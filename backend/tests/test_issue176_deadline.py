"""UF2 #176 — hạn gợi ý phải xếp đủ từng bước trước khi cho chốt."""

from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import func, select

from app.models import Session, Task
from app.models.user import UserPreference
from app.schemas.calendar import CalendarEvent, CalendarSource
from app.services.plan import candidates, contexts
from app.services.planning.calendar_ingestion import CalendarIngestionResult
from tests.test_local_planning_regressions import env as env
from tests.test_local_planning_regressions import headers, ready
from tests.test_local_planning_regressions import payload as payload

VN = ZoneInfo("Asia/Ho_Chi_Minh")


async def _candidate(env, payload, minutes, *, prefer_evenings=False):
    start = (datetime.now(VN) + timedelta(days=2)).replace(
        hour=8, minute=0, second=0, microsecond=0
    )
    deadline = start.replace(hour=23) + timedelta(days=1)
    summary = payload["summary"]
    summary["time_constraint"].update(
        input_timezone=VN.key, start_at=start.isoformat(), deadline_at=deadline.isoformat()
    )
    summary["availability"] = {
        "timezone": VN.key,
        "weekly_rules": [
            {"weekday": day, "start_local": "18:00", "end_local": "19:00"} for day in range(1, 8)
        ],
        "date_overrides": [],
    }
    if prefer_evenings:
        summary["extra_requirements"] = ["Ưu tiên buổi tối"]
        summary["availability"]["date_overrides"].append(
            {
                "date": (start.date() + timedelta(days=2)).isoformat(),
                "intervals": [
                    {"start_local": "09:00", "end_local": "12:00"},
                    {"start_local": "18:00", "end_local": "19:00"},
                ],
            }
        )
    draft = await ready(env, payload)
    response = await env["client"].post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates",
        headers=headers(),
        json={
            "source_summary_revision": draft["summary_revision"],
            "source_planning_input_revision": draft["planning_input_revision"],
            "manual_steps": [
                {
                    "order_index": i,
                    "title": f"Viết mục {i + 1}",
                    "expected_output": f"Mục {i + 1}",
                    "estimated_base_seconds": value * 60,
                }
                for i, value in enumerate(minutes)
            ],
        },
    )
    assert response.status_code == 201, response.text
    return start, deadline, response.json()["data"]


async def _apply(env, candidate, deadline=None):
    body = {"expected_review_revision": candidate["review_revision"]}
    if deadline:
        body["deadline_at"] = deadline.isoformat()
    return await env["client"].post(
        f"/api/v1/candidates/{candidate['candidate_id']}/apply-deadline",
        headers=headers(),
        json=body,
    )


async def _check_and_confirm(env, candidate, target):
    early = await _apply(env, candidate, target - timedelta(minutes=1))
    assert early.status_code == 409
    assert early.json()["error"]["code"] == "DEADLINE_INFEASIBLE"
    response = await _apply(env, candidate)
    assert response.status_code == 200, response.text
    plan = response.json()["data"]
    report = plan["feasibility"]
    assert report["fully_scheduled"] and report["status"] == "feasible"
    assert not report["unscheduled_step_keys"] and not report["extension_candidate_at"]
    assert plan["steps"] == candidate["steps"]
    for step in candidate["steps"]:
        actual = sum(
            s["work_seconds"]
            for s in plan["sessions"]
            if s["client_step_key"] == step["client_step_key"]
        )
        assert actual == step["buffered_work_seconds"] > 0
    assert all(datetime.fromisoformat(s["scheduled_end"]) <= target for s in plan["sessions"])
    async with env["db"]() as db:
        assert await db.scalar(select(func.count()).select_from(Task)) == 0
        assert await db.scalar(select(func.count()).select_from(Session)) == 0
    confirmed = await env["client"].post(
        f"/api/v1/candidates/{plan['candidate_id']}/confirm",
        headers=headers(),
        json={
            "expected_review_revision": plan["review_revision"],
            "expected_summary_revision": plan["source_summary_revision"],
            "expected_planning_input_revision": plan["source_planning_input_revision"],
            "expected_source_revisions": plan["source_revisions"],
        },
    )
    assert confirmed.status_code == 201, confirmed.text


@pytest.mark.parametrize(
    "minutes, prefer_evenings, expected",
    [([300], False, (7, 18, 10)), ([135], True, (2, 10, 12)), ([240, 540], False, (18, 18, 53))],
)
async def test_suggestion_schedules_every_step(env, payload, minutes, prefer_evenings, expected):
    start, deadline, candidate = await _candidate(
        env, payload, minutes, prefer_evenings=prefer_evenings
    )
    assert not candidate["feasibility"]["fully_scheduled"]
    manual = await _apply(env, candidate, deadline + timedelta(hours=2))
    assert manual.status_code == 409
    assert manual.json()["error"]["code"] == "DEADLINE_INFEASIBLE"
    day, hour, minute = expected
    target = datetime.fromisoformat(candidate["feasibility"]["earliest_feasible_end_at"])
    assert target == start.replace(hour=hour, minute=minute) + timedelta(days=day)
    await _check_and_confirm(env, candidate, target)


async def test_no_suggestion_beyond_max_horizon(env, payload):
    start, _, candidate = await _candidate(env, payload, [240, 540, 510])
    assert candidate["feasibility"]["earliest_feasible_end_at"] is None
    assert candidate["feasibility"]["suggested_extra_free_seconds_per_day"] > 0
    assert (await _apply(env, candidate)).json()["error"]["code"] == "NO_DEADLINE_SUGGESTION"
    manual = await _apply(env, candidate, start + timedelta(days=34))
    assert manual.status_code == 409
    assert manual.json()["error"]["code"] == "DEADLINE_INFEASIBLE"


async def test_preference_change_before_apply_invalidates_suggestion(env, payload):
    _, _, candidate = await _candidate(env, payload, [300])
    async with env["db"].begin() as db:
        pref = await db.scalar(select(UserPreference).where(UserPreference.user_id == env["owner"]))
        pref.effective_revision += 1
    response = await _apply(env, candidate)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "SOURCE_CHANGED"


@pytest.mark.parametrize("calendar", ["busy", "degraded", "changed", "timeout"])
async def test_step_edit_rechecks_future_calendar(env, payload, monkeypatch, calendar):
    source = CalendarSource(connection_id="test", google_calendar_id="primary")
    original = contexts._context_row

    def seed_calendar(user_id, context):
        return original(
            user_id,
            context.model_copy(
                update={
                    "selected_calendar_sources": [source],
                    "selected_calendar_ids": ["primary"],
                    "coverage_state": "complete",
                }
            ),
        )

    monkeypatch.setattr(contexts, "_context_row", seed_calendar)
    start, deadline, plan = await _candidate(env, payload, [20])
    assert plan["feasibility"]["fully_scheduled"]

    async def ingest(*args, query_start, query_end, **kwargs):
        applying = query_start < deadline
        if calendar == "degraded":
            return CalendarIngestionResult([], [], [], "degraded")
        if applying and calendar == "timeout":
            raise TimeoutError
        events = []
        if calendar == "busy" or (applying and calendar == "changed"):
            events.append(
                CalendarEvent(
                    **source.model_dump(),
                    google_event_id="busy",
                    start_at=deadline,
                    end_at=start + timedelta(days=4),
                )
            )
        return CalendarIngestionResult(events, [], [], "complete")

    monkeypatch.setattr(candidates, "ingest_calendar_sources", ingest)
    response = await env["client"].patch(
        f"/api/v1/candidates/{plan['candidate_id']}",
        headers=headers(),
        json={
            "expected_review_revision": plan["review_revision"],
            "edits": {
                "steps": [
                    {
                        "client_step_key": plan["steps"][0]["client_step_key"],
                        "estimated_base_seconds": 180 * 60,
                    }
                ]
            },
        },
    )
    assert response.status_code == 200, response.text
    edited = response.json()["data"]
    report = edited["feasibility"]
    if calendar == "degraded":
        assert report["earliest_feasible_end_at"] is None
        assert "CALENDAR_UNAVAILABLE" in {x["code"] for x in report["blocking_reasons"]}
        return
    target = datetime.fromisoformat(report["earliest_feasible_end_at"])
    if calendar == "busy":
        assert target == start.replace(hour=18, minute=16) + timedelta(days=6)
        await _check_and_confirm(env, edited, target)
        return

    draft_url = f"/api/v1/drafts/{plan['draft_id']}"
    before = (await env["client"].get(draft_url)).json()["data"]
    result = await _apply(env, edited)
    assert result.status_code == (503 if calendar == "timeout" else 409)
    assert result.json()["error"]["code"] == (
        "CALENDAR_UNAVAILABLE" if calendar == "timeout" else "DEADLINE_INFEASIBLE"
    )
    assert (await env["client"].get(draft_url)).json()["data"] == before

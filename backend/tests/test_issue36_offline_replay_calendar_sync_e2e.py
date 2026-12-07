"""Kiểm thử Issue #36: E2E Offline Replay (Idempotency-Key) -> UF6 -> Google Calendar Sync Worker."""

from __future__ import annotations

from datetime import UTC, datetime, timedelta
from typing import Any
from urllib.parse import parse_qs, urlsplit
from uuid import UUID, uuid4

import httpx
import pytest
from sqlalchemy import select

from app.api.deps import get_current_user
from app.core.database import get_db, make_engine, session_factory
from app.main import app
from app.models.calendar import (
    CalendarConnection,
    CalendarEventLink,
    CalendarSyncJob,
    PlanningContext,
)
from app.models.execution import CheckIn
from app.models.session import Session as SessionRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import User
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.user import CurrentUser
from app.services import reschedule_service, run_service
from app.services.calendar_sync_worker import process_calendar_sync_jobs
from app.services.google_calendar_client import (
    CalendarAuthError,
    CalendarConflictError,
    FakeCalendarClient,
    get_calendar_client,
    reset_fake_calendar_client,
)


def _auth_headers(user_id: UUID, idem_key: str | None = None) -> dict[str, str]:
    app.dependency_overrides[get_current_user] = lambda: CurrentUser(
        user_id=str(user_id),
        email=f"e2e36_{user_id.hex[:8]}@example.com",
        display_name="Trần Minh Khoa",
        is_active=True,
    )
    headers = {"Authorization": f"Bearer test-token-{user_id.hex[:8]}"}
    if idem_key:
        headers["Idempotency-Key"] = idem_key
    return headers


async def _seed_user(sf: Any, user_id: UUID) -> None:
    async with sf() as db:
        db.add(
            User(
                id=user_id,
                email=f"e2e36_{user_id.hex[:8]}@example.com",
                hashed_password="mocked_password",
                display_name="Trần Minh Khoa",
                is_active=True,
            )
        )
        await db.flush()
        db.add(
            UserPreferenceRow(
                user_id=user_id,
                revision=1,
                effective_revision=1,
                work_interval_seconds=1500,
                rest_interval_seconds=300,
                micro_task_seconds=120,
                reminder_offsets=[900, 600, 300],
                buffer_multiplier=1.2,
                reminder_style="gentle",
            )
        )
        await db.commit()


async def _connect_and_provision_google_calendar(
    client: httpx.AsyncClient,
    headers: dict[str, str],
) -> tuple[str, str]:
    r_auth = await client.post(
        "/api/v1/calendar/authorizations",
        headers=headers,
        json={"device_id": "android_e2e_offline"},
    )
    assert r_auth.status_code == 200, r_auth.text
    auth_url = r_auth.json()["data"]["auth_url"]
    state = parse_qs(urlsplit(auth_url).query)["state"][0]

    r_cb = await client.get(
        "/api/v1/calendar/oauth/callback",
        params={"state": state, "code": "mock_auth_code_123"},
        follow_redirects=False,
    )
    assert r_cb.status_code == 302, r_cb.text

    r_conns = await client.get("/api/v1/calendar/connections", headers=headers)
    assert r_conns.status_code == 200, r_conns.text
    conns = r_conns.json()["data"]
    assert len(conns) == 1
    conn = conns[0]
    assert conn["account_ref"] == "mock_user@gmail.com"
    assert conn["connection_state"] == "connected"
    conn_id = conn["connection_id"]

    r_prev = await client.post(
        f"/api/v1/calendar/connections/{conn_id}/configuration-previews",
        headers=headers,
        json={
            "read_calendar_ids": ["mock_user@gmail.com"],
            "existing_event_action": "provision_new",
        },
    )
    assert r_prev.status_code == 200, r_prev.text
    prev_data = r_prev.json()["data"]

    r_conf = await client.post(
        f"/api/v1/calendar/configuration-previews/{prev_data['preview_id']}/confirm",
        headers=headers,
        json={"expected_preview_revision": prev_data["preview_revision"]},
    )
    assert r_conf.status_code == 200, r_conf.text
    confirmed = r_conf.json()["data"]
    write_cal_id = confirmed["write_calendar_id"]
    assert write_cal_id
    return conn_id, write_cal_id


async def _create_and_confirm_uf2_task(
    client: httpx.AsyncClient,
    headers: dict[str, str],
    *,
    anchor_now: datetime,
    key_prefix: str,
    two_steps: bool = True,
    connection_id: str | None = None,
) -> dict[str, Any]:
    start_at = (anchor_now + timedelta(days=1)).replace(hour=8, minute=0, second=0, microsecond=0)
    deadline_at = start_at + timedelta(days=7)
    weekly_end = "10:00" if two_steps else "23:59"
    weekly_start = "09:00" if two_steps else "00:00"
    summary = {
        "title": "Xây dựng kiểm thử đồng bộ ngoại tuyến",
        "description": "Chạy thử nghiệm đầy đủ luồng offline replay và Calendar sync",
        "scope": "2 giai đoạn kiểm thử",
        "extra_requirements": [],
        "time_constraint": {
            "kind": "deadline",
            "start_at": start_at.isoformat(),
            "deadline_at": deadline_at.isoformat(),
            "input_timezone": "UTC",
        },
        "availability": {
            "timezone": "UTC",
            "weekly_rules": [
                {"weekday": wd, "start_local": weekly_start, "end_local": weekly_end}
                for wd in range(1, 8)
            ],
            "date_overrides": [],
        },
    }
    r_d = await client.post(
        "/api/v1/drafts",
        headers={**headers, "Idempotency-Key": f"{key_prefix}-draft"},
        json={
            "client_draft_id": f"{key_prefix}-cdraft",
            "input_source": "text",
            "summary": summary,
        },
    )
    assert r_d.status_code == 201, r_d.text
    draft = r_d.json()["data"]

    r_cs = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/confirm-summary",
        headers={**headers, "Idempotency-Key": f"{key_prefix}-csum"},
        json={"expected_summary_revision": draft["summary_revision"]},
    )
    assert r_cs.status_code == 200, r_cs.text

    if connection_id is not None:
        r_ctx = await client.post(
            "/api/v1/planning-contexts",
            headers={**headers, "Idempotency-Key": f"{key_prefix}-ctx"},
            json={
                "source_draft_id": draft["draft_id"],
                "expected_summary_revision": draft["summary_revision"],
                "from": start_at.isoformat(),
                "to": deadline_at.isoformat(),
                "selected_calendar_sources": [
                    {
                        "connection_id": connection_id,
                        "google_calendar_id": "mock_user@gmail.com",
                    }
                ],
                "manual_busy_intervals": [],
            },
        )
        assert r_ctx.status_code == 201, r_ctx.text

    r_loaded = await client.get(f"/api/v1/drafts/{draft['draft_id']}", headers=headers)
    assert r_loaded.status_code == 200, r_loaded.text
    loaded = r_loaded.json()["data"]

    manual_steps = [
        {
            "order_index": 0,
            "title": "Thực thi kịch bản offline vòng 1",
            "expected_output": "Hoàn tất ghi log vòng 1",
            "estimated_base_seconds": 5400 if two_steps else 1500,
        }
    ]
    if two_steps:
        manual_steps.append(
            {
                "order_index": 1,
                "title": "Rà soát và đối chiếu vòng 2",
                "expected_output": "Sẵn sàng đóng nhiệm vụ",
                "estimated_base_seconds": 1500,
            }
        )

    r_cand = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates",
        headers={**headers, "Idempotency-Key": f"{key_prefix}-cand"},
        json={
            "source_summary_revision": loaded["summary_revision"],
            "source_planning_input_revision": loaded["planning_input_revision"],
            "manual_steps": manual_steps,
        },
    )
    assert r_cand.status_code == 201, r_cand.text
    cand = r_cand.json()["data"]

    r_conf = await client.post(
        f"/api/v1/candidates/{cand['candidate_id']}/confirm",
        headers={**headers, "Idempotency-Key": f"{key_prefix}-conf"},
        json={
            "expected_review_revision": cand["review_revision"],
            "expected_summary_revision": cand["source_summary_revision"],
            "expected_planning_input_revision": cand["source_planning_input_revision"],
            "expected_source_revisions": cand["source_revisions"],
        },
    )
    assert r_conf.status_code == 201, r_conf.text
    conf_data = r_conf.json()["data"]
    conf_data["_candidate_source_revisions"] = cand["source_revisions"]
    return conf_data


def _assert_zero_duplicate_gcal_events(
    fake_client: FakeCalendarClient,
    write_cal_id: str,
) -> dict[str, dict[str, Any]]:
    events = fake_client.mock_events.get(write_cal_id, [])
    event_ids = [ev["id"] for ev in events]
    assert len(event_ids) == len(set(event_ids)), f"Trùng google_event_id: {event_ids}"

    by_session: dict[str, dict[str, Any]] = {}
    for ev in events:
        priv = ((ev.get("extendedProperties") or {}).get("private") or {})
        sess_id = priv.get("proactive_session_id")
        if sess_id:
            assert sess_id not in by_session, f"Trùng sự kiện cho session_id={sess_id}"
            by_session[sess_id] = ev
    return by_session


@pytest.mark.asyncio
async def test_issue36_full_offline_replay_postpone_skip_step_and_calendar_sync_idempotency(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    reset_fake_calendar_client()
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    anchor = datetime.now(UTC).replace(second=0, microsecond=0)
    clock = {"now": anchor}
    monkeypatch.setattr(run_service, "_current_utc_now", lambda now=None: now or clock["now"])
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or clock["now"])

    user_id = uuid4()
    fake_client = get_calendar_client()
    assert isinstance(fake_client, FakeCalendarClient)

    try:
        await _seed_user(sf, user_id)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(user_id)
            conn_id, write_cal_id = await _connect_and_provision_google_calendar(client, headers)

            confirmed = await _create_and_confirm_uf2_task(
                client,
                headers,
                anchor_now=anchor,
                key_prefix="e36-s1",
                two_steps=True,
                connection_id=conn_id,
            )
            task_id = confirmed["task"]["task_id"]
            steps = sorted(confirmed["task"]["steps"], key=lambda s: s["order_index"])
            step1_id = steps[0]["step_id"]
            sessions = sorted(confirmed["task"]["sessions"], key=lambda s: s["scheduled_start"])
            step1_sessions = [s for s in sessions if s["step_id"] == step1_id]
            step2_sessions = [s for s in sessions if s["step_id"] != step1_id]
            assert len(step1_sessions) >= 2
            assert len(step2_sessions) >= 1

            # 1. Worker đồng bộ lịch chính thức ban đầu lên Google Calendar để tất cảlink đều `synced`
            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            by_sess_initial = _assert_zero_duplicate_gcal_events(fake_client, write_cal_id)
            for s in sessions:
                assert s["session_id"] in by_sess_initial

            s1 = step1_sessions[0]
            s1_start = datetime.fromisoformat(s1["scheduled_start"])
            s1_end = datetime.fromisoformat(s1["scheduled_end"])

            # 2. Thiết bị vào offline -> replay mọi mutation X2 cùng Idempotency-Key
            clock["now"] = s1_start
            start_body = {
                "expected_schedule_revision": s1["schedule_revision"],
                "device_id": "android_e2e_offline",
                "requested_start_at": s1_start.isoformat(),
            }
            r_st1 = await client.post(
                f"/api/v1/sessions/{s1['session_id']}/start",
                headers={**headers, "Idempotency-Key": "replay-start-1"},
                json=start_body,
            )
            r_st2 = await client.post(
                f"/api/v1/sessions/{s1['session_id']}/start",
                headers={**headers, "Idempotency-Key": "replay-start-1"},
                json=start_body,
            )
            assert r_st1.status_code == 201 and r_st2.status_code == 201
            run_id = r_st1.json()["data"]["run_id"]
            assert r_st2.json()["data"]["run_id"] == run_id

            # /events PHẢI gửi trước /end
            clock["now"] = s1_start + timedelta(minutes=10)
            ev_body = {
                "device_id": "android_e2e_offline",
                "expected_run_revision": 1,
                "events": [
                    {
                        "event_id": "offline-ev-pause",
                        "event_type": "pause",
                        "occurred_at": (s1_start + timedelta(minutes=5)).isoformat(),
                        "segment_index": 0,
                        "work_elapsed_seconds": 300,
                        "rest_elapsed_seconds": 0,
                    },
                    {
                        "event_id": "offline-ev-resume",
                        "event_type": "resume",
                        "occurred_at": (s1_start + timedelta(minutes=8)).isoformat(),
                        "segment_index": 0,
                        "work_elapsed_seconds": 300,
                        "rest_elapsed_seconds": 0,
                    },
                ],
            }
            r_ev1 = await client.post(
                f"/api/v1/runs/{run_id}/events",
                headers={**headers, "Idempotency-Key": "replay-ev-1"},
                json=ev_body,
            )
            r_ev2 = await client.post(
                f"/api/v1/runs/{run_id}/events",
                headers={**headers, "Idempotency-Key": "replay-ev-1"},
                json=ev_body,
            )
            assert r_ev1.status_code == 200 and r_ev2.status_code == 200
            run_rev_after_ev = r_ev1.json()["data"]["run_revision"]
            assert r_ev2.json()["data"]["run_revision"] == run_rev_after_ev

            thought_body = {
                "client_thought_id": "offline-thought-1",
                "source_run_id": run_id,
                "input_type": "audio",
                "capture_state": "saved",
                "attempt_count": 1,
                "text_content": None,
            }
            r_th1 = await client.post(
                "/api/v1/thoughts",
                headers={**headers, "Idempotency-Key": "replay-th-1"},
                json=thought_body,
            )
            r_th2 = await client.post(
                "/api/v1/thoughts",
                headers={**headers, "Idempotency-Key": "replay-th-1"},
                json=thought_body,
            )
            assert r_th1.status_code == 201 and r_th2.status_code == 201
            thought_id = r_th1.json()["data"]["thought_id"]
            assert r_th2.json()["data"]["thought_id"] == thought_id

            clock["now"] = s1_end + timedelta(seconds=10)
            end_body = {
                "device_id": "android_e2e_offline",
                "expected_run_revision": run_rev_after_ev,
                "event_id": "offline-ev-end",
                "ended_at": s1_end.isoformat(),
                "end_reason": "timer_elapsed",
                "work_elapsed_seconds": s1["work_seconds"],
                "rest_elapsed_seconds": 0,
            }
            r_end1 = await client.post(
                f"/api/v1/runs/{run_id}/end",
                headers={**headers, "Idempotency-Key": "replay-end-1"},
                json=end_body,
            )
            r_end2 = await client.post(
                f"/api/v1/runs/{run_id}/end",
                headers={**headers, "Idempotency-Key": "replay-end-1"},
                json=end_body,
            )
            assert r_end1.status_code == 200 and r_end2.status_code == 200
            ci_id = r_end1.json()["data"]["check_in"]["checkin_id"]
            assert r_end2.json()["data"]["check_in"]["checkin_id"] == ci_id

            ci_body = {
                "expected_response_revision": 0,
                "responded_at": (s1_end + timedelta(seconds=20)).isoformat(),
                "session_outcome": "skipped",
                "skip_scope": "postpone_session",
                "step_completed": False,
                "task_completed": False,
            }
            r_ci1 = await client.put(
                f"/api/v1/check-ins/{ci_id}/response",
                headers={**headers, "Idempotency-Key": "replay-ci-1"},
                json=ci_body,
            )
            r_ci2 = await client.put(
                f"/api/v1/check-ins/{ci_id}/response",
                headers={**headers, "Idempotency-Key": "replay-ci-1"},
                json=ci_body,
            )
            assert r_ci1.status_code == 200 and r_ci2.status_code == 200

            async with sf() as db_rev:
                latest_task = await db_rev.scalar(select(TaskRow).where(TaskRow.id == UUID(task_id)))
                latest_ctx = await db_rev.scalar(
                    select(PlanningContext)
                    .where(PlanningContext.user_id == user_id)
                    .order_by(PlanningContext.revision.desc())
                    .limit(1)
                )
                assert latest_task is not None
                sched_ver = confirmed["schedule_version"]["version_number"]
                prop_revs = {
                    "task": latest_task.revision,
                    "schedule": sched_ver,
                    "availability": 0,
                    "settings": 1,
                    "calendar": latest_ctx.revision if latest_ctx is not None else 0,
                }
            prop_body = {
                "trigger_reason": "checkin_skipped",
                "target_task_id": task_id,
                "allowed_task_ids": [task_id],
                "expected_base_schedule_revision": sched_ver,
                "expected_source_revisions": prop_revs,
            }

            r_prop1 = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "replay-prop-1"},
                json=prop_body,
            )
            r_prop2 = await client.post(
                "/api/v1/proposals",
                headers={**headers, "Idempotency-Key": "replay-prop-1"},
                json=prop_body,
            )
            assert r_prop1.status_code == 201 and r_prop2.status_code == 201
            prop = r_prop1.json()["data"]
            assert prop["proposed_changes"]["sessions_to_add"][0]["reason"] == "postpone_session_replacement"

            app_body = {
                "expected_proposal_revision": prop["proposal_revision"],
                "expected_base_schedule_revision": prop["base_schedule_revision"],
                "expected_source_revisions": prop["source_revisions"],
                "start_continuation": False,
            }
            r_app1 = await client.post(
                f"/api/v1/proposals/{prop['proposal_id']}/approve",
                headers={**headers, "Idempotency-Key": "replay-app-1"},
                json=app_body,
            )
            r_app2 = await client.post(
                f"/api/v1/proposals/{prop['proposal_id']}/approve",
                headers={**headers, "Idempotency-Key": "replay-app-1"},
                json=app_body,
            )
            assert r_app1.status_code == 200 and r_app2.status_code == 200

            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            by_sess_after_postpone = _assert_zero_duplicate_gcal_events(fake_client, write_cal_id)
            async with sf() as db_check:
                rep_sess = await db_check.scalar(
                    select(SessionRow)
                    .where(
                        SessionRow.step_id == UUID(step1_id),
                        SessionRow.status == "scheduled",
                    )
                    .order_by(SessionRow.scheduled_start.asc())
                )
                assert rep_sess is not None
                assert str(rep_sess.id) in by_sess_after_postpone

            # 3. Hoàn tất replay DELETE thought X2
            r_del1 = await client.request(
                "DELETE",
                f"/api/v1/thoughts/{thought_id}",
                headers={**headers, "Idempotency-Key": "replay-del-th-1"},
                json={"expected_thought_revision": 1},
            )
            r_del2 = await client.request(
                "DELETE",
                f"/api/v1/thoughts/{thought_id}",
                headers={**headers, "Idempotency-Key": "replay-del-th-1"},
                json={"expected_thought_revision": 1},
            )
            assert r_del1.status_code == 200 and r_del2.status_code == 200
            assert r_del1.json()["data"]["deleted"] is True

            # 4. Bắt đầu phiên bù Step 1 -> CheckIn `skip_step` -> Google Calendar DELETE thật phiên s2
            rep_start = rep_sess.scheduled_start.astimezone(UTC)
            clock["now"] = rep_start
            r_rep_st = await client.post(
                f"/api/v1/sessions/{rep_sess.id}/start",
                headers={**headers, "Idempotency-Key": "skipstep-st"},
                json={
                    "expected_schedule_revision": rep_sess.schedule_revision,
                    "device_id": "android_e2e_offline",
                    "requested_start_at": rep_start.isoformat(),
                },
            )
            assert r_rep_st.status_code == 201, r_rep_st.text
            rep_run = r_rep_st.json()["data"]

            clock["now"] = rep_start + timedelta(minutes=5)
            r_rep_end = await client.post(
                f"/api/v1/runs/{rep_run['run_id']}/end",
                headers={**headers, "Idempotency-Key": "skipstep-end"},
                json={
                    "device_id": "android_e2e_offline",
                    "expected_run_revision": rep_run["run_revision"],
                    "event_id": "skipstep-end-ev",
                    "ended_at": clock["now"].isoformat(),
                    "end_reason": "user_stopped",
                    "work_elapsed_seconds": 300,
                    "rest_elapsed_seconds": 0,
                },
            )
            assert r_rep_end.status_code == 200, r_rep_end.text
            ci2_id = r_rep_end.json()["data"]["check_in"]["checkin_id"]

            r_skip1 = await client.put(
                f"/api/v1/check-ins/{ci2_id}/response",
                headers={**headers, "Idempotency-Key": "skipstep-ci"},
                json={
                    "expected_response_revision": 0,
                    "responded_at": (clock["now"] + timedelta(seconds=5)).isoformat(),
                    "session_outcome": "skipped",
                    "skip_scope": "skip_step",
                    "step_completed": False,
                    "task_completed": False,
                },
            )
            r_skip2 = await client.put(
                f"/api/v1/check-ins/{ci2_id}/response",
                headers={**headers, "Idempotency-Key": "skipstep-ci"},
                json={
                    "expected_response_revision": 0,
                    "responded_at": (clock["now"] + timedelta(seconds=5)).isoformat(),
                    "session_outcome": "skipped",
                    "skip_scope": "skip_step",
                    "step_completed": False,
                    "task_completed": False,
                },
            )
            assert r_skip1.status_code == 200 and r_skip2.status_code == 200

            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            by_sess_after_skip = _assert_zero_duplicate_gcal_events(fake_client, write_cal_id)
            s2_id = step1_sessions[1]["session_id"]
            assert s2_id not in by_sess_after_skip
            for st2_s in step2_sessions:
                assert st2_s["session_id"] in by_sess_after_skip
    finally:
        app.dependency_overrides.clear()
        reset_fake_calendar_client()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue36_offline_late_end_over_300s_no_respond_idempotent(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    reset_fake_calendar_client()
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    anchor = datetime.now(UTC).replace(second=0, microsecond=0)
    clock = {"now": anchor}
    monkeypatch.setattr(run_service, "_current_utc_now", lambda now=None: now or clock["now"])

    user_id = uuid4()

    try:
        await _seed_user(sf, user_id)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(user_id)
            confirmed = await _create_and_confirm_uf2_task(
                client, headers, anchor_now=anchor, key_prefix="e36-s2", two_steps=False
            )
            s1 = sorted(confirmed["task"]["sessions"], key=lambda s: s["scheduled_start"])[0]
            s1_start = datetime.fromisoformat(s1["scheduled_start"])
            s1_end = datetime.fromisoformat(s1["scheduled_end"])

            clock["now"] = s1_start
            r_st = await client.post(
                f"/api/v1/sessions/{s1['session_id']}/start",
                headers={**headers, "Idempotency-Key": "late-st"},
                json={
                    "expected_schedule_revision": s1["schedule_revision"],
                    "device_id": "android_e2e_offline",
                    "requested_start_at": s1_start.isoformat(),
                },
            )
            assert r_st.status_code == 201, r_st.text
            run_data = r_st.json()["data"]

            # Offline > 300s sau ended_at mới đồng bộ /end X2
            clock["now"] = s1_end + timedelta(seconds=360)
            end_body = {
                "device_id": "android_e2e_offline",
                "expected_run_revision": run_data["run_revision"],
                "event_id": "late-end-ev",
                "ended_at": s1_end.isoformat(),
                "end_reason": "timer_elapsed",
                "work_elapsed_seconds": 1500,
                "rest_elapsed_seconds": 0,
            }
            r_end1 = await client.post(
                f"/api/v1/runs/{run_data['run_id']}/end",
                headers={**headers, "Idempotency-Key": "late-end"},
                json=end_body,
            )
            r_end2 = await client.post(
                f"/api/v1/runs/{run_data['run_id']}/end",
                headers={**headers, "Idempotency-Key": "late-end"},
                json=end_body,
            )
            assert r_end1.status_code == 200 and r_end2.status_code == 200
            assert r_end1.json()["data"]["check_in"]["response_state"] == "no_respond"
            assert r_end2.json()["data"]["check_in"]["response_state"] == "no_respond"
            assert r_end1.json()["data"]["dnd_release_at"] is not None

        async with sf() as db_check:
            sess_row = await db_check.scalar(
                select(SessionRow).where(SessionRow.id == UUID(s1["session_id"]))
            )
            assert sess_row is not None
            assert sess_row.status != "completed"
            cis = (
                await db_check.scalars(
                    select(CheckIn).where(CheckIn.run_id == UUID(run_data["run_id"]))
                )
            ).all()
            assert len(cis) == 1
            assert cis[0].response_state == "no_respond"
    finally:
        app.dependency_overrides.clear()
        reset_fake_calendar_client()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue36_412_etag_conflict_retry_zero_duplicate_events(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    reset_fake_calendar_client()
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    anchor = datetime.now(UTC).replace(second=0, microsecond=0)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or anchor)

    user_id = uuid4()
    fake_client = get_calendar_client()
    assert isinstance(fake_client, FakeCalendarClient)

    try:
        await _seed_user(sf, user_id)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(user_id)
            conn_id, write_cal_id = await _connect_and_provision_google_calendar(client, headers)

            confirmed = await _create_and_confirm_uf2_task(
                client,
                headers,
                anchor_now=anchor,
                key_prefix="e36-s3",
                two_steps=False,
                connection_id=conn_id,
            )
            s1 = sorted(confirmed["task"]["sessions"], key=lambda s: s["scheduled_start"])[0]

            # Sync ban đầu -> event tồn tại trên FakeCalendarClient với link synced
            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            async with sf() as db_setup:
                link = await db_setup.scalar(
                    select(CalendarEventLink).where(
                        CalendarEventLink.session_id == UUID(s1["session_id"]),
                        CalendarEventLink.is_current.is_(True),
                    )
                )
                assert link is not None
                job = CalendarSyncJob(
                    id=uuid4(),
                    user_id=user_id,
                    connection_id=link.connection_id,
                    event_link_id=link.id,
                    target_kind="session_event",
                    target_ref=s1["session_id"],
                    operation="update",
                    target_schedule_revision=2,
                    expected_google_etag=link.google_etag,
                    payload_snapshot={
                        "id": link.google_event_id,
                        "summary": "Cập nhật phiên tập trung",
                        "start": {"dateTime": s1["scheduled_start"], "timeZone": "UTC"},
                        "end": {"dateTime": s1["scheduled_end"], "timeZone": "UTC"},
                        "extendedProperties": {
                            "private": {
                                "proactive_session_id": s1["session_id"],
                                "proactive_schedule_revision": "2",
                            }
                        },
                    },
                    idempotency_key=f"sync_412_{s1['session_id']}",
                    job_state="queued",
                    attempt_count=0,
                )
                db_setup.add(job)
                await db_setup.commit()
                update_job_id = job.id
                link_id = link.id

            # Tiêm lỗi 412 một lần ở lần sync đầu tiên
            orig_update = fake_client.update_event
            conflict_calls = {"count": 0}

            async def flaky_update(*args: Any, **kwargs: Any) -> dict[str, Any]:
                conflict_calls["count"] += 1
                if conflict_calls["count"] == 1:
                    raise CalendarConflictError("Simulated 412 ETag mismatch")
                return await orig_update(*args, **kwargs)

            monkeypatch.setattr(fake_client, "update_event", flaky_update)

            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            async with sf() as db_mid:
                mid_job = await db_mid.scalar(
                    select(CalendarSyncJob).where(CalendarSyncJob.id == update_job_id)
                )
                mid_link = await db_mid.scalar(
                    select(CalendarEventLink).where(CalendarEventLink.id == link_id)
                )
                assert mid_job is not None and mid_job.job_state == "conflict"
                assert mid_job.last_error_code == "ETAG_CONFLICT_412"
                assert mid_link is not None and mid_link.sync_state == "conflict"

            r_retry = await client.post(
                f"/api/v1/calendar/sync-jobs/{update_job_id}/retry",
                headers=headers,
                json={"expected_job_revision": mid_job.revision},
            )
            assert r_retry.status_code == 200, r_retry.text

            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            async with sf() as db_done:
                done_job = await db_done.scalar(
                    select(CalendarSyncJob).where(CalendarSyncJob.id == update_job_id)
                )
                done_link = await db_done.scalar(
                    select(CalendarEventLink).where(CalendarEventLink.id == link_id)
                )
                assert done_job is not None and done_job.job_state == "completed"
                assert done_link is not None and done_link.sync_state == "synced"

            by_sess = _assert_zero_duplicate_gcal_events(fake_client, write_cal_id)
            assert s1["session_id"] in by_sess
    finally:
        app.dependency_overrides.clear()
        reset_fake_calendar_client()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue36_401_needs_reconnect_oauth_recovery_retry_preserves_plan(
    sqlite_migration: tuple[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    reset_fake_calendar_client()
    url, alembic = sqlite_migration
    alembic("upgrade", "head")
    engine = make_engine(url)
    sf = session_factory(engine)

    async def _override_db():
        async with sf() as session:
            yield session

    app.dependency_overrides[get_db] = _override_db
    anchor = datetime.now(UTC).replace(second=0, microsecond=0)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or anchor)

    user_id = uuid4()
    fake_client = get_calendar_client()
    assert isinstance(fake_client, FakeCalendarClient)

    try:
        await _seed_user(sf, user_id)
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            headers = _auth_headers(user_id)
            conn_id, write_cal_id = await _connect_and_provision_google_calendar(client, headers)

            confirmed = await _create_and_confirm_uf2_task(
                client,
                headers,
                anchor_now=anchor,
                key_prefix="e36-s4",
                two_steps=False,
                connection_id=conn_id,
            )
            task_id = confirmed["task"]["task_id"]
            session_ids = [s["session_id"] for s in confirmed["task"]["sessions"]]

            # Tiêm lỗi 401 khi worker chạy đồng bộ các job `queued` vừa tạo
            orig_create = fake_client.create_event
            auth_fail = {"enabled": True}

            async def revoked_create(*args: Any, **kwargs: Any) -> dict[str, Any]:
                if auth_fail["enabled"]:
                    raise CalendarAuthError("Token revoked")
                return await orig_create(*args, **kwargs)

            monkeypatch.setattr(fake_client, "create_event", revoked_create)

            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            async with sf() as db_revoked:
                conn_row = await db_revoked.scalar(
                    select(CalendarConnection).where(CalendarConnection.id == UUID(conn_id))
                )
                assert conn_row is not None
                assert conn_row.connection_state == "needs_reconnect"

                failed_jobs = (
                    await db_revoked.scalars(
                        select(CalendarSyncJob).where(
                            CalendarSyncJob.user_id == user_id,
                            CalendarSyncJob.job_state == "failed",
                        )
                    )
                ).all()
                assert len(failed_jobs) >= 1
                assert all(j.last_error_code == "AUTH_EXPIRED" for j in failed_jobs)

                # Task/Step/Session cục bộ vẫn được giữ nguyên vẹn
                task_row = await db_revoked.scalar(select(TaskRow).where(TaskRow.id == UUID(task_id)))
                step_rows = (
                    await db_revoked.scalars(select(StepRow).where(StepRow.task_id == UUID(task_id)))
                ).all()
                sess_rows = (
                    await db_revoked.scalars(
                        select(SessionRow).where(
                            SessionRow.id.in_([UUID(sid) for sid in session_ids])
                        )
                    )
                ).all()
                assert task_row is not None
                assert len(step_rows) >= 1
                assert len(sess_rows) == len(session_ids)

            # Reconnect OAuth (fake_client trả account_ref="mock_user@gmail.com")
            auth_fail["enabled"] = False
            r_auth2 = await client.post(
                "/api/v1/calendar/authorizations",
                headers=headers,
                json={"device_id": "android_e2e_offline"},
            )
            assert r_auth2.status_code == 200, r_auth2.text
            state2 = parse_qs(urlsplit(r_auth2.json()["data"]["auth_url"]).query)["state"][0]
            r_cb2 = await client.get(
                "/api/v1/calendar/oauth/callback",
                params={"state": state2, "code": "mock_auth_code_123"},
                follow_redirects=False,
            )
            assert r_cb2.status_code == 302, r_cb2.text

            r_conns = await client.get("/api/v1/calendar/connections", headers=headers)
            assert r_conns.status_code == 200
            assert r_conns.json()["data"][0]["connection_state"] == "connected"

            for job in failed_jobs:
                r_ret = await client.post(
                    f"/api/v1/calendar/sync-jobs/{job.id}/retry",
                    headers=headers,
                    json={"expected_job_revision": job.revision},
                )
                assert r_ret.status_code == 200, r_ret.text

            async with sf() as worker_db:
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)
                await process_calendar_sync_jobs(worker_db, user_id=user_id, limit=50)

            async with sf() as db_ok:
                all_jobs = (
                    await db_ok.scalars(
                        select(CalendarSyncJob).where(CalendarSyncJob.user_id == user_id)
                    )
                ).all()
                assert all(j.job_state == "completed" for j in all_jobs)

            by_sess = _assert_zero_duplicate_gcal_events(fake_client, write_cal_id)
            for sid in session_ids:
                assert sid in by_sess
    finally:
        app.dependency_overrides.clear()
        reset_fake_calendar_client()
        await engine.dispose()

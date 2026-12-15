
"""Kiểm chứng FB22 qua HTTP, lịch đã chốt và lịch sử trước migration."""

import pytest
from sqlalchemy import select, text

from app.core.database import make_engine
from app.models.step import Step
from app.services.planning.durations import calculate_buffered_work
from tests.test_local_planning_regressions import env as env
from tests.test_local_planning_regressions import headers, ready
from tests.test_local_planning_regressions import payload as payload
from tests.test_w312_w317_uf7_settings_suggestions import _seed_completed_steps_for_suggestion


async def _history(env, owner, ratios, title, *, dirty=False):
    async with env["db"]() as db:
        ids = await _seed_completed_steps_for_suggestion(
            db, owner, ratios, include_dirty_samples=dirty
        )
        for step in (await db.scalars(select(Step).where(Step.id.in_(ids)))).all():
            assert step.estimation_basis is None
            assert step.pace_multiplier == 1.0
            step.title = title
        await db.commit()


async def _candidate(env, payload, *titles):
    draft = await ready(env, payload)
    reply = await env["client"].post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates",
        headers=headers(),
        json={
            "source_summary_revision": draft["summary_revision"],
            "source_planning_input_revision": draft["planning_input_revision"],
            "manual_steps": [
                {
                    "title": title,
                    "expected_output": "Một kết quả đã kiểm tra",
                    "estimated_base_seconds": 1200,
                    "order_index": index,
                }
                for index, title in enumerate(titles)
            ],
        },
    )
    assert reply.status_code == 201, reply.text
    return reply.json()["data"]


@pytest.mark.parametrize(("sample_count", "pace"), [(0, 1.0), (3, 1.15), (7, 1.35), (15, 1.35)])
async def test_uf2_http_history_and_scheduled_work(env, payload, sample_count, pace):
    await _history(env, env["other"], [1.8] * 10, "Debug API của người khác")
    await _history(
        env, env["owner"], [1.4] * sample_count + [3.2], "Debug API", dirty=True
    )
    result = await _candidate(env, payload, "Debug API", "Dọn inbox")
    analytical, routine = result["steps"]
    basis = analytical["estimation_basis"]
    assert basis["cognitive_group"] == "analytical"
    assert basis["sample_count"] == min(sample_count, 10)
    assert basis["global_sample_count"] == sample_count
    assert basis["outlier_excluded_count"] == 1
    assert basis["pace_multiplier"] == pace
    assert basis["buffer_multiplier"] == analytical["buffer_multiplier"] == 1.2
    assert basis["user_override_respected"] is True
    assert "dự phòng" in basis["plain_language_summary"]
    assert analytical["estimated_base_seconds"] == 1200
    planned = calculate_buffered_work(1200, 1.2, pace_multiplier=pace)
    adjusted = calculate_buffered_work(1200, 1.0, pace_multiplier=pace)
    assert analytical["buffered_work_seconds"] == planned
    assert analytical["buffer_extra_seconds"] == planned - adjusted
    assert result["feasibility"]["fully_scheduled"] is True
    assert sum(
        session["work_seconds"]
        for session in result["sessions"]
        if session["client_step_key"] == analytical["client_step_key"]
    ) == planned
    assert routine["estimation_basis"]["sample_count"] == 0
    assert routine["estimation_basis"]["pace_multiplier"] == 1.0

    if sample_count == 15:
        client = env["client"]
        reply = await client.post(
            f"/api/v1/candidates/{result['candidate_id']}/confirm",
            headers=headers(),
            json={
                "expected_review_revision": result["review_revision"],
                "expected_summary_revision": result["source_summary_revision"],
                "expected_planning_input_revision": result["source_planning_input_revision"],
                "expected_source_revisions": result["source_revisions"],
            },
        )
        assert reply.status_code == 201, reply.text
        confirmed = reply.json()["data"]["task"]
        reply = await client.get(f"/api/v1/tasks/{confirmed['task_id']}")
        assert reply.status_code == 200, reply.text
        stored = reply.json()["data"]["steps"][0]
        assert stored["estimated_base_seconds"] == 1200
        assert stored["estimation_basis"] == basis

        changed = await client.post(
            "/api/v1/settings/change-requests",
            headers=headers(),
            json={
                "expected_preferences_revision": 1,
                "changes": {"preferences": {"buffer_multiplier": 1.4}},
            },
        )
        assert changed.status_code == 200, changed.text
        assert changed.json()["data"]["application_state"] == "pending_review"
        proposal = (await client.get("/api/v1/proposals/current")).json()["data"]
        assert changed.json()["data"]["pending_proposal_id"] == proposal["proposal_id"]
        effective = (await client.get("/api/v1/preferences")).json()["data"]
        assert effective["buffer_multiplier"] == 1.2
        approved = await client.post(
            f"/api/v1/proposals/{proposal['proposal_id']}/approve",
            headers=headers(),
            json={
                "expected_proposal_revision": proposal["proposal_revision"],
                "expected_base_schedule_revision": proposal["base_schedule_revision"],
                "expected_source_revisions": proposal["source_revisions"],
            },
        )
        assert approved.status_code == 200, approved.text
        after = (await client.get(f"/api/v1/tasks/{confirmed['task_id']}")).json()["data"]
        updated_step = after["steps"][0]
        assert updated_step["estimation_basis"]["pace_multiplier"] == 1.35
        assert updated_step["estimation_basis"]["buffer_multiplier"] == 1.4
        assert updated_step["estimation_basis"]["combined_effective_multiplier"] == 1.89
        assert sum(
            session["work_seconds"]
            for session in after["sessions"]
            if session["step_id"] == updated_step["step_id"] and session["status"] == "scheduled"
        ) == calculate_buffered_work(1200, 1.4, pace_multiplier=1.35)


async def test_uf7_http_residual_snapshot_does_not_overwrite_manual_setting(env):
    await _history(env, env["owner"], [1.0] * 6 + [1.55] * 4, "Dọn inbox", dirty=True)
    client = env["client"]
    manual = await client.post(
        "/api/v1/settings/change-requests",
        headers=headers(),
        json={"expected_preferences_revision": 1, "changes": {"preferences": {"buffer_multiplier": 1.3}}},
    )
    assert manual.status_code in (200, 201), manual.text
    suggestion = await client.get("/api/v1/suggestions/current")
    assert suggestion.status_code == 200, suggestion.text
    data = suggestion.json()["data"]
    assert data["current_value"] == 1.3
    assert data["suggested_value"] == 1.55
    assert data["sample_count"] == 10
    basis = data["estimation_basis"]
    assert basis["buffer_multiplier"] == 1.3
    assert basis["pace_by_group"]["routine"] == 1.0
    assert basis["residual_p75"] == 1.55
    assert basis["user_override_respected"] is True
    assert data["policy_revision"] == "v3_pace_buffer_separated_eb"
    assert (await client.get("/api/v1/suggestions/current")).json()["data"] == data
    preference = await client.get("/api/v1/preferences")
    assert preference.json()["data"]["buffer_multiplier"] == 1.3


async def test_uf7_stable_slow_work_does_not_generate_duplicate_buffer(env):
    # A20 đề xuất 1.6 từ tỷ số thô. FB22 ghi nhận tốc độ trước, phần dư chỉ còn 1.10.
    await _history(env, env["owner"], [1.6] * 10, "Debug API")
    reply = await env["client"].get("/api/v1/suggestions/current")
    assert reply.status_code == 200, reply.text
    assert reply.json()["data"] is None



async def test_fb22_upgrades_and_downgrades_existing_sqlite_step(sqlite_migration):
    url, alembic = sqlite_migration
    alembic("upgrade", "20261211_01")
    engine = make_engine(url)
    try:
        async with engine.begin() as conn:
            await conn.execute(text(
                "INSERT INTO users (id, email, display_name, created_at, updated_at, revision, "
                "is_active, current_streak_days, streak_frozen, streak_freeze_tokens) "
                "VALUES ('00000000000000000000000000000001', 'legacy@example.test', 'Legacy', "
                "CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 1, true, 0, false, 2)"
            ))
            await conn.execute(text(
                "INSERT INTO tasks (id, user_id, title, time_constraint, status, decomposition_state, "
                "created_at, updated_at, revision, avoidance_count) "
                "VALUES ('00000000000000000000000000000002', '00000000000000000000000000000001', "
                "'Legacy', '{}', 'confirmed', 'complete', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 1, 0)"
            ))
            await conn.execute(text(
                "INSERT INTO steps (id, user_id, task_id, title, order_index, estimated_base_seconds, "
                "remaining_base_seconds, buffer_multiplier, estimate_source, status, created_at, updated_at, "
                "revision) VALUES ('00000000000000000000000000000003', '00000000000000000000000000000001', "
                "'00000000000000000000000000000002', 'Legacy', 0, 1200, 1200, 1.2, "
                "'user_confirmed', 'pending', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 1)"
            ))
        alembic("upgrade", "head")
        async with engine.connect() as conn:
            result = await conn.execute(text("SELECT estimated_base_seconds, estimation_basis FROM steps"))
            assert result.one() == (1200, None)
        alembic("downgrade", "20261211_01")
        async with engine.connect() as conn:
            assert await conn.scalar(text("SELECT estimated_base_seconds FROM steps")) == 1200
    finally:
        await engine.dispose()

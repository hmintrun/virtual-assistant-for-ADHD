"""Regression coverage for UF2 decomposition reuse and in-flight duplicates."""

import asyncio
from datetime import datetime, timedelta
from unittest.mock import AsyncMock
from uuid import UUID

import pytest

from app.models.planning import PlanCandidate
from app.schemas.task import StepPromptItem, TaskDecompositionResult
from app.services import plan_service
from tests.test_local_planning_regressions import env as env
from tests.test_local_planning_regressions import generate, headers, ready
from tests.test_local_planning_regressions import payload as payload


def decomposition(tier="tier_1_gemini"):
    return TaskDecompositionResult(
        task_title="Viết báo cáo",
        steps=[
            StepPromptItem(
                order_index=index + 1,
                title=title,
                expected_output=output,
                estimated_minutes=minutes,
                micro_task_prompt=micro,
                estimation_rationale=rationale,
            )
            for index, (title, output, minutes, micro, rationale) in enumerate(
                (
                    (
                        "Đọc nguồn",
                        "Danh sách tài liệu",
                        50,
                        "Mở danh sách.",
                        "Cần đối chiếu từng mục trong danh sách tài liệu.",
                    ),
                    (
                        "Viết nháp",
                        "Báo cáo hai trang",
                        60,
                        "Mở file báo cáo.",
                        "Cần tổng hợp số liệu và viết đủ hai trang.",
                    ),
                )
            )
        ],
        reasoning="Đối chiếu nguồn trước khi viết.",
        generation_tier=tier,
    )


async def patch_summary(env, draft, changes):
    client = env["client"]
    url = f"/api/v1/drafts/{draft['draft_id']}"
    response = await client.patch(
        url,
        headers=headers(),
        json={
            "expected_summary_revision": draft["summary_revision"],
            "expected_planning_input_revision": draft["planning_input_revision"],
            "changes": {"summary": changes},
        },
    )
    assert response.status_code == 200, response.text
    updated = response.json()["data"]
    if updated["stage"] != "summary_confirmed":
        response = await client.post(
            f"{url}/confirm-summary",
            headers=headers(),
            json={"expected_summary_revision": updated["summary_revision"]},
        )
        assert response.status_code == 200, response.text
        updated = response.json()["data"]
    return updated


async def patch_first_step(env, candidate, **changes):
    response = await env["client"].patch(
        f"/api/v1/candidates/{candidate['candidate_id']}",
        headers=headers(),
        json={
            "expected_review_revision": candidate["review_revision"],
            "edits": {
                "steps": [
                    {
                        "client_step_key": candidate["steps"][0]["client_step_key"],
                        **changes,
                    }
                ]
            },
        },
    )
    assert response.status_code == 200, response.text
    return response.json()["data"]


@pytest.mark.asyncio
@pytest.mark.parametrize("legacy_candidate", [False, True])
async def test_reschedule_reuses_reviewed_steps_and_recomputes_schedule(
    env, payload, monkeypatch, legacy_candidate,
):
    decompose = AsyncMock(return_value=decomposition())
    enrich = AsyncMock(side_effect=AssertionError("preview called LLM enrichment"))
    monkeypatch.setattr(plan_service.ai_service, "decompose_task", decompose)
    monkeypatch.setattr(plan_service.ai_service, "enrich_split_sessions", enrich)

    draft = await ready(env, payload)
    initial = await generate(env, draft)
    assert initial["decomposition_reused"] is False
    reviewed = await patch_first_step(
        env, initial, estimated_base_seconds=2100, title="Đọc tài liệu đã chọn"
    )
    before = reviewed["steps"]
    assert before[0]["estimated_base_seconds"] == 2100
    if legacy_candidate:
        async with env["db"]() as db:
            row = await db.get(PlanCandidate, UUID(reviewed["candidate_id"]))
            assert row is not None
            row.feasibility = {
                key: value
                for key, value in row.feasibility.items()
                if not key.startswith("_decomposition_")
            }
            await db.commit()

    time_constraint = payload["summary"]["time_constraint"]
    later_deadline = datetime.fromisoformat(time_constraint["deadline_at"]) + timedelta(hours=2)
    draft = await patch_summary(
        env,
        draft,
        {"time_constraint": {**time_constraint, "deadline_at": later_deadline.isoformat()}},
    )
    regenerated = await generate(env, draft)
    decompose.assert_awaited_once()
    enrich.assert_not_awaited()
    assert regenerated["decomposition_reused"] is True
    assert regenerated["reused_from_candidate_id"] == initial["candidate_id"]
    assert regenerated["steps"] == before
    assert regenerated["plan_reasoning"] == initial["plan_reasoning"]
    assert regenerated["source_planning_input_revision"] == draft["planning_input_revision"]

    reload = await env["client"].get(f"/api/v1/candidates/{regenerated['candidate_id']}")
    assert reload.status_code == 200, reload.text
    assert reload.json()["data"]["reused_from_candidate_id"] == initial["candidate_id"]

    reviewed_again = await patch_first_step(env, regenerated, title="Tên tạm")
    undone = await env["client"].post(
        f"/api/v1/candidates/{regenerated['candidate_id']}/undo",
        headers=headers(),
        json={"expected_review_revision": reviewed_again["review_revision"]},
    )
    assert undone.status_code == 200, undone.text
    restored = undone.json()["data"]
    assert restored["steps"] == before
    assert restored["reused_from_candidate_id"] == initial["candidate_id"]
    after_undo = await generate(env, draft)
    assert after_undo["steps"] == before
    assert after_undo["reused_from_candidate_id"] == regenerated["candidate_id"]
    decompose.assert_awaited_once()

    draft = await patch_summary(env, draft, {"scope": "One additional summary document"})
    revised_scope = await generate(env, draft)
    assert revised_scope["decomposition_reused"] is False
    assert decompose.await_count == 2

    forced = await env["client"].post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates",
        headers=headers(),
        json={
            "source_summary_revision": draft["summary_revision"],
            "source_planning_input_revision": draft["planning_input_revision"],
            "force_redecompose": True,
        },
    )
    assert forced.status_code == 201, forced.text
    assert forced.json()["data"]["decomposition_reused"] is False
    assert decompose.await_count == 3


@pytest.mark.asyncio
@pytest.mark.parametrize("edited", [False, True])
async def test_fallback_retry_and_preserving_reviewed_fallback(env, payload, monkeypatch, edited):
    decompose = AsyncMock(side_effect=[decomposition("tier_3_rule_based"), decomposition()])
    monkeypatch.setattr(plan_service.ai_service, "decompose_task", decompose)
    draft = await ready(env, payload)
    first = await generate(env, draft)
    if edited:
        first = await patch_first_step(env, first, title="Giữ tên đã sửa")
    second = await generate(env, draft)
    third = await generate(env, draft)
    assert second["decomposition_reused"] is edited
    assert third["decomposition_reused"] is True
    assert decompose.await_count == (1 if edited else 2)
    if edited:
        assert third["steps"][0]["title"] == "Giữ tên đã sửa"


@pytest.mark.asyncio
@pytest.mark.parametrize("tier", ["tier_1_gemini", "tier_3_rule_based"])
@pytest.mark.parametrize("force", [False, True])
async def test_two_first_requests_share_one_decomposition(env, payload, monkeypatch, tier, force):
    started = asyncio.Event()
    finish = asyncio.Event()

    async def provider(**_):
        started.set()
        await finish.wait()
        return decomposition(tier)

    decompose = AsyncMock(side_effect=provider)
    monkeypatch.setattr(plan_service.ai_service, "decompose_task", decompose)
    draft = await ready(env, payload)
    async def create_candidate():
        if not force:
            return await generate(env, draft)
        response = await env["client"].post(
            f"/api/v1/drafts/{draft['draft_id']}/candidates",
            headers=headers(),
            json={
                "source_summary_revision": draft["summary_revision"],
                "source_planning_input_revision": draft["planning_input_revision"],
                "force_redecompose": True,
            },
        )
        assert response.status_code == 201, response.text
        return response.json()["data"]

    async with asyncio.TaskGroup() as group:
        first = group.create_task(create_candidate())
        await asyncio.wait_for(started.wait(), timeout=2)
        second = group.create_task(create_candidate())
        await asyncio.sleep(0.03)
        finish.set()
    decompose.assert_awaited_once()
    assert second.result()["reused_from_candidate_id"] == first.result()["candidate_id"]
    if force:
        later = await create_candidate()
        assert later["decomposition_reused"] is False
        assert decompose.await_count == 2

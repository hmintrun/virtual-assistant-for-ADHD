"""Cầu nối UF7 <-> UF6: preview settings change, tạo proposal đồng bộ buffer."""

from __future__ import annotations

import logging
from datetime import datetime
from typing import Any
from uuid import UUID, uuid4

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.execution import SessionRun
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.settings import SettingChangeRequest
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.reschedule import (
    ProposalData,
)
from app.services.planning.adaptation import apply_estimation_buffer
from app.services.reschedule._facade import current_utc_now, get_call_uf6_fn
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _expired_for_settings,
    _get_current_schedule_revision,
)
from app.services.reschedule.constants import (
    _TERMINAL_OR_ARCHIVED_STATUSES,
    FeasibilityData,
    GenerationTier,
    SourceRevisions,
)
from app.services.reschedule.continuation import _pack_proposed_changes
from app.services.reschedule.empathy import (
    _build_uf6_fallback_explanation_and_tier,
    _has_schedule_diff,
    _resolve_uf6_empathy_inputs,
)
from app.services.reschedule.planner import _build_normal_proposal_plan
from app.services.reschedule.staleness import _proposal_row_to_schema

logger = logging.getLogger(__name__)

async def sync_active_steps_buffer_multiplier(
    db: AsyncSession,
    *,
    owner: UUID,
    new_buffer: float,
    now: datetime,
) -> int:
    """Đồng bộ Step.buffer_multiplier cho các bước chưa hoàn tất (không chạm step có phiên/run đang chạy)."""
    if not (1.0 <= new_buffer <= 2.0):
        return 0

    active_step_ids: set[UUID] = set(
        (
            await db.scalars(
                select(SessionRow.step_id).where(
                    SessionRow.user_id == owner,
                    SessionRow.status == "in_progress",
                )
            )
        ).all()
    )
    active_run_step_ids = (
        await db.scalars(
            select(SessionRow.step_id)
            .join(SessionRun, SessionRun.session_id == SessionRow.id)
            .where(
                SessionRow.user_id == owner,
                SessionRun.user_id == owner,
                SessionRun.run_state.in_(("running", "paused", "awaiting_checkin")),
            )
        )
    ).all()
    active_step_ids.update(active_run_step_ids)

    eligible_steps = (
        await db.execute(
            select(StepRow, TaskRow)
            .join(TaskRow, TaskRow.id == StepRow.task_id)
            .where(
                StepRow.user_id == owner,
                TaskRow.user_id == owner,
                TaskRow.status.not_in(_TERMINAL_OR_ARCHIVED_STATUSES),
                StepRow.status.not_in(_TERMINAL_OR_ARCHIVED_STATUSES),
            )
        )
    ).all()

    updated_count = 0
    for st_row, task in eligible_steps:
        if st_row.id in active_step_ids or _expired_for_settings(task, now):
            continue
        if abs(float(st_row.buffer_multiplier) - new_buffer) > 1e-9:
            st_row.buffer_multiplier = new_buffer
            if st_row.estimation_basis is not None:
                st_row.estimation_basis = apply_estimation_buffer(st_row.estimation_basis, new_buffer)
            st_row.revision += 1
            st_row.updated_at = now
            updated_count += 1
    return updated_count


async def _cancel_linked_setting_requests(
    db: AsyncSession,
    owner: UUID,
    proposal_id: UUID,
    now_utc: datetime,
) -> None:
    """Hủy toàn bộ SettingChangeRequest liên kết với proposal và dọn sạch cả 2 trường requested_* (UF6-BUG-02)."""
    pending_setting_reqs = (
        await db.scalars(
            select(SettingChangeRequest).where(
                SettingChangeRequest.user_id == owner,
                SettingChangeRequest.pending_proposal_id == proposal_id,
                SettingChangeRequest.application_state.in_(
                    ("pending_review", "pending_proposal")
                ),
            )
        )
    ).all()
    for s_req in pending_setting_reqs:
        s_req.application_state = "cancelled"
        s_req.requested_revision = None
        s_req.requested_availability_revision = None
        s_req.updated_at = now_utc


async def _supersede_existing_pending_proposal(
    db: AsyncSession,
    owner: UUID,
    calc_now: datetime,
) -> UUID | None:
    """Supersede proposal pending cũ (nếu có) và dọn dẹp liên kết SettingChangeRequest đang treo."""
    existing_pending = await db.scalar(
        select(RescheduleProposal).where(
            RescheduleProposal.user_id == owner,
            RescheduleProposal.status == "pending",
        )
    )
    if existing_pending is None:
        return None

    existing_pending.status = "superseded"
    existing_pending.updated_at = calc_now

    pref_row = await db.scalar(
        select(UserPreferenceRow).where(UserPreferenceRow.user_id == owner)
    )
    if pref_row is not None and pref_row.pending_proposal_id == existing_pending.id:
        pref_row.requested_revision = None
        pref_row.requested_changes = None
        pref_row.pending_proposal_id = None
        pref_row.updated_at = calc_now

    await _cancel_linked_setting_requests(db, owner, existing_pending.id, calc_now)

    await db.flush()
    return existing_pending.id


async def _resolve_settings_allowed_tasks(
    db: AsyncSession,
    owner: UUID,
    *,
    target_task_id: str | None = None,
    allowed_task_ids: list[str] | None = None,
) -> list[str]:
    if allowed_task_ids is not None:
        return list(dict.fromkeys(allowed_task_ids))
    if target_task_id is not None:
        return [target_task_id]
    active_task_ids = (
        await db.scalars(
            select(TaskRow.id)
            .where(
                TaskRow.user_id == owner,
                TaskRow.status.not_in(("completed", "cancelled", "skipped")),
            )
            .order_by(TaskRow.created_at.asc())
        )
    ).all()
    return [str(tid) for tid in active_task_ids]


async def compute_settings_change_revisions(
    db: AsyncSession,
    *,
    owner: UUID,
    target_task_id: str | None = None,
    allowed_task_ids: list[str] | None = None,
) -> tuple[SourceRevisions, dict[str, bool], int]:
    """Đọc source revisions và schedule revision hiện tại phục vụ đối soát Phase B UF7->UF6."""
    current_sched_rev = await _get_current_schedule_revision(db, owner)
    effective_allowed = await _resolve_settings_allowed_tasks(
        db,
        owner,
        target_task_id=target_task_id,
        allowed_task_ids=allowed_task_ids,
    )
    db_revs, present = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=target_task_id,
        allowed_task_ids=effective_allowed,
        fallback_revisions=None,
    )
    return db_revs, present, current_sched_rev


async def preview_settings_change_context(
    db: AsyncSession,
    *,
    owner: UUID,
    target_task_id: str | None = None,
    allowed_task_ids: list[str] | None = None,
    request_text: str | None = None,
    override_preferences: dict[str, Any] | None = None,
    override_availability: dict[str, Any] | None = None,
    now: datetime | None = None,
) -> tuple[SourceRevisions, dict[str, bool], int, FeasibilityData, bool]:
    """Tính trước ngữ cảnh và độ khả thi cho UF7->UF6 hoàn toàn read-only, không khóa DB và không gọi AI."""
    calc_now = current_utc_now(now)
    current_sched_rev = await _get_current_schedule_revision(db, owner)
    effective_allowed = await _resolve_settings_allowed_tasks(
        db,
        owner,
        target_task_id=target_task_id,
        allowed_task_ids=allowed_task_ids,
    )
    db_revs, present = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=target_task_id,
        allowed_task_ids=effective_allowed,
        fallback_revisions=None,
    )
    _, _, changes, feasibility, _ = await _build_normal_proposal_plan(
        db,
        owner,
        trigger_reason="settings_change",
        target_task_id=target_task_id,
        allowed_task_ids=effective_allowed,
        request_text=request_text,
        calc_now=calc_now,
        override_preferences=override_preferences,
        override_availability=override_availability,
        allow_ai_rollback=False,
    )
    return db_revs, present, current_sched_rev, feasibility, _has_schedule_diff(changes)


async def generate_settings_change_empathy(
    feasibility: FeasibilityData,
    *,
    has_schedule_diff: bool = True,
) -> tuple[str, GenerationTier]:
    """Sinh lời giải thích Guilt-free UF6 cho settings_change ngoài DB transaction/lock."""
    return await get_call_uf6_fn()(
        "settings_change",
        feasibility,
        has_schedule_diff=has_schedule_diff,
    )


async def create_settings_change_proposal(
    db: AsyncSession,
    *,
    owner: UUID,
    target_task_id: str | None = None,
    allowed_task_ids: list[str] | None = None,
    request_text: str | None = None,
    override_preferences: dict[str, Any] | None = None,
    override_availability: dict[str, Any] | None = None,
    suggestion_id: str | None = None,
    now: datetime | None = None,
    precomputed_empathy: tuple[str, GenerationTier] | None = None,
    precomputed_has_schedule_diff: bool | None = None,
    precomputed_feasibility: FeasibilityData | None = None,
) -> ProposalData:
    """Helper nội bộ (không bọc @durable_command) tạo RescheduleProposal cho UF7 settings_change."""
    calc_now = current_utc_now(now)
    current_sched_rev = await _get_current_schedule_revision(db, owner)
    effective_allowed = await _resolve_settings_allowed_tasks(
        db,
        owner,
        target_task_id=target_task_id,
        allowed_task_ids=allowed_task_ids,
    )

    db_revs, _ = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=target_task_id,
        allowed_task_ids=effective_allowed,
        fallback_revisions=None,
    )

    (
        target_uuid,
        affected_tasks,
        changes,
        feasibility,
        explanation,
    ) = await _build_normal_proposal_plan(
        db,
        owner,
        trigger_reason="settings_change",
        target_task_id=target_task_id,
        allowed_task_ids=effective_allowed,
        request_text=request_text,
        calc_now=calc_now,
        override_preferences=override_preferences,
        override_availability=override_availability,
        allow_ai_rollback=False,
    )
    packed_changes = _pack_proposed_changes(
        changes,
        calculated_at=calc_now,
        continuation_request=None,
        gap_exceptions=[],
        start_window=None,
        approval_envelope=None,
        request_text=request_text,
        override_preferences=override_preferences,
        override_availability=override_availability,
        suggestion_id=suggestion_id,
    )
    actual_has_schedule_diff = _has_schedule_diff(changes)
    if precomputed_empathy is not None:
        diff_matches = (
            precomputed_has_schedule_diff is None
            or precomputed_has_schedule_diff == actual_has_schedule_diff
        )
        feasibility_matches = precomputed_feasibility is None or (
            (
                *_resolve_uf6_empathy_inputs(
                    "settings_change",
                    precomputed_feasibility,
                    has_schedule_diff=(
                        precomputed_has_schedule_diff
                        if precomputed_has_schedule_diff is not None
                        else actual_has_schedule_diff
                    ),
                ),
                precomputed_feasibility.status == "insufficient_data",
            )
            == (
                *_resolve_uf6_empathy_inputs(
                    "settings_change",
                    feasibility,
                    has_schedule_diff=actual_has_schedule_diff,
                ),
                feasibility.status == "insufficient_data",
            )
        )
        if diff_matches and feasibility_matches:
            explanation, gen_tier = precomputed_empathy
        else:
            # Đang giữ khóa ghi Phase B: không gọi lại LLM mà dùng fallback Python theo kết quả tính lại.
            explanation, gen_tier = _build_uf6_fallback_explanation_and_tier(
                "settings_change",
                feasibility,
                has_schedule_diff=actual_has_schedule_diff,
            )
    elif bool(db.info.get("defer_command_commit")):
        # Phòng thủ lồng transaction (@durable_command): không gọi mạng/AI khi khóa ghi đang mở.
        explanation, gen_tier = _build_uf6_fallback_explanation_and_tier(
            "settings_change",
            feasibility,
            has_schedule_diff=actual_has_schedule_diff,
        )
    else:
        explanation, gen_tier = await get_call_uf6_fn()(
            "settings_change",
            feasibility,
            has_schedule_diff=actual_has_schedule_diff,
        )

    supersedes_id = await _supersede_existing_pending_proposal(db, owner, calc_now)

    new_proposal = RescheduleProposal(
        id=uuid4(),
        user_id=owner,
        created_at=calc_now,
        updated_at=calc_now,
        trigger_reason="settings_change",
        target_task_id=target_uuid,
        allowed_task_ids=effective_allowed,
        affected_task_ids=affected_tasks,
        base_schedule_revision=current_sched_rev,
        source_revisions=db_revs.model_dump(mode="json"),
        proposal_revision=1,
        status="pending",
        supersedes_proposal_id=supersedes_id,
        proposed_changes=packed_changes,
        feasibility=feasibility.model_dump(mode="json", by_alias=True),
        explanation=explanation,
        generation_tier=gen_tier,
        pending_notification_state="pending",
        pending_notification_sent_at=None,
    )
    db.add(new_proposal)
    await db.flush()

    return await _proposal_row_to_schema(db, owner, new_proposal, calc_now)

"""Đánh giá tính lỗi thời (`stale`) của proposal theo thời gian thực và revision nguồn."""

from __future__ import annotations

import logging
from datetime import datetime, timedelta
from typing import cast
from uuid import UUID

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.schedule_proposal import RescheduleProposal
from app.models.task import Task as TaskRow
from app.schemas.reschedule import (
    ProposalData,
    ProposalStatus,
)
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _ensure_aware,
    _extract_task_time_bounds,
    _get_current_schedule_revision,
)
from app.services.reschedule.constants import FeasibilityData, GenerationTier, SourceRevisions
from app.services.reschedule.continuation import (
    _unpack_proposal_meta,
    _validate_continuation_chain_at_time,
)

logger = logging.getLogger(__name__)

async def _evaluate_proposal_staleness(
    db: AsyncSession,
    owner: UUID,
    proposal: RescheduleProposal,
    now: datetime,
) -> tuple[bool, SourceRevisions, int]:
    """Kiểm tra tính lỗi thời (stale) của RescheduleProposal theo thời gian thực `now` và nguồn hiện hành."""
    prop_revs = SourceRevisions.model_validate(proposal.source_revisions)
    current_sched_rev = await _get_current_schedule_revision(db, owner)
    db_revs, present = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=str(proposal.target_task_id) if proposal.target_task_id else None,
        allowed_task_ids=proposal.allowed_task_ids,
        fallback_revisions=prop_revs,
    )

    if proposal.status != "pending":
        return False, db_revs, current_sched_rev

    # 1. Lệch base_schedule_revision hoặc các revision nguồn có trong DB
    if present["schedule"] and current_sched_rev != proposal.base_schedule_revision:
        return True, db_revs, current_sched_rev
    if present["task"] and db_revs.task != prop_revs.task:
        return True, db_revs, current_sched_rev
    if present["availability"] and db_revs.availability != prop_revs.availability:
        return True, db_revs, current_sched_rev
    if present["settings"] and db_revs.settings != prop_revs.settings:
        return True, db_revs, current_sched_rev
    if present["calendar"] and db_revs.calendar != prop_revs.calendar:
        return True, db_revs, current_sched_rev

    # 2. Kiểm tra start_window, approval_envelope và re-validate live DB (Continuation SY02 / R05 / RG02)
    changes, _, _, gap_ex, start_win, app_env, _ = _unpack_proposal_meta(proposal.proposed_changes)
    if start_win is not None:
        if now > _ensure_aware(start_win.not_after) or now > _ensure_aware(start_win.latest_start):
            return True, db_revs, current_sched_rev

    if app_env is not None:
        earliest = _ensure_aware(start_win.earliest_start) if start_win is not None else now
        actual_start = max(now, earliest)
        required_end_plus_break = actual_start + timedelta(
            seconds=app_env.continuation_fixed_work_seconds
            + app_env.continuation_min_break_after_seconds
        )
        for bound in app_env.shifted_sessions_bounds:
            if required_end_plus_break > _ensure_aware(bound.latest_start):
                return True, db_revs, current_sched_rev

    if start_win is not None or app_env is not None:
        chain_ok = await _validate_continuation_chain_at_time(
            db,
            owner,
            proposal=proposal,
            changes=changes,
            gap_exceptions=gap_ex,
            start_win=start_win,
            app_env=app_env,
            ref_now=now,
            start_continuation=True,
        )
        if not chain_ok:
            return True, db_revs, current_sched_rev

    # 3. Kiểm tra các ô lịch đề xuất đã trôi qua thời điểm `now` hoặc vượt quá deadline (đóng/mở lại app ở UF6)
    if start_win is None:
        task_deadlines: dict[str, datetime] = {}
        task_ids_needed = {
            t for t in ([mv.task_id for mv in changes.sessions_to_move] + [ad.task_id for ad in changes.sessions_to_add]) if t
        }
        if task_ids_needed:
            valid_tuuids = []
            for tid in task_ids_needed:
                try:
                    valid_tuuids.append(UUID(str(tid)))
                except ValueError:
                    continue
            if valid_tuuids:
                t_rows = (
                    await db.scalars(
                        select(TaskRow).where(TaskRow.user_id == owner, TaskRow.id.in_(valid_tuuids))
                    )
                ).all()
                for t_row in t_rows:
                    _, d_at = _extract_task_time_bounds(t_row)
                    if d_at is not None:
                        task_deadlines[str(t_row.id)] = d_at
        for mv in changes.sessions_to_move:
            target_start = mv.to_start or (mv.after.start if mv.after else None)
            target_end = mv.to_end or (mv.after.end if mv.after else None)
            if target_start is not None and _ensure_aware(target_start) < now:
                return True, db_revs, current_sched_rev
            if mv.task_id and mv.task_id in task_deadlines and target_end is not None:
                if _ensure_aware(target_end) > task_deadlines[mv.task_id]:
                    return True, db_revs, current_sched_rev
        for ad in changes.sessions_to_add:
            if _ensure_aware(ad.after.start) < now:
                return True, db_revs, current_sched_rev
            if ad.task_id in task_deadlines and _ensure_aware(ad.after.end) > task_deadlines[ad.task_id]:
                return True, db_revs, current_sched_rev

    return False, db_revs, current_sched_rev


async def _proposal_row_to_schema(
    db: AsyncSession,
    owner: UUID,
    proposal: RescheduleProposal,
    now: datetime,
) -> ProposalData:
    changes, calc_at, cont_req, gap_ex, start_win, app_env, _ = _unpack_proposal_meta(
        proposal.proposed_changes
    )
    stale, _, _ = await _evaluate_proposal_staleness(db, owner, proposal, now)
    notif_state = (
        proposal.pending_notification_state
        if proposal.pending_notification_state
        in ("not_needed", "not_sent", "pending", "sent")
        else "not_sent"
    )
    notif_sent_at = (
        _ensure_aware(proposal.pending_notification_sent_at)
        if proposal.pending_notification_sent_at is not None
        else None
    )
    return ProposalData(
        proposal_id=str(proposal.id),
        status=cast(ProposalStatus, proposal.status),
        trigger_reason=proposal.trigger_reason,
        target_task_id=str(proposal.target_task_id) if proposal.target_task_id else None,
        allowed_task_ids=[str(x) for x in (proposal.allowed_task_ids or [])],
        affected_task_ids=[str(x) for x in (proposal.affected_task_ids or [])],
        base_schedule_revision=proposal.base_schedule_revision,
        source_revisions=SourceRevisions.model_validate(proposal.source_revisions),
        proposal_revision=proposal.proposal_revision,
        supersedes_proposal_id=str(proposal.supersedes_proposal_id)
        if proposal.supersedes_proposal_id
        else None,
        calculated_at=calc_at,
        continuation_request=cont_req,
        proposed_changes=changes,
        gap_exceptions=gap_ex,
        start_window=start_win,
        approval_envelope=app_env,
        feasibility=FeasibilityData.model_validate(proposal.feasibility),
        explanation=proposal.explanation,
        generation_tier=cast(GenerationTier, proposal.generation_tier),
        stale=stale,
        pending_notification_state=notif_state,
        pending_notification_sent_at=notif_sent_at,
        created_at=_ensure_aware(proposal.created_at),
        updated_at=_ensure_aware(proposal.updated_at),
    )

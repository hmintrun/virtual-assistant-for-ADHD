"""Đánh giá tính lỗi thời (`stale`) của proposal theo thời gian thực và revision nguồn."""

from __future__ import annotations

import logging
from datetime import datetime, timedelta
from typing import cast
from uuid import UUID

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.execution import CheckIn, SessionRun
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.schemas.reschedule import (
    ProposalData,
    ProposalStatus,
    ProposedChanges,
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


async def _approved_postpone_source_run_ids(db: AsyncSession, owner: UUID) -> set[str]:
    """Lấy tập `source_run_id` đã được duyệt thay thế cho phiên hoãn trước đó (SQLite + Postgres)."""
    raw_proposals = (
        await db.scalars(
            select(RescheduleProposal.proposed_changes)
            .where(
                RescheduleProposal.user_id == owner,
                RescheduleProposal.status == "approved",
            )
            .execution_options(populate_existing=True)
        )
    ).all()
    approved_run_ids: set[str] = set()
    for pc in raw_proposals:
        if not isinstance(pc, dict):
            continue
        adds = pc.get("sessions_to_add")
        if not isinstance(adds, list):
            continue
        for item in adds:
            if not isinstance(item, dict):
                continue
            if item.get("reason") != "postpone_session_replacement":
                continue
            src_run_id = item.get("source_run_id")
            if src_run_id:
                approved_run_ids.add(str(src_run_id))
    return approved_run_ids


async def _validate_postpone_replacements_live(
    db: AsyncSession,
    owner: UUID,
    changes: ProposedChanges,
) -> bool:
    """Kiểm tra sống trạng thái CheckIn/Session/Step/Task cho mọi phiên bù `postpone_session_replacement`."""
    postpone_items = [
        item
        for item in changes.sessions_to_add
        if item.reason == "postpone_session_replacement"
    ]
    if not postpone_items:
        return True

    approved_run_ids = await _approved_postpone_source_run_ids(db, owner)
    terminal_statuses = ("completed", "skipped", "cancelled", "archived")

    for a_item in postpone_items:
        if not a_item.source_run_id:
            return False
        try:
            run_uuid = UUID(str(a_item.source_run_id))
        except ValueError:
            return False
        if str(run_uuid) in approved_run_ids:
            return False

        run_row = await db.scalar(
            select(SessionRun)
            .where(SessionRun.id == run_uuid, SessionRun.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if run_row is None:
            return False

        orig_sess = await db.scalar(
            select(SessionRow)
            .where(SessionRow.id == run_row.session_id, SessionRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if orig_sess is None or orig_sess.status != "skipped":
            return False

        step_row = await db.scalar(
            select(StepRow)
            .where(StepRow.id == orig_sess.step_id, StepRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if step_row is None or str(step_row.id) != str(a_item.after.step_id):
            return False
        if step_row.status in terminal_statuses:
            return False

        task_row = await db.scalar(
            select(TaskRow)
            .where(TaskRow.id == step_row.task_id, TaskRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if task_row is None or task_row.status in terminal_statuses:
            return False

        latest_ci = await db.scalar(
            select(CheckIn)
            .join(SessionRun, CheckIn.run_id == SessionRun.id)
            .where(
                CheckIn.user_id == owner,
                CheckIn.kind == "final",
                SessionRun.user_id == owner,
                SessionRun.session_id == orig_sess.id,
            )
            .order_by(CheckIn.updated_at.desc(), CheckIn.created_at.desc())
            .execution_options(populate_existing=True)
            .limit(1)
        )
        if (
            latest_ci is None
            or latest_ci.run_id != run_uuid
            or latest_ci.response_state != "answered"
            or latest_ci.session_outcome != "skipped"
            or latest_ci.skip_scope != "postpone_session"
        ):
            return False

    return True


async def _evaluate_proposal_staleness(
    db: AsyncSession,
    owner: UUID,
    proposal: RescheduleProposal,
    now: datetime,
) -> tuple[bool, SourceRevisions, int]:
    """Kiểm tra tính lỗi thời (stale) của RescheduleProposal theo thời gian thực `now` và nguồn hiện hành."""
    now = _ensure_aware(now)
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

    # 4. Kiểm tra Step/Task/Session nguồn còn hoạt động cho add, move, cancel & postpone_session_replacement
    terminal_statuses = ("completed", "skipped", "cancelled", "archived")
    target_session_ids: set[UUID] = set()
    for mv in changes.sessions_to_move:
        try:
            target_session_ids.add(UUID(str(mv.session_id)))
        except ValueError:
            return True, db_revs, current_sched_rev
    for cx in changes.sessions_to_cancel:
        try:
            target_session_ids.add(UUID(str(cx.session_id)))
        except ValueError:
            return True, db_revs, current_sched_rev
    if target_session_ids:
        live_sessions = (
            await db.scalars(
                select(SessionRow)
                .where(
                    SessionRow.user_id == owner,
                    SessionRow.id.in_(target_session_ids),
                )
                .execution_options(populate_existing=True)
            )
        ).all()
        if len(live_sessions) != len(target_session_ids) or any(
            s.status != "scheduled" for s in live_sessions
        ):
            return True, db_revs, current_sched_rev
        move_step_uuids = {s.step_id for s in live_sessions}
        move_steps = (
            await db.scalars(
                select(StepRow)
                .where(
                    StepRow.user_id == owner,
                    StepRow.id.in_(move_step_uuids),
                )
                .execution_options(populate_existing=True)
            )
        ).all()
        if len(move_steps) != len(move_step_uuids) or any(
            st.status in terminal_statuses for st in move_steps
        ):
            return True, db_revs, current_sched_rev
        move_task_uuids = {st.task_id for st in move_steps}
        move_tasks = (
            await db.scalars(
                select(TaskRow)
                .where(
                    TaskRow.user_id == owner,
                    TaskRow.id.in_(move_task_uuids),
                )
                .execution_options(populate_existing=True)
            )
        ).all()
        if len(move_tasks) != len(move_task_uuids) or any(
            t.status in terminal_statuses for t in move_tasks
        ):
            return True, db_revs, current_sched_rev

    if changes.steps_to_add:
        step_add_task_uuids: set[UUID] = set()
        for st in changes.steps_to_add:
            try:
                UUID(str(st.step_id))
                step_add_task_uuids.add(UUID(str(st.task_id)))
            except ValueError:
                return True, db_revs, current_sched_rev
        if step_add_task_uuids:
            add_tasks = (
                await db.scalars(
                    select(TaskRow)
                    .where(
                        TaskRow.user_id == owner,
                        TaskRow.id.in_(step_add_task_uuids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            if len(add_tasks) != len(step_add_task_uuids) or any(
                t.status in terminal_statuses for t in add_tasks
            ):
                return True, db_revs, current_sched_rev

    if changes.sessions_to_add:
        added_step_ids = {str(st.step_id) for st in changes.steps_to_add}
        existing_step_uuids: set[UUID] = set()
        for ad in changes.sessions_to_add:
            if str(ad.after.step_id) in added_step_ids:
                continue
            try:
                existing_step_uuids.add(UUID(str(ad.after.step_id)))
            except ValueError:
                return True, db_revs, current_sched_rev
        if existing_step_uuids:
            live_steps = (
                await db.scalars(
                    select(StepRow)
                    .where(
                        StepRow.user_id == owner,
                        StepRow.id.in_(existing_step_uuids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            if len(live_steps) != len(existing_step_uuids) or any(
                st.status in terminal_statuses for st in live_steps
            ):
                return True, db_revs, current_sched_rev
            live_task_uuids = {st.task_id for st in live_steps}
            live_tasks = (
                await db.scalars(
                    select(TaskRow)
                    .where(
                        TaskRow.user_id == owner,
                        TaskRow.id.in_(live_task_uuids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            if len(live_tasks) != len(live_task_uuids) or any(
                t.status in terminal_statuses for t in live_tasks
            ):
                return True, db_revs, current_sched_rev
        if not await _validate_postpone_replacements_live(db, owner, changes):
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

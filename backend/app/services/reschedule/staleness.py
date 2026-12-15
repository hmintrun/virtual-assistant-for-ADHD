"""Đánh giá tính lỗi thời (`stale`) của proposal theo thời gian thực và revision nguồn."""

from __future__ import annotations

import logging
from datetime import UTC, datetime, timedelta
from typing import cast
from uuid import UUID

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.execution import CheckIn, SessionRun
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.schemas.common import BlockingReason
from app.schemas.reschedule import (
    ProposalData,
    ProposalStatus,
    ProposedChanges,
)
from app.services.planning.durations import calculate_buffered_work, round_up_to_minute_seconds
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _ensure_aware,
    _extract_task_time_bounds,
    _get_current_schedule_revision,
    _load_external_and_manual_busy_items,
    _load_live_session_intervals_with_runs,
)
from app.services.reschedule.constants import (
    _TERMINAL_OR_ARCHIVED_STATUSES,
    FeasibilityData,
    GenerationTier,
    SourceRevisions,
)
from app.services.reschedule.continuation import (
    _unpack_proposal_meta,
    _validate_continuation_chain_at_time,
)

logger = logging.getLogger(__name__)


# Một run chỉ được bù một lần, kể cả khi người dùng gửi lại check-in.
_REPLACEMENT_OUTCOMES = {
    "postpone_session_replacement": "skipped",
    "checkin_busy_replacement": "busy",
    "checkin_incomplete_replacement": "incomplete",
}


def _interrupted_work_seconds(session: SessionRow, run: SessionRun, step: StepRow) -> int:
    """Tính lại khi duyệt để phát hiện cập nhật thời gian thực làm sau preview."""
    if step.remaining_base_seconds <= 0:
        return 0
    # Phiên đã gồm buffer. Nếu đã hết giờ mà vẫn chưa xong, chỉ đề xuất
    # làm lại tối đa một phiên và chờ duyệt, không tự ghi lịch.
    remaining = session.work_seconds - int(run.actual_work_seconds or 0)
    raw_work = remaining if remaining > 0 else session.work_seconds
    return min(
        round_up_to_minute_seconds(raw_work),
        calculate_buffered_work(
            step.remaining_base_seconds, step.buffer_multiplier, pace_multiplier=step.pace_multiplier
        ),
    )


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
            if item.get("reason") not in _REPLACEMENT_OUTCOMES:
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
    """Kiểm tra sống trạng thái CheckIn/Session/Step/Task cho phiên bù sau hoãn hoặc gián đoạn."""
    postpone_items = [
        item
        for item in changes.sessions_to_add
        if item.reason in _REPLACEMENT_OUTCOMES
    ]
    if not postpone_items:
        return True

    approved_run_ids = await _approved_postpone_source_run_ids(db, owner)
    terminal_statuses = _TERMINAL_OR_ARCHIVED_STATUSES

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
        outcome = _REPLACEMENT_OUTCOMES[a_item.reason]
        postponed = outcome == "skipped"
        if orig_sess is None or orig_sess.status != ("skipped" if postponed else "incomplete"):
            return False

        step_row = await db.scalar(
            select(StepRow)
            .where(StepRow.id == orig_sess.step_id, StepRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if step_row is None or str(step_row.id) != str(a_item.after.step_id):
            return False
        if not postponed:
            proposed_work = sum(
                item.after.work_seconds for item in postpone_items if item.source_run_id == a_item.source_run_id
            )
            if proposed_work != _interrupted_work_seconds(orig_sess, run_row, step_row):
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
            or latest_ci.session_outcome != outcome
            or (postponed and latest_ci.skip_scope != "postpone_session")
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

    # 3. Kiểm tra các ô lịch đề xuất đã trôi qua thời điểm `now` hoặc vượt biên start_at/deadline (đóng/mở lại app ở UF6)
    feas_status = (
        proposal.feasibility.get("status")
        if isinstance(proposal.feasibility, dict)
        else None
    )
    is_proposal_infeasible = feas_status != "feasible"
    terminal_statuses = _TERMINAL_OR_ARCHIVED_STATUSES
    eff_target_tid: UUID | None = proposal.target_task_id
    eff_target_tid_valid = eff_target_tid is not None
    if eff_target_tid is None and len(proposal.allowed_task_ids or []) == 1:
        try:
            eff_target_tid = UUID(str(proposal.allowed_task_ids[0]))
            eff_target_tid_valid = True
        except (ValueError, TypeError):
            eff_target_tid = None
            eff_target_tid_valid = False

    if start_win is None and not is_proposal_infeasible:
        move_sess_uuids: set[UUID] = set()
        cancel_sess_uuids: set[UUID] = set()
        for mv in changes.sessions_to_move:
            try:
                move_sess_uuids.add(UUID(str(mv.session_id)))
            except ValueError:
                continue
        for cx in changes.sessions_to_cancel:
            try:
                cancel_sess_uuids.add(UUID(str(cx.session_id)))
            except ValueError:
                continue

        missing_mv_task_sids: set[UUID] = set()
        for mv in changes.sessions_to_move:
            if not mv.task_id:
                try:
                    missing_mv_task_sids.add(UUID(str(mv.session_id)))
                except ValueError:
                    continue
        sess_to_task_fallback: dict[UUID, UUID] = {}
        if missing_mv_task_sids:
            pair_rows = (
                await db.execute(
                    select(SessionRow.id, StepRow.task_id)
                    .join(StepRow, StepRow.id == SessionRow.step_id)
                    .where(
                        SessionRow.user_id == owner,
                        StepRow.user_id == owner,
                        SessionRow.id.in_(missing_mv_task_sids),
                    )
                )
            ).all()
            sess_to_task_fallback = {sid: tid for sid, tid in pair_rows}

        task_bounds: dict[UUID, tuple[datetime | None, datetime | None]] = {}
        valid_tuuids: set[UUID] = set(sess_to_task_fallback.values())
        for raw_tid in [mv.task_id for mv in changes.sessions_to_move] + [
            ad.task_id for ad in changes.sessions_to_add
        ]:
            if not raw_tid:
                continue
            try:
                valid_tuuids.add(UUID(str(raw_tid)))
            except ValueError:
                continue
        if changes.proposed_time_constraint is not None and eff_target_tid is not None:
            valid_tuuids.add(eff_target_tid)
        if valid_tuuids:
            t_rows = (
                await db.scalars(
                    select(TaskRow)
                    .where(TaskRow.user_id == owner, TaskRow.id.in_(valid_tuuids))
                    .execution_options(populate_existing=True)
                )
            ).all()
            for t_row in t_rows:
                task_bounds[t_row.id] = _extract_task_time_bounds(t_row)

        if changes.proposed_time_constraint is not None and eff_target_tid is not None:
            prop_tc = changes.proposed_time_constraint
            prop_start = (
                _ensure_aware(prop_tc.start_at).astimezone(UTC)
                if prop_tc.start_at is not None
                else None
            )
            prop_end_raw = (
                prop_tc.deadline_at if prop_tc.kind == "deadline" else prop_tc.finish_by_at
            )
            prop_end = (
                _ensure_aware(prop_end_raw).astimezone(UTC)
                if prop_end_raw is not None
                else None
            )
            task_bounds[eff_target_tid] = (prop_start, prop_end)

            # Đồng nhất với approval._revalidate_normal_proposal_live_under_lock:
            # nếu proposed_time_constraint thu hẹp biên start_at/deadline, kiểm tra cả phiên scheduled chưa dời của target task
            unmoved_target_sessions = (
                await db.scalars(
                    select(SessionRow)
                    .join(StepRow, StepRow.id == SessionRow.step_id)
                    .where(
                        SessionRow.user_id == owner,
                        StepRow.user_id == owner,
                        StepRow.task_id == eff_target_tid,
                        StepRow.status.notin_(terminal_statuses),
                        SessionRow.status == "scheduled",
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            for u_s in unmoved_target_sessions:
                if u_s.id in move_sess_uuids or u_s.id in cancel_sess_uuids:
                    continue
                u_start = _ensure_aware(u_s.scheduled_start).astimezone(UTC)
                u_end = _ensure_aware(u_s.scheduled_end).astimezone(UTC)
                if prop_end is not None and u_end > prop_end:
                    return True, db_revs, current_sched_rev
                if prop_start is not None and u_start < prop_start:
                    return True, db_revs, current_sched_rev

        for mv in changes.sessions_to_move:
            target_start = mv.to_start or (mv.after.start if mv.after else None)
            target_end = mv.to_end or (mv.after.end if mv.after else None)
            if target_start is not None and _ensure_aware(target_start) < now:
                return True, db_revs, current_sched_rev
            mv_tuuid: UUID | None = None
            if mv.task_id:
                try:
                    mv_tuuid = UUID(str(mv.task_id))
                except ValueError:
                    mv_tuuid = None
            else:
                try:
                    mv_tuuid = sess_to_task_fallback.get(UUID(str(mv.session_id)))
                except ValueError:
                    mv_tuuid = None
            if mv_tuuid is not None and mv_tuuid in task_bounds:
                s_lim, d_lim = task_bounds[mv_tuuid]
                if d_lim is not None and target_end is not None:
                    if _ensure_aware(target_end).astimezone(UTC) > d_lim:
                        return True, db_revs, current_sched_rev
                if s_lim is not None and target_start is not None:
                    if _ensure_aware(target_start).astimezone(UTC) < s_lim:
                        return True, db_revs, current_sched_rev
        for ad in changes.sessions_to_add:
            ad_start = _ensure_aware(ad.after.start).astimezone(UTC)
            ad_end = _ensure_aware(ad.after.end).astimezone(UTC)
            if ad_start < now:
                return True, db_revs, current_sched_rev
            ad_tuuid: UUID | None = None
            try:
                ad_tuuid = UUID(str(ad.task_id))
            except ValueError:
                ad_tuuid = None
            if ad_tuuid is not None and ad_tuuid in task_bounds:
                s_lim, d_lim = task_bounds[ad_tuuid]
                if d_lim is not None and ad_end > d_lim:
                    return True, db_revs, current_sched_rev
                if s_lim is not None and ad_start < s_lim:
                    return True, db_revs, current_sched_rev

        # Kiểm tra các phiên scheduled chưa dời đã trôi qua giờ bắt đầu (M-T3-3)
        unmoved_task_uuids: set[UUID] = set()
        if eff_target_tid is not None:
            unmoved_task_uuids.add(eff_target_tid)
        for raw_aff_tid in proposal.affected_task_ids or []:
            try:
                unmoved_task_uuids.add(UUID(str(raw_aff_tid)))
            except ValueError:
                continue
        if unmoved_task_uuids:
            skip_step_uuids_stale: set[UUID] = set()
            for sk in changes.steps_to_skip:
                try:
                    skip_step_uuids_stale.add(UUID(str(sk.step_id)))
                except ValueError:
                    continue
            unmoved_sessions = (
                await db.scalars(
                    select(SessionRow)
                    .join(StepRow, StepRow.id == SessionRow.step_id)
                    .where(
                        SessionRow.user_id == owner,
                        StepRow.user_id == owner,
                        StepRow.task_id.in_(unmoved_task_uuids),
                        StepRow.status.notin_(terminal_statuses),
                        SessionRow.status == "scheduled",
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            for u_s in unmoved_sessions:
                if (
                    u_s.id in move_sess_uuids
                    or u_s.id in cancel_sess_uuids
                    or u_s.step_id in skip_step_uuids_stale
                ):
                    continue
                if _ensure_aware(u_s.scheduled_start).astimezone(UTC) < now:
                    return True, db_revs, current_sched_rev

        # Kiểm tra trực tiếp va chạm Google/manual busy & phiên live (gắn SessionRun) khi mở lại app (M-T3-4)
        planned_items_stale: list[tuple[datetime, datetime]] = []
        for mv in changes.sessions_to_move:
            mv_s = mv.to_start or (mv.after.start if mv.after else None)
            mv_e = mv.to_end or (mv.after.end if mv.after else None)
            if mv_s is not None and mv_e is not None:
                planned_items_stale.append(
                    (_ensure_aware(mv_s).astimezone(UTC), _ensure_aware(mv_e).astimezone(UTC))
                )
        for ad in changes.sessions_to_add:
            planned_items_stale.append(
                (
                    _ensure_aware(ad.after.start).astimezone(UTC),
                    _ensure_aware(ad.after.end).astimezone(UTC),
                )
            )
        if planned_items_stale:
            min_st = min(s for s, _ in planned_items_stale)
            max_en = max(e for _, e in planned_items_stale)
            gap_td = timedelta(seconds=900)
            ext_google_busy, manual_busy_items, _, _ = await _load_external_and_manual_busy_items(
                db, owner, min_st - timedelta(hours=1), max_en + timedelta(hours=1)
            )
            for s_utc, e_utc in planned_items_stale:
                for g_busy in ext_google_busy:
                    if not (e_utc <= g_busy.start or g_busy.end <= s_utc):
                        return True, db_revs, current_sched_rev
                for m_busy in manual_busy_items:
                    if not (e_utc <= m_busy.start or m_busy.end <= s_utc):
                        return True, db_revs, current_sched_rev
            live_intervals = await _load_live_session_intervals_with_runs(
                db,
                owner,
                min_start=min_st,
                max_end=max_en,
                gap_td=gap_td,
                ref_now=now,
                excluded_ids=move_sess_uuids | cancel_sess_uuids,
            )
            for o_s, o_e in live_intervals:
                for s_utc, e_utc in planned_items_stale:
                    if not (e_utc + gap_td <= o_s or o_e + gap_td <= s_utc):
                        return True, db_revs, current_sched_rev

    # 4. Kiểm tra Step/Task/Session nguồn còn hoạt động cho add, move, cancel & postpone_session_replacement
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
        active_run_on_targets = await db.scalar(
            select(SessionRun.id)
            .where(
                SessionRun.user_id == owner,
                SessionRun.session_id.in_(target_session_ids),
                SessionRun.run_state.in_(("running", "paused")),
            )
            .execution_options(populate_existing=True)
            .limit(1)
        )
        if active_run_on_targets is not None:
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

    if changes.steps_to_skip:
        skip_step_uuids: set[UUID] = set()
        for sk in changes.steps_to_skip:
            try:
                skip_step_uuids.add(UUID(str(sk.step_id)))
            except ValueError:
                return True, db_revs, current_sched_rev
        if skip_step_uuids:
            live_skip_steps = (
                await db.scalars(
                    select(StepRow)
                    .where(
                        StepRow.user_id == owner,
                        StepRow.id.in_(skip_step_uuids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            if len(live_skip_steps) != len(skip_step_uuids) or any(
                st.status in terminal_statuses for st in live_skip_steps
            ):
                return True, db_revs, current_sched_rev
            skip_task_uuids = {st.task_id for st in live_skip_steps}
            live_skip_tasks = (
                await db.scalars(
                    select(TaskRow)
                    .where(
                        TaskRow.user_id == owner,
                        TaskRow.id.in_(skip_task_uuids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            if len(live_skip_tasks) != len(skip_task_uuids) or any(
                t.status in terminal_statuses for t in live_skip_tasks
            ):
                return True, db_revs, current_sched_rev
            live_in_progress_on_skip = await db.scalar(
                select(SessionRow.id)
                .where(
                    SessionRow.user_id == owner,
                    SessionRow.step_id.in_(skip_step_uuids),
                    SessionRow.status == "in_progress",
                )
                .execution_options(populate_existing=True)
                .limit(1)
            )
            if live_in_progress_on_skip is not None:
                return True, db_revs, current_sched_rev
            active_run_on_skip = await db.scalar(
                select(SessionRun.id)
                .join(SessionRow, SessionRow.id == SessionRun.session_id)
                .where(
                    SessionRun.user_id == owner,
                    SessionRow.user_id == owner,
                    SessionRow.step_id.in_(skip_step_uuids),
                    SessionRun.run_state.in_(("running", "paused")),
                )
                .execution_options(populate_existing=True)
                .limit(1)
            )
            if active_run_on_skip is not None:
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

    if changes.proposed_time_constraint is not None or changes.proposed_availability is not None:
        if not eff_target_tid_valid or eff_target_tid is None:
            return True, db_revs, current_sched_rev
        target_task_row = await db.scalar(
            select(TaskRow)
            .where(
                TaskRow.user_id == owner,
                TaskRow.id == eff_target_tid,
            )
            .execution_options(populate_existing=True)
        )
        if target_task_row is None or target_task_row.status in terminal_statuses:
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
    explanation = proposal.explanation
    if stale:
        explanation = "Phương án cần tính lại theo giờ rảnh và lịch hiện tại. Lịch cũ vẫn được giữ."
        feasibility = FeasibilityData(
            status="conflict",
            confirmable=False,
            blocking_reasons=[BlockingReason(code="SOURCE_CHANGED", message=explanation)],
        )
    else:
        feasibility = FeasibilityData.model_validate(proposal.feasibility)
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
        feasibility=feasibility,
        explanation=explanation,
        generation_tier=cast(GenerationTier, proposal.generation_tier),
        stale=stale,
        pending_notification_state=notif_state,
        pending_notification_sent_at=notif_sent_at,
        created_at=_ensure_aware(proposal.created_at),
        updated_at=_ensure_aware(proposal.updated_at),
    )

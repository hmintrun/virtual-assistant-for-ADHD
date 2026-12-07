"""Lập phương án tái lập lịch chuẩn (`_build_normal_proposal_plan`) và kiểm tra nguồn."""

from __future__ import annotations

import asyncio
import logging
import math
import re
from datetime import UTC, date, datetime, timedelta
from typing import Any
from uuid import UUID, uuid4

from pydantic import ValidationError
from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.execution import CheckIn, SessionRun
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.common import (
    BlockingReason,
    SessionSegment,
)
from app.schemas.reschedule import (
    CreateProposalRequest,
    ProposalTimeRange,
    ProposedChanges,
    ProposedSessionAddAfter,
    ProposedSessionAddItem,
    ProposedSessionCancelItem,
    ProposedSessionMoveItem,
    ProposedStepItem,
)
from app.schemas.task import SplitSessionInputItem
from app.services.planning.availability import compute_effective_free_intervals
from app.services.planning.durations import (
    calculate_buffered_work,
)
from app.services.planning.scheduling import (
    ExtraSchedulingConstraints,
)
from app.services.reschedule._facade import get_ai_service
from app.services.reschedule.availability import (
    _ensure_aware,
    _extract_task_extra_constraints,
    _extract_task_time_bounds,
    _find_free_slot_with_constraints,
    _get_local_timezone,
    _is_scheduled_session_parent_active,
    _load_google_busy_items,
    _plan_step_sessions_with_constraints,
    _resolve_task_availability,
    _subtract_blocked_from_free,
    _uuid_or_404,
)
from app.services.reschedule.constants import (
    STANDARD_INTER_SESSION_GAP_SECONDS,
    FeasibilityData,
    SourceRevisions,
)
from app.services.reschedule.empathy import _has_schedule_diff
from app.services.reschedule.staleness import _approved_postpone_source_run_ids

logger = logging.getLogger(__name__)

async def _get_unscheduled_pending_steps(
    db: AsyncSession, owner: UUID, task_id: UUID
) -> list[StepRow]:
    """Lấy các Step của task vẫn đang pending, còn khối lượng và chưa có phiên hoạt động."""
    steps = (
        await db.scalars(
            select(StepRow)
            .where(
                StepRow.user_id == owner,
                StepRow.task_id == task_id,
                StepRow.status == "pending",
                StepRow.remaining_base_seconds > 0,
            )
            .order_by(StepRow.order_index.asc())
        )
    ).all()
    if not steps:
        return []
    step_ids = [st.id for st in steps]
    active_step_ids = set(
        (
            await db.scalars(
                select(SessionRow.step_id).where(
                    SessionRow.user_id == owner,
                    SessionRow.step_id.in_(step_ids),
                    SessionRow.status.notin_(("cancelled", "skipped")),
                )
            )
        ).all()
    )
    return [st for st in steps if st.id not in active_step_ids]


async def _build_normal_proposal_plan(
    db: AsyncSession,
    owner: UUID,
    *,
    trigger_reason: str,
    target_task_id: str | None,
    allowed_task_ids: list[str] | None,
    request_text: str | None,
    calc_now: datetime,
    override_preferences: dict[str, Any] | None = None,
    override_availability: dict[str, Any] | None = None,
    allow_ai_rollback: bool = True,
) -> tuple[UUID | None, list[str], ProposedChanges, FeasibilityData, str]:
    """Tính toán phương án tái lập lịch thường & tái phân đoạn UF7 (giữ cứng gap = 900s)."""
    target_uuid: UUID | None = None
    target_row: TaskRow | None = None
    if target_task_id:
        target_uuid = _uuid_or_404(target_task_id, "Không tìm thấy công việc mục tiêu.")
        target_row = await db.scalar(
            select(TaskRow).where(
                TaskRow.id == target_uuid,
                TaskRow.user_id == owner,
                TaskRow.status != "cancelled",
            )
        )
        if target_row is None:
            raise AppError(
                status_code=404,
                code="RESOURCE_NOT_FOUND",
                message="Không tìm thấy công việc mục tiêu.",
                next_action="reload",
            )

    pending_unscheduled_steps: list[StepRow] = []
    if trigger_reason == "expand_next_horizon":
        if target_row is None:
            candidate_tasks = (
                await db.scalars(
                    select(TaskRow)
                    .where(
                        TaskRow.user_id == owner,
                        TaskRow.status.not_in(("completed", "cancelled")),
                    )
                    .order_by(TaskRow.created_at.asc())
                )
            ).all()
            for cand_t in candidate_tasks:
                if allowed_task_ids and str(cand_t.id) not in allowed_task_ids:
                    continue
                cand_unexpanded = bool(cand_t.unexpanded_scope and cand_t.unexpanded_scope.strip())
                cand_pending = await _get_unscheduled_pending_steps(db, owner, cand_t.id)
                if cand_unexpanded or cand_pending:
                    target_row = cand_t
                    target_uuid = cand_t.id
                    pending_unscheduled_steps = cand_pending
                    break
        else:
            pending_unscheduled_steps = await _get_unscheduled_pending_steps(
                db, owner, target_row.id
            )
        has_unexpanded = bool(
            target_row is not None
            and target_row.unexpanded_scope
            and target_row.unexpanded_scope.strip()
        )
        if target_row is None or (not pending_unscheduled_steps and not has_unexpanded):
            raise AppError(
                status_code=409,
                code="INVALID_STATE_TRANSITION",
                message="Công việc này không còn phần phạm vi nào chưa mở rộng.",
                next_action="reload_and_review",
            )

    avail_row = await db.scalar(
        select(AvailabilityRow)
        .where(AvailabilityRow.user_id == owner)
        .order_by(AvailabilityRow.revision.desc())
        .limit(1)
    )
    has_task_avail = (
        (target_row is not None and bool(target_row.availability))
        or override_availability is not None
        or trigger_reason == "settings_change"
    )

    # UF6-BUG-09: Khi target_row is None nhưng toàn bộ Task mục tiêu đã có Task.availability riêng
    # (do UF1/UF2 bỏ availability_ref), không trả oan AVAILABILITY_NOT_CONFIRMED.
    if (avail_row is None or avail_row.confirmed_at is None) and not has_task_avail:
        scope_tasks: list[TaskRow] = []
        if allowed_task_ids:
            valid_allowed_uuids: list[UUID] = []
            for tid in allowed_task_ids:
                try:
                    valid_allowed_uuids.append(UUID(str(tid)))
                except ValueError:
                    continue
            if valid_allowed_uuids:
                scope_tasks = list(
                    (
                        await db.scalars(
                            select(TaskRow).where(
                                TaskRow.user_id == owner,
                                TaskRow.id.in_(valid_allowed_uuids),
                            )
                        )
                    ).all()
                )
        else:
            scope_tasks = list(
                (
                    await db.scalars(
                        select(TaskRow).where(
                            TaskRow.user_id == owner,
                            TaskRow.status.not_in(("completed", "cancelled")),
                        )
                    )
                ).all()
            )
        if scope_tasks and all(bool(t.availability) for t in scope_tasks):
            has_task_avail = True

    # Nếu chưa có Availability đã xác nhận -> trả về trạng thái insufficient_data (Sheet Dòng 33 Variant 1)
    if (avail_row is None or avail_row.confirmed_at is None) and not has_task_avail:
        changes = ProposedChanges(
            sessions_to_move=[],
            sessions_to_add=[],
            sessions_to_cancel=[],
            steps_to_add=[],
            next_horizon_from=None,
            next_horizon_to=None,
        )
        feasibility = FeasibilityData(
            status="insufficient_data",
            confirmable=False,
            deficit_seconds=None,
            blocking_reasons=[
                BlockingReason(
                    code="AVAILABILITY_NOT_CONFIRMED",
                    message="Chưa có khung giờ rảnh đã xác nhận.",
                )
            ],
            next_horizon_preview=None,
        )
        explanation = "Mình giữ nguyên lịch cũ và cần bạn xác nhận lại giờ rảnh trước khi xếp lịch mới."
        return target_uuid, [], changes, feasibility, explanation

    effective_allowed: list[str] = []
    if allowed_task_ids is not None:
        seen_allowed: set[str] = set()
        for raw_tid in allowed_task_ids:
            try:
                canon = str(UUID(str(raw_tid)))
            except ValueError:
                canon = str(raw_tid).strip()
            if canon and canon not in seen_allowed:
                seen_allowed.add(canon)
                effective_allowed.append(canon)
    if target_uuid is not None and str(target_uuid) not in effective_allowed:
        effective_allowed.append(str(target_uuid))
    allow_all_tasks = (
        allowed_task_ids is None
        and target_uuid is None
        and trigger_reason
        in ("settings_change", "expand_next_horizon", "early_completion_pull_forward")
    )

    pref_row = await db.scalar(
        select(UserPreferenceRow).where(UserPreferenceRow.user_id == owner)
    )
    old_work_int = pref_row.work_interval_seconds if pref_row else 1500
    old_rest_int = pref_row.rest_interval_seconds if pref_row else 300
    old_micro_sec = (
        pref_row.micro_task_seconds
        if (pref_row is not None and pref_row.micro_task_seconds is not None)
        else 120
    )
    old_buffer = float(pref_row.buffer_multiplier) if pref_row else 1.2

    eff_override_prefs: dict[str, Any] = {}
    if override_preferences:
        eff_override_prefs = dict(override_preferences)
    elif (
        trigger_reason == "settings_change"
        and pref_row is not None
        and isinstance(pref_row.requested_changes, dict)
    ):
        eff_override_prefs = dict(pref_row.requested_changes)

    new_work_int = int(eff_override_prefs.get("work_interval_seconds", old_work_int))
    new_rest_int = int(eff_override_prefs.get("rest_interval_seconds", old_rest_int))
    new_micro_sec = int(eff_override_prefs.get("micro_task_seconds", old_micro_sec))
    new_buffer = float(eff_override_prefs.get("buffer_multiplier", old_buffer))

    seg_config_changed = trigger_reason == "settings_change" and (
        new_work_int != old_work_int
        or new_rest_int != old_rest_int
        or abs(new_buffer - old_buffer) > 1e-9
        or new_micro_sec != old_micro_sec
    )

    # Tải tất cả các phiên scheduled của user
    all_scheduled = (
        await db.scalars(
            select(SessionRow)
            .where(SessionRow.user_id == owner, SessionRow.status == "scheduled")
            .order_by(SessionRow.scheduled_start.asc())
        )
    ).all()

    step_ids = list({s.step_id for s in all_scheduled})
    step_to_task: dict[UUID, UUID] = {}
    steps_map: dict[UUID, StepRow] = {}
    tasks_map: dict[UUID, TaskRow] = {}
    if target_row is not None:
        tasks_map[target_row.id] = target_row

    if step_ids:
        s_rows = (
            await db.scalars(
                select(StepRow).where(StepRow.user_id == owner, StepRow.id.in_(step_ids))
            )
        ).all()
        for s in s_rows:
            step_to_task[s.id] = s.task_id
            steps_map[s.id] = s
        needed_task_ids = list({s.task_id for s in s_rows if s.task_id not in tasks_map})
        if needed_task_ids:
            t_rows = (
                await db.scalars(
                    select(TaskRow).where(TaskRow.user_id == owner, TaskRow.id.in_(needed_task_ids))
                )
            ).all()
            for t in t_rows:
                tasks_map[t.id] = t

    all_scheduled = [
        sess
        for sess in all_scheduled
        if sess.step_id in step_to_task
        and _is_scheduled_session_parent_active(
            steps_map.get(sess.step_id),
            tasks_map.get(step_to_task[sess.step_id]),
        )
    ]

    # Issue #38: Khi CheckIn chọn `postpone_session` (SessionRow.status='skipped'),
    # nạp các phiên hoãn chưa có phiên bù đã duyệt để UF6 xếp lại khe trống giữ thứ tự Step.
    postponed_candidates: list[tuple[SessionRow, SessionRun, StepRow, TaskRow]] = []
    tasks_with_postponed_replacements: set[UUID] = set()
    if trigger_reason == "checkin_skipped":
        postpone_task_uuids: list[UUID] | None = None
        should_query_postponed = False
        if target_uuid is not None:
            postpone_task_uuids = [target_uuid]
            should_query_postponed = True
        elif effective_allowed:
            parsed_allowed: list[UUID] = []
            for tid in effective_allowed:
                try:
                    parsed_allowed.append(UUID(str(tid)))
                except ValueError:
                    continue
            if parsed_allowed:
                postpone_task_uuids = parsed_allowed
                should_query_postponed = True
        elif allow_all_tasks:
            postpone_task_uuids = None
            should_query_postponed = True

        if should_query_postponed:
            approved_postpone_runs = await _approved_postpone_source_run_ids(db, owner)
            postpone_stmt = (
                select(SessionRow, SessionRun, CheckIn, StepRow, TaskRow)
                .join(SessionRun, SessionRun.session_id == SessionRow.id)
                .join(CheckIn, CheckIn.run_id == SessionRun.id)
                .join(StepRow, SessionRow.step_id == StepRow.id)
                .join(TaskRow, StepRow.task_id == TaskRow.id)
                .where(
                    CheckIn.user_id == owner,
                    CheckIn.kind == "final",
                    SessionRun.user_id == owner,
                    SessionRow.user_id == owner,
                    SessionRow.status == "skipped",
                    StepRow.user_id == owner,
                    StepRow.status.notin_(("completed", "skipped", "cancelled")),
                    TaskRow.user_id == owner,
                    TaskRow.status.notin_(("completed", "skipped", "cancelled")),
                )
                .order_by(CheckIn.updated_at.desc(), CheckIn.created_at.desc())
            )
            if postpone_task_uuids is not None:
                postpone_stmt = postpone_stmt.where(TaskRow.id.in_(postpone_task_uuids))

            seen_postpone_sessions: set[UUID] = set()
            for orig_sess, run_row, ci_row, step_row, task_row in (
                await db.execute(postpone_stmt)
            ).all():
                if orig_sess.id in seen_postpone_sessions:
                    continue
                seen_postpone_sessions.add(orig_sess.id)
                if (
                    ci_row.response_state != "answered"
                    or ci_row.session_outcome != "skipped"
                    or ci_row.skip_scope != "postpone_session"
                    or str(run_row.id) in approved_postpone_runs
                ):
                    continue
                postponed_candidates.append((orig_sess, run_row, step_row, task_row))
                steps_map[step_row.id] = step_row
                step_to_task[step_row.id] = task_row.id
                tasks_map[task_row.id] = task_row
                tasks_with_postponed_replacements.add(task_row.id)

            if target_row is None and target_uuid is not None and target_uuid in tasks_map:
                target_row = tasks_map[target_uuid]

    horizon_days = 21 if trigger_reason != "expand_next_horizon" else 14
    horizon_end = calc_now + timedelta(days=horizon_days)
    if trigger_reason == "expand_next_horizon":
        for sess in all_scheduled:
            s_task_id = str(step_to_task.get(sess.step_id, target_uuid or ""))
            if allow_all_tasks or s_task_id in effective_allowed:
                horizon_end = max(horizon_end, _ensure_aware(sess.scheduled_end))
    busy_items, _, _ = await _load_google_busy_items(db, owner, calc_now, horizon_end)

    movable_sessions: list[SessionRow] = []
    fixed_intervals: list[tuple[datetime, datetime, str]] = [
        (b.start, b.end, f"busy:{b.event_id}") for b in busy_items
    ]

    for sess in all_scheduled:
        s_task_id = str(step_to_task.get(sess.step_id, target_uuid or ""))
        s_start = _ensure_aware(sess.scheduled_start)
        s_end = _ensure_aware(sess.scheduled_end)
        if allow_all_tasks or s_task_id in effective_allowed:
            movable_sessions.append(sess)
        else:
            fixed_intervals.append((s_start, s_end, f"task:{s_task_id}"))

    local_tz = _get_local_timezone(avail_row, target_row, override_availability)

    # UF6-BUG-06 (A4 / Bug 2.1): Nạp các phiên đang chạy / vừa kết thúc (completed/incomplete)
    # vào fixed_intervals để giữ khoảng nghỉ đệm 900s, đồng thời cộng ngân sách làm việc đã dùng trong ngày (UF6-BUG-05).
    gap_cutoff = calc_now - timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)
    local_day_start_utc = (
        calc_now.astimezone(local_tz).replace(hour=0, minute=0, second=0, microsecond=0).astimezone(UTC)
    )
    recent_non_scheduled = list(
        (
            await db.scalars(
                select(SessionRow).where(
                    SessionRow.user_id == owner,
                    SessionRow.status.in_(("in_progress", "completed", "incomplete")),
                    SessionRow.scheduled_end >= min(gap_cutoff, local_day_start_utc),
                )
            )
        ).all()
    )
    recent_runs = list(
        (
            await db.scalars(
                select(SessionRun)
                .where(
                    SessionRun.user_id == owner,
                    (SessionRun.ended_at >= gap_cutoff)
                    | SessionRun.run_state.in_(("running", "paused")),
                )
                .order_by(SessionRun.started_at.desc())
            )
        ).all()
    )
    run_by_session: dict[UUID, SessionRun] = {}
    extra_run_sess_ids: set[UUID] = set()
    recent_sess_ids = {s.id for s in recent_non_scheduled}
    for r in recent_runs:
        if r.session_id not in run_by_session:
            run_by_session[r.session_id] = r
        if r.session_id not in recent_sess_ids:
            extra_run_sess_ids.add(r.session_id)
    if extra_run_sess_ids:
        extra_s_rows = (
            await db.scalars(
                select(SessionRow).where(
                    SessionRow.user_id == owner,
                    SessionRow.id.in_(extra_run_sess_ids),
                    SessionRow.status.notin_(("cancelled", "skipped")),
                )
            )
        ).all()
        recent_non_scheduled.extend(extra_s_rows)

    # Nạp step_to_task cho các phiên non-scheduled để tính daily_work_used chính xác theo Task
    missing_st_ids = list({s.step_id for s in recent_non_scheduled if s.step_id not in step_to_task})
    if missing_st_ids:
        miss_st_rows = (
            await db.scalars(
                select(StepRow).where(StepRow.user_id == owner, StepRow.id.in_(missing_st_ids))
            )
        ).all()
        for st in miss_st_rows:
            step_to_task[st.id] = st.task_id
            steps_map[st.id] = st

    daily_work_by_task: dict[UUID | None, dict[date, int]] = {}
    for ns in recent_non_scheduled:
        r_row = run_by_session.get(ns.id)
        if r_row is not None and r_row.ended_at is not None:
            ns_start = _ensure_aware(r_row.started_at)
            ns_end = _ensure_aware(r_row.ended_at)
        elif r_row is not None:
            ns_start = _ensure_aware(r_row.started_at)
            ns_end = max(_ensure_aware(ns.scheduled_end), calc_now)
        else:
            ns_start = _ensure_aware(ns.scheduled_start)
            ns_end = _ensure_aware(ns.scheduled_end)

        if ns.status == "in_progress" or ns_end > gap_cutoff:
            fixed_intervals.append((ns_start, ns_end, f"recent:{ns.id}"))

        ns_task_uuid = step_to_task.get(ns.step_id)
        if ns_task_uuid is not None:
            ns_day = ns_start.astimezone(local_tz).date()
            ns_work = (
                int(r_row.actual_work_seconds)
                if (r_row is not None and r_row.actual_work_seconds is not None and r_row.actual_work_seconds > 0)
                else int(ns.work_seconds)
            )
            t_used = daily_work_by_task.setdefault(ns_task_uuid, {})
            t_used[ns_day] = t_used.get(ns_day, 0) + ns_work

    task_constraints_cache: dict[UUID | None, ExtraSchedulingConstraints] = {}

    def _get_constraints(t_uuid: UUID | None, task_obj: TaskRow | None) -> ExtraSchedulingConstraints:
        if t_uuid in task_constraints_cache:
            return task_constraints_cache[t_uuid]
        res = _extract_task_extra_constraints(task_obj)
        task_constraints_cache[t_uuid] = res
        return res

    def _record_daily_work(t_uuid: UUID | None, start_utc: datetime, work_secs_val: int) -> None:
        if t_uuid is None or work_secs_val <= 0:
            return
        d_local = start_utc.astimezone(local_tz).date()
        t_used = daily_work_by_task.setdefault(t_uuid, {})
        t_used[d_local] = t_used.get(d_local, 0) + work_secs_val

    initial_cursor = (calc_now + timedelta(minutes=15)).replace(second=0, microsecond=0)
    if request_text and re.search(r"(?<!\w)(?:ngày\s+)?mai(?!\w)", request_text.lower()):
        local_tomorrow_9am = (calc_now.astimezone(local_tz) + timedelta(days=1)).replace(
            hour=9, minute=0, second=0, microsecond=0
        )
        initial_cursor = max(initial_cursor, local_tomorrow_9am.astimezone(UTC))
    task_cursors: dict[UUID | None, datetime] = {}

    def _task_free_windows(
        task_obj: TaskRow | None,
        *,
        window_start_override: datetime | None = None,
        window_end_override: datetime | None = None,
    ) -> tuple[list[tuple[datetime, datetime]], datetime | None]:
        t_start_bound, t_deadline = _extract_task_time_bounds(task_obj)
        base_start = window_start_override if window_start_override is not None else calc_now
        base_end = window_end_override if window_end_override is not None else horizon_end
        w_start = max(base_start, t_start_bound) if t_start_bound is not None else base_start
        w_end = min(base_end, t_deadline) if t_deadline is not None else base_end
        if w_start >= w_end:
            return [], t_deadline
        t_avail = _resolve_task_availability(
            task_obj,
            avail_row,
            override_availability=override_availability,
            override_target_task_id=target_task_id,
        )
        if t_avail is not None:
            ivs = compute_effective_free_intervals(
                t_avail,
                window_start=w_start,
                window_end=w_end,
                task_id=str(task_obj.id) if task_obj is not None else None,
            )
            return [(iv.start_at.astimezone(UTC), iv.end_at.astimezone(UTC)) for iv in ivs], t_deadline
        return [(w_start, w_end)], t_deadline

    moves: list[ProposedSessionMoveItem] = []
    adds: list[ProposedSessionAddItem] = []
    cancels: list[ProposedSessionCancelItem] = []
    steps_to_add: list[ProposedStepItem] = []
    affected_tasks: list[str] = []
    blocking_reasons: list[BlockingReason] = []
    seen_blocking_codes: set[str] = set()
    deficit_seconds = 0

    def _record_blocking(
        t_deadline: datetime | None,
        earliest_req: datetime,
        needed_secs: int,
        task_free: list[tuple[datetime, datetime]],
    ) -> None:
        nonlocal deficit_seconds
        avail_slots = _subtract_blocked_from_free(task_free, fixed_intervals)
        usable_avail = sum(
            max(0, int((e - max(s, earliest_req)).total_seconds()))
            for s, e in avail_slots
            if e > max(s, earliest_req)
        )
        shortfall = max(needed_secs - usable_avail, 1)
        deficit_seconds += shortfall
        if t_deadline is not None and (t_deadline <= earliest_req + timedelta(seconds=needed_secs)):
            code = "DEADLINE_EXCEEDED"
            msg = (
                f"Không đủ khung giờ rảnh trước hạn chót "
                f"({t_deadline.astimezone(local_tz).isoformat()})."
            )
        else:
            code = "INSUFFICIENT_AVAILABILITY"
            msg = "Không còn khung giờ rảnh khả dụng phù hợp để xếp toàn bộ phiên tập trung."
        if code not in seen_blocking_codes:
            seen_blocking_codes.add(code)
            blocking_reasons.append(BlockingReason(code=code, message=msg))

    if seg_config_changed and movable_sessions:
        grouped_steps: dict[UUID, list[SessionRow]] = {}
        for sess in movable_sessions:
            grouped_steps.setdefault(sess.step_id, []).append(sess)

        # Kiểm tra xem mỗi step có các phiên đã hoàn thành / đang chạy / cố định khác hay không (UF6-BUG-06: bỏ skipped)
        step_ids_list = list(grouped_steps.keys())
        all_step_sessions = (
            await db.scalars(
                select(SessionRow).where(
                    SessionRow.user_id == owner,
                    SessionRow.step_id.in_(step_ids_list),
                    SessionRow.status.notin_(("cancelled", "skipped")),
                )
            )
        ).all()
        movable_ids = {s.id for s in movable_sessions}
        other_sessions_by_step: dict[UUID, list[SessionRow]] = {}
        for st_s in all_step_sessions:
            if st_s.id not in movable_ids:
                other_sessions_by_step.setdefault(st_s.step_id, []).append(st_s)

        reseg_counter = 0
        for step_id, step_sessions in grouped_steps.items():
            step_row = steps_map.get(step_id)
            t_uuid = step_to_task.get(step_id, target_uuid)
            task_row = tasks_map.get(t_uuid) if t_uuid is not None else target_row
            s_task_id = str(t_uuid or target_uuid or "")
            task_free, t_deadline = _task_free_windows(task_row)
            constraints = _get_constraints(t_uuid, task_row)
            t_daily_used = daily_work_by_task.setdefault(t_uuid, {})

            scheduled_work = sum(s.work_seconds for s in step_sessions)
            has_other_step_sessions = bool(other_sessions_by_step.get(step_id))
            if abs(new_buffer - old_buffer) > 1e-9 and scheduled_work > 0:
                eff_old_buffer = (
                    old_buffer
                    if old_buffer > 0
                    else (
                        step_row.buffer_multiplier
                        if step_row is not None and step_row.buffer_multiplier > 0
                        else 1.2
                    )
                )
                if (
                    not has_other_step_sessions
                    and step_row is not None
                    and step_row.remaining_base_seconds > 0
                ):
                    rem_base = step_row.remaining_base_seconds
                else:
                    rem_base = max(1, round(scheduled_work / eff_old_buffer))
                target_work = calculate_buffered_work(rem_base, new_buffer)
            else:
                target_work = scheduled_work

            micro_text = step_sessions[0].micro_task_text
            micro_secs = new_micro_sec if micro_text else 0

            # Thử phân đoạn và xếp vào các khe rảnh khả dụng (áp dụng extra_requirements UF6-BUG-05)
            avail_slots = _subtract_blocked_from_free(task_free, fixed_intervals)
            task_cursor = task_cursors.get(t_uuid, initial_cursor)
            planned, rem_work, _ = _plan_step_sessions_with_constraints(
                target_work=target_work,
                task_free=task_free,
                fixed_intervals=fixed_intervals,
                start_cursor=task_cursor,
                work_interval=new_work_int,
                rest_interval=new_rest_int,
                constraints=constraints,
                daily_work_used=t_daily_used,
                local_tz=local_tz,
            )

            if rem_work > 0:
                _record_blocking(t_deadline, task_cursor, rem_work, task_free)
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
                continue

            # Kiểm tra cấu hình phân đoạn có thực sự thay đổi so với phiên cũ hay không
            seg_same = len(planned) == len(step_sessions) and all(
                p_dur == old_s.duration_seconds
                and p_work == old_s.work_seconds
                and p_rest == old_s.rest_seconds
                and (old_s.micro_task_seconds or 0) == micro_secs
                and [sg.model_dump() for sg in p_segs] == (old_s.segments or [])
                for (_, _, p_work, p_rest, p_dur, p_segs), old_s in zip(
                    planned, step_sessions, strict=True
                )
            )
            if seg_same:
                for (_p_s, _p_e, _, _, _, _), old_s in zip(
                    planned, step_sessions, strict=True
                ):
                    o_s = _ensure_aware(old_s.scheduled_start)
                    o_e = _ensure_aware(old_s.scheduled_end)
                    cur_cursor = task_cursors.get(t_uuid, initial_cursor)
                    # Kiểm tra phiên cũ có còn nằm gọn trong task_free và không đụng fixed_intervals không
                    old_valid = any(fs <= o_s and o_e <= fe for fs, fe in avail_slots)
                    if old_valid and o_s >= cur_cursor:
                        fixed_intervals.append((o_s, o_e, f"session:{old_s.id}"))
                        _record_daily_work(t_uuid, o_s, old_s.work_seconds)
                        task_cursors[t_uuid] = max(
                            cur_cursor,
                            o_e + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                        )
                        continue
                    slot = _find_free_slot_with_constraints(
                        task_free,
                        fixed_intervals,
                        cur_cursor,
                        old_s.duration_seconds,
                        work_seconds=old_s.work_seconds,
                        constraints=constraints,
                        daily_work_used=t_daily_used,
                        local_tz=local_tz,
                    )
                    if slot is None:
                        _record_blocking(t_deadline, cur_cursor, old_s.duration_seconds, task_free)
                        if s_task_id and s_task_id not in affected_tasks:
                            affected_tasks.append(s_task_id)
                        continue
                    cand_s, cand_e = slot
                    moves.append(
                        ProposedSessionMoveItem(
                            session_id=str(old_s.id),
                            task_id=s_task_id or None,
                            step_id=str(old_s.step_id),
                            from_start=o_s,
                            from_end=o_e,
                            to_start=cand_s,
                            to_end=cand_e,
                            before=ProposalTimeRange(start=o_s, end=o_e),
                            after=ProposalTimeRange(start=cand_s, end=cand_e),
                            shift_seconds=int((cand_s - o_s).total_seconds()),
                            reason=trigger_reason,
                        )
                    )
                    fixed_intervals.append((cand_s, cand_e, f"session:{old_s.id}"))
                    _record_daily_work(t_uuid, cand_s, old_s.work_seconds)
                    task_cursors[t_uuid] = max(
                        cur_cursor,
                        cand_e + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                    )
                    if s_task_id and s_task_id not in affected_tasks:
                        affected_tasks.append(s_task_id)
            else:
                for old_s in step_sessions:
                    cancels.append(
                        ProposedSessionCancelItem(
                            session_id=str(old_s.id),
                            task_id=s_task_id or None,
                            step_id=str(old_s.step_id),
                            reason="resegmented_by_settings_change",
                        )
                    )
                for p_idx, (p_s, p_e, p_work, p_rest, p_dur, p_segs) in enumerate(planned):
                    reseg_counter += 1
                    adds.append(
                        ProposedSessionAddItem(
                            temp_session_id=f"temp_reseg_{reseg_counter}",
                            action="create_session",
                            task_id=s_task_id,
                            step_id=str(step_id),
                            source_run_id=None,
                            before=None,
                            after=ProposedSessionAddAfter(
                                step_id=str(step_id),
                                start=p_s,
                                end=p_e,
                                work_seconds=p_work,
                                rest_seconds=p_rest,
                                duration_seconds=p_dur,
                                micro_task_text=micro_text if p_idx == 0 else None,
                                micro_task_seconds=micro_secs if p_idx == 0 else 0,
                                segments=p_segs,
                            ),
                            reason="resegmented_by_settings_change",
                        )
                    )
                    fixed_intervals.append((p_s, p_e, f"reseg:{reseg_counter}"))
                    _record_daily_work(t_uuid, p_s, p_work)
                    cur_cursor = task_cursors.get(t_uuid, initial_cursor)
                    task_cursors[t_uuid] = max(
                        cur_cursor,
                        p_e + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                    )
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
    else:
        grouped_work: dict[UUID | None, list[tuple[int, datetime, int, str, bool, Any]]] = {}
        for orig_sess, run_row, step_row, task_row in postponed_candidates:
            grouped_work.setdefault(task_row.id, []).append(
                (
                    step_row.order_index,
                    _ensure_aware(orig_sess.scheduled_start),
                    0,
                    str(orig_sess.id),
                    True,
                    (orig_sess, run_row, step_row, task_row),
                )
            )
        for sess in movable_sessions:
            step_obj = steps_map.get(sess.step_id)
            t_uuid = step_to_task.get(sess.step_id, target_uuid)
            grouped_work.setdefault(t_uuid, []).append(
                (
                    step_obj.order_index if step_obj is not None else 0,
                    _ensure_aware(sess.scheduled_start),
                    1,
                    str(sess.id),
                    False,
                    sess,
                )
            )

        def _task_priority_tiebreak(t_uuid_val: UUID | None) -> tuple[datetime, int, datetime, tuple[datetime, str]]:
            task_obj = tasks_map.get(t_uuid_val) if t_uuid_val is not None else target_row
            if task_obj is None:
                return (
                    datetime.max.replace(tzinfo=UTC),
                    0,
                    datetime.max.replace(tzinfo=UTC),
                    (datetime.max.replace(tzinfo=UTC), str(t_uuid_val or "")),
                )
            t_start_bound, t_deadline = _extract_task_time_bounds(task_obj)
            end_utc = t_deadline.astimezone(UTC) if t_deadline is not None else datetime.max.replace(tzinfo=UTC)
            start_utc = t_start_bound.astimezone(UTC) if t_start_bound is not None else datetime.min.replace(tzinfo=UTC)
            imp_score = -(int(task_obj.importance) if task_obj.importance is not None else 0)
            created_raw = getattr(task_obj, "created_at", None)
            created_utc = (
                _ensure_aware(created_raw) if created_raw is not None else datetime.min.replace(tzinfo=UTC)
            )
            return (end_utc, imp_score, start_utc, (created_utc, str(t_uuid_val or task_obj.id)))

        # Giữ thứ tự theo giờ giữa các Task (hòa giờ thì ưu tiên theo deadline/importance);
        # trong từng Task luôn bảo đảm STEP_ORDER để không kẹt chạy phiên sau.
        work_items: list[tuple[datetime, tuple, int, int, str, bool, Any]] = []
        for t_uuid, task_entries in grouped_work.items():
            task_entries.sort(key=lambda entry: (entry[0], entry[1], entry[2], entry[3]))
            suffix_mins: list[datetime] = [task_entries[-1][1]] * len(task_entries)
            for idx_e in range(len(task_entries) - 2, -1, -1):
                suffix_mins[idx_e] = min(suffix_mins[idx_e + 1], task_entries[idx_e][1])

            t_prio = _task_priority_tiebreak(t_uuid)
            for intra_pos, ((_, _, kind_rank, item_id, is_postponed, payload), eff_start) in enumerate(
                zip(task_entries, suffix_mins, strict=True)
            ):
                work_items.append(
                    (eff_start, t_prio, intra_pos, kind_rank, item_id, is_postponed, payload)
                )

        work_items.sort(key=lambda item: (item[0], item[1], item[2], item[3], item[4]))

        postpone_counter = 0
        for _, _, _, _, _, is_postponed, item_payload in work_items:
            if is_postponed:
                orig_sess, run_row, step_row, task_row = item_payload
                t_uuid = task_row.id
                s_task_id = str(t_uuid)
                dur = orig_sess.duration_seconds
                task_cursor = task_cursors.get(t_uuid, initial_cursor)
                constraints = _get_constraints(t_uuid, task_row)
                t_daily_used = daily_work_by_task.setdefault(t_uuid, {})
                task_free, t_deadline = _task_free_windows(task_row)

                candidate_earliest = task_cursor
                slot = _find_free_slot_with_constraints(
                    task_free,
                    fixed_intervals,
                    candidate_earliest,
                    dur,
                    work_seconds=orig_sess.work_seconds,
                    constraints=constraints,
                    daily_work_used=t_daily_used,
                    local_tz=local_tz,
                )
                if slot is None:
                    _record_blocking(t_deadline, candidate_earliest, dur, task_free)
                    if s_task_id and s_task_id not in affected_tasks:
                        affected_tasks.append(s_task_id)
                    continue

                candidate_start, candidate_end = slot
                postpone_counter += 1
                adds.append(
                    ProposedSessionAddItem(
                        temp_session_id=f"temp_postpone_{postpone_counter}",
                        action="create_session",
                        task_id=s_task_id,
                        step_id=str(orig_sess.step_id),
                        source_run_id=str(run_row.id),
                        before=None,
                        after=ProposedSessionAddAfter(
                            step_id=str(orig_sess.step_id),
                            start=candidate_start,
                            end=candidate_end,
                            title=orig_sess.title,
                            session_goal=orig_sess.session_goal,
                            expected_output=orig_sess.expected_output,
                            work_seconds=orig_sess.work_seconds,
                            rest_seconds=orig_sess.rest_seconds,
                            duration_seconds=orig_sess.duration_seconds,
                            micro_task_text=orig_sess.micro_task_text,
                            micro_task_seconds=int(orig_sess.micro_task_seconds or 0),
                            segments=[
                                SessionSegment.model_validate(seg)
                                for seg in (orig_sess.segments or [])
                            ],
                        ),
                        reason="postpone_session_replacement",
                    )
                )
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
                fixed_intervals.append(
                    (candidate_start, candidate_end, f"postpone:{orig_sess.id}")
                )
                _record_daily_work(t_uuid, candidate_start, orig_sess.work_seconds)
                task_cursors[t_uuid] = max(
                    task_cursor,
                    candidate_end + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                )
                continue

            sess = item_payload
            s_start = _ensure_aware(sess.scheduled_start)
            s_end = _ensure_aware(sess.scheduled_end)
            t_uuid = step_to_task.get(sess.step_id, target_uuid)
            task_row = tasks_map.get(t_uuid) if t_uuid is not None else target_row
            s_task_id = str(t_uuid or "")
            dur = sess.duration_seconds
            task_cursor = task_cursors.get(t_uuid, initial_cursor)
            constraints = _get_constraints(t_uuid, task_row)
            t_daily_used = daily_work_by_task.setdefault(t_uuid, {})

            task_free, t_deadline = _task_free_windows(task_row)
            avail_for_existing = _subtract_blocked_from_free(task_free, fixed_intervals)
            existing_valid = any(fs <= s_start and s_end <= fe for fs, fe in avail_for_existing)

            is_targeted_reschedule = trigger_reason in (
                "checkin_incomplete",
                "checkin_busy",
                "checkin_skipped",
                "missed_start",
                "user_reschedule",
            ) and (target_uuid is None or t_uuid == target_uuid)
            if (
                trigger_reason == "checkin_skipped"
                and t_uuid is not None
                and t_uuid in tasks_with_postponed_replacements
            ):
                is_targeted_reschedule = False
            is_pull_forward = trigger_reason == "early_completion_pull_forward" and (
                target_uuid is None or t_uuid == target_uuid
            )
            min_valid_start = (
                task_cursors[t_uuid]
                if trigger_reason == "expand_next_horizon" and t_uuid in task_cursors
                else (calc_now if trigger_reason == "expand_next_horizon" else task_cursor)
            )
            needs_move = (not existing_valid) or (s_start < min_valid_start) or is_targeted_reschedule
            if not needs_move:
                if is_pull_forward and s_start > task_cursor:
                    earlier_slot = _find_free_slot_with_constraints(
                        task_free,
                        fixed_intervals,
                        task_cursor,
                        dur,
                        work_seconds=sess.work_seconds,
                        constraints=constraints,
                        daily_work_used=t_daily_used,
                        local_tz=local_tz,
                    )
                    if earlier_slot is not None and earlier_slot[0] < s_start:
                        candidate_start, candidate_end = earlier_slot
                        shift_secs = int((candidate_start - s_start).total_seconds())
                        moves.append(
                            ProposedSessionMoveItem(
                                session_id=str(sess.id),
                                task_id=s_task_id or None,
                                step_id=str(sess.step_id),
                                from_start=s_start,
                                from_end=s_end,
                                to_start=candidate_start,
                                to_end=candidate_end,
                                before=ProposalTimeRange(start=s_start, end=s_end),
                                after=ProposalTimeRange(
                                    start=candidate_start, end=candidate_end
                                ),
                                shift_seconds=shift_secs,
                                reason=trigger_reason,
                            )
                        )
                        if s_task_id and s_task_id not in affected_tasks:
                            affected_tasks.append(s_task_id)
                        fixed_intervals.append(
                            (candidate_start, candidate_end, f"session:{sess.id}")
                        )
                        _record_daily_work(t_uuid, candidate_start, sess.work_seconds)
                        task_cursors[t_uuid] = max(
                            task_cursor,
                            candidate_end + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                        )
                        continue
                fixed_intervals.append((s_start, s_end, f"session:{sess.id}"))
                _record_daily_work(t_uuid, s_start, sess.work_seconds)
                task_cursors[t_uuid] = max(
                    task_cursor,
                    s_end + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                )
                continue

            if (
                s_start <= calc_now
                or not existing_valid
                or s_start < task_cursor
                or not is_targeted_reschedule
            ):
                candidate_earliest = task_cursor
            else:
                candidate_earliest = max(task_cursor, s_start + timedelta(minutes=30))

            slot = _find_free_slot_with_constraints(
                task_free,
                fixed_intervals,
                candidate_earliest,
                dur,
                work_seconds=sess.work_seconds,
                constraints=constraints,
                daily_work_used=t_daily_used,
                local_tz=local_tz,
            )
            if slot is None:
                _record_blocking(t_deadline, candidate_earliest, dur, task_free)
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
                continue

            candidate_start, candidate_end = slot
            shift_secs = int((candidate_start - s_start).total_seconds())
            moves.append(
                ProposedSessionMoveItem(
                    session_id=str(sess.id),
                    task_id=s_task_id or None,
                    step_id=str(sess.step_id),
                    from_start=s_start,
                    from_end=s_end,
                    to_start=candidate_start,
                    to_end=candidate_end,
                    before=ProposalTimeRange(start=s_start, end=s_end),
                    after=ProposalTimeRange(start=candidate_start, end=candidate_end),
                    shift_seconds=shift_secs,
                    reason=trigger_reason,
                )
            )
            if s_task_id and s_task_id not in affected_tasks:
                affected_tasks.append(s_task_id)
            fixed_intervals.append((candidate_start, candidate_end, f"session:{sess.id}"))
            _record_daily_work(t_uuid, candidate_start, sess.work_seconds)
            task_cursors[t_uuid] = max(
                task_cursor,
                candidate_end + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
            )

    horizon_from_dt: datetime | None = calc_now if trigger_reason == "expand_next_horizon" else None
    horizon_to_dt: datetime | None = (
        (calc_now + timedelta(days=14)) if trigger_reason == "expand_next_horizon" else None
    )
    expanded_steps_count = 0
    remaining_unexpanded_scope: str | None = (
        ((target_row.unexpanded_scope or "").strip() or None)
        if target_row is not None
        else None
    )

    if trigger_reason == "expand_next_horizon" and target_row is not None:
        target_row_id = target_row.id
        target_id_str = str(target_row_id)
        target_title = target_row.title
        target_extra_reqs = list(target_row.extra_requirements or [])
        step_meta: dict[str, tuple[str, str | None, str]] = {}
        did_ai_rollback = False
        horizon_sess_counter = 0

        def _append_horizon_sessions(
            step_id_str: str,
            micro_text: str,
            micro_secs: int,
            planned_sessions: list[
                tuple[datetime, datetime, int, int, int, list[SessionSegment]]
            ],
        ) -> None:
            nonlocal horizon_sess_counter
            for p_idx, (p_s, p_e, p_work, p_rest, p_dur, p_segs) in enumerate(planned_sessions):
                horizon_sess_counter += 1
                adds.append(
                    ProposedSessionAddItem(
                        temp_session_id=f"temp_horizon_{horizon_sess_counter}",
                        action="create_session",
                        task_id=target_id_str,
                        step_id=step_id_str,
                        source_run_id=None,
                        before=None,
                        after=ProposedSessionAddAfter(
                            step_id=step_id_str,
                            start=p_s,
                            end=p_e,
                            work_seconds=p_work,
                            rest_seconds=p_rest,
                            duration_seconds=p_dur,
                            micro_task_text=micro_text,
                            micro_task_seconds=micro_secs if p_idx == 0 else 0,
                            segments=p_segs,
                        ),
                        reason="expand_next_horizon",
                    )
                )
                fixed_intervals.append((p_s, p_e, f"horizon:{horizon_sess_counter}"))
                _record_daily_work(target_row_id, p_s, p_work)
                cur_cursor = task_cursors.get(target_row_id, initial_cursor)
                task_cursors[target_row_id] = max(
                    cur_cursor,
                    p_e + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                )

        horizon_constraints = _get_constraints(target_row_id, target_row)
        horizon_daily_used = daily_work_by_task.setdefault(target_row_id, {})

        async def _prepare_horizon_window(
            target_obj: TaskRow,
        ) -> tuple[datetime, datetime, datetime, list[tuple[datetime, datetime]], datetime | None]:
            w_start = max(initial_cursor, task_cursors.get(target_row_id, initial_cursor))
            latest_task_sess_end = await db.scalar(
                select(func.max(SessionRow.scheduled_end))
                .join(StepRow, StepRow.id == SessionRow.step_id)
                .where(
                    StepRow.user_id == owner,
                    StepRow.task_id == target_row_id,
                    SessionRow.status.notin_(("cancelled", "skipped")),
                )
            )
            if latest_task_sess_end is not None:
                w_start = max(
                    w_start,
                    _ensure_aware(latest_task_sess_end)
                    + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                )
            _, deadline_dt = _extract_task_time_bounds(target_obj)
            w_limit = w_start + timedelta(days=14)
            w_end = min(deadline_dt, w_limit) if deadline_dt is not None else w_limit
            if w_end > horizon_end:
                extra_busy, _, _ = await _load_google_busy_items(db, owner, horizon_end, w_end)
                for b in extra_busy:
                    fixed_intervals.append((b.start, b.end, f"busy:{b.event_id}"))
            w_free, deadline_dt = _task_free_windows(
                target_obj,
                window_start_override=w_start,
                window_end_override=w_end,
            )
            return w_start, w_limit, w_end, w_free, deadline_dt

        if pending_unscheduled_steps:
            next_start, window_limit, next_end, task_free, t_deadline = (
                await _prepare_horizon_window(target_row)
            )
            horizon_from_dt = next_start
            horizon_to_dt = next_end
            step_cursor = next_start
            for st_row in pending_unscheduled_steps:
                eff_st_buf = (
                    float(st_row.buffer_multiplier)
                    if st_row.buffer_multiplier and st_row.buffer_multiplier > 0
                    else new_buffer
                )
                target_work = calculate_buffered_work(
                    st_row.remaining_base_seconds, eff_st_buf
                )
                micro_text = f"Mở tài liệu và bắt đầu 2 phút cho: {st_row.title[:80]}"
                micro_secs = new_micro_sec if new_micro_sec > 0 else 120
                st_id_str = str(st_row.id)
                step_meta[st_id_str] = (
                    st_row.title,
                    st_row.expected_output or st_row.title,
                    micro_text,
                )
                planned_horizon, rem_work, step_end_cursor = _plan_step_sessions_with_constraints(
                    target_work=target_work,
                    task_free=task_free,
                    fixed_intervals=fixed_intervals,
                    start_cursor=step_cursor,
                    work_interval=new_work_int,
                    rest_interval=new_rest_int,
                    constraints=horizon_constraints,
                    daily_work_used=horizon_daily_used,
                    local_tz=local_tz,
                )
                if rem_work > 0:
                    if (t_deadline is None or window_limit < t_deadline) and expanded_steps_count > 0:
                        break
                    _record_blocking(t_deadline, step_end_cursor, rem_work, task_free)
                    break
                expanded_steps_count += 1
                step_cursor = step_end_cursor
                _append_horizon_sessions(st_id_str, micro_text, micro_secs, planned_horizon)
        else:
            existing_task_steps = (
                await db.scalars(
                    select(StepRow)
                    .where(StepRow.user_id == owner, StepRow.task_id == target_row_id)
                    .order_by(StepRow.order_index.asc())
                )
            ).all()
            next_order_idx = (
                max((st.order_index for st in existing_task_steps), default=-1) + 1
            )
            raw_unexpanded = (target_row.unexpanded_scope or "").strip()
            all_parts = [
                seg.strip(" -•\t")
                for line in raw_unexpanded.splitlines()
                for seg in line.split(";")
                if seg.strip(" -•\t")
            ]
            if not all_parts and raw_unexpanded:
                all_parts = [raw_unexpanded]

            next_start, window_limit, next_end, task_free, t_deadline = (
                await _prepare_horizon_window(target_row)
            )
            horizon_from_dt = next_start
            horizon_to_dt = next_end
            avail_slots_for_window = _subtract_blocked_from_free(task_free, fixed_intervals)
            window_free_secs = sum(
                max(0, int((slot_end - max(slot_start, next_start)).total_seconds()))
                for slot_start, slot_end in avail_slots_for_window
                if slot_end > max(slot_start, next_start)
            )
            window_free_hours = round(window_free_secs / 3600.0, 2)
            total_rem_days = (
                max(1, math.ceil((t_deadline - calc_now).total_seconds() / 86400))
                if t_deadline is not None
                else 14
            )

            if allow_ai_rollback and not bool(db.info.get("defer_command_commit")):
                await db.rollback()
                did_ai_rollback = True

            ai_result = None
            try:
                ai_result = await get_ai_service().decompose_task(
                    task_title=target_title,
                    scope=raw_unexpanded,
                    extra_requirements=target_extra_reqs,
                    user_focus_duration=max(1, new_work_int // 60),
                    planning_horizon_days=14,
                    total_project_days=total_rem_days,
                    total_free_hours=window_free_hours,
                )
            except Exception:
                ai_result = None

            if (
                ai_result is not None
                and ai_result.generation_tier != "tier_3_rule_based"
                and not ai_result.requires_clarification
                and ai_result.steps
            ):
                selected_ai = ai_result.steps[:6]
                for idx, ai_step in enumerate(selected_ai):
                    step_id_str = str(uuid4())
                    step_title_str = ai_step.title[:200]
                    step_exp_out = (ai_step.expected_output or "").strip() or step_title_str
                    steps_to_add.append(
                        ProposedStepItem(
                            step_id=step_id_str,
                            task_id=target_id_str,
                            title=step_title_str,
                            expected_output=step_exp_out,
                            order_index=next_order_idx + idx,
                            estimated_base_seconds=ai_step.estimated_base_seconds,
                        )
                    )
                    step_meta[step_id_str] = (
                        step_title_str,
                        step_exp_out,
                        ai_step.micro_task_prompt,
                    )
                extra_titles = (
                    "; ".join(s.title for s in ai_result.steps[6:])
                    if len(ai_result.steps) > 6
                    else ""
                )
                raw_ai_rem = (ai_result.unexpanded_scope or "").strip()
                if raw_ai_rem and extra_titles:
                    remaining_unexpanded_scope = f"{extra_titles}; {raw_ai_rem}"
                else:
                    remaining_unexpanded_scope = raw_ai_rem or extra_titles or None
            else:
                raw_parts = all_parts[:6]
                leftover_parts = all_parts[6:]
                remaining_unexpanded_scope = "; ".join(leftover_parts) if leftover_parts else None
                base_est_per_step = max(300, round(new_work_int / max(new_buffer, 1.0)))
                for idx, part_title in enumerate(raw_parts):
                    step_id_str = str(uuid4())
                    step_title_str = part_title[:200]
                    steps_to_add.append(
                        ProposedStepItem(
                            step_id=step_id_str,
                            task_id=target_id_str,
                            title=step_title_str,
                            expected_output=step_title_str,
                            order_index=next_order_idx + idx,
                            estimated_base_seconds=base_est_per_step,
                        )
                    )
                    step_meta[step_id_str] = (
                        step_title_str,
                        step_title_str,
                        f"Mở tài liệu và bắt đầu 2 phút cho: {step_title_str[:80]}",
                    )

            scheduled_horizon_steps: list[ProposedStepItem] = []
            step_cursor = next_start
            for st_item in steps_to_add:
                target_work = calculate_buffered_work(
                    st_item.estimated_base_seconds, new_buffer
                )
                micro_text = step_meta[st_item.step_id][2]
                micro_secs = new_micro_sec if new_micro_sec > 0 else 120
                planned_horizon, rem_work, step_end_cursor = _plan_step_sessions_with_constraints(
                    target_work=target_work,
                    task_free=task_free,
                    fixed_intervals=fixed_intervals,
                    start_cursor=step_cursor,
                    work_interval=new_work_int,
                    rest_interval=new_rest_int,
                    constraints=horizon_constraints,
                    daily_work_used=horizon_daily_used,
                    local_tz=local_tz,
                )
                if rem_work > 0:
                    if (t_deadline is None or window_limit < t_deadline) and expanded_steps_count > 0:
                        unscheduled_tail = [
                            s.title for s in steps_to_add[expanded_steps_count:]
                        ]
                        if remaining_unexpanded_scope:
                            unscheduled_tail.append(remaining_unexpanded_scope)
                        remaining_unexpanded_scope = "; ".join(unscheduled_tail) or None
                        steps_to_add = scheduled_horizon_steps
                        break
                    _record_blocking(t_deadline, step_end_cursor, rem_work, task_free)
                    break
                expanded_steps_count += 1
                scheduled_horizon_steps.append(st_item)
                step_cursor = step_end_cursor
                _append_horizon_sessions(
                    st_item.step_id, micro_text, micro_secs, planned_horizon
                )

        horizon_adds = [item for item in adds if item.reason == "expand_next_horizon"]
        if horizon_adds:
            grouped_horizon: dict[str, list[ProposedSessionAddItem]] = {}
            for item in sorted(horizon_adds, key=lambda x: x.after.start):
                grouped_horizon.setdefault(item.step_id, []).append(item)
            split_inputs: list[SplitSessionInputItem] = []
            split_part_idx: dict[str, int] = {}
            for step_id_str, group in grouped_horizon.items():
                s_title, s_exp_out, s_micro = step_meta.get(
                    step_id_str, ("Bước tiếp theo", None, "Mở tài liệu và bắt đầu 2 phút.")
                )
                eff_exp_out = (s_exp_out or "").strip() or s_title
                if len(group) == 1:
                    item = group[0]
                    enriched = get_ai_service().build_single_session_enrichment(
                        client_session_key=item.temp_session_id,
                        step_title=s_title,
                        step_expected_output=eff_exp_out,
                        micro_task_text=item.after.micro_task_text or s_micro,
                    )
                    item.after.title = enriched.title
                    item.after.session_goal = enriched.session_goal
                    item.after.expected_output = enriched.expected_output
                    if not (item.after.micro_task_text and item.after.micro_task_text.strip()):
                        item.after.micro_task_text = enriched.micro_task_text
                elif len(group) <= 50:
                    total_parts = len(group)
                    split_group_inputs: list[SplitSessionInputItem] = []
                    try:
                        for p_idx, item in enumerate(group):
                            part_num = p_idx + 1
                            split_part_idx[item.temp_session_id] = part_num
                            split_group_inputs.append(
                                SplitSessionInputItem(
                                    client_session_key=item.temp_session_id,
                                    client_step_key=step_id_str,
                                    step_title=s_title[:255],
                                    step_expected_output=eff_exp_out[:500],
                                    step_micro_task_prompt=(s_micro[:300] if s_micro else None),
                                    session_index=part_num,
                                    total_sessions_in_step=total_parts,
                                    work_minutes=max(1, min(480, round(item.after.work_seconds / 60))),
                                )
                            )
                        split_inputs.extend(split_group_inputs)
                    except (ValidationError, ValueError):
                        for p_idx, item in enumerate(group):
                            part_num = p_idx + 1
                            split_part_idx.pop(item.temp_session_id, None)
                            enriched = get_ai_service().build_single_session_enrichment(
                                client_session_key=item.temp_session_id,
                                step_title=f"{s_title} (Phần {part_num}/{total_parts})",
                                step_expected_output=eff_exp_out,
                                micro_task_text=item.after.micro_task_text or s_micro,
                            )
                            item.after.title = enriched.title
                            item.after.session_goal = enriched.session_goal
                            item.after.expected_output = enriched.expected_output
                            if p_idx >= 1 or not (
                                item.after.micro_task_text and item.after.micro_task_text.strip()
                            ):
                                item.after.micro_task_text = enriched.micro_task_text
                else:
                    total_parts = len(group)
                    for p_idx, item in enumerate(group):
                        part_num = p_idx + 1
                        enriched = get_ai_service().build_single_session_enrichment(
                            client_session_key=item.temp_session_id,
                            step_title=f"{s_title} (Phần {part_num}/{total_parts})",
                            step_expected_output=eff_exp_out,
                            micro_task_text=item.after.micro_task_text or s_micro,
                        )
                        item.after.title = enriched.title
                        item.after.session_goal = enriched.session_goal
                        item.after.expected_output = enriched.expected_output
                        if p_idx >= 1 or not (
                            item.after.micro_task_text and item.after.micro_task_text.strip()
                        ):
                            item.after.micro_task_text = enriched.micro_task_text

            if split_inputs:
                if (
                    allow_ai_rollback
                    and not bool(db.info.get("defer_command_commit"))
                    and not did_ai_rollback
                ):
                    await db.rollback()
                    did_ai_rollback = True
                enrichment_items: list[Any] = []
                for start in range(0, len(split_inputs), 60):
                    chunk = split_inputs[start : start + 60]
                    try:
                        enrich_res = await get_ai_service().enrich_split_sessions(
                            split_sessions=chunk,
                            task_title=target_title,
                        )
                        enrichment_items.extend(enrich_res.sessions)
                    except asyncio.CancelledError:
                        raise
                    except Exception as exc:  # noqa: BLE001
                        logger.warning(
                            "UF6 expand_next_horizon enrich_split_sessions chunk failed (%s); falling back.",
                            type(exc).__name__,
                        )
                enriched_map = {e.client_session_key: e for e in enrichment_items}
                split_input_map = {si.client_session_key: si for si in split_inputs}
                for item in horizon_adds:
                    if item.temp_session_id not in split_part_idx:
                        continue
                    part_num = split_part_idx[item.temp_session_id]
                    enriched = enriched_map.get(item.temp_session_id)
                    if enriched is None:
                        si = split_input_map.get(item.temp_session_id)
                        if si is not None:
                            enriched = get_ai_service()._fallback_enrich_split_sessions([si]).sessions[0]
                        else:
                            enriched = get_ai_service().build_single_session_enrichment(
                                client_session_key=item.temp_session_id,
                                step_title=f"Bước hiện tại (Phần {part_num}/{part_num})",
                                step_expected_output="Hoàn thành phiên tập trung.",
                                micro_task_text=(
                                    item.after.micro_task_text
                                    or "Mở tài liệu và bắt đầu 2 phút."
                                ),
                            )
                    item.after.title = enriched.title
                    item.after.session_goal = enriched.session_goal
                    item.after.expected_output = enriched.expected_output
                    if part_num >= 2 or not (
                        item.after.micro_task_text and item.after.micro_task_text.strip()
                    ):
                        item.after.micro_task_text = enriched.micro_task_text

        if target_id_str not in affected_tasks:
            affected_tasks.append(target_id_str)

    if target_uuid is not None and str(target_uuid) not in affected_tasks and (
        moves or adds or cancels or steps_to_add or trigger_reason == "settings_change"
    ):
        affected_tasks.insert(0, str(target_uuid))
    if not affected_tasks and trigger_reason == "settings_change" and effective_allowed:
        affected_tasks.extend(effective_allowed)

    changes = ProposedChanges(
        sessions_to_move=moves,
        sessions_to_add=adds,
        sessions_to_cancel=cancels,
        steps_to_add=steps_to_add,
        next_horizon_from=horizon_from_dt,
        next_horizon_to=horizon_to_dt,
    )
    horizon_preview = (
        {
            "expanded_steps_count": expanded_steps_count,
            "added_sessions_count": len(adds),
            "unexpanded_scope": remaining_unexpanded_scope,
        }
        if trigger_reason == "expand_next_horizon"
        else None
    )
    if deficit_seconds > 0:
        feasibility = FeasibilityData(
            status="infeasible",
            confirmable=False,
            deficit_seconds=deficit_seconds,
            blocking_reasons=blocking_reasons,
            next_horizon_preview=horizon_preview,
        )
        explanation = (
            "Không đủ khung giờ rảnh khả dụng trước hạn chót để xếp lại toàn bộ các phiên. "
            "Mình giữ nguyên lịch cũ để bạn nới hạn chót hoặc mở thêm giờ rảnh."
        )
    else:
        feasibility = FeasibilityData(
            status="feasible",
            confirmable=True,
            deficit_seconds=0,
            blocking_reasons=[],
            next_horizon_preview=horizon_preview,
        )
        if trigger_reason == "settings_change" and not _has_schedule_diff(changes):
            explanation = (
                "Các phiên đã xếp hiện tại đều phù hợp với cài đặt mới nên không cần thay đổi giờ. "
                "Bạn có thể áp dụng để lưu cấu hình mới cho các phiên tiếp theo."
            )
        else:
            explanation = (
                "Mình đã sắp xếp lại các phiên vào khung giờ rảnh tiếp theo, đảm bảo khoảng nghỉ 15 phút giữa các phiên và giữ nguyên các công việc khác."
            )
    return target_uuid, affected_tasks, changes, feasibility, explanation


def _validate_create_source_revisions(
    payload: CreateProposalRequest,
    *,
    current_sched_rev: int,
    db_revs: SourceRevisions,
    present: dict[str, bool],
) -> None:
    """Kiểm tra expected_base_schedule_revision và expected_source_revisions với DB thực tế."""
    if present["schedule"] and (
        payload.expected_base_schedule_revision != current_sched_rev
        or payload.expected_source_revisions.schedule != current_sched_rev
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản lịch chính thức đã thay đổi.",
            current_revisions=db_revs.model_dump(),
            next_action="reload_and_review",
        )
    if present["task"] and payload.expected_source_revisions.task != db_revs.task:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản công việc đã thay đổi.",
            current_revisions=db_revs.model_dump(),
            next_action="reload_and_review",
        )
    if present["availability"] and (
        payload.expected_source_revisions.availability != db_revs.availability
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản khung giờ rảnh đã thay đổi.",
            current_revisions=db_revs.model_dump(),
            next_action="reload_and_review",
        )
    if present["settings"] and (
        payload.expected_source_revisions.settings != db_revs.settings
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản cài đặt người dùng đã thay đổi.",
            current_revisions=db_revs.model_dump(),
            next_action="reload_and_review",
        )
    if present["calendar"] and (
        payload.expected_source_revisions.calendar != db_revs.calendar
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản ngữ cảnh lịch đã thay đổi.",
            current_revisions=db_revs.model_dump(),
            next_action="reload_and_review",
        )

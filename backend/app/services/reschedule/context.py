"""Ngữ cảnh lịch sắp tới (`get_upcoming_schedule_context`) và giới hạn nới phiên."""

from __future__ import annotations

import logging
from datetime import UTC, datetime, timedelta
from uuid import UUID

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.execution import SessionRun
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.schemas.reschedule import (
    CoverageWindow,
    CurrentStepBrief,
    LimitAssumptions,
    TimelineGoogleBusyItem,
    TimelineItem,
    TimelineSessionItem,
    UpcomingScheduleContextData,
)
from app.services import draft_service, run_service
from app.services.planning.availability import compute_effective_free_intervals
from app.services.reschedule._facade import current_utc_now
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _ensure_aware,
    _extract_task_time_bounds,
    _load_google_busy_items,
    _resolve_task_availability,
    _scheduled_parent_active_clause,
    _uuid_or_404,
    _validation_error,
)
from app.services.reschedule.constants import (
    IMMEDIATE_CONTINUATION_GAP_SECONDS,
    STANDARD_INTER_SESSION_GAP_SECONDS,
)

logger = logging.getLogger(__name__)

def _compute_max_extension_without_borrow(
    continuation_start: datetime,
    upcoming_sessions: list[TimelineSessionItem],
    busy_items: list[TimelineGoogleBusyItem],
    *,
    deadline_at: datetime | None = None,
    availability_end: datetime | None = None,
) -> tuple[int, list[int]]:
    """Tính số giây tối đa có thể làm thêm mà không cần mượn giờ nghỉ (gap = 900s)."""
    locked_points: list[datetime] = [b.start for b in busy_items if b.end > continuation_start]
    for s in upcoming_sessions:
        if not s.is_movable and s.scheduled_end > continuation_start:
            locked_points.append(s.scheduled_start)

    earliest_locked = min(locked_points) if locked_points else None
    movable_sessions = [
        s for s in upcoming_sessions if s.is_movable and s.scheduled_end > continuation_start
    ]

    if not movable_sessions and earliest_locked is None:
        max_ext = 3600
    elif not movable_sessions and earliest_locked is not None:
        avail_secs = int((earliest_locked - continuation_start).total_seconds())
        max_ext = max(0, min(3600, avail_secs - STANDARD_INTER_SESSION_GAP_SECONDS))
    else:
        # Tính latest_start của phiên movable đầu tiên trước rào chắn cố định gần nhất
        first_sess = movable_sessions[0]
        if earliest_locked is not None and earliest_locked <= first_sess.scheduled_start:
            avail_secs = int((earliest_locked - continuation_start).total_seconds())
            max_ext = max(0, min(3600, avail_secs - STANDARD_INTER_SESSION_GAP_SECONDS))
        elif earliest_locked is not None and earliest_locked > first_sess.scheduled_start:
            # Các phiên movable nằm trước earliest_locked
            squeezed = [
                s for s in movable_sessions if s.scheduled_start < earliest_locked
            ]
            total_squeezed_dur = sum(s.duration_seconds for s in squeezed)
            required_gaps = max(0, len(squeezed) - 1) * STANDARD_INTER_SESSION_GAP_SECONDS
            first_latest_start = min(
                first_sess.scheduled_start + timedelta(seconds=3600),
                earliest_locked - timedelta(seconds=total_squeezed_dur + required_gaps),
            )
            avail_before_first = int((first_latest_start - continuation_start).total_seconds())
            max_ext = max(0, min(3600, avail_before_first - STANDARD_INTER_SESSION_GAP_SECONDS))
        else:
            # Nếu không bị chặn bởi sự kiện cố định gần đó, cho phép dịch tối đa 60 phút
            first_latest_start = first_sess.scheduled_start + timedelta(seconds=3600)
            avail_before_first = int((first_latest_start - continuation_start).total_seconds())
            max_ext = max(0, min(3600, avail_before_first - STANDARD_INTER_SESSION_GAP_SECONDS))

    hard_caps: list[int] = []
    if earliest_locked is not None:
        hard_caps.append(
            max(0, int((earliest_locked - continuation_start).total_seconds()) - STANDARD_INTER_SESSION_GAP_SECONDS)
        )
    if deadline_at is not None:
        dl_aware = _ensure_aware(deadline_at)
        total_movable_dur = sum(s.duration_seconds for s in movable_sessions)
        total_movable_gaps = len(movable_sessions) * STANDARD_INTER_SESSION_GAP_SECONDS
        avail_for_cont = int((dl_aware - continuation_start).total_seconds()) - total_movable_dur - total_movable_gaps
        hard_caps.append(max(0, avail_for_cont))
    if availability_end is not None:
        hard_caps.append(
            max(0, int((_ensure_aware(availability_end) - continuation_start).total_seconds()))
        )
    if hard_caps:
        max_ext = min(max_ext, min(hard_caps))

    candidates = [x for x in (300, 600, 900, 1200, 1500) if x <= max_ext]
    if max_ext >= 60 and max_ext not in candidates:
        if len(candidates) < 2:
            candidates.append(max_ext)
            candidates.sort()
        else:
            candidates = [candidates[0], max_ext]
    return max_ext, candidates


async def get_upcoming_schedule_context(
    db: AsyncSession,
    *,
    user_id: str,
    run_id: str,
    from_time: datetime | None = None,
    to_time: datetime | None = None,
    cursor: str | None = None,
    limit: int = 50,
    now: datetime | None = None,
) -> UpcomingScheduleContextData:
    """Dòng 64 trên API Sheet: GET /api/v1/runs/{run_id}/upcoming-schedule-context."""
    calc_now = current_utc_now(now)
    owner = draft_service.resolve_user_uuid(user_id)
    run_uuid = _uuid_or_404(run_id, "Không tìm thấy lượt chạy phiên tập trung.")

    await run_service.reconcile_expired_checkins(db, user_id, now=calc_now, commit_if_read=True)

    run = await db.scalar(
        select(SessionRun).where(SessionRun.id == run_uuid, SessionRun.user_id == owner)
    )
    if run is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy lượt chạy phiên tập trung.",
            next_action="reload",
        )

    if from_time is not None and from_time.utcoffset() is None:
        raise _validation_error("Tham số from phải có múi giờ (ISO-8601).", "from")
    if to_time is not None and to_time.utcoffset() is None:
        raise _validation_error("Tham số to phải có múi giờ (ISO-8601).", "to")

    base_ref = _ensure_aware(run.ended_at or run.started_at or calc_now)
    window_from = _ensure_aware(from_time) if from_time is not None else base_ref
    window_to = _ensure_aware(to_time) if to_time is not None else (window_from + timedelta(hours=8))

    if window_from >= window_to:
        raise _validation_error("Khoảng thời gian truy vấn không hợp lệ (from phải nhỏ hơn to).", "to")

    offset = 0
    if cursor is not None:
        try:
            offset = int(cursor)
            if offset < 0:
                raise ValueError
        except ValueError as exc:
            raise _validation_error("Giá trị cursor không hợp lệ.", "cursor") from exc

    session_row = await db.scalar(
        select(SessionRow).where(SessionRow.id == run.session_id, SessionRow.user_id == owner)
    )
    step_row = (
        await db.scalar(
            select(StepRow).where(StepRow.id == session_row.step_id, StepRow.user_id == owner)
        )
        if session_row is not None
        else None
    )
    task_row = (
        await db.scalar(
            select(TaskRow).where(TaskRow.id == step_row.task_id, TaskRow.user_id == owner)
        )
        if step_row is not None
        else None
    )

    if session_row is None or step_row is None or task_row is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy thông tin công việc hoặc bước của lượt chạy này.",
            next_action="reload",
        )

    revisions, _ = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=str(task_row.id),
    )

    avail_row = await db.scalar(
        select(AvailabilityRow)
        .where(AvailabilityRow.user_id == owner)
        .order_by(AvailabilityRow.revision.desc())
        .limit(1)
    )
    tz_name = avail_row.timezone if avail_row is not None and avail_row.timezone else "Asia/Ho_Chi_Minh"

    # Lấy các phiên sắp tới trong khoảng [window_from, window_to)
    upcoming_rows = (
        await db.scalars(
            select(SessionRow)
            .join(StepRow, StepRow.id == SessionRow.step_id)
            .join(TaskRow, TaskRow.id == StepRow.task_id)
            .where(
                SessionRow.user_id == owner,
                SessionRow.id != run.session_id,
                SessionRow.status.in_(("scheduled", "in_progress")),
                SessionRow.scheduled_end > window_from,
                SessionRow.scheduled_start < window_to,
                _scheduled_parent_active_clause(),
            )
            .order_by(SessionRow.scheduled_start.asc())
        )
    ).all()

    step_ids = list({r.step_id for r in upcoming_rows})
    steps_map: dict[UUID, StepRow] = {}
    tasks_map: dict[UUID, TaskRow] = {task_row.id: task_row}
    if step_ids:
        s_rows = (
            await db.scalars(
                select(StepRow).where(StepRow.user_id == owner, StepRow.id.in_(step_ids))
            )
        ).all()
        steps_map = {s.id: s for s in s_rows}
        t_ids = list({s.task_id for s in s_rows if s.task_id not in tasks_map})
        if t_ids:
            t_rows = (
                await db.scalars(
                    select(TaskRow).where(TaskRow.user_id == owner, TaskRow.id.in_(t_ids))
                )
            ).all()
            for t in t_rows:
                tasks_map[t.id] = t

    session_items: list[TimelineSessionItem] = []
    for r in upcoming_rows:
        st = steps_map.get(r.step_id)
        tk = tasks_map.get(st.task_id) if st is not None else None
        session_items.append(
            TimelineSessionItem(
                kind="session",
                session_id=str(r.id),
                task_id=str(tk.id) if tk is not None else str(task_row.id),
                task_title=tk.title if tk is not None else task_row.title,
                step_id=str(r.step_id),
                step_title=st.title if st is not None else step_row.title,
                scheduled_start=_ensure_aware(r.scheduled_start),
                scheduled_end=_ensure_aware(r.scheduled_end),
                duration_seconds=r.duration_seconds,
                status=r.status,
                is_movable=(r.status == "scheduled" and tk is not None and tk.id == task_row.id),
            )
        )

    busy_items, cal_status, cal_fetched_at = await _load_google_busy_items(
        db, owner, window_from, window_to
    )

    combined: list[TimelineItem] = [*session_items, *busy_items]
    combined.sort(
        key=lambda item: item.scheduled_start
        if isinstance(item, TimelineSessionItem)
        else item.start
    )

    paged_timeline = combined[offset : offset + limit]
    next_cursor = str(offset + limit) if (offset + limit) < len(combined) else None

    cont_base = _ensure_aware(run.ended_at or calc_now)
    continuation_start = cont_base + timedelta(seconds=IMMEDIATE_CONTINUATION_GAP_SECONDS)
    _, task_deadline = _extract_task_time_bounds(task_row)
    avail_schema = _resolve_task_availability(task_row, avail_row)
    availability_end: datetime | None = None
    if avail_schema is not None:
        free_ivs = compute_effective_free_intervals(
            avail_schema,
            window_start=continuation_start,
            window_end=continuation_start + timedelta(hours=24),
            task_id=str(task_row.id),
        )
        matching_iv = next(
            (
                iv
                for iv in free_ivs
                if iv.start_at.astimezone(UTC) <= continuation_start < iv.end_at.astimezone(UTC)
            ),
            None,
        )
        availability_end = (
            matching_iv.end_at.astimezone(UTC) if matching_iv is not None else continuation_start
        )
    # Độc lập hoàn toàn với cửa sổ phân trang UI: truy vấn toàn khung [continuation_start, continuation_start + 24h)
    calc_window_from = continuation_start
    calc_window_to = continuation_start + timedelta(hours=24)
    if window_from <= calc_window_from and window_to >= calc_window_to:
        calc_session_items = session_items
        calc_busy_items = busy_items
    else:
        calc_rows = (
            await db.scalars(
                select(SessionRow)
                .join(StepRow, StepRow.id == SessionRow.step_id)
                .join(TaskRow, TaskRow.id == StepRow.task_id)
                .where(
                    SessionRow.user_id == owner,
                    SessionRow.id != run.session_id,
                    SessionRow.status.in_(("scheduled", "in_progress")),
                    SessionRow.scheduled_end > calc_window_from,
                    SessionRow.scheduled_start < calc_window_to,
                    _scheduled_parent_active_clause(),
                )
                .order_by(SessionRow.scheduled_start.asc())
            )
        ).all()
        calc_step_ids = list({r.step_id for r in calc_rows})
        calc_steps_map: dict[UUID, StepRow] = dict(steps_map)
        missing_step_ids = [sid for sid in calc_step_ids if sid not in calc_steps_map]
        if missing_step_ids:
            s_rows = (
                await db.scalars(
                    select(StepRow).where(StepRow.user_id == owner, StepRow.id.in_(missing_step_ids))
                )
            ).all()
            for s in s_rows:
                calc_steps_map[s.id] = s
        calc_t_ids = list({s.task_id for s in calc_steps_map.values() if s.task_id not in tasks_map})
        calc_tasks_map: dict[UUID, TaskRow] = dict(tasks_map)
        if calc_t_ids:
            t_rows = (
                await db.scalars(
                    select(TaskRow).where(TaskRow.user_id == owner, TaskRow.id.in_(calc_t_ids))
                )
            ).all()
            for t in t_rows:
                calc_tasks_map[t.id] = t

        calc_session_items = []
        for r in calc_rows:
            st = calc_steps_map.get(r.step_id)
            tk = calc_tasks_map.get(st.task_id) if st is not None else None
            calc_session_items.append(
                TimelineSessionItem(
                    kind="session",
                    session_id=str(r.id),
                    task_id=str(tk.id) if tk is not None else str(task_row.id),
                    task_title=tk.title if tk is not None else task_row.title,
                    step_id=str(r.step_id),
                    step_title=st.title if st is not None else step_row.title,
                    scheduled_start=_ensure_aware(r.scheduled_start),
                    scheduled_end=_ensure_aware(r.scheduled_end),
                    duration_seconds=r.duration_seconds,
                    status=r.status,
                    is_movable=(r.status == "scheduled" and tk is not None and tk.id == task_row.id),
                )
            )
        calc_busy_items, _, _ = await _load_google_busy_items(
            db, owner, calc_window_from, calc_window_to
        )

    max_ext, rec_ext = _compute_max_extension_without_borrow(
        continuation_start,
        calc_session_items,
        calc_busy_items,
        deadline_at=task_deadline,
        availability_end=availability_end,
    )

    rem_secs = (
        step_row.remaining_base_seconds
        if step_row.remaining_base_seconds is not None
        else step_row.estimated_base_seconds
    )

    return UpcomingScheduleContextData(
        run_id=str(run.id),
        task_id=str(task_row.id),
        task_title=task_row.title,
        current_step=CurrentStepBrief(
            step_id=str(step_row.id),
            order_index=step_row.order_index,
            title=step_row.title,
            remaining_seconds=max(0, rem_secs),
            status=step_row.status,
        ),
        calculated_at=calc_now,
        source_run_revision=run.revision,
        source_revisions=revisions,
        calendar_status=cal_status,
        calendar_fetched_at=cal_fetched_at,
        coverage=CoverageWindow(
            **{
                "from": window_from,
                "to": window_to,
                "timezone": tz_name,
                "complete": next_cursor is None,
            }
        ),
        next_cursor=next_cursor,
        max_extension_seconds_without_borrow=max_ext,
        recommended_extension_seconds=rec_ext,
        limit_assumptions=LimitAssumptions(
            immediate_continuation=True,
            continuation_start=continuation_start,
            inter_session_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
            borrow_break_seconds=0,
        ),
        timeline=paged_timeline,
    )

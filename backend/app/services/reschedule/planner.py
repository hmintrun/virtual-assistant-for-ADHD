"""Lập phương án tái lập lịch chuẩn (`_build_normal_proposal_plan`) và kiểm tra nguồn."""

from __future__ import annotations

import asyncio
import logging
import math
from datetime import UTC, date, datetime, timedelta
from decimal import Decimal
from typing import Any
from uuid import UUID, uuid4

from pydantic import ValidationError
from sqlalchemy import func, select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import CalendarConnection, PlanningContext
from app.models.execution import CheckIn, SessionRun
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.availability import DraftAvailability
from app.schemas.calendar import CalendarSource, ManualBusyInterval
from app.schemas.common import (
    BlockingReason,
    SessionSegment,
    TimeConstraint,
)
from app.schemas.planning import CandidateStep
from app.schemas.reschedule import (
    CreateProposalRequest,
    ManualRescheduleEdits,
    ProposalBlockingDetail,
    ProposalTimeRange,
    ProposedChanges,
    ProposedSessionAddAfter,
    ProposedSessionAddItem,
    ProposedSessionCancelItem,
    ProposedSessionMoveItem,
    ProposedStepItem,
    ProposedStepSkipItem,
)
from app.schemas.settings import UserPreference
from app.schemas.task import Session as TaskSessionSchema
from app.schemas.task import SplitSessionInputItem
from app.services.planning.availability import (
    compute_effective_free_intervals,
    compute_raw_free_intervals,
)
from app.services.planning.calendar_ingestion import ingest_calendar_sources
from app.services.planning.durations import (
    build_session_segments,
    calculate_buffered_work,
    round_up_to_minute_dt,
    round_up_to_minute_seconds,
)
from app.services.planning.scheduling import (
    ExtraSchedulingConstraints,
    _split_intervals_by_local_day,
    compute_time_budget_breakdown,
    find_earliest_feasible_end_at,
)
from app.services.planning.work_progress import (
    buffered_historical_work,
    latest_closed_run_id,
    manual_budget_reset_times,
    unscheduled_step_work,
)
from app.services.reschedule._facade import get_ai_service
from app.services.reschedule.availability import (
    _ensure_aware,
    _expired_for_settings,
    _extract_task_extra_constraints,
    _extract_task_time_bounds,
    _find_free_slot_with_constraints,
    _get_local_timezone,
    _is_scheduled_session_parent_active,
    _load_external_and_manual_busy_items,
    _load_google_busy_items,
    _moved_segments,
    _moved_work_seconds,
    _plan_step_sessions_with_constraints,
    _resolve_task_availability,
    _subtract_blocked_from_free,
    _uuid_or_404,
    _validation_error,
)
from app.services.reschedule.budget import (
    BlockedWork,
    available_seconds,
    count_suggestion_days,
    shortage_seconds,
)
from app.services.reschedule.constants import (
    _TERMINAL_OR_ARCHIVED_STATUSES,
    STANDARD_INTER_SESSION_GAP_SECONDS,
    FeasibilityData,
    SourceRevisions,
)
from app.services.reschedule.empathy import _has_schedule_diff
from app.services.reschedule.staleness import (
    _approved_postpone_source_run_ids,
    _interrupted_work_seconds,
)
from app.utils.temporal_parser import InvalidCalendarDate, extract_temporal_anchors

logger = logging.getLogger(__name__)

_PERIOD_DEFAULT_HHMM: dict[str, tuple[int, int]] = {
    "sáng": (8, 0),
    "trưa": (12, 0),
    "chiều": (13, 30),
    "tối": (19, 0),
    "đêm": (21, 0),
    "khuya": (22, 0),
}


def _extract_time_constraint_bounds(
    tc: TimeConstraint | None,
) -> tuple[datetime | None, datetime | None]:
    if tc is None:
        return None, None
    start_at = _ensure_aware(tc.start_at).astimezone(UTC) if tc.start_at is not None else None
    raw_end = tc.deadline_at if tc.kind == "deadline" else tc.finish_by_at
    end_at = _ensure_aware(raw_end).astimezone(UTC) if raw_end is not None else None
    return start_at, end_at


def _extract_request_cursor_from_text(
    request_text: str | None,
    calc_now: datetime,
    local_tz: Any,
    *,
    strict_dates: bool = False,
) -> tuple[datetime | None, bool]:
    """Dùng temporal_parser (Mini-Duckling) trích mốc thời gian đích từ request_text UF6."""
    if not request_text or not request_text.strip():
        return None, False
    tz_name = getattr(local_tz, "key", None) or "Asia/Ho_Chi_Minh"
    try:
        anchors = extract_temporal_anchors(
            request_text, reference_now=calc_now, timezone=tz_name, strict_dates=strict_dates
        )
    except InvalidCalendarDate as exc:
        raise _validation_error(str(exc), "request_text") from exc
    today_local = calc_now.astimezone(local_tz).date()
    for anchor in anchors:
        if anchor.weekday_date_conflict:
            if strict_dates:
                raise _validation_error("Thứ và ngày không khớp. Bạn hãy chọn lại ngày.", "request_text")
            continue
        target_date: date | None = None
        if anchor.resolved_date:
            try:
                target_date = date.fromisoformat(anchor.resolved_date)
            except ValueError:
                target_date = None
        if target_date is None:
            if (anchor.has_explicit_clock_time and anchor.start_local) or anchor.period is not None:
                target_date = today_local
            else:
                continue

        if strict_dates and target_date < today_local:
            raise _validation_error("Ngày đã qua. Bạn hãy chọn lại ngày dời phiên.", "request_text")

        if strict_dates and target_date == date.max:
            raise _validation_error("Ngày vượt phạm vi lập lịch. Bạn hãy chọn lại ngày.", "request_text")

        hh, mm = 9, 0
        if anchor.has_explicit_clock_time and anchor.start_local:
            parts = anchor.start_local.split(":")
            try:
                hh = int(parts[0])
                mm = int(parts[1]) if len(parts) > 1 else 0
                if hh == 24 and mm == 0:
                    hh, mm = 23, 59
            except (ValueError, IndexError):
                hh, mm = 9, 0
        elif anchor.period and anchor.period in _PERIOD_DEFAULT_HHMM:
            hh, mm = _PERIOD_DEFAULT_HHMM[anchor.period]
        elif strict_dates and anchor.resolved_date:
            # Không áp đặt 09:00 nếu người dùng chỉ chọn ngày.
            hh, mm = 0, 0
        elif target_date > today_local:
            hh, mm = 9, 0
        else:
            continue

        local_dt = datetime(
            target_date.year,
            target_date.month,
            target_date.day,
            hh,
            mm,
            0,
            tzinfo=local_tz,
        )
        # Nếu user chỉ nói giờ (vd: "dời sang 8h sáng") mà giờ đó hôm nay đã qua -> hiểu là ngày mai
        if not anchor.resolved_date and local_dt <= calc_now.astimezone(local_tz):
            next_day = target_date + timedelta(days=1)
            local_dt = datetime(
                next_day.year,
                next_day.month,
                next_day.day,
                hh,
                mm,
                0,
                tzinfo=local_tz,
            )
        return local_dt.astimezone(UTC), bool(anchor.has_explicit_clock_time)
    return None, False


async def _extend_planning_context_if_needed(
    db: AsyncSession,
    owner: UUID,
    *,
    calc_now: datetime,
    horizon_end: datetime,
    allow_network: bool,
    force_check: bool = False,
) -> None:
    """Mở rộng PlanningContext.query_end và event_snapshots ở Pha A khi horizon vượt >21d/query_end (BUG-06).

    Giữ nguyên revision của PlanningContext (hoặc khớp conn.revision nếu tạo mới) để không gây
    REVISION_CONFLICT giả giữa Phase A và Phase B của create_proposal / rebuild_proposal.
    """
    if not allow_network:
        return
    valid_ctx = await db.scalar(
        select(PlanningContext)
        .where(
            PlanningContext.user_id == owner,
            PlanningContext.sync_state.in_(("valid", "ok", "synced")),
        )
        .order_by(PlanningContext.created_at.desc(), PlanningContext.id.desc())
        .limit(1)
    )
    needs_extension = (
        horizon_end > calc_now + timedelta(days=21)
        and (valid_ctx is None or _ensure_aware(valid_ctx.query_end) < horizon_end)
    ) or (
        force_check
        and (valid_ctx is None or _ensure_aware(valid_ctx.query_end) < horizon_end)
    )
    if not needs_extension:
        return

    connected_conns = list(
        (
            await db.scalars(
                select(CalendarConnection).where(
                    CalendarConnection.user_id == owner,
                    CalendarConnection.connection_state == "connected",
                )
            )
        ).all()
    )
    selected_sources: list[CalendarSource] = []
    for conn in connected_conns:
        for cal_id in conn.read_calendar_ids or []:
            if isinstance(cal_id, str) and cal_id.strip():
                selected_sources.append(
                    CalendarSource(
                        connection_id=str(conn.id),
                        google_calendar_id=cal_id.strip(),
                    )
                )
    if not selected_sources:
        return

    existing_ctx_id = valid_ctx.id if valid_ctx is not None else None
    existing_query_start = _ensure_aware(valid_ctx.query_start) if valid_ctx is not None else calc_now
    existing_query_end = _ensure_aware(valid_ctx.query_end) if valid_ctx is not None else calc_now
    # Khớp chính xác cách tính calendar revision của _compute_db_source_revisions để không gây false 409 ở Pha B
    latest_any_ctx_rev = await db.scalar(
        select(PlanningContext.revision)
        .where(PlanningContext.user_id == owner)
        .order_by(PlanningContext.created_at.desc())
        .limit(1)
    )
    latest_any_conn_rev = await db.scalar(
        select(CalendarConnection.revision)
        .where(CalendarConnection.user_id == owner)
        .order_by(CalendarConnection.created_at.desc())
        .limit(1)
    )
    fallback_conn_rev = int(
        latest_any_ctx_rev
        if latest_any_ctx_rev is not None
        else (
            latest_any_conn_rev
            if latest_any_conn_rev is not None
            else connected_conns[0].revision
        )
    )
    fetch_start = min(calc_now, existing_query_start)

    # Giải phóng transaction đọc trước khi gọi Google HTTP (không giữ lock DB khi chờ mạng)
    await db.rollback()
    prev_defer_flag = db.info.get("defer_command_commit")
    try:
        # Chặn ingest_calendar_sources tự commit mark_connection_needs_reconnect làm nhảy
        # CalendarConnection.revision giữa Pha A và Pha B của create/rebuild_proposal.
        db.info["defer_command_commit"] = True
        try:
            ingestion = await ingest_calendar_sources(
                db=db,
                user_id=str(owner),
                selected_sources=selected_sources,
                excluded_sources=[],
                query_start=fetch_start,
                query_end=horizon_end,
                manual_busy_intervals=[],
            )
        finally:
            if prev_defer_flag is None:
                db.info.pop("defer_command_commit", None)
            else:
                db.info["defer_command_commit"] = prev_defer_flag
        await db.rollback()
        if ingestion.coverage_state == "degraded":
            return
        new_snapshots = [item.model_dump(mode="json") for item in ingestion.event_snapshots]
        new_busy = [item.model_dump(mode="json") for item in ingestion.busy_intervals]
        if existing_ctx_id is not None:
            ctx_row = await db.scalar(
                select(PlanningContext)
                .where(PlanningContext.id == existing_ctx_id, PlanningContext.user_id == owner)
                .execution_options(populate_existing=True)
            )
            if ctx_row is not None:
                merged_snaps = list(ctx_row.event_snapshots or [])
                seen_snap_keys = {
                    (
                        str(s.get("google_event_id") or s.get("event_id") or s.get("id") or ""),
                        str(s.get("start_at") or s.get("start") or ""),
                        str(s.get("end_at") or s.get("end") or ""),
                    )
                    for s in merged_snaps
                    if isinstance(s, dict)
                }
                for snap in new_snapshots:
                    s_key = (
                        str(snap.get("google_event_id") or snap.get("event_id") or snap.get("id") or ""),
                        str(snap.get("start_at") or snap.get("start") or ""),
                        str(snap.get("end_at") or snap.get("end") or ""),
                    )
                    if s_key not in seen_snap_keys:
                        seen_snap_keys.add(s_key)
                        merged_snaps.append(snap)
                merged_busy = list(ctx_row.busy_intervals or [])
                seen_busy_keys = {
                    (
                        str(b.get("start_at") or b.get("start") or ""),
                        str(b.get("end_at") or b.get("end") or ""),
                        str((b.get("source") or {}).get("google_event_id") or "")
                        if isinstance(b.get("source"), dict)
                        else "",
                    )
                    for b in merged_busy
                    if isinstance(b, dict)
                }
                for b_item in new_busy:
                    b_end = b_item.get("end_at") or b_item.get("end")
                    if isinstance(b_end, str):
                        try:
                            if datetime.fromisoformat(b_end.replace("Z", "+00:00")) > existing_query_end:
                                b_key = (
                                    str(b_item.get("start_at") or b_item.get("start") or ""),
                                    b_end,
                                    str((b_item.get("source") or {}).get("google_event_id") or "")
                                    if isinstance(b_item.get("source"), dict)
                                    else "",
                                )
                                if b_key not in seen_busy_keys:
                                    seen_busy_keys.add(b_key)
                                    merged_busy.append(b_item)
                        except ValueError:
                            pass
                new_query_end = max(_ensure_aware(ctx_row.query_end), horizon_end)
                # Dùng Core SQL update để mở rộng cửa sổ query_end mà KHÔNG làm tăng version_id_col (revision)
                # tránh gây false 409 SOURCE_CHANGED ngay ở Pha B cùng request.
                await db.execute(
                    update(PlanningContext)
                    .where(
                        PlanningContext.id == existing_ctx_id,
                        PlanningContext.user_id == owner,
                    )
                    .values(
                        event_snapshots=merged_snaps,
                        busy_intervals=merged_busy,
                        query_end=new_query_end,
                        fetched_at=calc_now,
                    )
                )
                await db.commit()
        else:
            avail_row = await db.scalar(
                select(AvailabilityRow)
                .where(AvailabilityRow.user_id == owner)
                .order_by(AvailabilityRow.revision.desc())
                .limit(1)
            )
            if avail_row is not None:
                new_ctx_id = uuid4()
                db.add(
                    PlanningContext(
                        id=new_ctx_id,
                        user_id=owner,
                        availability_id=avail_row.id,
                        availability_revision=avail_row.revision,
                        source_draft_id=None,
                        source_summary_revision=None,
                        availability_snapshot=None,
                        query_start=fetch_start,
                        query_end=horizon_end,
                        fetched_at=calc_now,
                        sync_state="valid",
                        coverage_state=ingestion.coverage_state,
                        selected_calendar_ids=[s.google_calendar_id for s in selected_sources],
                        selected_calendar_sources=[
                            s.model_dump(mode="json") for s in selected_sources
                        ],
                        busy_intervals=new_busy,
                        calendar_errors=[
                            e.model_dump(mode="json") for e in ingestion.calendar_errors
                        ],
                        event_snapshots=new_snapshots,
                        manual_busy_intervals=[],
                        excluded_sources=[],
                        expires_at=None,
                    )
                )
                await db.flush()
                # RecordMixin.version_id_col ép revision=1 khi ORM INSERT; dùng Core SQL update để khớp đúng fallback_conn_rev.
                if fallback_conn_rev != 1:
                    await db.execute(
                        update(PlanningContext)
                        .where(PlanningContext.id == new_ctx_id, PlanningContext.user_id == owner)
                        .values(revision=fallback_conn_rev)
                    )
                await db.commit()
    except Exception as exc:  # noqa: BLE001
        logger.warning(
            "UF6 Phase A mở rộng PlanningContext >21d thất bại (%s); tiếp tục với ngữ cảnh hiện có.",
            type(exc).__name__,
        )
        if db.in_transaction():
            await db.rollback()

async def _get_unscheduled_pending_steps_with_work(
    db: AsyncSession,
    owner: UUID,
    task_id: UUID,
    *,
    default_buffer: float = 1.2,
) -> list[tuple[StepRow, int]]:
    """Lấy các Step pending còn khối lượng chưa xếp kèm số giây làm việc (đã buffer) còn thiếu."""
    steps = list(
        (
            await db.scalars(
                select(StepRow)
                .where(
                    StepRow.user_id == owner,
                    StepRow.task_id == task_id,
                    StepRow.status.in_(("pending", "in_progress")),
                    StepRow.remaining_base_seconds > 0,
                )
                .order_by(StepRow.order_index.asc())
                .execution_options(populate_existing=True)
            )
        ).all()
    )
    if not steps:
        return []
    eff_default_buf = default_buffer if default_buffer > 0 else 1.2
    buffers = {
        st.id: float(st.buffer_multiplier) if st.buffer_multiplier > 0 else eff_default_buf
        for st in steps
    }
    reset_times = await manual_budget_reset_times(
        db, owner, {st.id for st in steps if st.remaining_base_seconds < st.estimated_base_seconds},
    )
    scheduled_rows = await db.execute(
        select(
            SessionRow.step_id,
            SessionRow.status,
            SessionRow.work_seconds,
            SessionRun.settings_snapshot,
            SessionRun.ended_at,
            SessionRow.scheduled_end,
        )
        .outerjoin(SessionRun, SessionRun.id == latest_closed_run_id(owner))
        .where(
            SessionRow.user_id == owner,
            SessionRow.step_id.in_(buffers),
            SessionRow.status.notin_(("cancelled", "skipped")),
        )
    )
    scheduled_by_step: dict[UUID, int] = {}
    historical_by_step: dict[UUID, Decimal] = {}
    for sid, status, work, snapshot, ended_at, scheduled_end in scheduled_rows:
        if status in ("scheduled", "in_progress"):
            scheduled_by_step[sid] = scheduled_by_step.get(sid, 0) + work
        elif sid not in reset_times or (ended_at or scheduled_end) > reset_times[sid]:
            historical_by_step[sid] = historical_by_step.get(sid, Decimal(0)) + buffered_historical_work(
                work, snapshot, buffers[sid]
            )
    result: list[tuple[StepRow, int]] = []
    for st in steps:
        unscheduled_work = unscheduled_step_work(
            st.estimated_base_seconds, st.remaining_base_seconds, buffers[st.id],
            scheduled_by_step.get(st.id, 0), historical_by_step.get(st.id, Decimal(0)),
            manual_budget_reset=st.id in reset_times,
            pace_multiplier=st.pace_multiplier,
        )
        if unscheduled_work > 0:
            result.append((st, unscheduled_work))
    return result


async def _get_unscheduled_pending_steps(
    db: AsyncSession,
    owner: UUID,
    task_id: UUID,
    *,
    default_buffer: float = 1.2,
) -> list[StepRow]:
    """Lấy các Step của task vẫn đang pending và còn khối lượng chưa được lên lịch."""
    return [
        st
        for st, _ in await _get_unscheduled_pending_steps_with_work(
            db, owner, task_id, default_buffer=default_buffer
        )
    ]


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
    manual_edits: ManualRescheduleEdits | None = None,
    allow_ai_rollback: bool = True,
) -> tuple[UUID | None, list[str], ProposedChanges, FeasibilityData, str]:
    """Tính toán phương án tái lập lịch thường, chỉnh sửa thủ công có cấu trúc & tái phân đoạn UF7 (giữ cứng gap = 900s)."""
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

    if (
        manual_edits is not None
        and target_row is None
        and (manual_edits.new_time_constraint is not None or manual_edits.availability_override is not None)
    ):
        if allowed_task_ids and len(allowed_task_ids) == 1:
            target_uuid = _uuid_or_404(allowed_task_ids[0], "Không tìm thấy công việc mục tiêu.")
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
        else:
            raise _validation_error(
                "Cần chỉ định target_task_id khi thay đổi thời hạn hoặc giờ rảnh của công việc.",
                "target_task_id",
            )

    if (
        manual_edits is not None
        and target_row is not None
        and (manual_edits.new_time_constraint is not None or manual_edits.availability_override is not None)
        and target_row.status in _TERMINAL_OR_ARCHIVED_STATUSES
    ):
        raise _validation_error(
            "Công việc mục tiêu đã hoàn thành hoặc đã đóng nên không thể thay đổi thời hạn hoặc giờ rảnh.",
            "target_task_id",
        )

    effective_override_availability: dict[str, Any] | None = override_availability
    if manual_edits is not None and manual_edits.availability_override is not None:
        effective_override_availability = manual_edits.availability_override.model_dump(mode="json")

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

    pending_unscheduled_steps: list[tuple[StepRow, int]] = []
    if trigger_reason == "expand_next_horizon":
        if target_row is None:
            candidate_tasks = (
                await db.scalars(
                    select(TaskRow)
                    .where(
                        TaskRow.user_id == owner,
                        TaskRow.status.not_in(("completed", "cancelled", "skipped")),
                    )
                    .order_by(TaskRow.created_at.asc())
                )
            ).all()
            for cand_t in candidate_tasks:
                if allowed_task_ids and str(cand_t.id) not in allowed_task_ids:
                    continue
                cand_unexpanded = bool(cand_t.unexpanded_scope and cand_t.unexpanded_scope.strip())
                cand_pending = await _get_unscheduled_pending_steps_with_work(
                    db, owner, cand_t.id, default_buffer=new_buffer
                )
                if cand_unexpanded or cand_pending:
                    target_row = cand_t
                    target_uuid = cand_t.id
                    pending_unscheduled_steps = cand_pending
                    break
        else:
            pending_unscheduled_steps = await _get_unscheduled_pending_steps_with_work(
                db, owner, target_row.id, default_buffer=new_buffer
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

    horizon_days = 21 if trigger_reason != "expand_next_horizon" else 14
    horizon_end = calc_now + timedelta(days=horizon_days)
    # Mở rộng horizon_end vượt quá 21 ngày khi deadline mới/hiện hành hoặc session_moves nằm xa hơn (BUG-06)
    target_tc_start, target_tc_deadline = (
        _extract_time_constraint_bounds(manual_edits.new_time_constraint)
        if manual_edits is not None and manual_edits.new_time_constraint is not None
        else _extract_task_time_bounds(target_row)
    )
    if target_tc_deadline is not None and target_tc_deadline > horizon_end:
        horizon_end = max(horizon_end, min(target_tc_deadline, calc_now + timedelta(days=90)))
    if manual_edits is not None and manual_edits.session_moves:
        for mv_req in manual_edits.session_moves:
            mv_horizon_probe = _ensure_aware(mv_req.target_start).astimezone(UTC) + timedelta(
                hours=8
            )
            if mv_horizon_probe > horizon_end:
                horizon_end = max(
                    horizon_end,
                    min(mv_horizon_probe, calc_now + timedelta(days=365)),
                )

    await _extend_planning_context_if_needed(
        db,
        owner,
        calc_now=calc_now,
        horizon_end=horizon_end,
        allow_network=allow_ai_rollback and not bool(db.info.get("defer_command_commit")),
        force_check=(manual_edits is not None),
    )
    if target_uuid is not None:
        target_row = await db.scalar(
            select(TaskRow)
            .where(
                TaskRow.id == target_uuid,
                TaskRow.user_id == owner,
                TaskRow.status != "cancelled",
            )
            .execution_options(populate_existing=True)
        )
        if target_row is None:
            raise AppError(
                status_code=404,
                code="RESOURCE_NOT_FOUND",
                message="Không tìm thấy công việc mục tiêu.",
                next_action="reload",
            )
        if (
            manual_edits is not None
            and (
                manual_edits.new_time_constraint is not None
                or manual_edits.availability_override is not None
            )
            and target_row.status in _TERMINAL_OR_ARCHIVED_STATUSES
        ):
            raise _validation_error(
                "Công việc mục tiêu đã hoàn thành hoặc đã đóng nên không thể thay đổi thời hạn hoặc giờ rảnh.",
                "target_task_id",
            )
    if trigger_reason == "expand_next_horizon" and target_row is not None:
        # C2: Sau _extend_planning_context_if_needed (có thể gọi db.rollback()), phải nạp lại pending_unscheduled_steps
        pending_unscheduled_steps = await _get_unscheduled_pending_steps_with_work(
            db, owner, target_row.id, default_buffer=new_buffer
        )

    avail_row = await db.scalar(
        select(AvailabilityRow)
        .where(AvailabilityRow.user_id == owner)
        .order_by(AvailabilityRow.revision.desc())
        .limit(1)
    )
    has_task_avail = (
        (target_row is not None and bool(target_row.availability))
        or effective_override_availability is not None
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
                            TaskRow.status.not_in(("completed", "cancelled", "skipped")),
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

    if trigger_reason == "settings_change":
        # #183: loại khỏi cả xếp lại và tổng khối lượng/deficit. Không hủy
        # phiên cũ và không đổi deadline của việc đã quá hạn.
        expired = {tid for tid, task in tasks_map.items() if _expired_for_settings(task, calc_now)}
        all_scheduled = [s for s in all_scheduled if step_to_task[s.step_id] not in expired]
        expired_ids = {str(tid) for tid in expired}
        effective_allowed = [tid for tid in effective_allowed if tid not in expired_ids]

    # Issue #38: Khi CheckIn chọn `postpone_session` (SessionRow.status='skipped'),
    # nạp các phiên hoãn chưa có phiên bù đã duyệt để UF6 xếp lại khe trống giữ thứ tự Step.
    postponed_candidates: list[tuple[SessionRow, SessionRun, StepRow, TaskRow]] = []
    tasks_with_postponed_replacements: set[UUID] = set()
    # #182: Khi phiên cuối bị ngắt, không còn hàng scheduled để vòng dời
    # lịch xử lý. Dùng cùng cơ chế đối chiếu run và loại phiên đã bù như #38.
    recover_interrupted = trigger_reason in ("checkin_busy", "checkin_incomplete")
    if trigger_reason == "checkin_skipped" or (recover_interrupted and manual_edits is None):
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
                    SessionRow.status == ("incomplete" if recover_interrupted else "skipped"),
                    StepRow.user_id == owner,
                    StepRow.status.notin_(("completed", "skipped", "cancelled")),
                    TaskRow.user_id == owner,
                    TaskRow.status.notin_(_TERMINAL_OR_ARCHIVED_STATUSES),
                )
                .order_by(CheckIn.updated_at.desc(), CheckIn.created_at.desc())
            )
            if postpone_task_uuids is not None:
                postpone_stmt = postpone_stmt.where(TaskRow.id.in_(postpone_task_uuids))

            # Chỉ khôi phục lượt gần nhất của bước không còn phiên chờ.
            covered_steps = {s.step_id for s in all_scheduled}
            seen_postpone_sessions: set[UUID] = set()
            for orig_sess, run_row, ci_row, step_row, task_row in (
                await db.execute(postpone_stmt)
            ).all():
                if orig_sess.id in seen_postpone_sessions:
                    continue
                seen_postpone_sessions.add(orig_sess.id)
                if recover_interrupted:
                    if step_row.id in covered_steps or step_row.remaining_base_seconds <= 0:
                        continue
                    covered_steps.add(step_row.id)
                    if ci_row.session_outcome != trigger_reason.removeprefix("checkin_"):
                        continue
                elif ci_row.session_outcome != "skipped" or ci_row.skip_scope != "postpone_session":
                    continue
                if ci_row.response_state != "answered" or str(run_row.id) in approved_postpone_runs:
                    continue
                postponed_candidates.append((orig_sess, run_row, step_row, task_row))
                steps_map[step_row.id] = step_row
                step_to_task[step_row.id] = task_row.id
                tasks_map[task_row.id] = task_row
                tasks_with_postponed_replacements.add(task_row.id)

            if target_row is None and target_uuid is not None and target_uuid in tasks_map:
                target_row = tasks_map[target_uuid]

    if trigger_reason == "expand_next_horizon":
        for sess in all_scheduled:
            s_task_id = str(step_to_task.get(sess.step_id, target_uuid or ""))
            if allow_all_tasks or s_task_id in effective_allowed:
                horizon_end = max(horizon_end, _ensure_aware(sess.scheduled_end))
    ext_google_busy, manual_busy_items, _, _ = await _load_external_and_manual_busy_items(
        db, owner, calc_now, horizon_end
    )

    movable_sessions: list[SessionRow] = []
    fixed_intervals: list[tuple[datetime, datetime, str]] = [
        (b.start, b.end, f"busy:{b.event_id}") for b in ext_google_busy
    ] + [
        (b.start, b.end, f"manual:{b.event_id}") for b in manual_busy_items
    ]

    for sess in all_scheduled:
        s_task_id = str(step_to_task.get(sess.step_id, target_uuid or ""))
        s_start = _ensure_aware(sess.scheduled_start)
        s_end = _ensure_aware(sess.scheduled_end)
        if allow_all_tasks or s_task_id in effective_allowed:
            movable_sessions.append(sess)
        else:
            fixed_intervals.append((s_start, s_end, f"task:{s_task_id}"))

    local_tz = _get_local_timezone(avail_row, target_row, effective_override_availability)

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
    recent_runs.sort(
        key=lambda r: (
            1 if r.run_state in ("running", "paused") else 0,
            _ensure_aware(r.ended_at or r.started_at).astimezone(UTC),
            _ensure_aware(r.started_at).astimezone(UTC),
        ),
        reverse=True,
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

    # Bản chụp các phiên cố định của Task khác + phiên gần đây phục vụ Waterfall Breakdown (Tầng 3)
    base_other_fixed_intervals: list[tuple[datetime, datetime]] = [
        (s, e)
        for s, e, tag in fixed_intervals
        if not tag.startswith("busy:") and not tag.startswith("manual:")
    ]
    active_run_session_ids: set[UUID] = {
        r.session_id for r in recent_runs if r.run_state in ("running", "paused")
    }

    task_constraints_cache: dict[UUID | None, ExtraSchedulingConstraints] = {}

    def _get_constraints(t_uuid: UUID | None, task_obj: TaskRow | None) -> ExtraSchedulingConstraints:
        if t_uuid in task_constraints_cache:
            return task_constraints_cache[t_uuid]
        res = _extract_task_extra_constraints(task_obj)
        task_constraints_cache[t_uuid] = res
        return res

    def _fits_daily_cap(
        start: datetime,
        end: datetime,
        work_seconds: int,
        daily_cap: int | None,
        daily_used: dict[date, int],
    ) -> bool:
        if daily_cap is None:
            return True
        day = start.astimezone(local_tz).date()
        last_day = (end - timedelta(microseconds=1)).astimezone(local_tz).date()
        return day == last_day and daily_used.get(day, 0) + work_seconds <= daily_cap

    def _record_daily_work(t_uuid: UUID | None, start_utc: datetime, work_secs_val: int) -> None:
        if t_uuid is None or work_secs_val <= 0:
            return
        d_local = start_utc.astimezone(local_tz).date()
        t_used = daily_work_by_task.setdefault(t_uuid, {})
        t_used[d_local] = t_used.get(d_local, 0) + work_secs_val

    # #181: phiên lỡ giờ cần khe gần nhất đủ thời gian để duyệt (1–2 phút).
    # Gap với các phiên thực sự đã chạy vẫn do fixed_intervals bảo vệ.
    lead_minutes = 15
    if trigger_reason == "missed_start":
        lead_minutes = 2 if calc_now.second or calc_now.microsecond else 1
    initial_cursor = (calc_now + timedelta(minutes=lead_minutes)).replace(second=0, microsecond=0)
    requested_day_end: datetime | None = None
    if manual_edits is None:
        parsed_req_cursor, parsed_req_explicit_clock = _extract_request_cursor_from_text(
            request_text, calc_now, local_tz, strict_dates=trigger_reason == "user_reschedule"
        )
        if (
            trigger_reason == "user_reschedule"
            and parsed_req_explicit_clock
            and parsed_req_cursor is not None
            and parsed_req_cursor < calc_now + timedelta(minutes=2)
        ):
            raise _validation_error(
                "Giờ bắt đầu mới phải sau thời điểm hiện tại ít nhất 2 phút.",
                "request_text",
            )
        if parsed_req_cursor is not None:
            if trigger_reason == "user_reschedule":
                local_start = parsed_req_cursor.astimezone(local_tz)
                requested_day_end = (
                    local_start.replace(hour=0, minute=0) + timedelta(days=1)
                ).astimezone(UTC)
            initial_cursor = max(initial_cursor, parsed_req_cursor)
    else:
        parsed_req_cursor, parsed_req_explicit_clock = None, False
    task_cursors: dict[UUID | None, datetime] = {}
    explicit_req_time_used: set[UUID | None] = set()

    proposed_time_constraint: TimeConstraint | None = (
        manual_edits.new_time_constraint if manual_edits is not None else None
    )
    proposed_availability: DraftAvailability | None = (
        manual_edits.availability_override if manual_edits is not None else None
    )

    def _effective_task_bounds(
        task_obj: TaskRow | None,
    ) -> tuple[datetime | None, datetime | None]:
        if (
            proposed_time_constraint is not None
            and task_obj is not None
            and target_uuid is not None
            and task_obj.id == target_uuid
        ):
            return _extract_time_constraint_bounds(proposed_time_constraint)
        return _extract_task_time_bounds(task_obj)

    def _task_free_windows(
        task_obj: TaskRow | None,
        *,
        window_start_override: datetime | None = None,
        window_end_override: datetime | None = None,
    ) -> tuple[list[tuple[datetime, datetime]], datetime | None]:
        t_start_bound, t_deadline = _effective_task_bounds(task_obj)
        base_start = window_start_override if window_start_override is not None else calc_now
        base_end = window_end_override if window_end_override is not None else horizon_end
        w_start = max(base_start, t_start_bound) if t_start_bound is not None else base_start
        w_end = min(base_end, t_deadline) if t_deadline is not None else base_end
        if w_start >= w_end:
            return [], t_deadline
        t_avail = _resolve_task_availability(
            task_obj,
            avail_row,
            override_availability=effective_override_availability,
            override_target_task_id=str(target_uuid) if target_uuid is not None else target_task_id,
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
    steps_to_skip: list[ProposedStepSkipItem] = []
    affected_tasks: list[str] = []
    blocking_reasons: list[BlockingReason] = []
    seen_blocking_codes: set[str] = set()
    extra_summary_notes: list[str] = []
    blocked_work: list[BlockedWork] = []
    unplaced_work_items: list[tuple[UUID, UUID | None, int, int, str, str]] = []
    extra_horizon_busy_pairs: list[tuple[datetime, datetime]] = []

    def _add_blocking_reason(code: str, message: str) -> None:
        if code not in seen_blocking_codes:
            seen_blocking_codes.add(code)
            blocking_reasons.append(BlockingReason(code=code, message=message))

    def _record_blocking(
        t_deadline: datetime | None,
        earliest_req: datetime,
        needed_secs: int,
        task_free: list[tuple[datetime, datetime]],
        *,
        task_id: UUID | None,
        session: SessionRow | None = None,
        blocked_step: UUID | None = None,
    ) -> None:
        # Bước chưa lưu phần xếp thử được tính bằng target_work trên toàn bộ khe còn lại.
        remaining_slots = _subtract_blocked_from_free(task_free, fixed_intervals)
        windows = [
            (max(start, earliest_req), end)
            for start, end in remaining_slots
            if end > earliest_req
        ]
        if session is not None:
            needed_secs = round_up_to_minute_seconds(needed_secs)
        work = _moved_work_seconds(session) if session is not None else needed_secs
        limits = task_constraints_cache.get(task_id, ExtraSchedulingConstraints())
        slots = (
            _split_intervals_by_local_day(windows, local_tz)
            if limits.max_daily_work_seconds is not None else windows
        )
        longest = max((int((end - start).total_seconds()) for start, end in slots), default=0)
        required = max(needed_secs, limits.min_contiguous_slot_seconds or 0)
        # Thử bỏ riêng khoảng nghỉ giữa phiên để xác định chính xác nguyên nhân.
        without_gap_start = earliest_req
        if task_cursors.get(task_id) == earliest_req:
            without_gap_start = max(
                initial_cursor, earliest_req - timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)
            )
        gap_blocks = session is not None and longest < required and any(
            (end - max(start, without_gap_start)).total_seconds() >= required
            for start, end in _subtract_blocked_from_free(task_free, fixed_intervals, gap_seconds=0)
        )
        if gap_blocks:
            code = "INTER_SESSION_GAP"
            msg = (
                f"Cần cách phiên khác ít nhất {STANDARD_INTER_SESSION_GAP_SECONDS // 60} phút. "
                "Khe còn lại sau khoảng nghỉ chưa đủ dài."
            )
        elif t_deadline is not None and t_deadline < earliest_req + timedelta(seconds=needed_secs):
            code = "DEADLINE_EXCEEDED"
            msg = f"Không đủ thời gian trước hạn chót ({t_deadline.astimezone(local_tz).isoformat()})."
        elif session is not None and earliest_req > initial_cursor and longest < required and any(
            (end - max(start, initial_cursor)).total_seconds() >= required
            for start, end in remaining_slots
        ):
            code = "EARLIEST_START"
            msg = (
                f"Chỉ tìm giờ mới từ {earliest_req.astimezone(local_tz):%H:%M ngày %d/%m}. "
                "Các khung còn lại chưa đủ dài cho phiên này."
            )
        elif available_seconds(windows) < work:
            code = "INSUFFICIENT_AVAILABILITY"
            msg = "Quỹ giờ rảnh còn lại trong khung yêu cầu chưa đủ để xếp công việc."
        elif session is not None and work <= longest < needed_secs:
            code = "SESSION_REST"
            msg = "Khung trống chỉ đủ cho phần làm việc, còn thiếu chỗ cho thời gian nghỉ trong phiên."
        elif session is not None and longest < required:
            code = "FRAGMENTED_FREE_SLOTS"
            msg = (
                f"Phiên cần một khe liên tục {math.ceil(required / 60)} phút, "
                f"khe dài nhất hiện có là {longest // 60} phút."
            )
        elif limits.max_daily_work_seconds is not None:
            code = "MAX_DAILY_WORK_EXCEEDED"
            msg = "Chưa xếp được phiên trong giới hạn thời gian làm việc mỗi ngày."
        else:
            code = "SCHEDULING_CONSTRAINT"
            msg = "Chưa có khe phù hợp với thứ tự bước, thời gian nghỉ và độ dài phiên."
        step = session.step_id if session is not None else blocked_step
        detail = ProposalBlockingDetail(
            code=code,
            task_id=str(task_id) if task_id else None,
            step_id=str(step) if step else None,
            session_id=str(session.id) if session else None,
            earliest_start=earliest_req,
            deadline=t_deadline,
            required_slot_seconds=required if session else None,
            longest_slot_seconds=longest,
        )
        blocked_work.append(BlockedWork(detail, work, windows))
        _add_blocking_reason(code, msg)

    if manual_edits is not None and not seg_config_changed:
        gap_td = timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)
        if target_uuid is not None and (
            proposed_time_constraint is not None or proposed_availability is not None
        ):
            if str(target_uuid) not in affected_tasks:
                affected_tasks.append(str(target_uuid))

        # 1. Xử lý skip_step_ids
        skipped_step_uuids: set[UUID] = set()
        cancelled_session_uuids: set[UUID] = set()
        if manual_edits.skip_step_ids:
            dedup_step_uuids: list[UUID] = []
            seen_st_u: set[UUID] = set()
            for raw_sid in manual_edits.skip_step_ids:
                su = _uuid_or_404(raw_sid, "Không tìm thấy bước cần bỏ qua.")
                if su not in seen_st_u:
                    seen_st_u.add(su)
                    dedup_step_uuids.append(su)
            skip_step_rows = list(
                (
                    await db.scalars(
                        select(StepRow).where(
                            StepRow.user_id == owner,
                            StepRow.id.in_(dedup_step_uuids),
                        )
                    )
                ).all()
            )
            skip_steps_by_id = {st.id: st for st in skip_step_rows}
            miss_sk_tasks = list(
                {st.task_id for st in skip_step_rows if st.task_id not in tasks_map}
            )
            if miss_sk_tasks:
                for t_row in (
                    await db.scalars(
                        select(TaskRow).where(
                            TaskRow.user_id == owner,
                            TaskRow.id.in_(miss_sk_tasks),
                        )
                    )
                ).all():
                    tasks_map[t_row.id] = t_row
            for su in dedup_step_uuids:
                st_obj = skip_steps_by_id.get(su)
                if st_obj is None:
                    raise AppError(
                        status_code=404,
                        code="RESOURCE_NOT_FOUND",
                        message="Không tìm thấy bước cần bỏ qua.",
                        next_action="reload",
                    )
                st_tid = str(st_obj.task_id)
                if not allow_all_tasks and st_tid not in effective_allowed:
                    raise _validation_error(
                        "Bước cần bỏ qua không thuộc phạm vi công việc được phép điều chỉnh.",
                        "manual_edits.skip_step_ids",
                    )
                if st_obj.status in _TERMINAL_OR_ARCHIVED_STATUSES:
                    raise _validation_error(
                        "Bước này đã hoàn thành hoặc đã đóng nên không thể bỏ qua.",
                        "manual_edits.skip_step_ids",
                    )
                sk_parent_task = tasks_map.get(st_obj.task_id)
                if (
                    sk_parent_task is None
                    or sk_parent_task.status in _TERMINAL_OR_ARCHIVED_STATUSES
                ):
                    raise _validation_error(
                        "Công việc chứa bước này đã hoàn thành hoặc đã đóng nên không thể bỏ qua bước.",
                        "manual_edits.skip_step_ids",
                    )
                steps_map[st_obj.id] = st_obj
                step_to_task[st_obj.id] = st_obj.task_id
                step_sessions_live = list(
                    (
                        await db.scalars(
                            select(SessionRow).where(
                                SessionRow.user_id == owner,
                                SessionRow.step_id == st_obj.id,
                                SessionRow.status.in_(("scheduled", "in_progress")),
                            )
                        )
                    ).all()
                )
                if any(
                    s.status == "in_progress" or s.id in active_run_session_ids
                    for s in step_sessions_live
                ):
                    _add_blocking_reason(
                        "SESSION_RUNNING_OR_PAUSED",
                        "Bước này đang có phiên chạy hoặc tạm dừng; vui lòng kết thúc phiên trước khi bỏ qua bước.",
                    )
                    continue
                skipped_step_uuids.add(st_obj.id)
                cancelled_count = 0
                for s_row in step_sessions_live:
                    if s_row.status == "scheduled" and s_row.id not in cancelled_session_uuids:
                        cancelled_session_uuids.add(s_row.id)
                        cancels.append(
                            ProposedSessionCancelItem(
                                session_id=str(s_row.id),
                                task_id=st_tid,
                                step_id=str(st_obj.id),
                                reason="user_skip_step",
                            )
                        )
                        cancelled_count += 1
                steps_to_skip.append(
                    ProposedStepSkipItem(
                        task_id=st_tid,
                        step_id=str(st_obj.id),
                        step_title=st_obj.title,
                        cancelled_session_count=cancelled_count,
                    )
                )
                if st_tid not in affected_tasks:
                    affected_tasks.append(st_tid)

        # 2. Xử lý cancel_session_ids
        if manual_edits.cancel_session_ids:
            dedup_cancel_uuids: list[UUID] = []
            seen_c_u: set[UUID] = set()
            for raw_cid in manual_edits.cancel_session_ids:
                cu = _uuid_or_404(raw_cid, "Không tìm thấy phiên cần hủy.")
                if cu not in seen_c_u and cu not in cancelled_session_uuids:
                    seen_c_u.add(cu)
                    dedup_cancel_uuids.append(cu)
            if dedup_cancel_uuids:
                cancel_rows = list(
                    (
                        await db.scalars(
                            select(SessionRow).where(
                                SessionRow.user_id == owner,
                                SessionRow.id.in_(dedup_cancel_uuids),
                            )
                        )
                    ).all()
                )
                cancel_by_id = {s.id: s for s in cancel_rows}
                missing_st = list(
                    {s.step_id for s in cancel_rows if s.step_id not in step_to_task}
                )
                if missing_st:
                    for st in (
                        await db.scalars(
                            select(StepRow).where(
                                StepRow.user_id == owner, StepRow.id.in_(missing_st)
                            )
                        )
                    ).all():
                        steps_map[st.id] = st
                        step_to_task[st.id] = st.task_id
                miss_c_tasks = list(
                    {
                        step_to_task[s.step_id]
                        for s in cancel_rows
                        if s.step_id in step_to_task and step_to_task[s.step_id] not in tasks_map
                    }
                )
                if miss_c_tasks:
                    for t_row in (
                        await db.scalars(
                            select(TaskRow).where(
                                TaskRow.user_id == owner, TaskRow.id.in_(miss_c_tasks)
                            )
                        )
                    ).all():
                        tasks_map[t_row.id] = t_row
                for cu in dedup_cancel_uuids:
                    s_obj = cancel_by_id.get(cu)
                    if s_obj is None:
                        raise AppError(
                            status_code=404,
                            code="RESOURCE_NOT_FOUND",
                            message="Không tìm thấy phiên cần hủy.",
                            next_action="reload",
                        )
                    s_tid_uuid = step_to_task.get(s_obj.step_id)
                    s_tid = str(s_tid_uuid) if s_tid_uuid else ""
                    if not allow_all_tasks and s_tid not in effective_allowed:
                        raise _validation_error(
                            "Phiên cần hủy không thuộc phạm vi công việc được phép điều chỉnh.",
                            "manual_edits.cancel_session_ids",
                        )
                    c_parent_step = steps_map.get(s_obj.step_id)
                    c_parent_task = tasks_map.get(s_tid_uuid) if s_tid_uuid is not None else None
                    if (
                        c_parent_step is None
                        or c_parent_step.status in _TERMINAL_OR_ARCHIVED_STATUSES
                        or c_parent_task is None
                        or c_parent_task.status in _TERMINAL_OR_ARCHIVED_STATUSES
                    ):
                        raise _validation_error(
                            "Công việc hoặc bước chứa phiên này đã hoàn thành hoặc đã đóng nên không thể hủy phiên.",
                            "manual_edits.cancel_session_ids",
                        )
                    if s_obj.status != "scheduled" or s_obj.id in active_run_session_ids:
                        _add_blocking_reason(
                            "SESSION_RUNNING_OR_PAUSED",
                            "Chỉ có thể hủy phiên ở trạng thái scheduled và không có lượt chạy đang mở.",
                        )
                        continue
                    cancelled_session_uuids.add(s_obj.id)
                    cancels.append(
                        ProposedSessionCancelItem(
                            session_id=str(s_obj.id),
                            task_id=s_tid or None,
                            step_id=str(s_obj.step_id),
                            reason="user_manual_cancel",
                        )
                    )
                    if s_tid and s_tid not in affected_tasks:
                        affected_tasks.append(s_tid)

        remaining_movable: list[SessionRow] = [
            s for s in movable_sessions if s.id not in cancelled_session_uuids
        ]

        # 3. Xử lý và kiểm tra 5 ràng buộc cứng + manual_busy_intervals cho session_moves
        explicit_moves: dict[UUID, tuple[SessionRow, datetime, datetime]] = {}
        cascaded_same_task_session_ids: set[UUID] = set()
        if manual_edits.session_moves:
            move_uuids = [
                _uuid_or_404(req.session_id, "Không tìm thấy phiên cần dời.")
                for req in manual_edits.session_moves
            ]
            fetched_move_rows = list(
                (
                    await db.scalars(
                        select(SessionRow).where(
                            SessionRow.user_id == owner,
                            SessionRow.id.in_(move_uuids),
                        )
                    )
                ).all()
            )
            fetched_move_map = {s.id: s for s in fetched_move_rows}
            miss_m_steps = list(
                {s.step_id for s in fetched_move_rows if s.step_id not in step_to_task}
            )
            if miss_m_steps:
                for st in (
                    await db.scalars(
                        select(StepRow).where(
                            StepRow.user_id == owner, StepRow.id.in_(miss_m_steps)
                        )
                    )
                ).all():
                    steps_map[st.id] = st
                    step_to_task[st.id] = st.task_id
            miss_m_tasks = list(
                {
                    step_to_task[s.step_id]
                    for s in fetched_move_rows
                    if s.step_id in step_to_task and step_to_task[s.step_id] not in tasks_map
                }
            )
            if miss_m_tasks:
                for t_row in (
                    await db.scalars(
                        select(TaskRow).where(
                            TaskRow.user_id == owner, TaskRow.id.in_(miss_m_tasks)
                        )
                    )
                ).all():
                    tasks_map[t_row.id] = t_row

            for mv_req, mv_uuid in zip(manual_edits.session_moves, move_uuids, strict=True):
                s_obj = fetched_move_map.get(mv_uuid)
                if s_obj is None:
                    raise AppError(
                        status_code=404,
                        code="RESOURCE_NOT_FOUND",
                        message="Không tìm thấy phiên cần dời.",
                        next_action="reload",
                    )
                if s_obj.step_id in skipped_step_uuids:
                    raise _validation_error(
                        "Không thể vừa dời phiên vừa bỏ qua bước chứa phiên đó.",
                        "manual_edits.session_moves",
                    )
                s_tid_uuid = step_to_task.get(s_obj.step_id)
                s_tid = str(s_tid_uuid) if s_tid_uuid else ""
                if not allow_all_tasks and s_tid not in effective_allowed:
                    raise _validation_error(
                        "Phiên cần dời không thuộc phạm vi công việc được phép điều chỉnh.",
                        "manual_edits.session_moves",
                    )
                mv_parent_step = steps_map.get(s_obj.step_id)
                mv_parent_task = tasks_map.get(s_tid_uuid) if s_tid_uuid is not None else None
                if (
                    mv_parent_step is None
                    or mv_parent_step.status in _TERMINAL_OR_ARCHIVED_STATUSES
                    or mv_parent_task is None
                    or mv_parent_task.status in _TERMINAL_OR_ARCHIVED_STATUSES
                ):
                    raise _validation_error(
                        "Công việc hoặc bước chứa phiên này đã hoàn thành hoặc đã đóng nên không thể dời phiên.",
                        "manual_edits.session_moves",
                    )
                mv_start = round_up_to_minute_dt(_ensure_aware(mv_req.target_start).astimezone(UTC))
                mv_end = mv_start + timedelta(seconds=round_up_to_minute_seconds(s_obj.duration_seconds))
                if s_obj.status != "scheduled" or s_obj.id in active_run_session_ids:
                    _add_blocking_reason(
                        "SESSION_RUNNING_OR_PAUSED",
                        "Phiên đang chạy, tạm dừng hoặc không ở trạng thái scheduled nên không thể dời.",
                    )
                    if s_tid and s_tid not in affected_tasks:
                        affected_tasks.append(s_tid)
                    continue
                explicit_moves[s_obj.id] = (s_obj, mv_start, mv_end)
                if s_tid and s_tid not in affected_tasks:
                    affected_tasks.append(s_tid)

            # Kiểm tra 5 ràng buộc cứng + manual_busy_intervals + phiên chưa dời cùng Task/pairwise/intra-step
            outside_weekly_manual = False
            explicit_list = list(explicit_moves.items())
            unmoved_remaining_by_task: dict[UUID | None, list[SessionRow]] = {}
            unmoved_movable_ids: set[UUID] = set()
            for s_rem in remaining_movable:
                if s_rem.id not in explicit_moves:
                    unmoved_movable_ids.add(s_rem.id)
                    unmoved_remaining_by_task.setdefault(
                        step_to_task.get(s_rem.step_id), []
                    ).append(s_rem)

            for sess_id, (s_obj, mv_start, mv_end) in explicit_list:
                t_uuid_s = step_to_task.get(s_obj.step_id, target_uuid)
                t_obj_s = tasks_map.get(t_uuid_s) if t_uuid_s is not None else target_row
                t_start_b, t_deadline_b = _effective_task_bounds(t_obj_s)

                # Ràng buộc cứng #3: scheduled & không running/paused
                if s_obj.status != "scheduled" or sess_id in active_run_session_ids:
                    _add_blocking_reason(
                        "SESSION_RUNNING_OR_PAUSED",
                        "Phiên đang chạy, tạm dừng hoặc không ở trạng thái scheduled nên không thể dời.",
                    )
                # Ràng buộc cứng #1: không ở quá khứ (>= calc_now + 2 phút)
                if mv_start < calc_now + timedelta(minutes=2):
                    _add_blocking_reason(
                        "PAST_SESSION",
                        "Giờ bắt đầu mới phải sau thời điểm hiện tại ít nhất 2 phút.",
                    )
                # Ràng buộc cứng #2: trong giới hạn deadline / time_constraint
                if t_deadline_b is not None and mv_end > t_deadline_b:
                    _add_blocking_reason(
                        "DEADLINE_EXCEEDED",
                        f"Phiên kết thúc sau hạn chót ({t_deadline_b.astimezone(local_tz).isoformat()}).",
                    )
                if t_start_b is not None and mv_start < t_start_b:
                    _add_blocking_reason(
                        "OUTSIDE_TIME_CONSTRAINT",
                        "Phiên bắt đầu sớm hơn mốc cho phép của công việc.",
                    )
                # Ràng buộc cứng #4a: không trùng và giữ gap >= 900s với Task khác & phiên gần đây
                for f_s, f_e in base_other_fixed_intervals:
                    if not (mv_end + gap_td <= f_s or f_e + gap_td <= mv_start):
                        _add_blocking_reason(
                            "OVERLAPS_OTHER_TASK",
                            "Khung giờ mới trùng hoặc chưa cách phiên của công việc khác ít nhất 15 phút.",
                        )
                        break
                # Ràng buộc cứng #4b: kiểm tra chéo cặp đôi giữa các mục trong session_moves (gap >= 900s)
                for other_id, (_, o_s, o_e) in explicit_list:
                    if other_id == sess_id:
                        continue
                    if not (mv_end + gap_td <= o_s or o_e + gap_td <= mv_start):
                        _add_blocking_reason(
                            "OVERLAPS_MOVED_SESSION",
                            "Các phiên được dời bị trùng giờ hoặc chưa cách nhau ít nhất 15 phút.",
                        )
                        break
                # Ràng buộc cứng #4c: chỉ chặn khi dời đè ngược lên phiên đứng TRƯỚC cùng Task;
                # các phiên đứng SAU cùng Task sẽ tự động cascade (dời theo, giữ gap >= 900s).
                mv_step_obj = steps_map.get(s_obj.step_id)
                mv_step_ord = mv_step_obj.order_index if mv_step_obj is not None else 0
                mv_order_key = (mv_step_ord, _ensure_aware(s_obj.scheduled_start), str(s_obj.id))
                for unmoved_s in unmoved_remaining_by_task.get(t_uuid_s, []):
                    u_s = _ensure_aware(unmoved_s.scheduled_start)
                    u_e = _ensure_aware(unmoved_s.scheduled_end)
                    if not (mv_end + gap_td <= u_s or u_e + gap_td <= mv_start):
                        u_step_obj = steps_map.get(unmoved_s.step_id)
                        u_step_ord = u_step_obj.order_index if u_step_obj is not None else 0
                        u_order_key = (u_step_ord, u_s, str(unmoved_s.id))
                        if u_order_key > mv_order_key:
                            cascaded_same_task_session_ids.add(unmoved_s.id)
                        else:
                            _add_blocking_reason(
                                "OVERLAPS_SAME_TASK",
                                "Khung giờ mới trùng hoặc chưa cách phiên chưa dời đứng trước của cùng công việc ít nhất 15 phút.",
                            )
                            break
                # Ràng buộc cứng #5a: không đè external_google_busy (0s gap, đã lọc ProPlan BUG-02)
                for g_busy in ext_google_busy:
                    if not (mv_end <= g_busy.start or g_busy.end <= mv_start):
                        _add_blocking_reason(
                            "OVERLAPS_GOOGLE_CALENDAR",
                            f"Khung giờ mới trùng sự kiện Google Calendar ({g_busy.title}).",
                        )
                        break
                # Ràng buộc cứng #5b: không đè manual_busy_intervals (0s gap)
                for m_busy in manual_busy_items:
                    if not (mv_end <= m_busy.start or m_busy.end <= mv_start):
                        _add_blocking_reason(
                            "OVERLAPS_MANUAL_BUSY",
                            f"Khung giờ mới trùng khung bận đã khai báo ({m_busy.title}).",
                        )
                        break

                # Kiểm tra khung rảnh weekly_rules/date_overrides (Chính sách Lead #3: không chặn, ghi lưu ý nhẹ;
                # dùng raw free không bị cắt theo deadline để không báo nhầm ngoài khung rảnh khi chỉ vượt deadline)
                t_avail_chk = _resolve_task_availability(
                    t_obj_s,
                    avail_row,
                    override_availability=effective_override_availability,
                    override_target_task_id=str(target_uuid)
                    if target_uuid is not None
                    else target_task_id,
                )
                if t_avail_chk is not None:
                    raw_check = compute_raw_free_intervals(
                        t_avail_chk,
                        mv_start - timedelta(days=1),
                        mv_end + timedelta(days=1),
                        task_id=str(t_obj_s.id) if t_obj_s is not None else None,
                    )
                    if not any(fs <= mv_start and mv_end <= fe for fs, fe in raw_check):
                        outside_weekly_manual = True

            # Ràng buộc cứng #5c: giữ thứ tự Step i -> Step i+1 VÀ thứ tự các phiên trong cùng Step (Session j -> j+1, gap >= 900s)
            # Bao gồm cả phiên in_progress cùng Task để chặn xếp Step sau trước Step đang chạy.
            moved_task_uuids = {
                step_to_task.get(s_obj.step_id)
                for s_obj, _, _ in explicit_moves.values()
                if step_to_task.get(s_obj.step_id) is not None
            }
            for t_uuid_check in moved_task_uuids:
                assert t_uuid_check is not None
                task_active_sess: list[tuple[int, datetime, UUID, datetime, datetime]] = []
                seen_order_sess_ids: set[UUID] = set()
                for s_rem in remaining_movable:
                    if step_to_task.get(s_rem.step_id) != t_uuid_check:
                        continue
                    seen_order_sess_ids.add(s_rem.id)
                    st_row_c = steps_map.get(s_rem.step_id)
                    st_ord = st_row_c.order_index if st_row_c is not None else 0
                    orig_st = _ensure_aware(s_rem.scheduled_start)
                    if s_rem.id in explicit_moves:
                        _, p_s, p_e = explicit_moves[s_rem.id]
                    else:
                        p_s = orig_st
                        p_e = _ensure_aware(s_rem.scheduled_end)
                    task_active_sess.append((st_ord, orig_st, s_rem.id, p_s, p_e))
                # Nạp thêm phiên in_progress cùng Task
                in_prog_task_sessions = list(
                    (
                        await db.scalars(
                            select(SessionRow)
                            .join(StepRow, StepRow.id == SessionRow.step_id)
                            .where(
                                SessionRow.user_id == owner,
                                StepRow.task_id == t_uuid_check,
                                SessionRow.status == "in_progress",
                            )
                        )
                    ).all()
                )
                missing_ip_run_ids = [
                    s_ip.id for s_ip in in_prog_task_sessions if s_ip.id not in run_by_session
                ]
                if missing_ip_run_ids:
                    extra_ip_runs = list(
                        (
                            await db.scalars(
                                select(SessionRun)
                                .where(
                                    SessionRun.user_id == owner,
                                    SessionRun.session_id.in_(missing_ip_run_ids),
                                )
                                .execution_options(populate_existing=True)
                            )
                        ).all()
                    )
                    extra_ip_runs.sort(
                        key=lambda r: (
                            1 if r.run_state in ("running", "paused") else 0,
                            _ensure_aware(r.ended_at or r.started_at).astimezone(UTC),
                            _ensure_aware(r.started_at).astimezone(UTC),
                        ),
                        reverse=True,
                    )
                    for r_extra in extra_ip_runs:
                        if r_extra.session_id not in run_by_session:
                            run_by_session[r_extra.session_id] = r_extra
                for s_ip in in_prog_task_sessions:
                    if s_ip.id in seen_order_sess_ids or s_ip.id in cancelled_session_uuids:
                        continue
                    seen_order_sess_ids.add(s_ip.id)
                    st_row_ip = steps_map.get(s_ip.step_id)
                    if st_row_ip is None:
                        st_row_ip = await db.get(StepRow, s_ip.step_id)
                        if st_row_ip is not None:
                            steps_map[st_row_ip.id] = st_row_ip
                    st_ord_ip = st_row_ip.order_index if st_row_ip is not None else 0
                    orig_ip_s = _ensure_aware(s_ip.scheduled_start)
                    r_ip = run_by_session.get(s_ip.id)
                    if r_ip is not None and r_ip.ended_at is not None:
                        ip_s = _ensure_aware(r_ip.started_at)
                        ip_e = _ensure_aware(r_ip.ended_at)
                    elif r_ip is not None:
                        ip_s = _ensure_aware(r_ip.started_at)
                        ip_e = max(_ensure_aware(s_ip.scheduled_end), calc_now)
                    else:
                        ip_s = orig_ip_s
                        ip_e = max(_ensure_aware(s_ip.scheduled_end), calc_now)
                    task_active_sess.append((st_ord_ip, orig_ip_s, s_ip.id, ip_s, ip_e))
                # Sắp theo thứ tự tự nhiên: (step.order_index, original scheduled_start, session_id)
                task_active_sess.sort(key=lambda item: (item[0], item[1], str(item[2])))
                step_order_blocked = False
                # Kiểm tra cặp cố định với nhau (explicit_moves / in_progress): không thể tự dời để gỡ xung đột
                fixed_active_sess = [
                    item for item in task_active_sess if item[2] not in unmoved_movable_ids
                ]
                for idx_fa in range(len(fixed_active_sess)):
                    ord_a, _, _, _, end_a = fixed_active_sess[idx_fa]
                    for idx_fb in range(idx_fa + 1, len(fixed_active_sess)):
                        ord_b, _, _, start_b, _ = fixed_active_sess[idx_fb]
                        if end_a + gap_td > start_b:
                            if ord_a < ord_b:
                                _add_blocking_reason(
                                    "STEP_ORDER_VIOLATION",
                                    "Phiên của bước sau không thể bắt đầu trước khi bước trước kết thúc và nghỉ đủ 15 phút.",
                                )
                            else:
                                _add_blocking_reason(
                                    "STEP_ORDER_VIOLATION",
                                    "Các phiên trong cùng một bước phải giữ đúng thứ tự và cách nhau ít nhất 15 phút.",
                                )
                            step_order_blocked = True
                            break
                    if step_order_blocked:
                        break
                if not step_order_blocked:
                    for idx_p in range(len(task_active_sess) - 1):
                        ord_a, _, id_a, _, end_a = task_active_sess[idx_p]
                        ord_b, _, id_b, start_b, _ = task_active_sess[idx_p + 1]
                        if end_a + gap_td > start_b:
                            if id_b in unmoved_movable_ids:
                                # Phiên chưa dời đứng sau sẽ được cascade ở bước 4 thay vì chặn cứng
                                cascaded_same_task_session_ids.add(id_b)
                            else:
                                if ord_a < ord_b:
                                    _add_blocking_reason(
                                        "STEP_ORDER_VIOLATION",
                                        "Phiên của bước sau không thể bắt đầu trước khi bước trước kết thúc và nghỉ đủ 15 phút.",
                                    )
                                else:
                                    _add_blocking_reason(
                                        "STEP_ORDER_VIOLATION",
                                        "Các phiên trong cùng một bước phải giữ đúng thứ tự và cách nhau ít nhất 15 phút.",
                                    )
                                break

            if outside_weekly_manual:
                extra_summary_notes.append(
                    "Phiên được đặt theo giờ bạn chọn ngoài khung rảnh thường lệ."
                )

            # Khóa các phiên dời thủ công hợp lệ vào moves & fixed_intervals
            for _sess_id, (s_obj, mv_start, mv_end) in explicit_list:
                orig_s = _ensure_aware(s_obj.scheduled_start)
                orig_e = _ensure_aware(s_obj.scheduled_end)
                s_tid_u = step_to_task.get(s_obj.step_id, target_uuid)
                s_tid = str(s_tid_u) if s_tid_u else None
                t_obj = tasks_map.get(s_tid_u) if s_tid_u is not None else target_row
                constraints = _get_constraints(s_tid_u, t_obj)
                daily_used = daily_work_by_task.setdefault(s_tid_u, {})
                if not _fits_daily_cap(
                    mv_start, mv_end, _moved_work_seconds(s_obj), constraints.max_daily_work_seconds, daily_used
                ):
                    _add_blocking_reason(
                        "MAX_DAILY_WORK_EXCEEDED",
                        "Các phiên đã chốt giờ vượt tổng thời gian làm việc tối đa trong ngày.",
                    )
                if mv_start != orig_s or mv_end != orig_e:
                    moves.append(
                        ProposedSessionMoveItem(
                            session_id=str(s_obj.id),
                            task_id=s_tid,
                            step_id=str(s_obj.step_id),
                            from_start=orig_s,
                            from_end=orig_e,
                            to_start=mv_start,
                            to_end=mv_end,
                            before=ProposalTimeRange(start=orig_s, end=orig_e),
                            after=ProposalTimeRange(start=mv_start, end=mv_end),
                            shift_seconds=int((mv_start - orig_s).total_seconds()),
                            reason="user_manual_move",
                        )
                    )
                fixed_intervals.append((mv_start, mv_end, f"session:{s_obj.id}"))
                _record_daily_work(s_tid_u, mv_start, _moved_work_seconds(s_obj))

        # 4. Với các phiên chưa dời của công việc mục tiêu: chỉ tự động dời nếu nay vi phạm deadline/availability mới hoặc đã trôi qua
        #    (TUYỆT ĐỐI không đẩy +30p vô cớ; mọi phiên auto-shift BẮT BUỘC nằm trong weekly_rules + date_overrides)
        ordered_remaining = sorted(
            remaining_movable,
            key=lambda s: (
                steps_map[s.step_id].order_index if s.step_id in steps_map else 0,
                _ensure_aware(s.scheduled_start),
                str(s.id),
            ),
        )
        # Tìm mốc chặn sau gần nhất của phiên đã khóa thủ công cho từng phiên chưa dời cùng Task
        next_locked_start_by_sess: dict[UUID, datetime] = {}
        by_task_ordered: dict[UUID | None, list[SessionRow]] = {}
        for s_item in ordered_remaining:
            by_task_ordered.setdefault(step_to_task.get(s_item.step_id, target_uuid), []).append(
                s_item
            )
        for task_sess_seq in by_task_ordered.values():
            next_locked: datetime | None = None
            for s_item in reversed(task_sess_seq):
                if s_item.id in explicit_moves:
                    _, m_s, _ = explicit_moves[s_item.id]
                    next_locked = m_s if next_locked is None else min(next_locked, m_s)
                elif next_locked is not None:
                    next_locked_start_by_sess[s_item.id] = next_locked

        for sess in ordered_remaining:
            if sess.id in explicit_moves:
                _, mv_s, mv_e = explicit_moves[sess.id]
                t_u_m = step_to_task.get(sess.step_id, target_uuid)
                task_cursors[t_u_m] = (
                    max(task_cursors[t_u_m], mv_e + gap_td)
                    if t_u_m in task_cursors
                    else (mv_e + gap_td)
                )
                continue

            s_start = _ensure_aware(sess.scheduled_start)
            s_end = _ensure_aware(sess.scheduled_end)
            t_uuid = step_to_task.get(sess.step_id, target_uuid)
            task_row = tasks_map.get(t_uuid) if t_uuid is not None else target_row
            s_task_id = str(t_uuid or "")
            dur = sess.duration_seconds
            constraints = _get_constraints(t_uuid, task_row)
            t_daily_used = daily_work_by_task.setdefault(t_uuid, {})
            t_start_b, t_deadline_b = _effective_task_bounds(task_row)

            # Giới hạn biên trên bởi phiên thủ công đã khóa phía sau (nếu có) để bảo toàn thứ tự Step/Session
            upper_bound = next_locked_start_by_sess.get(sess.id)
            win_end_override = (
                upper_bound - gap_td
                if upper_bound is not None
                else None
            )
            task_free, t_deadline = _task_free_windows(
                task_row,
                window_end_override=win_end_override,
            )

            overlaps_busy = any(
                not (s_end <= b.start or b.end <= s_start)
                for b in (*ext_google_busy, *manual_busy_items)
            )
            overlaps_other_fixed = any(
                not (s_end + gap_td <= fs or fe + gap_td <= s_start)
                for fs, fe, tag in fixed_intervals
                if not tag.startswith("busy:") and not tag.startswith("manual:")
            )
            violates_deadline = t_deadline_b is not None and s_end > t_deadline_b
            violates_start_bound = t_start_b is not None and s_start < t_start_b
            violates_avail_override = (
                proposed_availability is not None
                and target_uuid is not None
                and t_uuid == target_uuid
                and not any(fs <= s_start and s_end <= fe for fs, fe in task_free)
            )
            violates_past = s_start < calc_now
            violates_prev_cursor = t_uuid in task_cursors and s_start < task_cursors[t_uuid]
            violates_next_locked = upper_bound is not None and s_end + gap_td > upper_bound
            violates_daily_cap = not _fits_daily_cap(
                s_start, s_end, sess.work_seconds, constraints.max_daily_work_seconds, t_daily_used
            )

            needs_auto_shift = (
                sess.id in cascaded_same_task_session_ids
                or violates_daily_cap
                or violates_past
                or violates_deadline
                or violates_start_bound
                or violates_avail_override
                or overlaps_busy
                or (
                    overlaps_other_fixed
                    and not any(r.code == "OVERLAPS_SAME_TASK" for r in blocking_reasons)
                )
                or (
                    (violates_prev_cursor or violates_next_locked)
                    and not any(r.code == "STEP_ORDER_VIOLATION" for r in blocking_reasons)
                )
            )
            if not needs_auto_shift:
                fixed_intervals.append((s_start, s_end, f"session:{sess.id}"))
                _record_daily_work(t_uuid, s_start, sess.work_seconds)
                task_cursors[t_uuid] = (
                    max(task_cursors[t_uuid], s_end + gap_td)
                    if t_uuid in task_cursors
                    else (s_end + gap_td)
                )
                continue

            candidate_earliest = max(initial_cursor, task_cursors.get(t_uuid, initial_cursor))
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
                _record_blocking(t_deadline, candidate_earliest, dur, task_free, task_id=t_uuid, session=sess)
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
                continue

            candidate_start, candidate_end = slot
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
                    shift_seconds=int((candidate_start - s_start).total_seconds()),
                    reason=trigger_reason,
                )
            )
            if s_task_id and s_task_id not in affected_tasks:
                affected_tasks.append(s_task_id)
            fixed_intervals.append((candidate_start, candidate_end, f"session:{sess.id}"))
            _record_daily_work(t_uuid, candidate_start, _moved_work_seconds(sess))
            task_cursors[t_uuid] = max(
                candidate_earliest,
                candidate_end + gap_td,
            )

    elif seg_config_changed and movable_sessions:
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
            pace = step_row.pace_multiplier if step_row is not None else 1.0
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
                    rem_base = max(1, round(scheduled_work / (eff_old_buffer * pace)))
                target_work = calculate_buffered_work(rem_base, new_buffer, pace_multiplier=pace)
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
                delta_w = target_work - scheduled_work
                if delta_w > 0:
                    unplaced_work_items.append(
                        (
                            step_id,
                            t_uuid,
                            step_row.order_index if step_row is not None else 0,
                            delta_w,
                            step_row.title if step_row is not None else "Bước",
                            (step_row.expected_output or step_row.title)
                            if step_row is not None
                            else "Hoàn thành bước",
                        )
                    )
                _record_blocking(t_deadline, task_cursor, target_work, task_free, task_id=t_uuid, blocked_step=step_id)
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
                        _record_blocking(t_deadline, cur_cursor, old_s.duration_seconds, task_free, task_id=t_uuid, session=old_s)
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
                    _record_daily_work(t_uuid, cand_s, _moved_work_seconds(old_s))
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

                if recover_interrupted:
                    work = _interrupted_work_seconds(orig_sess, run_row, step_row)
                    planned, left, next_cursor = _plan_step_sessions_with_constraints(
                        target_work=work, task_free=task_free, fixed_intervals=fixed_intervals,
                        start_cursor=task_cursor, work_interval=new_work_int, rest_interval=new_rest_int,
                        constraints=constraints, daily_work_used=t_daily_used, local_tz=local_tz,
                    )
                    if s_task_id not in affected_tasks:
                        affected_tasks.append(s_task_id)
                    if left:
                        unplaced_work_items.append((
                            step_row.id, t_uuid, step_row.order_index, work, step_row.title,
                            step_row.expected_output or step_row.title,
                        ))
                        _record_blocking(
                            t_deadline, task_cursor, work, task_free, task_id=t_uuid, blocked_step=step_row.id
                        )
                        continue
                    for start, end, work_secs, rest_secs, duration, segments in planned:
                        adds.append(ProposedSessionAddItem(
                            temp_session_id=f"temp_recovery_{len(adds)}",
                            action="create_session", task_id=s_task_id, step_id=str(step_row.id),
                            source_run_id=str(run_row.id), before=None,
                            after=ProposedSessionAddAfter(
                                step_id=str(step_row.id), start=start, end=end, title=orig_sess.title,
                                session_goal=orig_sess.session_goal, expected_output=orig_sess.expected_output,
                                work_seconds=work_secs, rest_seconds=rest_secs, duration_seconds=duration,
                                micro_task_text=orig_sess.micro_task_text,
                                micro_task_seconds=int(orig_sess.micro_task_seconds or 0),
                                segments=segments,
                            ),
                            reason=f"{trigger_reason}_replacement",
                        ))
                        fixed_intervals.append((start, end, f"recovery:{orig_sess.id}"))
                        _record_daily_work(t_uuid, start, work_secs)
                    task_cursors[t_uuid] = next_cursor
                    continue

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
                    st_ord_p = step_row.order_index if step_row is not None else 0
                    st_title_p = (
                        step_row.title
                        if step_row is not None
                        else (orig_sess.title or "Bước")
                    )
                    st_out_p = (
                        (step_row.expected_output or step_row.title)
                        if step_row is not None
                        else (orig_sess.expected_output or orig_sess.title or "Hoàn thành bước")
                    )
                    unplaced_work_items.append(
                        (
                            orig_sess.step_id,
                            t_uuid,
                            st_ord_p,
                            int(orig_sess.work_seconds),
                            st_title_p,
                            st_out_p,
                        )
                    )
                    _record_blocking(t_deadline, candidate_earliest, dur, task_free, task_id=t_uuid, session=orig_sess)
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
                            work_seconds=_moved_work_seconds(orig_sess),
                            rest_seconds=orig_sess.rest_seconds,
                            duration_seconds=round_up_to_minute_seconds(orig_sess.duration_seconds),
                            micro_task_text=orig_sess.micro_task_text,
                            micro_task_seconds=int(orig_sess.micro_task_seconds or 0),
                            segments=_moved_segments(orig_sess),
                        ),
                        reason="postpone_session_replacement",
                    )
                )
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
                fixed_intervals.append(
                    (candidate_start, candidate_end, f"postpone:{orig_sess.id}")
                )
                _record_daily_work(t_uuid, candidate_start, _moved_work_seconds(orig_sess))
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
            # Chỉ phiên đích bị giới hạn trong ngày yêu cầu. Các phiên sau
            # vẫn được dời dây chuyền sang ngày khác nếu cần (#74).
            target_end = (
                min(requested_day_end, horizon_end)
                if requested_day_end is not None
                and t_uuid not in task_cursors
                and (target_uuid is None or t_uuid == target_uuid)
                else None
            )
            task_free, t_deadline = _task_free_windows(task_row, window_end_override=target_end)
            avail_for_existing = _subtract_blocked_from_free(task_free, fixed_intervals)
            existing_valid = any(fs <= s_start and s_end <= fe for fs, fe in avail_for_existing)
            if trigger_reason == "user_reschedule" and existing_valid:
                existing_valid = _fits_daily_cap(
                    s_start, s_end, sess.work_seconds, constraints.max_daily_work_seconds, t_daily_used
                )

            is_targeted_reschedule = trigger_reason in (
                "checkin_incomplete",
                "checkin_busy",
                "checkin_skipped",
                "missed_start",
                "user_reschedule",
            ) and (target_uuid is None or t_uuid == target_uuid)
            if (
                t_uuid in tasks_with_postponed_replacements
                or (trigger_reason == "missed_start" and t_uuid in task_cursors)
                or (
                    trigger_reason == "user_reschedule"
                    and manual_edits is None
                    and (not (request_text or "").strip() or t_uuid in task_cursors)
                )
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
                        _record_daily_work(t_uuid, candidate_start, _moved_work_seconds(sess))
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

            use_explicit_req_clock = (
                trigger_reason == "user_reschedule"
                and is_targeted_reschedule
                and parsed_req_explicit_clock
                and parsed_req_cursor is not None
                and t_uuid not in explicit_req_time_used
                and t_uuid not in task_cursors
                and parsed_req_cursor >= calc_now + timedelta(minutes=2)
            )
            slot: tuple[datetime, datetime] | None = None
            if use_explicit_req_clock and parsed_req_cursor is not None:
                explicit_req_time_used.add(t_uuid)
                req_start = round_up_to_minute_dt(parsed_req_cursor)
                req_end = req_start + timedelta(seconds=round_up_to_minute_seconds(dur))
                t_start_lim, t_end_lim = _effective_task_bounds(task_row)
                gap_req_td = timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)
                cur_step_ord = (
                    steps_map[sess.step_id].order_index if sess.step_id in steps_map else 0
                )
                def _ns_live_end(ns_row: SessionRow) -> datetime:
                    r_ns = run_by_session.get(ns_row.id)
                    if r_ns is not None and r_ns.ended_at is not None:
                        return _ensure_aware(r_ns.ended_at)
                    return max(_ensure_aware(ns_row.scheduled_end), calc_now)

                prior_in_prog_conflict = any(
                    ns.status == "in_progress"
                    and step_to_task.get(ns.step_id) == t_uuid
                    and (steps_map[ns.step_id].order_index if ns.step_id in steps_map else 0)
                    <= cur_step_ord
                    and _ns_live_end(ns) + gap_req_td > req_start
                    for ns in recent_non_scheduled
                )
                req_hard_ok = (
                    not prior_in_prog_conflict
                    and (t_start_lim is None or req_start >= t_start_lim)
                    and (t_end_lim is None or req_end <= t_end_lim)
                    and (target_end is None or req_end <= target_end)
                    and _fits_daily_cap(
                        req_start, req_end, _moved_work_seconds(sess), constraints.max_daily_work_seconds, t_daily_used
                    )
                    and not any(
                        not (req_end <= b.start or b.end <= req_start)
                        for b in (*ext_google_busy, *manual_busy_items)
                    )
                    and not any(
                        not (req_end + gap_req_td <= fs or fe + gap_req_td <= req_start)
                        for fs, fe, tag in fixed_intervals
                        if not tag.startswith("busy:") and not tag.startswith("manual:")
                    )
                )
                if req_hard_ok:
                    slot = (req_start, req_end)
                    if not any(fs <= req_start and req_end <= fe for fs, fe in task_free):
                        note_outside = "Phiên được đặt theo giờ bạn chọn ngoài khung rảnh thường lệ."
                        if note_outside not in extra_summary_notes:
                            extra_summary_notes.append(note_outside)
                else:
                    candidate_earliest = max(task_cursor, req_start)
            else:
                if (
                    trigger_reason == "user_reschedule"
                    and t_uuid in explicit_req_time_used
                    and existing_valid
                    and s_start >= task_cursor
                    and s_start > calc_now
                    and _fits_daily_cap(
                        s_start, s_end, sess.work_seconds, constraints.max_daily_work_seconds, t_daily_used
                    )
                ):
                    fixed_intervals.append((s_start, s_end, f"session:{sess.id}"))
                    _record_daily_work(t_uuid, s_start, sess.work_seconds)
                    task_cursors[t_uuid] = max(
                        task_cursor,
                        s_end + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS),
                    )
                    continue
                candidate_earliest = task_cursor
                # Khi yêu cầu dời không chỉ định giờ, tìm khe khác sau phiên đích.
                # Các phiên tiếp theo chỉ cần dịch nếu không còn vừa lịch.
                if (
                    is_targeted_reschedule
                    and trigger_reason in ("user_reschedule", "checkin_busy")
                    and parsed_req_cursor is None
                    and t_uuid not in task_cursors
                    and existing_valid
                    and s_start >= task_cursor
                ):
                    candidate_earliest = s_end

            if slot is None:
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
                _record_blocking(t_deadline, candidate_earliest, dur, task_free, task_id=t_uuid, session=sess)
                if s_task_id and s_task_id not in affected_tasks:
                    affected_tasks.append(s_task_id)
                continue

            candidate_start, candidate_end = slot
            if (candidate_start, candidate_end) != (s_start, s_end):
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
            _record_daily_work(t_uuid, candidate_start, _moved_work_seconds(sess))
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

    # Chụp dữ liệu thuần Python cho Waterfall Breakdown & recovery TRƯỚC khi expand_next_horizon gọi db.rollback()
    rep_task_pre: TaskRow | None = target_row
    if rep_task_pre is None and affected_tasks:
        for tid_str in affected_tasks:
            try:
                rep_task_pre = tasks_map.get(UUID(tid_str))
            except ValueError:
                rep_task_pre = None
            if rep_task_pre is not None:
                break
    if rep_task_pre is None and tasks_map:
        rep_task_pre = next(iter(tasks_map.values()))

    rep_task_uuid_snap: UUID | None = rep_task_pre.id if rep_task_pre is not None else None
    rep_avail_snap = _resolve_task_availability(
        rep_task_pre,
        avail_row,
        override_availability=effective_override_availability,
        override_target_task_id=str(target_uuid) if target_uuid is not None else target_task_id,
    )
    rep_start_bound_snap, rep_deadline_snap = _effective_task_bounds(rep_task_pre)
    rep_constraints_snap = _get_constraints(rep_task_uuid_snap, rep_task_pre)
    rep_extra_reqs_snap: list[str] | None = (
        list(rep_task_pre.extra_requirements or []) if rep_task_pre is not None else None
    )
    cancelled_ids_for_snap = {str(c.session_id) for c in cancels}
    step_meta_snap: dict[UUID, tuple[int, str, str]] = {
        st_u: (st_r.order_index, st_r.title, st_r.expected_output or st_r.title)
        for st_u, st_r in steps_map.items()
    }
    movable_work_snap: list[tuple[UUID, UUID | None, int, int, str, str]] = []
    for s_m in movable_sessions:
        if str(s_m.id) in cancelled_ids_for_snap:
            continue
        st_m = steps_map.get(s_m.step_id)
        movable_work_snap.append(
            (
                s_m.step_id,
                step_to_task.get(s_m.step_id),
                st_m.order_index if st_m is not None else 0,
                int(s_m.work_seconds),
                st_m.title if st_m is not None else "Bước",
                (st_m.expected_output or st_m.title) if st_m is not None else "Hoàn thành bước",
            )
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
                    extra_horizon_busy_pairs.append((b.start, b.end))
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
            for idx_p, (st_row, target_work) in enumerate(pending_unscheduled_steps):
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
                    unplaced_work_items.append(
                        (
                            st_row.id,
                            target_row_id,
                            st_row.order_index,
                            target_work,
                            st_row.title,
                            st_row.expected_output or st_row.title,
                        )
                    )
                    if t_deadline is not None and window_limit >= t_deadline:
                        for st_rem, rem_target_work in pending_unscheduled_steps[idx_p + 1 :]:
                            unplaced_work_items.append(
                                (
                                    st_rem.id,
                                    target_row_id,
                                    st_rem.order_index,
                                    rem_target_work,
                                    st_rem.title,
                                    st_rem.expected_output or st_rem.title,
                                )
                            )
                    _record_blocking(t_deadline, step_cursor, target_work, task_free, task_id=target_row_id, blocked_step=st_row.id)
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
            for idx_s, st_item in enumerate(steps_to_add):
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
                    unplaced_work_items.append(
                        (
                            UUID(st_item.step_id),
                            target_row_id,
                            st_item.order_index,
                            target_work,
                            st_item.title,
                            st_item.expected_output or st_item.title,
                        )
                    )
                    if t_deadline is not None and window_limit >= t_deadline:
                        for st_next in steps_to_add[idx_s + 1 :]:
                            next_work = calculate_buffered_work(
                                st_next.estimated_base_seconds, new_buffer
                            )
                            unplaced_work_items.append(
                                (
                                    UUID(st_next.step_id),
                                    target_row_id,
                                    st_next.order_index,
                                    next_work,
                                    st_next.title,
                                    st_next.expected_output or st_next.title,
                                )
                            )
                    _record_blocking(t_deadline, step_cursor, target_work, task_free, task_id=target_row_id, blocked_step=UUID(st_item.step_id))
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
        moves
        or adds
        or cancels
        or steps_to_add
        or steps_to_skip
        or proposed_time_constraint is not None
        or proposed_availability is not None
        or (trigger_reason == "settings_change" and str(target_uuid) in effective_allowed)
    ):
        affected_tasks.insert(0, str(target_uuid))
    if not affected_tasks and trigger_reason == "settings_change" and effective_allowed:
        affected_tasks.extend(effective_allowed)

    changes = ProposedChanges(
        sessions_to_move=moves,
        sessions_to_add=adds,
        sessions_to_cancel=cancels,
        steps_to_add=steps_to_add,
        steps_to_skip=steps_to_skip,
        proposed_time_constraint=proposed_time_constraint,
        proposed_availability=proposed_availability,
        next_horizon_from=horizon_from_dt,
        next_horizon_to=horizon_to_dt,
    )
    if (
        trigger_reason == "user_reschedule"
        and (manual_edits is not None or parsed_req_cursor is not None)
        and not blocking_reasons
        and not _has_schedule_diff(changes)
    ):
        raise AppError(
            status_code=409,
            code="INVALID_STATE_TRANSITION",
            message="Lịch đã ở đúng thời gian yêu cầu. Không có thay đổi cần áp dụng.",
            next_action="rebuild_and_review",
        )
    if recover_interrupted and not blocking_reasons and not _has_schedule_diff(changes):
        _add_blocking_reason("NO_REMAINING_WORK", "Không còn phiên cần xếp lại từ lần báo tiến độ này.")
    horizon_preview = (
        {
            "expanded_steps_count": expanded_steps_count,
            "added_sessions_count": len(adds),
            "unexpanded_scope": remaining_unexpanded_scope,
        }
        if trigger_reason == "expand_next_horizon"
        else None
    )

    # Tính Waterfall Breakdown 4 tầng + gợi ý hồi phục hoàn toàn từ snapshot thuần Python (an toàn sau AI rollback)
    _work_add_reasons = (
        "expand_next_horizon",
        "resegmented_by_settings_change",
        "postpone_session_replacement",
        "checkin_busy_replacement",
        "checkin_incomplete_replacement",
    )
    is_horizon_window = (
        trigger_reason == "expand_next_horizon"
        and horizon_from_dt is not None
        and horizon_to_dt is not None
    )
    if is_horizon_window:
        assert horizon_from_dt is not None and horizon_to_dt is not None
        b_start = horizon_from_dt
        b_end = horizon_to_dt
    else:
        b_start = (
            max(calc_now, rep_start_bound_snap)
            if rep_start_bound_snap is not None
            else calc_now
        )
        b_end = (
            min(horizon_end, rep_deadline_snap)
            if rep_deadline_snap is not None else horizon_end
        )
    # Dùng chung phạm vi cho tổng giờ, lý do thiếu và gợi ý. Với nhiều
    # phiên, các phiên nối tiếp vẫn dùng quỹ đến hạn chót của công việc.
    if requested_day_end is not None and parsed_req_cursor is not None:
        b_start = max(b_start, parsed_req_cursor if parsed_req_explicit_clock else initial_cursor)
        if len(movable_work_snap) == 1:
            b_end = min(b_end, requested_day_end)
        extra_summary_notes.append(
            f"Quỹ giờ rảnh tính từ {b_start.astimezone(local_tz):%H:%M ngày %d/%m} "
            f"đến {max(b_start, b_end).astimezone(local_tz):%H:%M ngày %d/%m}."
        )
    if b_end <= b_start:
        raw_i0 = []
    elif rep_avail_snap is not None:
        raw_i0 = compute_raw_free_intervals(
            rep_avail_snap,
            b_start,
            b_end,
            task_id=str(rep_task_uuid_snap) if rep_task_uuid_snap is not None else None,
        )
    else:
        raw_i0 = [(b_start, b_end)]
    ext_busy_pairs = (
        [(b.start, b.end) for b in ext_google_busy]
        + extra_horizon_busy_pairs
        + [(b.start, b.end) for b in manual_busy_items]
    )
    scope_buffered_secs = (
        (0 if is_horizon_window else sum(item[3] for item in movable_work_snap))
        + sum(int(a.after.work_seconds) for a in adds if a.reason in _work_add_reasons)
        + sum(item[3] for item in unplaced_work_items)
    )
    eff_buf_val = max(1.0, float(new_buffer))
    scope_base_secs = (
        math.floor(scope_buffered_secs / eff_buf_val) if scope_buffered_secs > 0 else 0
    )
    # Với cùng một task, dùng ngân sách trước khi xếp thử. Khoảng nghỉ giữa
    # các phiên đang dời chỉ là ràng buộc, không phải công việc còn thiếu.
    single_scope = (
        all(item[1] == rep_task_uuid_snap for item in movable_work_snap + unplaced_work_items)
        and all(str(a.task_id) == str(rep_task_uuid_snap) for a in adds)
    )
    budget_start = b_start if requested_day_end is not None else max(initial_cursor, b_start)
    if blocked_work and single_scope and manual_edits is None:
        budget_windows = _subtract_blocked_from_free(
            [(max(start, budget_start), end) for start, end in raw_i0 if end > budget_start],
            [(s, e, "busy:external") for s, e in ext_busy_pairs]
            + [(s, e, "fixed") for s, e in base_other_fixed_intervals],
        )
        deficit_seconds = max(0, scope_buffered_secs - available_seconds(budget_windows))
    else:
        deficit_seconds = shortage_seconds(blocked_work)
    is_infeasible = bool(blocking_reasons)
    breakdown = compute_time_budget_breakdown(
        raw_free_intervals=raw_i0,
        external_busy_intervals=ext_busy_pairs,
        fixed_session_intervals=base_other_fixed_intervals,
        min_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
        work_interval_seconds=max(1, new_work_int),
        constraints=rep_constraints_snap,
        local_tz=local_tz,
        base_work_seconds=scope_base_secs,
        buffered_work_seconds=scope_buffered_secs,
        buffer_multiplier=eff_buf_val,
        deficit_seconds=deficit_seconds,
        unscheduled_seconds=sum(item.work_seconds for item in blocked_work),
        status="infeasible" if is_infeasible else "feasible",
        extra_summary_notes=extra_summary_notes,
    )

    earliest_feasible_end_at: datetime | None = None
    suggested_extra_free_per_day: int | None = None
    suggestion_day_count: int | None = None
    if deficit_seconds > 0 and rep_avail_snap is not None:
        pseudo_pref = UserPreference(
            revision=1,
            effective_revision=1,
            work_interval_seconds=max(1, new_work_int),
            rest_interval_seconds=max(0, new_rest_int),
            micro_task_seconds=max(0, new_micro_sec),
            reminder_offsets=[900, 600, 300],
            buffer_multiplier=min(2.0, max(1.0, eff_buf_val)),
            reminder_style="gentle",
        )
        tz_str = getattr(local_tz, "key", None) or "Asia/Ho_Chi_Minh"
        day_count = count_suggestion_days(raw_i0, budget_start, local_tz) if single_scope else 0
        if day_count:
            _, _, _, gross = build_session_segments(
                deficit_seconds, pseudo_pref.work_interval_seconds, pseudo_pref.rest_interval_seconds
            )
            suggestion_day_count = day_count
            suggested_extra_free_per_day = math.ceil(gross / day_count)
        try:
            # Ước lượng mốc hoàn thành khả thi sớm nhất dựa trên khối lượng cần xếp và quỹ giờ rảnh
            step_work_map: dict[UUID, tuple[int, int, str, str]] = {}
            def _merge_step_work(
                st_id_s: UUID,
                t_id_s: UUID | None,
                st_ord_s: int,
                w_s: int,
                st_title_s: str,
                st_out_s: str,
            ) -> None:
                if rep_task_uuid_snap is not None and t_id_s != rep_task_uuid_snap:
                    return
                prev_entry = step_work_map.get(st_id_s)
                if prev_entry is None:
                    step_work_map[st_id_s] = (st_ord_s, w_s, st_title_s, st_out_s)
                else:
                    step_work_map[st_id_s] = (
                        prev_entry[0],
                        prev_entry[1] + w_s,
                        prev_entry[2],
                        prev_entry[3],
                    )

            if not is_horizon_window:
                for st_id_s, t_id_s, st_ord_s, w_s, st_title_s, st_out_s in movable_work_snap:
                    _merge_step_work(st_id_s, t_id_s, st_ord_s, w_s, st_title_s, st_out_s)
            for st_id_u, t_id_u, st_ord_u, w_u, st_title_u, st_out_u in unplaced_work_items:
                _merge_step_work(st_id_u, t_id_u, st_ord_u, w_u, st_title_u, st_out_u)
            add_step_meta_by_id = {st_a.step_id: st_a for st_a in steps_to_add}
            for a_item in adds:
                if a_item.reason not in _work_add_reasons:
                    continue
                try:
                    a_task_u = UUID(str(a_item.task_id)) if a_item.task_id else None
                except ValueError:
                    a_task_u = None
                if rep_task_uuid_snap is not None and a_task_u != rep_task_uuid_snap:
                    continue
                try:
                    a_step_u = UUID(str(a_item.after.step_id))
                except ValueError:
                    continue
                w_add = int(a_item.after.work_seconds)
                if a_step_u in step_work_map:
                    prev_entry = step_work_map[a_step_u]
                    step_work_map[a_step_u] = (
                        prev_entry[0],
                        prev_entry[1] + w_add,
                        prev_entry[2],
                        prev_entry[3],
                    )
                else:
                    if a_step_u in step_meta_snap:
                        s_ord_a, s_title_a, s_out_a = step_meta_snap[a_step_u]
                    elif str(a_step_u) in add_step_meta_by_id:
                        st_add_obj = add_step_meta_by_id[str(a_step_u)]
                        s_ord_a = st_add_obj.order_index
                        s_title_a = st_add_obj.title
                        s_out_a = st_add_obj.expected_output or st_add_obj.title
                    else:
                        s_ord_a = len(step_work_map) + 100
                        s_title_a = a_item.after.title or "Bước làm việc"
                        s_out_a = a_item.after.expected_output or s_title_a
                    step_work_map[a_step_u] = (s_ord_a, w_add, s_title_a, s_out_a)
            recovery_steps: list[CandidateStep] = []
            for idx_st, (_st_u, (_st_ord, w_secs, st_title_s, st_out_s)) in enumerate(
                sorted(step_work_map.items(), key=lambda kv: kv[1][0])
            ):
                if w_secs <= 0:
                    continue
                base_est = max(60, math.ceil(w_secs / eff_buf_val))
                recovery_steps.append(
                    CandidateStep(
                        client_step_key=f"step-{idx_st + 1}",
                        title=st_title_s,
                        expected_output=st_out_s,
                        order_index=idx_st,
                        estimated_base_seconds=base_est,
                        remaining_base_seconds=base_est,
                        buffer_multiplier=min(2.0, max(1.0, eff_buf_val)),
                        estimate_source="user_confirmed",
                        status="pending",
                    )
                )
            if recovery_steps:
                fixed_schemas = [
                    TaskSessionSchema(
                        session_id=f"fixed-{idx_f}",
                        step_id=f"fixed-step-{idx_f}",
                        scheduled_start=f_s,
                        scheduled_end=f_e,
                        micro_task_text="Phiên cố định",
                        micro_task_seconds=0,
                        work_seconds=max(1, int((f_e - f_s).total_seconds())),
                        rest_seconds=0,
                        segments=[
                            SessionSegment(
                                order_index=0,
                                kind="work",
                                duration_seconds=max(1, int((f_e - f_s).total_seconds())),
                            )
                        ],
                        duration_seconds=max(1, int((f_e - f_s).total_seconds())),
                        schedule_revision=1,
                        status="scheduled",
                        start_state="waiting",
                        start_decision_due_at=f_s + timedelta(seconds=900),
                    )
                    for idx_f, (f_s, f_e) in enumerate(base_other_fixed_intervals)
                    if f_e > f_s
                ]
                manual_busy_schemas = [
                    ManualBusyInterval(
                        client_interval_id=f"ext-{idx_b}",
                        start_at=b_s,
                        end_at=b_e,
                    )
                    for idx_b, (b_s, b_e) in enumerate(ext_busy_pairs)
                    if b_e > b_s
                ]
                earliest_feasible_end_at = find_earliest_feasible_end_at(
                    recovery_steps,
                    rep_avail_snap,
                    fixed_schemas,
                    budget_start,
                    pseudo_pref,
                    calendar_context=None,
                    manual_busy=manual_busy_schemas,
                    min_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
                    max_search_days=90,
                    extra_requirements=rep_extra_reqs_snap,
                    input_timezone=tz_str,
                    task_id=str(rep_task_uuid_snap) if rep_task_uuid_snap is not None else None,
                )
        except Exception:  # noqa: BLE001
            earliest_feasible_end_at = None

    if requested_day_end is not None and earliest_feasible_end_at is not None:
        if earliest_feasible_end_at > requested_day_end and len(movable_work_snap) == 1:
            earliest_feasible_end_at = None

    if is_infeasible:
        feasibility = FeasibilityData(
            status="infeasible",
            confirmable=False,
            deficit_seconds=deficit_seconds,
            required_seconds=scope_buffered_secs,
            suggestion_day_count=suggestion_day_count,
            blocking_details=[item.detail for item in blocked_work],
            blocking_reasons=blocking_reasons,
            next_horizon_preview=horizon_preview,
            breakdown=breakdown,
            earliest_feasible_end_at=earliest_feasible_end_at,
            suggested_extra_free_seconds_per_day=suggested_extra_free_per_day,
        )
        explanation = (
            "Không đủ khung giờ rảnh khả dụng trước hạn chót hoặc có ràng buộc xung đột để xếp lại toàn bộ các phiên. "
            "Mình giữ nguyên lịch cũ để bạn điều chỉnh lại khung giờ hoặc hạn chót."
        )
    else:
        unchanged = trigger_reason == "user_reschedule" and not _has_schedule_diff(changes)
        feasibility = FeasibilityData(
            status="feasible",
            confirmable=not unchanged,
            deficit_seconds=0,
            required_seconds=scope_buffered_secs,
            blocking_reasons=[],
            next_horizon_preview=horizon_preview,
            breakdown=breakdown,
            earliest_feasible_end_at=None,
            suggested_extra_free_seconds_per_day=None,
        )
        if unchanged:
            explanation = "Lịch hiện tại đã phù hợp. Hãy chọn giờ khác nếu bạn muốn dời phiên."
        elif trigger_reason == "settings_change" and not _has_schedule_diff(changes):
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

"""Đọc revision nguồn DB, nạp khoảng bận Google/rảnh khả dụng và tìm slot UF6."""

from __future__ import annotations

import logging
import re
import zoneinfo
from datetime import UTC, date, datetime, time, timedelta
from typing import Any, Literal
from uuid import UUID

from sqlalchemy import and_, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import (
    CalendarConnection,
    CalendarEventLink,
    PlanningContext,
)
from app.models.execution import SessionRun
from app.models.planning import ScheduleVersion as ScheduleVersionRow
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.availability import DateOverride, DraftAvailability, LocalInterval, WeeklyRule
from app.schemas.common import (
    FieldError,
    SessionSegment,
)
from app.schemas.reschedule import (
    TimelineGoogleBusyItem,
)
from app.services.planning.durations import (
    fit_session_to_slot,
    round_up_to_minute_dt,
    round_up_to_minute_seconds,
)
from app.services.planning.scheduling import (
    ExtraSchedulingConstraints,
    _intersect_preferred_windows,
    _split_intervals_by_local_day,
    parse_extra_requirements,
)
from app.services.reschedule._facade import datetime_cls
from app.services.reschedule.constants import (
    STANDARD_INTER_SESSION_GAP_SECONDS,
    TERMINAL_PARENT_STATUSES,
    SourceRevisions,
)

logger = logging.getLogger(__name__)

def _current_utc_now(now: datetime | None = None) -> datetime:
    return (now or datetime_cls().now(UTC)).astimezone(UTC)


def _ensure_aware(dt: datetime) -> datetime:
    return dt if dt.utcoffset() is not None else dt.replace(tzinfo=UTC)


def _scheduled_parent_active_clause():
    """Chỉ giữ phiên scheduled có Step và Task chưa kết thúc (giữ nguyên phiên đã chạy)."""
    return or_(
        SessionRow.status != "scheduled",
        and_(
            StepRow.status.notin_(TERMINAL_PARENT_STATUSES),
            TaskRow.status.notin_(TERMINAL_PARENT_STATUSES),
        ),
    )


def _is_scheduled_session_parent_active(
    step: StepRow | None,
    task: TaskRow | None,
) -> bool:
    """Kiểm tra in-memory Step và Task của phiên scheduled đều chưa kết thúc."""
    if step is not None and step.status in TERMINAL_PARENT_STATUSES:
        return False
    if task is not None and task.status in TERMINAL_PARENT_STATUSES:
        return False
    return True


def _parse_iso_dt(value: Any) -> datetime | None:
    if isinstance(value, datetime):
        return _ensure_aware(value)
    if isinstance(value, str) and value:
        try:
            parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return _ensure_aware(parsed)
        except ValueError:
            return None
    return None


def _uuid_or_404(raw_id: str, message: str = "Không tìm thấy tài nguyên.") -> UUID:
    try:
        return UUID(str(raw_id))
    except (ValueError, TypeError) as exc:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message=message,
            next_action="reload",
        ) from exc


def _validation_error(message: str, field_path: str = "body") -> AppError:
    return AppError(
        status_code=422,
        code="VALIDATION_ERROR",
        message=message,
        field_errors=[FieldError(field_path=field_path, message=message)],
        next_action="fix_fields",
    )


async def _get_current_schedule_revision(db: AsyncSession, owner: UUID) -> int:
    max_ver = await db.scalar(
        select(ScheduleVersionRow.version_number)
        .where(ScheduleVersionRow.user_id == owner)
        .order_by(ScheduleVersionRow.version_number.desc())
        .limit(1)
    )
    if max_ver is not None:
        return int(max_ver)
    max_sess_rev = await db.scalar(
        select(SessionRow.schedule_revision)
        .where(SessionRow.user_id == owner)
        .order_by(SessionRow.schedule_revision.desc())
        .limit(1)
    )
    return int(max_sess_rev) if max_sess_rev is not None else 0


async def _compute_db_source_revisions(
    db: AsyncSession,
    owner: UUID,
    *,
    target_task_id: str | None = None,
    allowed_task_ids: list[str] | None = None,
    fallback_revisions: SourceRevisions | None = None,
) -> tuple[SourceRevisions, dict[str, bool]]:
    """Đọc các revision nguồn thực tế từ DB và đánh dấu trường nào có bản ghi thực trong DB."""
    present: dict[str, bool] = {
        "task": False,
        "schedule": False,
        "availability": False,
        "settings": False,
        "calendar": False,
    }

    # 1. Schedule revision
    ver_row = await db.scalar(
        select(ScheduleVersionRow.version_number)
        .where(ScheduleVersionRow.user_id == owner)
        .order_by(ScheduleVersionRow.version_number.desc())
        .limit(1)
    )
    sess_rev = await db.scalar(
        select(SessionRow.schedule_revision)
        .where(SessionRow.user_id == owner)
        .order_by(SessionRow.schedule_revision.desc())
        .limit(1)
    )
    if ver_row is not None or sess_rev is not None:
        present["schedule"] = True
        schedule_rev = max(int(ver_row or 0), int(sess_rev or 0))
    else:
        schedule_rev = fallback_revisions.schedule if fallback_revisions else 0

    # 2. Task revision
    task_rev: int | None = None
    if target_task_id:
        try:
            t_uuid = UUID(str(target_task_id))
            t_row = await db.scalar(
                select(TaskRow).where(TaskRow.id == t_uuid, TaskRow.user_id == owner)
            )
            if t_row is not None:
                present["task"] = True
                task_rev = int(t_row.revision)
        except ValueError:
            pass
    if task_rev is None and allowed_task_ids:
        valid_uuids: list[UUID] = []
        for tid in allowed_task_ids:
            try:
                valid_uuids.append(UUID(str(tid)))
            except ValueError:
                continue
        if valid_uuids:
            t_rows = (
                await db.scalars(
                    select(TaskRow).where(
                        TaskRow.user_id == owner,
                        TaskRow.id.in_(valid_uuids),
                    )
                )
            ).all()
            if t_rows:
                present["task"] = True
                task_rev = max(int(r.revision) for r in t_rows)
    if task_rev is None:
        latest_task_rev = await db.scalar(
            select(TaskRow.revision)
            .where(TaskRow.user_id == owner)
            .order_by(TaskRow.revision.desc())
            .limit(1)
        )
        if latest_task_rev is not None:
            present["task"] = True
            task_rev = int(latest_task_rev)
        else:
            task_rev = fallback_revisions.task if fallback_revisions else 0

    # 3. Availability revision
    avail_row = await db.scalar(
        select(AvailabilityRow)
        .where(AvailabilityRow.user_id == owner)
        .order_by(AvailabilityRow.revision.desc())
        .limit(1)
    )
    if avail_row is not None:
        present["availability"] = True
        avail_rev = int(avail_row.revision) if avail_row.confirmed_at is not None else 0
    else:
        avail_rev = fallback_revisions.availability if fallback_revisions else 0

    # 4. Settings revision
    pref_row = await db.scalar(
        select(UserPreferenceRow).where(UserPreferenceRow.user_id == owner)
    )
    if pref_row is not None:
        present["settings"] = True
        settings_rev = int(pref_row.effective_revision)
    else:
        settings_rev = fallback_revisions.settings if fallback_revisions else 1

    # 5. Calendar revision
    ctx_rev = await db.scalar(
        select(PlanningContext.revision)
        .where(PlanningContext.user_id == owner)
        .order_by(PlanningContext.created_at.desc())
        .limit(1)
    )
    conn_rev = await db.scalar(
        select(CalendarConnection.revision)
        .where(CalendarConnection.user_id == owner)
        .order_by(CalendarConnection.created_at.desc())
        .limit(1)
    )
    if ctx_rev is not None:
        present["calendar"] = True
        calendar_rev = int(ctx_rev)
    elif conn_rev is not None:
        present["calendar"] = True
        calendar_rev = int(conn_rev)
    else:
        calendar_rev = fallback_revisions.calendar if fallback_revisions else 0

    return (
        SourceRevisions(
            task=task_rev,
            schedule=schedule_rev,
            availability=avail_rev,
            settings=settings_rev,
            calendar=calendar_rev,
        ),
        present,
    )


_PROPLAN_GOOGLE_EVENT_ID_RE = re.compile(r"^session[0-9a-f]{32}(?:v\d+)?$")


def _is_proplan_google_event(
    event_id: str | None,
    proactive_event_ids: set[str],
) -> bool:
    """Kiểm tra google_event_id có thuộc sự kiện do ProPlan VA tạo hay không (BUG-02)."""
    if not event_id:
        return False
    clean = str(event_id).strip()
    return bool(clean) and (
        clean in proactive_event_ids or bool(_PROPLAN_GOOGLE_EVENT_ID_RE.match(clean))
    )


async def _load_external_and_manual_busy_items(
    db: AsyncSession,
    owner: UUID,
    from_time: datetime,
    to_time: datetime,
) -> tuple[
    list[TimelineGoogleBusyItem],
    list[TimelineGoogleBusyItem],
    Literal["ok", "stale", "unavailable"],
    datetime | None,
]:
    """Đọc tách biệt khoảng bận Google ngoại vi (đã lọc link ProPlan trên event_snapshots) và manual_busy_intervals (BUG-02)."""
    conn_states = (
        await db.scalars(
            select(CalendarConnection.connection_state).where(
                CalendarConnection.user_id == owner
            )
        )
    ).all()
    all_disconnected = bool(conn_states) and all(state == "disconnected" for state in conn_states)

    latest_ctx = await db.scalar(
        select(PlanningContext)
        .where(PlanningContext.user_id == owner)
        .order_by(PlanningContext.created_at.desc(), PlanningContext.id.desc())
        .limit(1)
    )
    valid_ctx = await db.scalar(
        select(PlanningContext)
        .where(
            PlanningContext.user_id == owner,
            PlanningContext.sync_state.in_(("valid", "ok", "synced")),
        )
        .order_by(PlanningContext.created_at.desc(), PlanningContext.id.desc())
        .limit(1)
    )

    if all_disconnected:
        manual_only: list[TimelineGoogleBusyItem] = []
        if valid_ctx is not None:
            raw_manual_dc = (
                valid_ctx.manual_busy_intervals
                if isinstance(valid_ctx.manual_busy_intervals, list)
                else []
            )
            raw_busy_dc = (
                valid_ctx.busy_intervals
                if isinstance(valid_ctx.busy_intervals, list)
                else []
            )
            seen_manual_dc: set[str] = set()
            seen_manual_dc_spans: set[tuple[datetime, datetime]] = set()

            def _append_manual_dc(
                item: dict[str, Any], idx: int, fallback_id: str | None = None
            ) -> None:
                start_dt = _parse_iso_dt(item.get("start") or item.get("start_at"))
                end_dt = _parse_iso_dt(item.get("end") or item.get("end_at"))
                if start_dt is None or end_dt is None:
                    return
                if end_dt <= from_time or start_dt >= to_time:
                    return
                raw_mid = str(
                    fallback_id
                    or item.get("client_interval_id")
                    or item.get("id")
                    or f"manual_busy_{idx + 1}"
                )
                ev_id = raw_mid if raw_mid.startswith("manual:") else f"manual:{raw_mid}"
                span = (start_dt.astimezone(UTC), end_dt.astimezone(UTC))
                if ev_id in seen_manual_dc or span in seen_manual_dc_spans:
                    return
                seen_manual_dc.add(ev_id)
                seen_manual_dc_spans.add(span)
                manual_only.append(
                    TimelineGoogleBusyItem(
                        kind="google_busy",
                        event_id=ev_id,
                        title=str(item.get("title") or "Bận nhập tay"),
                        start=start_dt,
                        end=end_dt,
                        is_locked=True,
                        is_movable=False,
                    )
                )

            for idx, item in enumerate(raw_manual_dc):
                if isinstance(item, dict):
                    _append_manual_dc(item, idx)
            for idx, item in enumerate(raw_busy_dc):
                if not isinstance(item, dict):
                    continue
                raw_src = item.get("source")
                src: dict[str, Any] = raw_src if isinstance(raw_src, dict) else {}
                if src.get("kind") == "manual":
                    _append_manual_dc(item, idx, fallback_id=src.get("client_interval_id"))
        return [], manual_only, "ok", None

    if latest_ctx is None and valid_ctx is None:
        conn = await db.scalar(
            select(CalendarConnection)
            .where(CalendarConnection.user_id == owner)
            .order_by(CalendarConnection.created_at.desc())
            .limit(1)
        )
        fetched_at = conn.last_successful_sync_at if conn is not None else None
        return [], [], "ok", fetched_at

    cal_status: Literal["ok", "stale", "unavailable"] = "ok"
    if latest_ctx is not None:
        if latest_ctx.coverage_state == "degraded" or latest_ctx.sync_state in ("error", "failed"):
            cal_status = "unavailable"
        elif latest_ctx.sync_state == "stale":
            cal_status = "stale"

    external_google_busy: list[TimelineGoogleBusyItem] = []
    manual_busy_items: list[TimelineGoogleBusyItem] = []
    seen_google_ids: set[str] = set()
    seen_manual_ids: set[str] = set()
    seen_manual_spans: set[tuple[datetime, datetime]] = set()

    if valid_ctx is not None:
        proactive_event_ids: set[str] = {
            str(eid).strip()
            for eid in (
                await db.scalars(
                    select(CalendarEventLink.google_event_id).where(
                        CalendarEventLink.user_id == owner,
                        CalendarEventLink.google_event_id.is_not(None),
                    )
                )
            ).all()
            if isinstance(eid, str) and eid.strip()
        }

        def _append_manual(item: dict[str, Any], idx: int, fallback_id: str | None = None) -> None:
            start_dt = _parse_iso_dt(item.get("start") or item.get("start_at"))
            end_dt = _parse_iso_dt(item.get("end") or item.get("end_at"))
            if start_dt is None or end_dt is None or end_dt <= from_time or start_dt >= to_time:
                return
            raw_mid = str(
                fallback_id
                or item.get("client_interval_id")
                or item.get("id")
                or f"manual_busy_{idx + 1}"
            )
            ev_id = raw_mid if raw_mid.startswith("manual:") else f"manual:{raw_mid}"
            span = (start_dt.astimezone(UTC), end_dt.astimezone(UTC))
            if ev_id in seen_manual_ids or span in seen_manual_spans:
                return
            seen_manual_ids.add(ev_id)
            seen_manual_spans.add(span)
            manual_busy_items.append(
                TimelineGoogleBusyItem(
                    kind="google_busy",
                    event_id=ev_id,
                    title=str(item.get("title") or "Bận nhập tay"),
                    start=start_dt,
                    end=end_dt,
                    is_locked=True,
                    is_movable=False,
                )
            )

        raw_manual = (
            valid_ctx.manual_busy_intervals
            if isinstance(valid_ctx.manual_busy_intervals, list)
            else []
        )
        for idx, item in enumerate(raw_manual):
            if isinstance(item, dict):
                _append_manual(item, idx)

        raw_snapshots = (
            valid_ctx.event_snapshots if isinstance(valid_ctx.event_snapshots, list) else []
        )
        raw_busy = (
            valid_ctx.busy_intervals if isinstance(valid_ctx.busy_intervals, list) else []
        )

        if raw_snapshots:
            # Ưu tiên tuyệt đối event_snapshots chưa gộp để lọc sạch link ProPlan mà vẫn bảo toàn lịch họp thật liền kề
            for idx, item in enumerate(raw_snapshots):
                if not isinstance(item, dict):
                    continue
                start_dt = _parse_iso_dt(item.get("start") or item.get("start_at"))
                end_dt = _parse_iso_dt(item.get("end") or item.get("end_at"))
                if start_dt is None or end_dt is None:
                    continue
                if end_dt <= from_time or start_dt >= to_time:
                    continue
                ev_id = str(
                    item.get("event_id")
                    or item.get("google_event_id")
                    or item.get("id")
                    or f"gcal_event_{idx + 1}"
                )
                if _is_proplan_google_event(ev_id, proactive_event_ids):
                    continue
                if ev_id in seen_google_ids:
                    continue
                seen_google_ids.add(ev_id)
                external_google_busy.append(
                    TimelineGoogleBusyItem(
                        kind="google_busy",
                        event_id=ev_id,
                        title=str(item.get("title") or item.get("summary") or "Busy"),
                        start=start_dt,
                        end=end_dt,
                        is_locked=bool(item.get("is_locked", True)),
                        is_movable=bool(item.get("is_movable", False)),
                    )
                )
            # Nạp bổ sung manual intervals nếu chỉ nằm trong busy_intervals (chưa có ở manual_busy_intervals)
            if not raw_manual:
                for idx, item in enumerate(raw_busy):
                    if not isinstance(item, dict):
                        continue
                    raw_src = item.get("source")
                    src: dict[str, Any] = raw_src if isinstance(raw_src, dict) else {}
                    if src.get("kind") == "manual":
                        _append_manual(item, idx, fallback_id=src.get("client_interval_id"))
        else:
            # Fallback sang busy_intervals khi event_snapshots rỗng (legacy/test context)
            for idx, item in enumerate(raw_busy):
                if not isinstance(item, dict):
                    continue
                raw_src = item.get("source")
                src: dict[str, Any] = raw_src if isinstance(raw_src, dict) else {}
                src_kind = src.get("kind")
                if src_kind == "manual":
                    _append_manual(item, idx, fallback_id=src.get("client_interval_id"))
                    continue
                if src_kind == "confirmed_session":
                    continue
                start_dt = _parse_iso_dt(item.get("start") or item.get("start_at"))
                end_dt = _parse_iso_dt(item.get("end") or item.get("end_at"))
                if start_dt is None or end_dt is None:
                    continue
                if end_dt <= from_time or start_dt >= to_time:
                    continue
                src_ev_id = src.get("google_event_id") if src_kind == "calendar_event" else None
                ev_id = str(
                    src_ev_id
                    or item.get("event_id")
                    or item.get("source_event_id")
                    or item.get("google_event_id")
                    or item.get("id")
                    or f"gcal_busy_{idx + 1}"
                )
                if _is_proplan_google_event(src_ev_id or ev_id, proactive_event_ids):
                    continue
                if ev_id in seen_google_ids:
                    continue
                seen_google_ids.add(ev_id)
                external_google_busy.append(
                    TimelineGoogleBusyItem(
                        kind="google_busy",
                        event_id=ev_id,
                        title=str(item.get("title") or item.get("summary") or "Busy"),
                        start=start_dt,
                        end=end_dt,
                        is_locked=True,
                        is_movable=False,
                    )
                )

    fetched_at = (
        valid_ctx.fetched_at
        if valid_ctx is not None
        else (latest_ctx.fetched_at if latest_ctx is not None else None)
    )
    return external_google_busy, manual_busy_items, cal_status, fetched_at


async def _load_google_busy_items(
    db: AsyncSession,
    owner: UUID,
    from_time: datetime,
    to_time: datetime,
) -> tuple[list[TimelineGoogleBusyItem], Literal["ok", "stale", "unavailable"], datetime | None]:
    """Đọc các khoảng bận Google Calendar (đã lọc ProPlan) và manual_busy_intervals từ PlanningContext valid gần nhất."""
    ext_google, manual_busy, cal_status, fetched_at = await _load_external_and_manual_busy_items(
        db, owner, from_time, to_time
    )
    return [*ext_google, *manual_busy], cal_status, fetched_at


async def _load_live_session_intervals_with_runs(
    db: AsyncSession,
    owner: UUID,
    *,
    min_start: datetime,
    max_end: datetime,
    gap_td: timedelta,
    ref_now: datetime,
    excluded_ids: set[UUID],
) -> list[tuple[datetime, datetime]]:
    """Nạp khoảng chiếm dụng thực tế của các phiên live (gắn SessionRun cho in_progress/completed/incomplete)."""
    gap_cutoff = ref_now - gap_td
    live_stmt = (
        select(SessionRow)
        .join(StepRow, StepRow.id == SessionRow.step_id)
        .join(TaskRow, TaskRow.id == StepRow.task_id)
        .where(
            SessionRow.user_id == owner,
            SessionRow.status.notin_(("cancelled", "skipped")),
            SessionRow.scheduled_end > min_start - timedelta(hours=1),
            SessionRow.scheduled_start < max_end + timedelta(hours=1),
            _scheduled_parent_active_clause(),
        )
        .execution_options(populate_existing=True)
    )
    if excluded_ids:
        live_stmt = live_stmt.where(SessionRow.id.notin_(excluded_ids))
    live_rows_map: dict[UUID, SessionRow] = {
        s.id: s for s in (await db.scalars(live_stmt)).all()
    }

    # Truy vấn thêm các SessionRun hoạt động/kết thúc gần cửa sổ đề xuất để bắt cả phiên làm sớm/trễ ngoài ±1h
    direct_runs = list(
        (
            await db.scalars(
                select(SessionRun)
                .where(
                    SessionRun.user_id == owner,
                    (
                        (SessionRun.ended_at > min_start - gap_td)
                        & (SessionRun.started_at < max_end + gap_td)
                    )
                    | SessionRun.run_state.in_(("running", "paused")),
                )
                .execution_options(populate_existing=True)
            )
        ).all()
    )
    extra_sess_ids = {
        r.session_id
        for r in direct_runs
        if r.session_id not in live_rows_map and r.session_id not in excluded_ids
    }
    if extra_sess_ids:
        extra_stmt = (
            select(SessionRow)
            .join(StepRow, StepRow.id == SessionRow.step_id)
            .join(TaskRow, TaskRow.id == StepRow.task_id)
            .where(
                SessionRow.user_id == owner,
                SessionRow.id.in_(extra_sess_ids),
                SessionRow.status.notin_(("cancelled", "skipped")),
                _scheduled_parent_active_clause(),
            )
            .execution_options(populate_existing=True)
        )
        for s_ext in (await db.scalars(extra_stmt)).all():
            live_rows_map[s_ext.id] = s_ext

    run_sess_ids = [
        s.id
        for s in live_rows_map.values()
        if s.status in ("in_progress", "completed", "incomplete")
    ]
    latest_run_by_sess: dict[UUID, SessionRun] = {}
    if run_sess_ids:
        all_runs = list(
            (
                await db.scalars(
                    select(SessionRun)
                    .where(
                        SessionRun.user_id == owner,
                        SessionRun.session_id.in_(run_sess_ids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
        )
        all_runs.sort(
            key=lambda r: (
                1 if r.run_state in ("running", "paused") else 0,
                _ensure_aware(r.ended_at or r.started_at).astimezone(UTC),
                _ensure_aware(r.started_at).astimezone(UTC),
            ),
            reverse=True,
        )
        for r in all_runs:
            if r.session_id not in latest_run_by_sess:
                latest_run_by_sess[r.session_id] = r

    intervals: list[tuple[datetime, datetime]] = []
    for other in live_rows_map.values():
        if other.status == "scheduled":
            o_s = _ensure_aware(other.scheduled_start).astimezone(UTC)
            o_e = _ensure_aware(other.scheduled_end).astimezone(UTC)
            intervals.append((o_s, o_e))
            continue

        run = latest_run_by_sess.get(other.id)
        if run is not None and run.ended_at is not None:
            # Gồm cả completed/incomplete và in_progress đang awaiting_checkin (đã có ended_at)
            o_s = _ensure_aware(run.started_at).astimezone(UTC)
            o_e = _ensure_aware(run.ended_at).astimezone(UTC)
            if o_e <= gap_cutoff:
                continue
        elif other.status == "in_progress":
            o_s = (
                _ensure_aware(run.started_at).astimezone(UTC)
                if run is not None
                else _ensure_aware(other.scheduled_start).astimezone(UTC)
            )
            o_e = max(_ensure_aware(other.scheduled_end).astimezone(UTC), ref_now)
        else:
            o_s = _ensure_aware(other.scheduled_start).astimezone(UTC)
            o_e = _ensure_aware(other.scheduled_end).astimezone(UTC)
            if o_e <= gap_cutoff:
                continue
        intervals.append((o_s, o_e))
    return intervals


def _parse_local_time_hhmm(raw: Any) -> time | None:
    if isinstance(raw, time):
        return raw.replace(tzinfo=None)
    if isinstance(raw, str) and raw.strip():
        s = raw.strip()
        if s.startswith("24:00"):
            return time(23, 59, 59)
        parts = s.split(":")
        try:
            hh = int(parts[0])
            mm = int(parts[1])
            ss = int(parts[2]) if len(parts) > 2 else 0
            if hh == 24 and mm == 0:
                return time(23, 59, 59)
            return time(hh, mm, ss)
        except (ValueError, IndexError):
            return None
    return None


def _normalize_availability_schema(
    raw_avail: Any,
    *,
    default_tz: str = "Asia/Ho_Chi_Minh",
    allow_empty: bool = False,
) -> DraftAvailability | None:
    """Chuẩn hóa AvailabilityRow hoặc dict (hỗ trợ cả schema chuẩn & legacy day_of_week/start_local_time)."""
    if raw_avail is None:
        return None
    if isinstance(raw_avail, DraftAvailability):
        return raw_avail

    if isinstance(raw_avail, AvailabilityRow):
        tz_raw = raw_avail.timezone or default_tz
        rules_raw = raw_avail.weekly_rules or []
        overrides_raw = raw_avail.date_overrides or []
    elif isinstance(raw_avail, dict):
        tz_raw = raw_avail.get("timezone") or default_tz
        rules_raw = raw_avail.get("weekly_rules") or []
        overrides_raw = raw_avail.get("date_overrides") or []
        if not rules_raw and not overrides_raw and not allow_empty:
            return None
    else:
        return None

    try:
        zoneinfo.ZoneInfo(str(tz_raw))
        tz_name = str(tz_raw)
    except Exception:
        tz_name = default_tz

    weekly_rules: list[WeeklyRule] = []
    for item in rules_raw:
        if not isinstance(item, dict):
            continue
        if "weekday" in item and item["weekday"] is not None:
            wday = int(item["weekday"])
        elif "day_of_week" in item and item["day_of_week"] is not None:
            dow = int(item["day_of_week"])
            wday = 7 if dow == 0 else dow
        else:
            continue
        if not (1 <= wday <= 7):
            continue
        st = _parse_local_time_hhmm(item.get("start_local") or item.get("start_local_time"))
        en = _parse_local_time_hhmm(item.get("end_local") or item.get("end_local_time"))
        if st is None or en is None or st >= en:
            continue
        weekly_rules.append(WeeklyRule(weekday=wday, start_local=st, end_local=en))

    date_overrides: list[DateOverride] = []
    seen_dates: set[date] = set()
    for ov in overrides_raw:
        if not isinstance(ov, dict) or not ov.get("date"):
            continue
        try:
            ov_date = date.fromisoformat(str(ov["date"])[:10])
        except ValueError:
            continue
        if ov_date in seen_dates:
            continue
        seen_dates.add(ov_date)
        ov_ints: list[LocalInterval] = []
        for iv in ov.get("intervals") or []:
            if not isinstance(iv, dict):
                continue
            st = _parse_local_time_hhmm(iv.get("start_local") or iv.get("start_local_time"))
            en = _parse_local_time_hhmm(iv.get("end_local") or iv.get("end_local_time"))
            if st is None or en is None or st >= en:
                continue
            ov_ints.append(LocalInterval(start_local=st, end_local=en))
        date_overrides.append(DateOverride(date=ov_date, intervals=ov_ints))

    if not weekly_rules and not date_overrides and not allow_empty:
        return None
    return DraftAvailability(
        timezone=tz_name,
        weekly_rules=weekly_rules,
        date_overrides=date_overrides,
    )


def _resolve_task_availability(
    task_row: TaskRow | None,
    avail_row: AvailabilityRow | None,
    *,
    override_availability: dict[str, Any] | None = None,
    override_target_task_id: str | None = None,
) -> DraftAvailability | None:
    if override_availability is not None and (
        override_target_task_id is None
        or (task_row is not None and str(task_row.id) == str(override_target_task_id))
    ):
        norm_override = _normalize_availability_schema(override_availability, allow_empty=True)
        if norm_override is not None:
            return norm_override
    if task_row is not None and isinstance(task_row.availability, dict):
        norm_task = _normalize_availability_schema(task_row.availability, allow_empty=False)
        if norm_task is not None:
            return norm_task
    if avail_row is not None:
        return _normalize_availability_schema(avail_row, allow_empty=True)
    return None


def _expired_for_settings(task: TaskRow, now: datetime) -> bool:
    """Chỉ UF7 bỏ qua hạn đã qua. UF6 thủ công vẫn cho phép nới hạn."""
    _, end = _extract_task_time_bounds(task)
    return end is not None and end <= _ensure_aware(now)


def _extract_task_time_bounds(
    task_row: TaskRow | None,
) -> tuple[datetime | None, datetime | None]:
    if task_row is None or not isinstance(task_row.time_constraint, dict):
        return None, None
    tc = task_row.time_constraint
    start_at = _parse_iso_dt(tc.get("start_at"))
    deadline_at = _parse_iso_dt(tc.get("deadline_at") or tc.get("finish_by_at") or tc.get("at"))
    return (
        start_at.astimezone(UTC) if start_at is not None else None,
        deadline_at.astimezone(UTC) if deadline_at is not None else None,
    )


def _get_local_timezone(
    avail_row: AvailabilityRow | None,
    target_row: TaskRow | None = None,
    override_availability: dict[str, Any] | None = None,
) -> zoneinfo.ZoneInfo:
    candidates: list[Any] = [
        (override_availability or {}).get("timezone") if isinstance(override_availability, dict) else None,
        (target_row.availability or {}).get("timezone")
        if target_row is not None and isinstance(target_row.availability, dict)
        else None,
        (target_row.time_constraint or {}).get("input_timezone") or (target_row.time_constraint or {}).get("timezone")
        if target_row is not None and isinstance(target_row.time_constraint, dict)
        else None,
        avail_row.timezone if avail_row is not None else None,
        "Asia/Ho_Chi_Minh",
    ]
    for raw in candidates:
        if isinstance(raw, str) and raw.strip():
            try:
                return zoneinfo.ZoneInfo(raw.strip())
            except Exception:
                continue
    return zoneinfo.ZoneInfo("Asia/Ho_Chi_Minh")


def _subtract_blocked_from_free(
    free_intervals: list[tuple[datetime, datetime]],
    fixed_intervals: list[tuple[datetime, datetime, str]],
    *,
    gap_seconds: int = STANDARD_INTER_SESSION_GAP_SECONDS,
) -> list[tuple[datetime, datetime]]:
    """Trừ các khoảng bận/phiên cố định khỏi tập khoảng rảnh.

    Đồng nhất với UF2 (RISK-01): lịch bận Google (`busy:*`) và bận nhập tay (`manual:*`) trừ theo
    đúng biên sự kiện (0s gap); các phiên Focus cố định giữ đệm hai đầu `±gap_seconds` (900s).
    """
    if not free_intervals:
        return []
    gap = timedelta(seconds=gap_seconds)
    blocked = sorted(
        [
            (s, e)
            if (tag.startswith("busy:") or tag.startswith("manual:"))
            else (s - gap, e + gap)
            for s, e, tag in fixed_intervals
            if e > s
        ],
        key=lambda x: (x[0], x[1]),
    )
    if not blocked:
        return list(free_intervals)
    merged_blocked: list[tuple[datetime, datetime]] = [blocked[0]]
    for b_s, b_e in blocked[1:]:
        p_s, p_e = merged_blocked[-1]
        if b_s <= p_e:
            merged_blocked[-1] = (p_s, max(p_e, b_e))
        else:
            merged_blocked.append((b_s, b_e))

    result: list[tuple[datetime, datetime]] = []
    b_idx = 0
    num_b = len(merged_blocked)
    for f_s, f_e in free_intervals:
        curr = f_s
        while b_idx < num_b and merged_blocked[b_idx][1] <= curr:
            b_idx += 1
        ptr = b_idx
        while ptr < num_b and merged_blocked[ptr][0] < f_e:
            b_s, b_e = merged_blocked[ptr]
            if b_s > curr:
                result.append((curr, min(b_s, f_e)))
            curr = max(curr, b_e)
            if curr >= f_e:
                break
            ptr += 1
        if curr < f_e:
            result.append((curr, f_e))
    return [(s, e) for s, e in result if e > s]


def _moved_work_seconds(session: SessionRow) -> int:
    """Phần lẻ chỉ được bù vào quãng làm cuối của phiên tương lai khi duyệt dời."""
    return round_up_to_minute_seconds(session.duration_seconds) - session.rest_seconds


def _moved_segments(session: SessionRow) -> list[SessionSegment]:
    """Tạo bản sao cho đề xuất, giữ nguyên các quãng nghỉ và lịch đã chốt."""
    segments = [SessionSegment.model_validate(seg) for seg in session.segments]
    padding = _moved_work_seconds(session) - session.work_seconds
    if padding:
        for idx in range(len(segments) - 1, -1, -1):
            seg = segments[idx]
            if seg.kind == "work":
                segments[idx] = seg.model_copy(update={"duration_seconds": seg.duration_seconds + padding})
                break
        else:
            raise _validation_error("Phiên thiếu quãng làm việc.", "session_id")
    return segments


def _find_free_slot(
    free_intervals: list[tuple[datetime, datetime]],
    fixed_intervals: list[tuple[datetime, datetime, str]],
    earliest_start: datetime,
    duration_seconds: int,
) -> tuple[datetime, datetime] | None:
    """Tìm khoảng trống đầu tiên >= earliest_start vừa duration_seconds và giữ gap 900s."""
    duration_seconds = round_up_to_minute_seconds(duration_seconds)
    available_slots = _subtract_blocked_from_free(free_intervals, fixed_intervals)
    for slot_s, slot_e in available_slots:
        cand_s = round_up_to_minute_dt(max(earliest_start, slot_s))
        cand_e = cand_s + timedelta(seconds=duration_seconds)
        if cand_e <= slot_e:
            return cand_s, cand_e
    return None


def _extract_task_extra_constraints(task_row: TaskRow | None) -> ExtraSchedulingConstraints:
    """Đọc & phân tích offline `extra_requirements` từ TaskRow (UF6-BUG-05 / A4)."""
    if task_row is None:
        return ExtraSchedulingConstraints()
    raw_extra = (
        task_row.extra_requirements
        if task_row.extra_requirements is not None
        else ((task_row.source_summary or {}).get("extra_requirements") or [])
    )
    return parse_extra_requirements(raw_extra)


def _has_extra_constraints(constraints: ExtraSchedulingConstraints) -> bool:
    return bool(
        constraints.max_daily_work_seconds is not None
        or constraints.min_contiguous_slot_seconds is not None
        or constraints.preferred_time_windows
    )


def _filter_min_contiguous_slots(
    slots: list[tuple[datetime, datetime]],
    min_slot_seconds: int | None,
) -> list[tuple[datetime, datetime]]:
    if min_slot_seconds is None or min_slot_seconds <= 0:
        return list(slots)
    return [
        (s, e)
        for s, e in slots
        if int((e - s).total_seconds()) >= min_slot_seconds
    ]


def _find_free_slot_with_constraints(
    free_intervals: list[tuple[datetime, datetime]],
    fixed_intervals: list[tuple[datetime, datetime, str]],
    earliest_start: datetime,
    duration_seconds: int,
    *,
    work_seconds: int,
    constraints: ExtraSchedulingConstraints,
    daily_work_used: dict[date, int],
    local_tz: zoneinfo.ZoneInfo,
) -> tuple[datetime, datetime] | None:
    """Tìm khe rảnh cho phiên có tôn trọng extra_requirements (daily cap, min slot, preferred windows)."""
    padding = round_up_to_minute_seconds(duration_seconds) - duration_seconds
    duration_seconds += padding
    work_seconds += padding
    if not _has_extra_constraints(constraints):
        return _find_free_slot(free_intervals, fixed_intervals, earliest_start, duration_seconds)

    raw_avail = _subtract_blocked_from_free(free_intervals, fixed_intervals)
    avail_slots = _filter_min_contiguous_slots(raw_avail, constraints.min_contiguous_slot_seconds)
    if not avail_slots:
        return None

    passes: list[list[tuple[datetime, datetime]]] = []
    if constraints.preferred_time_windows:
        pref_slots = _intersect_preferred_windows(
            avail_slots, constraints.preferred_time_windows, local_tz
        )
        pref_slots = _filter_min_contiguous_slots(
            pref_slots, constraints.min_contiguous_slot_seconds
        )
        if pref_slots:
            passes.append(pref_slots)
    passes.append(avail_slots)

    daily_cap = constraints.max_daily_work_seconds
    min_slot_secs = constraints.min_contiguous_slot_seconds
    for candidate_slots in passes:
        scan_slots = (
            _split_intervals_by_local_day(candidate_slots, local_tz)
            if daily_cap is not None
            else candidate_slots
        )
        for slot_s, slot_e in scan_slots:
            if (
                min_slot_secs is not None
                and (slot_e - slot_s).total_seconds() < min_slot_secs
            ):
                continue
            cand_s = round_up_to_minute_dt(max(earliest_start, slot_s))
            if cand_s >= slot_e:
                continue
            if (
                min_slot_secs is not None
                and (slot_e - cand_s).total_seconds() < min_slot_secs
            ):
                continue
            cand_e = cand_s + timedelta(seconds=duration_seconds)
            if cand_e > slot_e:
                continue
            if daily_cap is not None:
                local_day = cand_s.astimezone(local_tz).date()
                if daily_work_used.get(local_day, 0) + work_seconds > daily_cap:
                    continue
            return cand_s, cand_e
    return None


def _plan_step_sessions_with_constraints(
    *,
    target_work: int,
    task_free: list[tuple[datetime, datetime]],
    fixed_intervals: list[tuple[datetime, datetime, str]],
    start_cursor: datetime,
    work_interval: int,
    rest_interval: int,
    constraints: ExtraSchedulingConstraints,
    daily_work_used: dict[date, int],
    local_tz: zoneinfo.ZoneInfo,
) -> tuple[list[tuple[datetime, datetime, int, int, int, list[SessionSegment]]], int, datetime]:
    """Phân đoạn & xếp phiên cho 1 Step có tôn trọng extra_requirements (UF6-BUG-05 / A4)."""
    if work_interval >= 60 and rest_interval % 60 == 0:
        target_work = round_up_to_minute_seconds(target_work)
    raw_avail = _subtract_blocked_from_free(task_free, fixed_intervals)
    avail_slots = _filter_min_contiguous_slots(raw_avail, constraints.min_contiguous_slot_seconds)
    daily_cap = constraints.max_daily_work_seconds
    min_slot_secs = constraints.min_contiguous_slot_seconds
    min_chunk = min(300, work_interval)

    def _run_pass(
        slots: list[tuple[datetime, datetime]],
        rem_init: int,
        cursor_init: datetime,
        used_by_day: dict[date, int],
    ) -> tuple[list[tuple[datetime, datetime, int, int, int, list[SessionSegment]]], int, datetime]:
        planned_out: list[tuple[datetime, datetime, int, int, int, list[SessionSegment]]] = []
        rem = rem_init
        cur = cursor_init
        scan = (
            _split_intervals_by_local_day(slots, local_tz)
            if daily_cap is not None
            else slots
        )
        for slot_s, slot_e in scan:
            if rem <= 0:
                break
            if (
                min_slot_secs is not None
                and (slot_e - slot_s).total_seconds() < min_slot_secs
            ):
                continue
            left = round_up_to_minute_dt(max(slot_s, cur))
            cap = int((slot_e - left).total_seconds())
            if cap <= 0:
                continue
            if min_slot_secs is not None and cap < min_slot_secs:
                continue
            req_work = rem
            local_day = left.astimezone(local_tz).date()
            if daily_cap is not None:
                rem_daily = daily_cap - used_by_day.get(local_day, 0)
                if rem_daily <= 0:
                    continue
                req_work = min(rem, rem_daily)
            segs, work, rest, dur = fit_session_to_slot(
                req_work, cap, work_interval, rest_interval
            )
            if work <= 0:
                continue
            if work < rem and work < min_chunk:
                continue
            right = left + timedelta(seconds=dur)
            planned_out.append((left, right, work, rest, dur, segs))
            rem -= work
            used_by_day[local_day] = used_by_day.get(local_day, 0) + work
            cur = right + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)
        return planned_out, rem, cur

    if constraints.preferred_time_windows:
        pref_slots = _intersect_preferred_windows(
            avail_slots, constraints.preferred_time_windows, local_tz
        )
        pref_slots = _filter_min_contiguous_slots(
            pref_slots, constraints.min_contiguous_slot_seconds
        )
        if pref_slots:
            temp_used = dict(daily_work_used)
            p1_planned, p1_rem, p1_cursor = _run_pass(
                pref_slots, target_work, start_cursor, temp_used
            )
            if p1_rem <= 0:
                return p1_planned, 0, p1_cursor
            # Nếu khung ưu tiên chưa đủ, xếp tiếp phần còn lại trên toàn bộ avail_slots (trừ phần vừa đặt)
            extra_fixed = list(fixed_intervals) + [
                (p_s, p_e, f"pref_tmp:{i}") for i, (p_s, p_e, _, _, _, _) in enumerate(p1_planned)
            ]
            fallback_avail = _filter_min_contiguous_slots(
                _subtract_blocked_from_free(task_free, extra_fixed),
                constraints.min_contiguous_slot_seconds,
            )
            p2_planned, p2_rem, p2_cursor = _run_pass(
                fallback_avail, p1_rem, start_cursor, temp_used
            )
            combined = sorted([*p1_planned, *p2_planned], key=lambda item: item[0])
            final_cursor = (
                combined[-1][1] + timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)
                if combined
                else max(p1_cursor, p2_cursor)
            )
            return combined, p2_rem, final_cursor

    temp_used = dict(daily_work_used)
    return _run_pass(avail_slots, target_work, start_cursor, temp_used)

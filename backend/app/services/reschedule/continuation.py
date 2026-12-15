"""Đóng gói metadata proposal và tính phương án làm tiếp ngay SY02/R04."""

from __future__ import annotations

import logging
from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import UUID

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.execution import SessionRun
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.schemas.common import (
    BlockingReason,
    SessionSegment,
)
from app.schemas.reschedule import (
    ApprovalEnvelope,
    ContinuationRequest,
    GapException,
    ManualRescheduleEdits,
    ProposalTimeRange,
    ProposedChanges,
    ProposedSessionAddAfter,
    ProposedSessionAddItem,
    ProposedSessionMoveItem,
    ShiftedSessionBound,
    StartWindow,
)
from app.services.planning.availability import compute_effective_free_intervals
from app.services.reschedule.availability import (
    _ensure_aware,
    _extract_task_time_bounds,
    _load_google_busy_items,
    _parse_iso_dt,
    _resolve_task_availability,
    _scheduled_parent_active_clause,
    _subtract_blocked_from_free,
    _uuid_or_404,
)
from app.services.reschedule.constants import (
    IMMEDIATE_CONTINUATION_GAP_SECONDS,
    STANDARD_INTER_SESSION_GAP_SECONDS,
    TERMINAL_PARENT_STATUSES,
    FeasibilityData,
)

logger = logging.getLogger(__name__)

def _pack_proposed_changes(
    changes: ProposedChanges,
    *,
    calculated_at: datetime | None = None,
    continuation_request: ContinuationRequest | None = None,
    gap_exceptions: list[GapException] | None = None,
    start_window: StartWindow | None = None,
    approval_envelope: ApprovalEnvelope | None = None,
    request_text: str | None = None,
    override_preferences: dict[str, Any] | None = None,
    override_availability: dict[str, Any] | None = None,
    suggestion_id: str | None = None,
    manual_edits: ManualRescheduleEdits | dict[str, Any] | None = None,
) -> dict[str, Any]:
    raw = changes.model_dump(mode="json")
    clean_suggestion_id = (
        suggestion_id.strip() if isinstance(suggestion_id, str) and suggestion_id.strip() else None
    )
    packed_manual_edits: dict[str, Any] | None = None
    if isinstance(manual_edits, ManualRescheduleEdits):
        packed_manual_edits = manual_edits.model_dump(mode="json")
    elif isinstance(manual_edits, dict):
        packed_manual_edits = dict(manual_edits)
    raw["_meta"] = {
        "calculated_at": calculated_at.isoformat() if calculated_at else None,
        "continuation_request": continuation_request.model_dump(mode="json")
        if continuation_request
        else None,
        "gap_exceptions": [g.model_dump(mode="json") for g in (gap_exceptions or [])],
        "start_window": start_window.model_dump(mode="json") if start_window else None,
        "approval_envelope": approval_envelope.model_dump(mode="json")
        if approval_envelope
        else None,
        "request_text": request_text,
        "override_preferences": dict(override_preferences) if override_preferences else None,
        "override_availability": dict(override_availability) if override_availability else None,
        "suggestion_id": clean_suggestion_id,
        "manual_edits": packed_manual_edits,
    }
    return raw


def _unpack_manual_edits(raw_changes: dict[str, Any] | None) -> ManualRescheduleEdits | None:
    """Đọc lại manual_edits từ _meta của proposal để bảo toàn qua rebuild rỗng (BUG-05)."""
    meta = (raw_changes or {}).get("_meta") or {}
    raw_edits = meta.get("manual_edits")
    if isinstance(raw_edits, dict):
        return ManualRescheduleEdits.model_validate(raw_edits)
    return None


def _unpack_suggestion_id(raw_changes: dict[str, Any] | None) -> str | None:
    meta = (raw_changes or {}).get("_meta") or {}
    raw_id = meta.get("suggestion_id")
    if isinstance(raw_id, str) and raw_id.strip():
        return raw_id.strip()
    return None


def _unpack_settings_overrides(
    raw_changes: dict[str, Any],
) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    meta = (raw_changes or {}).get("_meta") or {}
    prefs = meta.get("override_preferences")
    avail = meta.get("override_availability")
    return (
        dict(prefs) if isinstance(prefs, dict) else None,
        dict(avail) if isinstance(avail, dict) else None,
    )


def _unpack_proposal_meta(
    raw_changes: dict[str, Any],
) -> tuple[
    ProposedChanges,
    datetime | None,
    ContinuationRequest | None,
    list[GapException],
    StartWindow | None,
    ApprovalEnvelope | None,
    str | None,
]:
    clean_changes = {k: v for k, v in (raw_changes or {}).items() if not k.startswith("_")}
    meta = (raw_changes or {}).get("_meta") or {}

    changes = ProposedChanges.model_validate(clean_changes)
    calc_at = _parse_iso_dt(meta.get("calculated_at"))
    cont_req = (
        ContinuationRequest.model_validate(meta["continuation_request"])
        if meta.get("continuation_request")
        else None
    )
    gap_ex = [GapException.model_validate(item) for item in (meta.get("gap_exceptions") or [])]
    start_win = (
        StartWindow.model_validate(meta["start_window"]) if meta.get("start_window") else None
    )
    app_env = (
        ApprovalEnvelope.model_validate(meta["approval_envelope"])
        if meta.get("approval_envelope")
        else None
    )
    req_text = meta.get("request_text")
    return changes, calc_at, cont_req, gap_ex, start_win, app_env, req_text


async def _validate_continuation_chain_at_time(
    db: AsyncSession,
    owner: UUID,
    *,
    proposal: RescheduleProposal,
    changes: ProposedChanges,
    gap_exceptions: list[GapException],
    start_win: StartWindow | None,
    app_env: ApprovalEnvelope | None,
    ref_now: datetime,
    start_continuation: bool = True,
) -> bool:
    """Re-validate toàn chuỗi Continuation trên dữ liệu DB live tại `ref_now` (UF6-BUG-01 / RG02)."""
    cont_add = next(
        (a for a in changes.sessions_to_add if a.action == "create_continuation_session"),
        None,
    )
    if cont_add is None:
        return True

    base_start = _ensure_aware(cont_add.after.start)
    if start_win is not None:
        base_start = max(base_start, _ensure_aware(start_win.earliest_start))
    actual_cont_start = max(ref_now, base_start) if start_continuation else base_start
    actual_cont_end = actual_cont_start + timedelta(seconds=cont_add.after.duration_seconds)

    min_break_after_cont = (
        app_env.continuation_min_break_after_seconds
        if app_env is not None
        else STANDARD_INTER_SESSION_GAP_SECONDS
    )

    # Chuỗi (ref_str, task_id_str, start_utc, end_utc)
    planned_chain: list[tuple[str, str, datetime, datetime]] = [
        (cont_add.temp_session_id, str(cont_add.task_id), actual_cont_start, actual_cont_end)
    ]
    prev_end = actual_cont_end
    moved_ids: set[UUID] = set()
    for idx, mv in enumerate(changes.sessions_to_move):
        try:
            moved_ids.add(UUID(str(mv.session_id)))
        except ValueError:
            pass
        t_start_raw = mv.to_start or (mv.after.start if mv.after else None)
        t_end_raw = mv.to_end or (mv.after.end if mv.after else None)
        if t_start_raw is None or t_end_raw is None:
            continue
        t_start = _ensure_aware(t_start_raw)
        dur_secs = max(1, int((_ensure_aware(t_end_raw) - t_start).total_seconds()))
        req_gap = min_break_after_cont if idx == 0 else STANDARD_INTER_SESSION_GAP_SECONDS
        min_allowed = prev_end + timedelta(seconds=req_gap)
        eff_start = max(t_start, min_allowed)
        eff_end = eff_start + timedelta(seconds=dur_secs)
        planned_chain.append((str(mv.session_id), str(mv.task_id or ""), eff_start, eff_end))
        prev_end = eff_end

    cancelled_ids: set[UUID] = set()
    for c_item in changes.sessions_to_cancel:
        try:
            cancelled_ids.add(UUID(str(c_item.session_id)))
        except ValueError:
            pass

    source_session_id: UUID | None = None
    src_run_bounds: tuple[datetime, datetime] | None = None
    if cont_add.source_run_id:
        try:
            src_run_uuid = UUID(str(cont_add.source_run_id))
            src_run = await db.scalar(
                select(SessionRun).where(
                    SessionRun.id == src_run_uuid,
                    SessionRun.user_id == owner,
                )
            )
            if src_run is not None:
                source_session_id = src_run.session_id
                if src_run.ended_at is not None:
                    src_run_bounds = (
                        _ensure_aware(src_run.started_at),
                        _ensure_aware(src_run.ended_at),
                    )
        except ValueError:
            pass

    min_chain_start = min(item[2] for item in planned_chain)
    max_chain_end = max(item[3] for item in planned_chain)
    query_start = min_chain_start - timedelta(hours=24)
    query_end = max_chain_end + timedelta(hours=24)

    excluded_ids = moved_ids | cancelled_ids
    live_stmt = (
        select(SessionRow)
        .join(StepRow, StepRow.id == SessionRow.step_id)
        .join(TaskRow, TaskRow.id == StepRow.task_id)
        .where(
            SessionRow.user_id == owner,
            SessionRow.status.notin_(("cancelled", "skipped")),
            SessionRow.scheduled_end > query_start,
            SessionRow.scheduled_start < query_end,
            _scheduled_parent_active_clause(),
        )
    )
    if excluded_ids:
        live_stmt = live_stmt.where(SessionRow.id.notin_(excluded_ids))
    live_sessions = list((await db.scalars(live_stmt)).all())

    # Map step_id -> task_id cho toàn bộ live_sessions và lấy ended_run cho phiên đã kết thúc
    live_step_ids = list({s.step_id for s in live_sessions})
    live_step_to_task: dict[UUID, UUID] = {}
    if live_step_ids:
        st_rows = (
            await db.scalars(
                select(StepRow).where(StepRow.user_id == owner, StepRow.id.in_(live_step_ids))
            )
        ).all()
        for st in st_rows:
            live_step_to_task[st.id] = st.task_id

    finished_ids = [
        s.id for s in live_sessions if s.status in ("completed", "incomplete")
    ]
    ended_run_bounds: dict[UUID, tuple[datetime, datetime]] = {}
    if finished_ids:
        runs = (
            await db.scalars(
                select(SessionRun)
                .where(
                    SessionRun.user_id == owner,
                    SessionRun.session_id.in_(finished_ids),
                    SessionRun.ended_at.is_not(None),
                )
                .order_by(SessionRun.ended_at.desc())
            )
        ).all()
        for r in runs:
            if r.session_id not in ended_run_bounds and r.ended_at is not None:
                ended_run_bounds[r.session_id] = (
                    _ensure_aware(r.started_at),
                    _ensure_aware(r.ended_at),
                )
    if source_session_id is not None and src_run_bounds is not None:
        ended_run_bounds[source_session_id] = src_run_bounds

    allowed_set = {str(x) for x in (proposal.allowed_task_ids or [])}
    gap_ex_map: dict[tuple[str, str], int] = {}
    for gx in gap_exceptions:
        if gx.applied_gap_seconds is not None:
            gap_ex_map[(str(gx.from_session_ref), str(gx.to_session_ref))] = max(
                0, int(gx.applied_gap_seconds)
            )

    for item_ref, _item_tid, item_start, item_end in planned_chain:
        for other in live_sessions:
            if other.id in ended_run_bounds:
                other_start, other_end = ended_run_bounds[other.id]
            else:
                other_start = _ensure_aware(other.scheduled_start)
                other_end = _ensure_aware(other.scheduled_end)

            if source_session_id is not None and other.id == source_session_id:
                req_after_src = gap_ex_map.get(
                    (str(other.id), item_ref), STANDARD_INTER_SESSION_GAP_SECONDS
                )
                if item_start < other_end + timedelta(seconds=req_after_src):
                    return False
                continue

            other_tid = str(live_step_to_task.get(other.step_id, ""))
            # Chỉ cho phép nới gap theo gap_exceptions với phiên thuộc allowed_task_ids;
            # TUYỆT ĐỐI KHÔNG nới gap với Task cố định ngoài allowed_task_ids.
            req_gap = STANDARD_INTER_SESSION_GAP_SECONDS
            if other_tid in allowed_set:
                override_gap = gap_ex_map.get((item_ref, str(other.id)))
                if override_gap is not None:
                    req_gap = override_gap

            gap_td = timedelta(seconds=req_gap)
            if item_start < other_end + gap_td and other_start < item_end + gap_td:
                return False

    # Kiểm tra va chạm trực tiếp với Google Calendar busy intervals hiện hành
    busy_items, _, _ = await _load_google_busy_items(db, owner, min_chain_start, max_chain_end)
    for _item_ref, _item_tid, item_start, item_end in planned_chain:
        for busy in busy_items:
            if item_start < busy.end and item_end > busy.start:
                return False

    # Kiểm tra lại deadline và khung giờ rảnh (availability) của từng Task bị chạm
    chain_task_uuids: list[UUID] = []
    for _item_ref, item_tid, _s, _e in planned_chain:
        if item_tid:
            try:
                tu = UUID(item_tid)
                if tu not in chain_task_uuids:
                    chain_task_uuids.append(tu)
            except ValueError:
                pass

    if chain_task_uuids:
        t_rows = (
            await db.scalars(
                select(TaskRow).where(TaskRow.user_id == owner, TaskRow.id.in_(chain_task_uuids))
            )
        ).all()
        tasks_by_id = {str(t.id): t for t in t_rows}
        avail_row = await db.scalar(
            select(AvailabilityRow)
            .where(AvailabilityRow.user_id == owner)
            .order_by(AvailabilityRow.revision.desc())
            .limit(1)
        )
        for _item_ref, item_tid, item_start, item_end in planned_chain:
            t_row = tasks_by_id.get(item_tid)
            if t_row is None:
                continue
            _, t_deadline = _extract_task_time_bounds(t_row)
            if t_deadline is not None and item_end > t_deadline:
                return False
            t_avail = _resolve_task_availability(t_row, avail_row)
            if t_avail is not None:
                eff_free = compute_effective_free_intervals(
                    t_avail,
                    window_start=item_start,
                    window_end=item_end,
                    task_id=str(t_row.id),
                )
                if not any(
                    iv.start_at.astimezone(UTC) <= item_start
                    and item_end <= iv.end_at.astimezone(UTC)
                    for iv in eff_free
                ):
                    return False

    return True

async def _check_continuation_chain_limit(
    db: AsyncSession,
    owner: UUID,
    source_run: SessionRun,
) -> None:
    """R04 Guard: Mỗi phiên gốc chỉ được phép xin Continuation tối đa 1 lần (chống mượn nối chuỗi)."""
    raw_snap = source_run.settings_snapshot or {}
    if isinstance(raw_snap, dict) and raw_snap.get("_continuation_of_run_id"):
        raise AppError(
            status_code=409,
            code="CONTINUATION_LIMIT_REACHED",
            message="Phiên hiện tại đã là phiên làm tiếp (continuation). Không được phép mượn nối chuỗi liên tiếp.",
            next_action="finish_and_take_break",
        )

    # Kiểm tra xem đã có lượt chạy continuation nào được tạo từ source_run.id chưa
    user_runs = (
        await db.scalars(select(SessionRun).where(SessionRun.user_id == owner))
    ).all()
    for r in user_runs:
        snap = r.settings_snapshot or {}
        if isinstance(snap, dict) and snap.get("_continuation_of_run_id") == str(source_run.id):
            raise AppError(
                status_code=409,
                code="CONTINUATION_LIMIT_REACHED",
                message="Phiên gốc này đã sử dụng quyền làm tiếp 1 lần. Không được phép xin làm tiếp lần thứ hai.",
                next_action="finish_and_take_break",
            )


async def _build_continuation_plan(
    db: AsyncSession,
    owner: UUID,
    *,
    cont_req: ContinuationRequest,
    allowed_task_ids: list[str],
    calc_now: datetime,
) -> tuple[
    UUID,
    list[str],
    ProposedChanges,
    list[GapException],
    StartWindow,
    ApprovalEnvelope,
    FeasibilityData,
    str,
]:
    """Tính toán phương án Continuation (SY02 / R04 / R05)."""
    run_uuid = _uuid_or_404(cont_req.source_run_id, "Không tìm thấy lượt chạy nguồn.")
    source_run = await db.scalar(
        select(SessionRun).where(SessionRun.id == run_uuid, SessionRun.user_id == owner)
    )
    if source_run is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy lượt chạy nguồn.",
            next_action="reload",
        )

    if source_run.revision != cont_req.expected_run_revision:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản của lượt chạy nguồn đã thay đổi.",
            current_revisions={"run_revision": source_run.revision},
            next_action="reload_and_review",
        )

    if source_run.ended_at is None or source_run.run_state not in ("awaiting_checkin", "closed"):
        raise AppError(
            status_code=409,
            code="INVALID_RUN_STATE",
            message="Chỉ có thể tạo đề xuất làm tiếp sau khi phiên gốc đã kết thúc.",
            current_revisions={"run_revision": source_run.revision},
            next_action="end_run_first",
        )

    await _check_continuation_chain_limit(db, owner, source_run)

    source_session = await db.scalar(
        select(SessionRow).where(SessionRow.id == source_run.session_id, SessionRow.user_id == owner)
    )
    source_step = (
        await db.scalar(
            select(StepRow).where(StepRow.id == source_session.step_id, StepRow.user_id == owner)
        )
        if source_session is not None
        else None
    )
    source_task = (
        await db.scalar(
            select(TaskRow).where(TaskRow.id == source_step.task_id, TaskRow.user_id == owner)
        )
        if source_step is not None
        else None
    )
    if (
        source_session is None
        or source_step is None
        or source_task is None
        or source_task.status == "cancelled"
        or source_session.status == "cancelled"
    ):
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy phiên hoặc bước của lượt chạy nguồn.",
            next_action="reload",
        )

    effective_allowed = list(
        dict.fromkeys(
            cont_req.allowed_task_ids
            if cont_req.allowed_task_ids is not None
            else (allowed_task_ids or [str(source_task.id)])
        )
    )
    if str(source_task.id) not in effective_allowed:
        effective_allowed.append(str(source_task.id))

    transition_gap = (
        IMMEDIATE_CONTINUATION_GAP_SECONDS
        if cont_req.immediate_continuation
        else STANDARD_INTER_SESSION_GAP_SECONDS
    )
    ended_at = _ensure_aware(source_run.ended_at)
    earliest_cont_start = ended_at + timedelta(seconds=transition_gap)
    cont_start = max(earliest_cont_start, calc_now)
    work_secs = cont_req.additional_work_seconds
    cont_end = cont_start + timedelta(seconds=work_secs)

    borrow_secs = cont_req.borrow_break_seconds
    required_after_gap = STANDARD_INTER_SESSION_GAP_SECONDS - borrow_secs  # >= 780s

    # Tải các phiên phía sau và sự kiện Google Calendar bận trong 24h tới
    horizon_end = cont_start + timedelta(hours=24)
    upcoming_sessions = (
        await db.scalars(
            select(SessionRow)
            .join(StepRow, StepRow.id == SessionRow.step_id)
            .join(TaskRow, TaskRow.id == StepRow.task_id)
            .where(
                SessionRow.user_id == owner,
                SessionRow.id != source_session.id,
                SessionRow.status == "scheduled",
                SessionRow.scheduled_end > cont_start,
                SessionRow.scheduled_start < horizon_end,
                StepRow.status.notin_(TERMINAL_PARENT_STATUSES),
                TaskRow.status.notin_(TERMINAL_PARENT_STATUSES),
            )
            .order_by(SessionRow.scheduled_start.asc())
        )
    ).all()

    busy_items, _, _ = await _load_google_busy_items(db, owner, cont_start, horizon_end)

    # Kiểm tra va chạm trực tiếp giữa phiên continuation mới và sự kiện lịch cố định
    for busy in busy_items:
        if cont_start < busy.end and cont_end > busy.start:
            raise AppError(
                status_code=409,
                code="LOCKED_CALENDAR_COLLISION",
                message="Phiên làm tiếp bị trùng với sự kiện cố định trên Google Calendar.",
                next_action="reduce_extension",
            )

    _, cont_deadline = _extract_task_time_bounds(source_task)
    if cont_deadline is not None and cont_end > cont_deadline:
        raise AppError(
            status_code=409,
            code="LOCKED_CALENDAR_COLLISION",
            message="Phiên làm tiếp vượt quá hạn chót của công việc.",
            next_action="reduce_extension",
        )
    cont_avail_row = await db.scalar(
        select(AvailabilityRow)
        .where(AvailabilityRow.user_id == owner)
        .order_by(AvailabilityRow.revision.desc())
        .limit(1)
    )
    cont_avail = _resolve_task_availability(source_task, cont_avail_row)
    cont_avail_end: datetime | None = None
    if cont_avail is not None:
        cont_free = compute_effective_free_intervals(
            cont_avail,
            window_start=cont_start,
            window_end=horizon_end,
            task_id=str(source_task.id),
        )
        matching_cont_iv = next(
            (
                iv
                for iv in cont_free
                if iv.start_at.astimezone(UTC) <= cont_start
                and cont_end <= iv.end_at.astimezone(UTC)
            ),
            None,
        )
        if matching_cont_iv is None:
            raise AppError(
                status_code=409,
                code="LOCKED_CALENDAR_COLLISION",
                message="Phiên làm tiếp vượt ra ngoài khung giờ rảnh khả dụng.",
                next_action="reduce_extension",
            )
        cont_avail_end = matching_cont_iv.end_at.astimezone(UTC)

    # Map step_id -> task_id và tải TaskRow cho các phiên sắp tới
    up_step_ids = list({s.step_id for s in upcoming_sessions})
    step_to_task: dict[UUID, UUID] = {source_step.id: source_task.id}
    if up_step_ids:
        s_rows = (
            await db.scalars(
                select(StepRow).where(StepRow.user_id == owner, StepRow.id.in_(up_step_ids))
            )
        ).all()
        for s in s_rows:
            step_to_task[s.id] = s.task_id

    other_task_ids = [tid for tid in set(step_to_task.values()) if tid != source_task.id]
    cont_tasks_map: dict[UUID, TaskRow] = {source_task.id: source_task}
    if other_task_ids:
        t_rows = (
            await db.scalars(
                select(TaskRow).where(TaskRow.user_id == owner, TaskRow.id.in_(other_task_ids))
            )
        ).all()
        for t in t_rows:
            cont_tasks_map[t.id] = t

    cont_busy_fixed: list[tuple[datetime, datetime, str]] = [
        (b.start, b.end, f"gcal:{b.event_id}") for b in busy_items if b.end > b.start
    ]
    cont_task_windows_cache: dict[
        UUID, tuple[list[tuple[datetime, datetime]], datetime | None, bool]
    ] = {}

    def _get_cont_task_windows(
        task_uuid: UUID,
    ) -> tuple[list[tuple[datetime, datetime]], datetime | None, bool]:
        if task_uuid in cont_task_windows_cache:
            return cont_task_windows_cache[task_uuid]
        t_row = cont_tasks_map.get(task_uuid)
        t_start_bound, t_deadline = _extract_task_time_bounds(t_row)
        t_avail = _resolve_task_availability(t_row, cont_avail_row)
        if t_avail is None:
            res = ([], t_deadline, False)
            cont_task_windows_cache[task_uuid] = res
            return res
        eff_end = horizon_end
        if t_deadline is not None and t_deadline < eff_end:
            eff_end = t_deadline
        if eff_end <= cont_start:
            res = ([], t_deadline, True)
            cont_task_windows_cache[task_uuid] = res
            return res
        eff_ivs = compute_effective_free_intervals(
            t_avail,
            window_start=cont_start,
            window_end=eff_end,
            task_id=str(task_uuid),
        )
        windows: list[tuple[datetime, datetime]] = []
        for iv in eff_ivs:
            s_utc = max(cont_start, iv.start_at.astimezone(UTC))
            e_utc = min(eff_end, iv.end_at.astimezone(UTC))
            if t_start_bound is not None:
                s_utc = max(s_utc, t_start_bound)
            if e_utc > s_utc:
                windows.append((s_utc, e_utc))
        res = (windows, t_deadline, True)
        cont_task_windows_cache[task_uuid] = res
        return res

    temp_session_id = "temp_cont_session_1"
    moves: list[ProposedSessionMoveItem] = []
    bounds: list[ShiftedSessionBound] = []
    affected_tasks: list[str] = [str(source_task.id)]
    cont_blocking_reasons: list[BlockingReason] = []
    cont_seen_codes: set[str] = set()
    cont_deficit_seconds = 0
    required_seconds = work_secs

    def _add_cont_blocking(code: str, msg: str, shortfall: int) -> None:
        nonlocal cont_deficit_seconds
        cont_deficit_seconds += max(0, shortfall)
        if code not in cont_seen_codes:
            cont_seen_codes.add(code)
            cont_blocking_reasons.append(BlockingReason(code=code, message=msg))

    fixed_blockers: list[SessionRow] = [
        s
        for s in upcoming_sessions
        if str(step_to_task.get(s.step_id, source_task.id)) not in effective_allowed
    ]

    prev_end = cont_end
    for idx, sess in enumerate(upcoming_sessions):
        sess_task_uuid = step_to_task.get(sess.step_id, source_task.id)
        sess_task_id = str(sess_task_uuid)
        # Không bao giờ nới gap dưới 900s với phiên thuộc Task cố định ngoài effective_allowed
        req_gap = (
            required_after_gap
            if (idx == 0 and sess_task_id in effective_allowed)
            else STANDARD_INTER_SESSION_GAP_SECONDS
        )
        s_start = _ensure_aware(sess.scheduled_start)
        s_end = _ensure_aware(sess.scheduled_end)
        min_allowed_start = prev_end + timedelta(seconds=req_gap)

        if s_start < min_allowed_start:
            if sess_task_id not in effective_allowed:
                raise AppError(
                    status_code=409,
                    code="UNALLOWED_TASK_COLLISION",
                    message="Không được phép tự ý dời lịch của công việc khác ngoài danh sách cho phép.",
                    next_action="expand_allowed_tasks_or_reduce_extension",
                )

            new_start = min_allowed_start
            new_end = new_start + timedelta(seconds=sess.duration_seconds)

            # Kiểm tra va chạm của phiên bị đẩy với sự kiện lịch cố định
            for busy in busy_items:
                if new_start < busy.end and new_end > busy.start:
                    raise AppError(
                        status_code=409,
                        code="LOCKED_CALENDAR_COLLISION",
                        message="Không thể dời phiên kế tiếp do vướng sự kiện cố định trên Google Calendar.",
                        next_action="reduce_extension",
                    )

            required_seconds += sess.work_seconds
            t_free, t_deadline, has_t_avail = _get_cont_task_windows(sess_task_uuid)
            if t_deadline is not None and new_end > t_deadline:
                _add_cont_blocking(
                    "DEADLINE_EXCEEDED",
                    f"Dời phiên kế tiếp làm công việc vượt quá hạn chót ({t_deadline.isoformat()}).",
                    int((new_end - t_deadline).total_seconds()),
                )
            elif has_t_avail and not any(
                fs <= new_start and new_end <= fe for fs, fe in t_free
            ):
                # Thử tìm khe rảnh hợp lệ tiếp theo trong khung giờ rảnh của task (tránh giờ bận Google)
                avail_slots = _subtract_blocked_from_free(
                    t_free, cont_busy_fixed, gap_seconds=0
                )
                found_slot: tuple[datetime, datetime] | None = None
                for fs, fe in avail_slots:
                    cand_s = max(new_start, fs)
                    cand_e = cand_s + timedelta(seconds=sess.duration_seconds)
                    if cand_e <= fe:
                        found_slot = (cand_s, cand_e)
                        break
                if found_slot is not None:
                    new_start, new_end = found_slot
                else:
                    usable = sum(
                        max(0, int((fe - max(fs, new_start)).total_seconds()))
                        for fs, fe in avail_slots
                        if fe > max(fs, new_start)
                    )
                    shortfall = max(0, sess.work_seconds - usable)
                    if shortfall == 0:
                        _add_cont_blocking(
                            "FRAGMENTED_FREE_SLOTS",
                            "Các khe còn lại không đủ dài liên tục cho phiên kế tiếp và thời gian nghỉ.",
                            0,
                        )
                    elif t_deadline is not None and (
                        t_deadline <= new_start + timedelta(seconds=sess.duration_seconds)
                    ):
                        _add_cont_blocking(
                            "DEADLINE_EXCEEDED",
                            f"Không còn đủ khung giờ rảnh trước hạn chót ({t_deadline.isoformat()}) cho phiên kế tiếp.",
                            shortfall,
                        )
                    else:
                        _add_cont_blocking(
                            "INSUFFICIENT_AVAILABILITY",
                            "Dời phiên kế tiếp vượt ra ngoài khung giờ rảnh khả dụng của công việc.",
                            shortfall,
                        )

            shift_secs = int((new_start - s_start).total_seconds())

            # Tính latest_sess_start đầy đủ với Google busy, fixed sessions, deadline và availability (UF6-BUG-01)
            sess_caps: list[datetime] = [new_start + timedelta(seconds=300)]
            locked_event_id: str | None = None
            later_busies = [b for b in busy_items if b.start >= new_end]
            if later_busies:
                nearest_busy = min(later_busies, key=lambda b: b.start)
                busy_cap = nearest_busy.start - timedelta(seconds=sess.duration_seconds)
                sess_caps.append(busy_cap)
                if busy_cap <= min(sess_caps):
                    locked_event_id = nearest_busy.event_id

            later_fixed = [
                f for f in fixed_blockers if _ensure_aware(f.scheduled_start) >= new_end
            ]
            if later_fixed:
                nearest_fixed = min(later_fixed, key=lambda f: _ensure_aware(f.scheduled_start))
                sess_caps.append(
                    _ensure_aware(nearest_fixed.scheduled_start)
                    - timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS + sess.duration_seconds)
                )

            if not cont_blocking_reasons and t_deadline is not None:
                sess_caps.append(t_deadline - timedelta(seconds=sess.duration_seconds))

            if not cont_blocking_reasons and has_t_avail:
                matching_t_iv = next(
                    ((fs, fe) for fs, fe in t_free if fs <= new_start and new_end <= fe),
                    None,
                )
                if matching_t_iv is not None:
                    sess_caps.append(
                        matching_t_iv[1] - timedelta(seconds=sess.duration_seconds)
                    )

            latest_sess_start = min(sess_caps)

            moves.append(
                ProposedSessionMoveItem(
                    session_id=str(sess.id),
                    task_id=sess_task_id,
                    step_id=str(sess.step_id),
                    from_start=s_start,
                    from_end=s_end,
                    to_start=new_start,
                    to_end=new_end,
                    before=ProposalTimeRange(start=s_start, end=s_end),
                    after=ProposalTimeRange(start=new_start, end=new_end),
                    shift_seconds=shift_secs,
                    reason="shift_after_continuation",
                )
            )
            bounds.append(
                ShiftedSessionBound(
                    session_id=str(sess.id),
                    earliest_start=new_start,
                    latest_start=latest_sess_start,
                    fixed_duration_seconds=sess.duration_seconds,
                    locked_after_event_id=locked_event_id,
                )
            )
            if sess_task_id not in affected_tasks:
                affected_tasks.append(sess_task_id)
            prev_end = new_end
        else:
            # Phiên kế tiếp không nằm trong sessions_to_move (approve giữ nguyên tại s_start),
            # do đó luôn là cận trên cứng <= s_start cho toàn chuỗi phía trước (UF6-BUG-01 / RG02).
            static_caps: list[datetime] = [s_start]
            locked_event_id = None
            later_busies = [b for b in busy_items if b.start >= s_end]
            if later_busies:
                nearest_busy = min(later_busies, key=lambda b: b.start)
                busy_cap = nearest_busy.start - timedelta(seconds=sess.duration_seconds)
                if busy_cap < s_start:
                    static_caps.append(busy_cap)
                locked_event_id = nearest_busy.event_id
            bounds.append(
                ShiftedSessionBound(
                    session_id=str(sess.id),
                    earliest_start=s_start,
                    latest_start=min(static_caps),
                    fixed_duration_seconds=sess.duration_seconds,
                    locked_after_event_id=locked_event_id,
                )
            )
            break

    # Lan truyền ngược cận latest_start theo dây chuyền (multi-hop chain)
    for b_idx in range(len(bounds) - 2, -1, -1):
        chained_cap = bounds[b_idx + 1].latest_start - timedelta(
            seconds=bounds[b_idx].fixed_duration_seconds + STANDARD_INTER_SESSION_GAP_SECONDS
        )
        if chained_cap < bounds[b_idx].latest_start:
            bounds[b_idx] = bounds[b_idx].model_copy(update={"latest_start": chained_cap})

    # Tính latest_start cho chính phiên continuation B theo R05 & RG02 (lấy min mọi cận thực tế)
    cont_caps: list[datetime] = [cont_start + timedelta(seconds=300)]
    if bounds:
        first_bound = bounds[0]
        first_bound_is_fixed = any(
            str(f.id) == first_bound.session_id for f in fixed_blockers
        )
        first_gap = (
            STANDARD_INTER_SESSION_GAP_SECONDS
            if first_bound_is_fixed
            else required_after_gap
        )
        cont_caps.append(
            first_bound.latest_start - timedelta(seconds=work_secs + first_gap)
        )
    later_cont_busies = [b for b in busy_items if b.start >= cont_end]
    if later_cont_busies:
        nearest_busy = min(later_cont_busies, key=lambda b: b.start)
        busy_gap = 0 if bounds else required_after_gap
        cont_caps.append(nearest_busy.start - timedelta(seconds=work_secs + busy_gap))
    for fb in fixed_blockers:
        fb_start = _ensure_aware(fb.scheduled_start)
        if fb_start > cont_start:
            cont_caps.append(
                fb_start - timedelta(seconds=work_secs + STANDARD_INTER_SESSION_GAP_SECONDS)
            )
    if cont_deadline is not None:
        cont_caps.append(cont_deadline - timedelta(seconds=work_secs))
    if cont_avail_end is not None:
        cont_caps.append(cont_avail_end - timedelta(seconds=work_secs))
    cont_latest_start = min(cont_caps)

    if not cont_blocking_reasons and cont_start > cont_latest_start:
        raise AppError(
            status_code=409,
            code="LOCKED_CALENDAR_COLLISION",
            message="Thời lượng làm thêm vượt quá khoảng trống cho phép trước sự kiện cố định.",
            next_action="reduce_extension",
        )
    if cont_blocking_reasons and cont_latest_start < cont_start:
        cont_latest_start = cont_start

    add_item = ProposedSessionAddItem(
        temp_session_id=temp_session_id,
        action="create_continuation_session",
        task_id=str(source_task.id),
        step_id=str(source_step.id),
        source_run_id=str(source_run.id),
        before=None,
        after=ProposedSessionAddAfter(
            step_id=str(source_step.id),
            start=cont_start,
            end=cont_end,
            title=source_session.title or source_step.title,
            session_goal=source_session.session_goal,
            expected_output=source_session.expected_output,
            work_seconds=work_secs,
            rest_seconds=0,
            duration_seconds=work_secs,
            micro_task_text=None,
            micro_task_seconds=0,
            segments=[
                SessionSegment(
                    order_index=0,
                    kind="work",
                    duration_seconds=work_secs,
                )
            ],
        ),
        reason="continue_current_step_with_user_approved_extension",
    )

    gap_exceptions: list[GapException] = []
    if cont_req.immediate_continuation:
        gap_exceptions.append(
            GapException(
                from_session_ref=str(source_session.id),
                to_session_ref=temp_session_id,
                standard_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
                applied_gap_seconds=IMMEDIATE_CONTINUATION_GAP_SECONDS,
                reason="immediate_continuation",
            )
        )
    if borrow_secs > 0 and upcoming_sessions:
        first_up_tid = str(step_to_task.get(upcoming_sessions[0].step_id, source_task.id))
        if first_up_tid in effective_allowed:
            gap_exceptions.append(
                GapException(
                    from_session_ref=temp_session_id,
                    to_session_ref=str(upcoming_sessions[0].id),
                    standard_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
                    applied_gap_seconds=required_after_gap,
                    borrowed_seconds=borrow_secs,
                    reason="user_borrowed_break",
                )
            )

    start_window = StartWindow(
        earliest_start=cont_start,
        latest_start=cont_latest_start,
        not_before=cont_start,
        not_after=cont_latest_start,
    )
    approval_envelope = ApprovalEnvelope(
        rule="actual_start_plus_fixed_work_plus_min_break_le_latest_start",
        continuation_fixed_work_seconds=work_secs,
        continuation_min_break_after_seconds=required_after_gap,
        shifted_sessions_bounds=bounds,
    )
    changes = ProposedChanges(
        sessions_to_move=moves,
        sessions_to_add=[add_item],
        sessions_to_cancel=[],
        steps_to_add=[],
        next_horizon_from=None,
        next_horizon_to=None,
    )
    if cont_blocking_reasons:
        feasibility = FeasibilityData(
            status="infeasible",
            confirmable=False,
            deficit_seconds=cont_deficit_seconds,
            required_seconds=required_seconds,
            blocking_reasons=cont_blocking_reasons,
            next_horizon_preview=None,
        )
        explanation = cont_blocking_reasons[0].message
    else:
        feasibility = FeasibilityData(
            status="feasible",
            confirmable=True,
            deficit_seconds=0,
            required_seconds=required_seconds,
            blocking_reasons=[],
            next_horizon_preview=None,
        )
        work_mins = max(1, work_secs // 60)
        explanation = (
            f"Bạn có thể làm tiếp {work_mins} phút để hoàn tất bước đang dở"
            + (
                f", phiên kế tiếp sẽ dời nhẹ về sau và vẫn giữ tối thiểu {required_after_gap // 60} phút nghỉ."
                if moves
                else " mà không ảnh hưởng các phiên khác."
            )
        )
    return (
        source_task.id,
        affected_tasks,
        changes,
        gap_exceptions,
        start_window,
        approval_envelope,
        feasibility,
        explanation,
    )

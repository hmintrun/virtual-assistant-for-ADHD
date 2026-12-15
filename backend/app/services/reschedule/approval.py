"""Duyệt đề xuất UF6 nguyên tử (`approve_proposal`) và đồng bộ Google Calendar outbox."""

from __future__ import annotations

import logging
import math
from datetime import UTC, datetime, timedelta
from typing import Any, Literal, NoReturn, cast
from uuid import UUID, uuid4

from sqlalchemy import func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import (
    CalendarConnection,
    CalendarEventLink,
    CalendarPreview,
    CalendarSyncJob,
)
from app.models.execution import RunEvent, SessionRun
from app.models.planning import ScheduleVersion as ScheduleVersionRow
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.settings import AdaptationSuggestion, SettingChangeRequest
from app.models.step import Step as StepRow
from app.models.system import Reminder
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.common import (
    SessionSegment,
)
from app.schemas.execution import SessionSnapshot, SettingsSnapshot
from app.schemas.reschedule import (
    ApproveProposalData,
    ApproveProposalRequest,
    ProposedChanges,
)
from app.services import command_service, draft_service, run_service
from app.services.calendar_service import (
    migrate_primary_alias_link_in_place,
    resolve_task_iana_timezone,
    resolve_user_iana_timezone,
)
from app.services.calendar_service import (
    next_session_google_event_id as _next_session_google_event_id,
)
from app.services.plan.enrichment import build_calendar_event_text
from app.services.reschedule._facade import current_utc_now
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _ensure_aware,
    _extract_task_time_bounds,
    _get_current_schedule_revision,
    _load_external_and_manual_busy_items,
    _load_live_session_intervals_with_runs,
    _moved_segments,
    _moved_work_seconds,
    _uuid_or_404,
    _validation_error,
)
from app.services.reschedule.constants import (
    _TERMINAL_OR_ARCHIVED_STATUSES,
    STANDARD_INTER_SESSION_GAP_SECONDS,
    START_GRACE_SECONDS,
    FeasibilityData,
    ScheduleVersionData,
    SessionData,
    SourceRevisions,
)
from app.services.reschedule.continuation import (
    _check_continuation_chain_limit,
    _unpack_proposal_meta,
    _unpack_suggestion_id,
    _validate_continuation_chain_at_time,
)
from app.services.reschedule.empathy import _has_schedule_diff
from app.services.reschedule.planner import _get_unscheduled_pending_steps
from app.services.reschedule.settings_bridge import sync_active_steps_buffer_multiplier
from app.services.reschedule.staleness import _validate_postpone_replacements_live

logger = logging.getLogger(__name__)

async def _sync_calendar_on_approve(
    db: AsyncSession,
    owner: UUID,
    *,
    added_sessions: list[SessionRow],
    moved_sessions: list[SessionRow],
    cancelled_sessions: list[SessionRow],
    version: int,
) -> tuple[Literal["not_integrated", "pending"], bool]:
    """Tạo CalendarEventLink và CalendarSyncJob trong cùng transaction khi Approve UF6."""
    conn = await db.scalar(
        select(CalendarConnection)
        .where(
            CalendarConnection.user_id == owner,
            CalendarConnection.connection_state == "connected",
            CalendarConnection.write_calendar_id.is_not(None),
        )
        .order_by(CalendarConnection.created_at.desc())
        .limit(1)
    )
    if conn is None or not conn.write_calendar_id:
        return "not_integrated", False

    latest_cfg = await db.scalar(
        select(CalendarPreview)
        .where(
            CalendarPreview.user_id == owner,
            CalendarPreview.connection_id == conn.id,
            CalendarPreview.kind == "configuration",
            CalendarPreview.status == "confirmed",
        )
        .order_by(CalendarPreview.updated_at.desc(), CalendarPreview.created_at.desc())
        .limit(1)
    )
    existing_event_action = (
        (latest_cfg.payload or {}).get("existing_event_action")
        if latest_cfg is not None
        else None
    )

    job_enqueued = False
    all_step_ids = list({sess.step_id for sess in added_sessions + moved_sessions})
    step_titles: dict[UUID, str] = {}
    step_to_task_id: dict[UUID, UUID] = {}
    tasks_by_id: dict[UUID, TaskRow] = {}
    default_user_tz = await resolve_user_iana_timezone(db, owner)
    if all_step_ids:
        st_rows = (
            await db.execute(
                select(StepRow.id, StepRow.title, StepRow.task_id).where(
                    StepRow.user_id == owner,
                    StepRow.id.in_(all_step_ids),
                )
            )
        ).all()
        for st_id, st_title, st_task_id in st_rows:
            step_titles[st_id] = st_title
            step_to_task_id[st_id] = st_task_id
        task_uuids = list(set(step_to_task_id.values()))
        if task_uuids:
            t_rows = (
                await db.scalars(
                    select(TaskRow).where(
                        TaskRow.user_id == owner,
                        TaskRow.id.in_(task_uuids),
                    )
                )
            ).all()
            tasks_by_id = {t.id: t for t in t_rows}

    def _session_tz(sess: SessionRow) -> str:
        t_id = step_to_task_id.get(sess.step_id)
        return resolve_task_iana_timezone(
            tasks_by_id.get(t_id) if t_id is not None else None,
            fallback_tz=default_user_tz,
        )

    for sess in added_sessions:
        event_id = await _next_session_google_event_id(
            db,
            connection_id=conn.id,
            calendar_id=conn.write_calendar_id,
            session_id=sess.id,
        )
        link = CalendarEventLink(
            id=uuid4(),
            user_id=owner,
            session_id=sess.id,
            connection_id=conn.id,
            google_calendar_id=conn.write_calendar_id,
            google_event_id=event_id,
            google_etag=None,
            desired_schedule_revision=version,
            synced_schedule_revision=None,
            sync_state="pending",
            is_current=True,
        )
        db.add(link)
        await db.flush()

        summary, description = build_calendar_event_text(
            sess.title,
            step_titles.get(sess.step_id),
            sess.session_goal,
            sess.expected_output,
        )
        sess_tz = _session_tz(sess)
        payload_snapshot: dict[str, Any] = {
            "id": event_id,
            "summary": summary,
            "start": {
                "dateTime": _ensure_aware(sess.scheduled_start).isoformat(),
                "timeZone": sess_tz,
            },
            "end": {
                "dateTime": _ensure_aware(sess.scheduled_end).isoformat(),
                "timeZone": sess_tz,
            },
            "transparency": "opaque",
            "reminders": {"useDefault": False, "overrides": []},
            "extendedProperties": {
                "private": {
                    "proactive_session_id": str(sess.id),
                    "proactive_schedule_revision": str(version),
                }
            },
        }
        if description is not None:
            payload_snapshot["description"] = description
        db.add(
            CalendarSyncJob(
                id=uuid4(),
                user_id=owner,
                connection_id=conn.id,
                event_link_id=link.id,
                target_kind="session_event",
                target_ref=str(sess.id),
                operation="create",
                target_schedule_revision=version,
                expected_google_etag=None,
                payload_snapshot=payload_snapshot,
                idempotency_key=f"sync_session:{sess.id}:v{version}:create",
                job_state="queued",
                attempt_count=0,
            )
        )
        job_enqueued = True

    for sess in moved_sessions:
        all_current_links = list(
            (
                await db.scalars(
                    select(CalendarEventLink).where(
                        CalendarEventLink.user_id == owner,
                        CalendarEventLink.session_id == sess.id,
                        CalendarEventLink.is_current.is_(True),
                    )
                )
            ).all()
        )
        existing_link, non_alias_links = await migrate_primary_alias_link_in_place(
            db,
            conn=conn,
            current_links=all_current_links,
            target_cal_id=conn.write_calendar_id,
            session_id=sess.id,
            now_utc=datetime.now(UTC),
        )
        for lk in non_alias_links:
            # Đóng link cũ trên connection/calendar cũ trước khi tạo link mới trên write_calendar_id hiện hành
            lk.is_current = False
            lk.desired_schedule_revision = version
            if existing_event_action == "keep" and lk.connection_id == conn.id:
                # Tôn trọng cấu hình existing_event_action="keep": giữ nguyên sự kiện cũ trên Google Calendar
                if lk.sync_state == "synced":
                    lk.sync_state = "synced"
            else:
                lk.sync_state = "pending"
                db.add(
                    CalendarSyncJob(
                        id=uuid4(),
                        user_id=owner,
                        connection_id=lk.connection_id,
                        event_link_id=lk.id,
                        target_kind="session_event",
                        target_ref=str(sess.id),
                        operation="delete",
                        target_schedule_revision=version,
                        expected_google_etag=lk.google_etag,
                        payload_snapshot={
                            "id": lk.google_event_id,
                            "google_calendar_id": lk.google_calendar_id,
                        },
                        idempotency_key=f"sync_session:{sess.id}:v{version}:delete:{lk.id.hex[:8]}",
                        job_state="queued",
                        attempt_count=0,
                    )
                )
                job_enqueued = True

        if existing_link is None:
            event_id = await _next_session_google_event_id(
                db,
                connection_id=conn.id,
                calendar_id=conn.write_calendar_id,
                session_id=sess.id,
            )
            existing_link = CalendarEventLink(
                id=uuid4(),
                user_id=owner,
                session_id=sess.id,
                connection_id=conn.id,
                google_calendar_id=conn.write_calendar_id,
                google_event_id=event_id,
                google_etag=None,
                desired_schedule_revision=version,
                synced_schedule_revision=None,
                sync_state="pending",
                is_current=True,
            )
            db.add(existing_link)
            await db.flush()
            op = "create"
        else:
            event_id = (
                existing_link.google_event_id
                if existing_link.google_event_id
                else await _next_session_google_event_id(
                    db,
                    connection_id=conn.id,
                    calendar_id=conn.write_calendar_id,
                    session_id=sess.id,
                )
            )
            existing_link.desired_schedule_revision = version
            existing_link.sync_state = "pending"
            op = "update"

        summary, description = build_calendar_event_text(
            sess.title,
            step_titles.get(sess.step_id),
            sess.session_goal,
            sess.expected_output,
        )
        sess_tz = _session_tz(sess)
        payload_snapshot: dict[str, Any] = {
            "id": event_id,
            "summary": summary,
            "start": {
                "dateTime": _ensure_aware(sess.scheduled_start).isoformat(),
                "timeZone": sess_tz,
            },
            "end": {
                "dateTime": _ensure_aware(sess.scheduled_end).isoformat(),
                "timeZone": sess_tz,
            },
            "transparency": "opaque",
            "reminders": {"useDefault": False, "overrides": []},
            "extendedProperties": {
                "private": {
                    "proactive_session_id": str(sess.id),
                    "proactive_schedule_revision": str(version),
                }
            },
        }
        if description is not None:
            payload_snapshot["description"] = description
        db.add(
            CalendarSyncJob(
                id=uuid4(),
                user_id=owner,
                connection_id=conn.id,
                event_link_id=existing_link.id,
                target_kind="session_event",
                target_ref=str(sess.id),
                operation=op,
                target_schedule_revision=version,
                expected_google_etag=existing_link.google_etag if op == "update" else None,
                payload_snapshot=payload_snapshot,
                idempotency_key=f"sync_session:{sess.id}:v{version}:{op}",
                job_state="queued",
                attempt_count=0,
            )
        )
        job_enqueued = True

    for sess in cancelled_sessions:
        current_links = list(
            (
                await db.scalars(
                    select(CalendarEventLink).where(
                        CalendarEventLink.user_id == owner,
                        CalendarEventLink.session_id == sess.id,
                        CalendarEventLink.is_current.is_(True),
                    )
                )
            ).all()
        )
        for existing_link in current_links:
            existing_link.desired_schedule_revision = version
            existing_link.sync_state = "pending"
            idem_suffix = (
                ""
                if (
                    existing_link.connection_id == conn.id
                    and existing_link.google_calendar_id == conn.write_calendar_id
                )
                else f":{existing_link.id.hex[:8]}"
            )
            db.add(
                CalendarSyncJob(
                    id=uuid4(),
                    user_id=owner,
                    connection_id=existing_link.connection_id,
                    event_link_id=existing_link.id,
                    target_kind="session_event",
                    target_ref=str(sess.id),
                    operation="delete",
                    target_schedule_revision=version,
                    expected_google_etag=existing_link.google_etag,
                    payload_snapshot={
                        "id": existing_link.google_event_id,
                        "google_calendar_id": existing_link.google_calendar_id,
                    },
                    idempotency_key=f"sync_session:{sess.id}:v{version}:delete{idem_suffix}",
                    job_state="queued",
                    attempt_count=0,
                )
            )
            job_enqueued = True

    return ("pending" if job_enqueued else "not_integrated"), job_enqueued


def _session_row_to_schema(sess: SessionRow, link_id: str | None = None) -> SessionData:
    due_at = sess.start_decision_due_at or (
        _ensure_aware(sess.scheduled_start) + timedelta(seconds=START_GRACE_SECONDS)
    )
    return SessionData(
        session_id=str(sess.id),
        step_id=str(sess.step_id),
        scheduled_start=_ensure_aware(sess.scheduled_start),
        scheduled_end=_ensure_aware(sess.scheduled_end),
        title=sess.title,
        session_goal=sess.session_goal,
        expected_output=sess.expected_output,
        micro_task_text=sess.micro_task_text,
        micro_task_seconds=sess.micro_task_seconds,
        work_seconds=sess.work_seconds,
        rest_seconds=sess.rest_seconds,
        segments=[SessionSegment.model_validate(seg) for seg in (sess.segments or [])],
        duration_seconds=sess.duration_seconds,
        schedule_revision=sess.schedule_revision,
        status=cast(
            Literal["scheduled", "in_progress", "completed", "incomplete", "skipped", "cancelled"],
            sess.status,
        ),
        calendar_event_link_id=link_id,
        start_state=cast(
            Literal[
                "waiting",
                "not_started",
                "started",
                "pending",
                "missed_pending_replan",
                "superseded",
            ],
            sess.start_state,
        ),
        start_decision_due_at=_ensure_aware(due_at),
    )


async def _revalidate_normal_proposal_live_under_lock(
    db: AsyncSession,
    owner: UUID,
    *,
    row: RescheduleProposal,
    changes: ProposedChanges,
    approve_now: datetime,
    current_sched_rev: int,
) -> None:
    """Re-validate sống 5 ràng buộc cứng + manual_busy + cùng Task/pairwise/intra-step dưới lock (BUG-06).

    Tuyệt đối không gọi Google HTTP bên trong hàm này; chỉ đọc DB & PlanningContext đã lưu từ Pha A.
    """
    gap_td = timedelta(seconds=STANDARD_INTER_SESSION_GAP_SECONDS)

    def _raise_preview_stale(message: str) -> NoReturn:
        raise AppError(
            status_code=409,
            code="PREVIEW_STALE",
            message=message,
            current_revisions={
                "schedule": current_sched_rev,
                "proposal_revision": row.proposal_revision,
            },
            next_action="rebuild_and_review",
        )

    planned_moves: dict[UUID, tuple[datetime, datetime, UUID | None, UUID | None]] = {}
    planned_items: list[tuple[str, UUID | None, UUID | None, datetime, datetime]] = []
    moved_uuids: set[UUID] = set()
    cancelled_uuids: set[UUID] = set()
    for c_item in changes.sessions_to_cancel:
        try:
            cancelled_uuids.add(UUID(str(c_item.session_id)))
        except ValueError:
            pass

    missing_mv_task_sids: set[UUID] = set()
    for mv in changes.sessions_to_move:
        if not mv.task_id:
            try:
                missing_mv_task_sids.add(UUID(str(mv.session_id)))
            except ValueError:
                pass
    mv_sess_to_task: dict[UUID, UUID] = {}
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
        mv_sess_to_task = {sid: tid for sid, tid in pair_rows}

    for mv in changes.sessions_to_move:
        t_start = mv.to_start or (mv.after.start if mv.after else None)
        t_end = mv.to_end or (mv.after.end if mv.after else None)
        if t_start is None or t_end is None:
            continue
        s_utc = _ensure_aware(t_start).astimezone(UTC)
        e_utc = _ensure_aware(t_end).astimezone(UTC)
        try:
            m_uuid = UUID(str(mv.session_id))
        except ValueError:
            continue
        t_uuid = UUID(str(mv.task_id)) if mv.task_id else mv_sess_to_task.get(m_uuid)
        st_uuid = UUID(str(mv.step_id)) if mv.step_id else None
        moved_uuids.add(m_uuid)
        planned_moves[m_uuid] = (s_utc, e_utc, t_uuid, st_uuid)
        planned_items.append((str(m_uuid), t_uuid, st_uuid, s_utc, e_utc))

    for ad in changes.sessions_to_add:
        s_utc = _ensure_aware(ad.after.start).astimezone(UTC)
        e_utc = _ensure_aware(ad.after.end).astimezone(UTC)
        try:
            t_uuid = UUID(str(ad.task_id))
            st_uuid = UUID(str(ad.after.step_id))
        except ValueError:
            t_uuid = None
            st_uuid = None
        planned_items.append((ad.temp_session_id, t_uuid, st_uuid, s_utc, e_utc))

    # 1. Nạp deadline hiệu lực (phủ proposed_time_constraint cho target_task_id)
    eff_target_tid: UUID | None = row.target_task_id
    if eff_target_tid is None and len(row.allowed_task_ids or []) == 1:
        try:
            eff_target_tid = UUID(str(row.allowed_task_ids[0]))
        except ValueError:
            eff_target_tid = None

    affected_task_uuids: set[UUID] = {t for _, t, _, _, _ in planned_items if t is not None}
    if eff_target_tid is not None:
        affected_task_uuids.add(eff_target_tid)

    task_bounds: dict[UUID, tuple[datetime | None, datetime | None]] = {}
    if affected_task_uuids:
        t_rows = list(
            (
                await db.scalars(
                    select(TaskRow)
                    .where(TaskRow.user_id == owner, TaskRow.id.in_(affected_task_uuids))
                    .execution_options(populate_existing=True)
                )
            ).all()
        )
        for t_row in t_rows:
            task_bounds[t_row.id] = _extract_task_time_bounds(t_row)

    if changes.proposed_time_constraint is not None and eff_target_tid is not None:
        ptc = changes.proposed_time_constraint
        ptc_start = _ensure_aware(ptc.start_at).astimezone(UTC) if ptc.start_at is not None else None
        ptc_end_raw = ptc.deadline_at if ptc.kind == "deadline" else ptc.finish_by_at
        ptc_end = _ensure_aware(ptc_end_raw).astimezone(UTC) if ptc_end_raw is not None else None
        task_bounds[eff_target_tid] = (ptc_start, ptc_end)

    # Nếu có proposed_time_constraint thu hẹp hạn chót/mốc bắt đầu, kiểm tra cả phiên chưa dời của target_task_id
    if changes.proposed_time_constraint is not None and eff_target_tid is not None:
        t_start_lim, t_end_lim = task_bounds.get(eff_target_tid, (None, None))
        unmoved_target_sessions = list(
            (
                await db.scalars(
                    select(SessionRow)
                    .join(StepRow, StepRow.id == SessionRow.step_id)
                    .where(
                        SessionRow.user_id == owner,
                        StepRow.user_id == owner,
                        StepRow.task_id == eff_target_tid,
                        StepRow.status.notin_(_TERMINAL_OR_ARCHIVED_STATUSES),
                        SessionRow.status == "scheduled",
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
        )
        for u_s in unmoved_target_sessions:
            if u_s.id in moved_uuids or u_s.id in cancelled_uuids:
                continue
            u_start = _ensure_aware(u_s.scheduled_start).astimezone(UTC)
            u_end = _ensure_aware(u_s.scheduled_end).astimezone(UTC)
            if t_end_lim is not None and u_end > t_end_lim:
                _raise_preview_stale(
                    "Một phiên chưa dời vượt quá thời hạn mới. Vui lòng tính toán lại đề xuất."
                )
            if t_start_lim is not None and u_start < t_start_lim:
                _raise_preview_stale(
                    "Một phiên chưa dời nằm trước mốc bắt đầu mới. Vui lòng tính toán lại đề xuất."
                )

    # Kiểm tra các phiên scheduled chưa dời (kể cả khi planned_items rỗng do chỉ đổi deadline/skip/cancel — M-T3-3)
    unmoved_check_task_uuids: set[UUID] = set()
    if eff_target_tid is not None:
        unmoved_check_task_uuids.add(eff_target_tid)
    for raw_aff_tid in row.affected_task_ids or []:
        try:
            unmoved_check_task_uuids.add(UUID(str(raw_aff_tid)))
        except ValueError:
            continue
    if unmoved_check_task_uuids:
        skip_step_uuids_set: set[UUID] = set()
        for sk in changes.steps_to_skip:
            try:
                skip_step_uuids_set.add(UUID(str(sk.step_id)))
            except ValueError:
                continue
        unmoved_live_sessions = list(
            (
                await db.scalars(
                    select(SessionRow)
                    .join(StepRow, StepRow.id == SessionRow.step_id)
                    .where(
                        SessionRow.user_id == owner,
                        StepRow.user_id == owner,
                        StepRow.task_id.in_(unmoved_check_task_uuids),
                        StepRow.status.notin_(_TERMINAL_OR_ARCHIVED_STATUSES),
                        SessionRow.status == "scheduled",
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
        )
        for u_s in unmoved_live_sessions:
            if (
                u_s.id in moved_uuids
                or u_s.id in cancelled_uuids
                or u_s.step_id in skip_step_uuids_set
            ):
                continue
            if _ensure_aware(u_s.scheduled_start).astimezone(UTC) < approve_now:
                _raise_preview_stale(
                    "Một phiên chưa dời của công việc đã trôi qua giờ bắt đầu. Vui lòng tính toán lại đề xuất."
                )

    if not planned_items:
        return

    # 2. Kiểm tra mốc bắt đầu, deadline & cặp đôi giữa các phiên được dời/thêm
    for _, t_uuid, _, s_utc, e_utc in planned_items:
        if s_utc < approve_now:
            _raise_preview_stale("Khung giờ đề xuất đã trôi qua. Vui lòng tính toán lại đề xuất lịch.")
        if t_uuid is not None and t_uuid in task_bounds:
            s_lim, d_lim = task_bounds[t_uuid]
            if d_lim is not None and e_utc > d_lim:
                _raise_preview_stale(
                    "Khung giờ đề xuất vượt quá hạn chót hiện hành. Vui lòng tính toán lại đề xuất."
                )
            if s_lim is not None and s_utc < s_lim:
                _raise_preview_stale(
                    "Khung giờ đề xuất nằm trước mốc bắt đầu cho phép của công việc. Vui lòng tính toán lại đề xuất."
                )

    for idx_i in range(len(planned_items)):
        _, _, _, s1, e1 = planned_items[idx_i]
        for idx_j in range(idx_i + 1, len(planned_items)):
            _, _, _, s2, e2 = planned_items[idx_j]
            if not (e1 + gap_td <= s2 or e2 + gap_td <= s1):
                _raise_preview_stale(
                    "Các phiên trong đề xuất bị trùng giờ hoặc chưa cách nhau đủ 15 phút. Vui lòng tính toán lại."
                )

    # 3. Kiểm tra trùng Google Calendar ngoại vi (đã lọc ProPlan) và manual_busy_intervals (0s gap, chỉ đọc DB)
    min_start = min(item[3] for item in planned_items)
    max_end = max(item[4] for item in planned_items)
    ext_google_busy, manual_busy_items, _, _ = await _load_external_and_manual_busy_items(
        db, owner, min_start - timedelta(hours=1), max_end + timedelta(hours=1)
    )
    for _, _, _, s_utc, e_utc in planned_items:
        for g_busy in ext_google_busy:
            if not (e_utc <= g_busy.start or g_busy.end <= s_utc):
                _raise_preview_stale(
                    "Khung giờ đề xuất trùng lịch Google Calendar mới cập nhật. Vui lòng tính toán lại."
                )
        for m_busy in manual_busy_items:
            if not (e_utc <= m_busy.start or m_busy.end <= s_utc):
                _raise_preview_stale(
                    "Khung giờ đề xuất trùng khung bận đã khai báo. Vui lòng tính toán lại."
                )

    # 4. Kiểm tra va chạm (gap >= 900s) với toàn bộ phiên live khác (gắn giờ chạy thực tế SessionRun — C1)
    excluded_ids = moved_uuids | cancelled_uuids
    live_intervals = await _load_live_session_intervals_with_runs(
        db,
        owner,
        min_start=min_start,
        max_end=max_end,
        gap_td=gap_td,
        ref_now=approve_now,
        excluded_ids=excluded_ids,
    )
    for o_s, o_e in live_intervals:
        for _, _, _, s_utc, e_utc in planned_items:
            if not (e_utc + gap_td <= o_s or o_e + gap_td <= s_utc):
                _raise_preview_stale(
                    "Lịch thực tế hiện tại đã có phiên xung đột hoặc không đủ 15 phút nghỉ giữa hai phiên. Vui lòng tính toán lại."
                )

    # 5. Kiểm tra thứ tự Step i -> Step i+1 và thứ tự nội bộ trong cùng 1 Step (Session j -> j+1, gap >= 900s)
    if planned_moves:
        move_task_uuids: set[UUID] = set()
        for _, _, t_u, _ in planned_moves.values():
            if t_u is not None:
                move_task_uuids.add(t_u)
        if not move_task_uuids and moved_uuids:
            m_task_rows = (
                await db.scalars(
                    select(StepRow.task_id)
                    .join(SessionRow, SessionRow.step_id == StepRow.id)
                    .where(SessionRow.id.in_(moved_uuids), SessionRow.user_id == owner)
                )
            ).all()
            move_task_uuids.update(m_task_rows)

        for t_u in move_task_uuids:
            step_rows_t = list(
                (
                    await db.scalars(
                        select(StepRow)
                        .where(StepRow.user_id == owner, StepRow.task_id == t_u)
                        .execution_options(populate_existing=True)
                    )
                ).all()
            )
            order_by_step = {st.id: st.order_index for st in step_rows_t}
            sess_rows_t = list(
                (
                    await db.scalars(
                        select(SessionRow)
                        .join(StepRow, StepRow.id == SessionRow.step_id)
                        .where(
                            SessionRow.user_id == owner,
                            StepRow.task_id == t_u,
                            SessionRow.status.in_(("scheduled", "in_progress")),
                        )
                        .execution_options(populate_existing=True)
                    )
                ).all()
            )
            in_prog_ids_t = [
                s_t.id
                for s_t in sess_rows_t
                if s_t.status == "in_progress" and s_t.id not in cancelled_uuids
            ]
            latest_ip_run: dict[UUID, SessionRun] = {}
            if in_prog_ids_t:
                ip_runs = list(
                    (
                        await db.scalars(
                            select(SessionRun)
                            .where(
                                SessionRun.user_id == owner,
                                SessionRun.session_id.in_(in_prog_ids_t),
                            )
                            .execution_options(populate_existing=True)
                        )
                    ).all()
                )
                ip_runs.sort(
                    key=lambda r: (
                        1 if r.run_state in ("running", "paused") else 0,
                        _ensure_aware(r.ended_at or r.started_at).astimezone(UTC),
                        _ensure_aware(r.started_at).astimezone(UTC),
                    ),
                    reverse=True,
                )
                for r_ip_row in ip_runs:
                    if r_ip_row.session_id not in latest_ip_run:
                        latest_ip_run[r_ip_row.session_id] = r_ip_row
            seq: list[tuple[int, datetime, str, datetime, datetime]] = []
            for s_t in sess_rows_t:
                if s_t.id in cancelled_uuids:
                    continue
                st_ord = order_by_step.get(s_t.step_id, 0)
                orig_s = _ensure_aware(s_t.scheduled_start).astimezone(UTC)
                if s_t.id in planned_moves:
                    p_s, p_e, _, _ = planned_moves[s_t.id]
                elif s_t.status == "in_progress":
                    r_ip = latest_ip_run.get(s_t.id)
                    if r_ip is not None and r_ip.ended_at is not None:
                        p_s = _ensure_aware(r_ip.started_at).astimezone(UTC)
                        p_e = _ensure_aware(r_ip.ended_at).astimezone(UTC)
                    elif r_ip is not None:
                        p_s = _ensure_aware(r_ip.started_at).astimezone(UTC)
                        p_e = max(_ensure_aware(s_t.scheduled_end).astimezone(UTC), approve_now)
                    else:
                        p_s = orig_s
                        p_e = max(_ensure_aware(s_t.scheduled_end).astimezone(UTC), approve_now)
                else:
                    p_s = orig_s
                    p_e = _ensure_aware(s_t.scheduled_end).astimezone(UTC)
                seq.append((st_ord, orig_s, str(s_t.id), p_s, p_e))
            seq.sort(key=lambda item: (item[0], item[1], item[2]))
            for idx_k in range(len(seq) - 1):
                _, _, _, _, end_k = seq[idx_k]
                _, _, _, start_next, _ = seq[idx_k + 1]
                if end_k + gap_td > start_next:
                    _raise_preview_stale(
                        "Thứ tự bước hoặc thứ tự phiên trong cùng bước không còn hợp lệ. Vui lòng tính toán lại."
                    )


@command_service.durable_command("approve_proposal", ApproveProposalData, resource_arg="proposal_id")
async def approve_proposal(
    db: AsyncSession,
    *,
    user_id: str,
    proposal_id: str,
    idempotency_key: str,
    payload: ApproveProposalRequest,
    now: datetime | None = None,
) -> ApproveProposalData:
    """Dòng 37 trên API Sheet: POST /api/v1/proposals/{proposal_id}/approve."""
    approve_now = current_utc_now(now)
    owner = draft_service.resolve_user_uuid(user_id)
    prop_uuid = _uuid_or_404(proposal_id, "Không tìm thấy đề xuất điều chỉnh lịch.")

    row = await db.scalar(
        select(RescheduleProposal).where(
            RescheduleProposal.id == prop_uuid,
            RescheduleProposal.user_id == owner,
        )
    )
    if row is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy đề xuất điều chỉnh lịch.",
            next_action="reload",
        )

    if row.status != "pending":
        raise AppError(
            status_code=409,
            code="PROPOSAL_CHANGED",
            message="Đề xuất điều chỉnh lịch không còn ở trạng thái chờ duyệt.",
            current_revisions={"proposal_revision": row.proposal_revision},
            next_action="reload_and_review",
        )

    if row.proposal_revision != payload.expected_proposal_revision:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản đề xuất đã thay đổi.",
            current_revisions={"proposal_revision": row.proposal_revision},
            next_action="reload_and_review",
        )

    prop_revs = SourceRevisions.model_validate(row.source_revisions)
    current_sched_rev = await _get_current_schedule_revision(db, owner)
    db_revs, present = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=str(row.target_task_id) if row.target_task_id else None,
        allowed_task_ids=row.allowed_task_ids,
        fallback_revisions=prop_revs,
    )

    # Kiểm tra expected_base_schedule_revision và expected_source_revisions
    if (
        payload.expected_base_schedule_revision != row.base_schedule_revision
        or (present["schedule"] and current_sched_rev != row.base_schedule_revision)
    ):
        raise AppError(
            status_code=409,
            code="SOURCE_CHANGED",
            message="Lịch chính thức đã thay đổi kể từ khi tạo đề xuất. Vui lòng tính toán lại.",
            current_revisions={
                "schedule": current_sched_rev,
                "proposal_revision": row.proposal_revision,
            },
            next_action="rebuild_and_review",
        )

    if payload.expected_source_revisions != prop_revs or (
        (present["task"] and db_revs.task != prop_revs.task)
        or (present["availability"] and db_revs.availability != prop_revs.availability)
        or (present["settings"] and db_revs.settings != prop_revs.settings)
        or (present["calendar"] and db_revs.calendar != prop_revs.calendar)
    ):
        raise AppError(
            status_code=409,
            code="SOURCE_CHANGED",
            message="Dữ liệu nguồn (công việc, giờ rảnh, cài đặt hoặc lịch) đã thay đổi.",
            current_revisions=db_revs.model_dump(),
            next_action="rebuild_and_review",
        )

    feas = FeasibilityData.model_validate(row.feasibility)
    if feas.status != "feasible" or not feas.confirmable:
        raise AppError(
            status_code=409,
            code="PLAN_NOT_CONFIRMABLE",
            message="Đề xuất lịch chưa đủ điều kiện khả thi để áp dụng.",
            next_action="rebuild_and_review",
        )

    # Kiểm tra không có SessionRun đang chạy song song
    active_run = await db.scalar(
        select(SessionRun)
        .where(
            SessionRun.user_id == owner,
            SessionRun.run_state.in_(("running", "paused")),
        )
        .execution_options(populate_existing=True)
    )
    if active_run is not None:
        raise AppError(
            status_code=409,
            code="ACTIVE_RUN_EXISTS",
            message="Đang có một phiên tập trung khác đang chạy.",
            next_action="finish_active_run",
        )

    changes, _, cont_req, gap_ex, start_win, app_env, _ = _unpack_proposal_meta(
        row.proposed_changes
    )
    if (
        row.trigger_reason in ("user_reschedule", "checkin_busy", "checkin_incomplete")
        and cont_req is None
        and not _has_schedule_diff(changes)
    ):
        raise AppError(
            status_code=409,
            code="PLAN_NOT_CONFIRMABLE",
            message="Lịch đã ở đúng thời gian yêu cầu. Không có thay đổi cần áp dụng.",
            next_action="rebuild_and_review",
        )

    # Kiểm tra R05: start_window & approval_envelope theo thời điểm bấm thực tế (approve_now)
    if start_win is not None:
        if approve_now > _ensure_aware(start_win.not_after) or approve_now > _ensure_aware(
            start_win.latest_start
        ):
            raise AppError(
                status_code=409,
                code="PREVIEW_STALE",
                message="Đã quá khung giờ cho phép bắt đầu phiên làm tiếp. Vui lòng tính toán lại đề xuất.",
                current_revisions={
                    "schedule": row.base_schedule_revision,
                    "proposal_revision": row.proposal_revision,
                },
                next_action="rebuild_and_review",
            )

    if app_env is not None:
        earliest = (
            _ensure_aware(start_win.earliest_start) if start_win is not None else approve_now
        )
        actual_start = max(approve_now, earliest)
        required_end_plus_break = actual_start + timedelta(
            seconds=app_env.continuation_fixed_work_seconds
            + app_env.continuation_min_break_after_seconds
        )
        for bound in app_env.shifted_sessions_bounds:
            if required_end_plus_break > _ensure_aware(bound.latest_start):
                raise AppError(
                    status_code=409,
                    code="PREVIEW_STALE",
                    message="Thời điểm duyệt hiện tại không còn đủ khoảng trống cho thời lượng làm và nghỉ tối thiểu.",
                    current_revisions={
                        "schedule": row.base_schedule_revision,
                        "proposal_revision": row.proposal_revision,
                    },
                    next_action="rebuild_and_review",
                )
        # Re-validate toàn chuỗi Continuation trên dữ liệu DB live tại `approve_now` (UF6-BUG-01 / RG02)
        chain_ok = await _validate_continuation_chain_at_time(
            db,
            owner,
            proposal=row,
            changes=changes,
            gap_exceptions=gap_ex,
            start_win=start_win,
            app_env=app_env,
            ref_now=approve_now,
            start_continuation=bool(payload.start_continuation),
        )
        if not chain_ok:
            raise AppError(
                status_code=409,
                code="PREVIEW_STALE",
                message="Lịch thực tế hiện tại không còn đủ khoảng nghỉ tối thiểu 15 phút hoặc bị vướng lịch cố định. Vui lòng tính toán lại đề xuất.",
                current_revisions={
                    "schedule": row.base_schedule_revision,
                    "proposal_revision": row.proposal_revision,
                },
                next_action="rebuild_and_review",
            )
    else:
        # Với đề xuất thường: kiểm tra không có phiên nào trong proposed_changes đã trôi qua approve_now
        for mv in changes.sessions_to_move:
            target_start = mv.to_start or (mv.after.start if mv.after else None)
            if target_start is not None and _ensure_aware(target_start) < approve_now:
                raise AppError(
                    status_code=409,
                    code="PREVIEW_STALE",
                    message="Khung giờ đề xuất đã trôi qua. Vui lòng tính toán lại đề xuất lịch.",
                    current_revisions={
                        "schedule": row.base_schedule_revision,
                        "proposal_revision": row.proposal_revision,
                    },
                    next_action="rebuild_and_review",
                )
        for ad in changes.sessions_to_add:
            if _ensure_aware(ad.after.start) < approve_now:
                raise AppError(
                    status_code=409,
                    code="PREVIEW_STALE",
                    message="Khung giờ đề xuất đã trôi qua. Vui lòng tính toán lại đề xuất lịch.",
                    current_revisions={
                        "schedule": row.base_schedule_revision,
                        "proposal_revision": row.proposal_revision,
                    },
                    next_action="rebuild_and_review",
                )

    source_run: SessionRun | None = None
    if payload.start_continuation:
        if cont_req is None:
            raise _validation_error(
                "Đề xuất này không phải là đề xuất làm tiếp (continuation).",
                "start_continuation",
            )
        source_run = await db.scalar(
            select(SessionRun).where(
                SessionRun.id == _uuid_or_404(cont_req.source_run_id),
                SessionRun.user_id == owner,
            )
        )
        if source_run is None:
            raise AppError(
                status_code=404,
                code="RESOURCE_NOT_FOUND",
                message="Không tìm thấy lượt chạy nguồn.",
                next_action="reload",
            )
        if source_run.revision != payload.expected_source_run_revision:
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Phiên bản lượt chạy nguồn đã thay đổi.",
                current_revisions={"run_revision": source_run.revision},
                next_action="reload_and_review",
            )
        await _check_continuation_chain_limit(db, owner, source_run)

    # Pre-Mutation Integrity Guard (H1-01): xác minh trạng thái live của toàn bộ đích trước khi ghi DB
    terminal_step_task_statuses = _TERMINAL_OR_ARCHIVED_STATUSES

    def _raise_stale_target() -> NoReturn:
        raise AppError(
            status_code=409,
            code="SOURCE_CHANGED",
            message="Một số phiên, bước hoặc công việc mục tiêu đã thay đổi trạng thái kể từ khi tạo đề xuất. Vui lòng tính toán lại.",
            current_revisions={
                "schedule": current_sched_rev,
                "proposal_revision": row.proposal_revision,
            },
            next_action="rebuild_and_review",
        )

    def _parse_uuid_or_stale(raw_id: str | None) -> UUID:
        try:
            return UUID(str(raw_id))
        except (ValueError, TypeError, AttributeError):
            _raise_stale_target()

    added_step_ids: set[UUID] = set()
    if changes.steps_to_add:
        step_task_uuids: set[UUID] = set()
        for st_item in changes.steps_to_add:
            added_step_ids.add(_parse_uuid_or_stale(st_item.step_id))
            step_task_uuids.add(_parse_uuid_or_stale(st_item.task_id))
        step_tasks_by_id = {
            t.id: t
            for t in (
                await db.scalars(
                    select(TaskRow)
                    .where(TaskRow.user_id == owner, TaskRow.id.in_(step_task_uuids))
                    .execution_options(populate_existing=True)
                )
            ).all()
        }
        for t_uuid in step_task_uuids:
            t_obj = step_tasks_by_id.get(t_uuid)
            if t_obj is None or t_obj.status in terminal_step_task_statuses:
                _raise_stale_target()

    target_session_uuids = {
        _parse_uuid_or_stale(item.session_id)
        for item in [*changes.sessions_to_cancel, *changes.sessions_to_move]
    }
    if target_session_uuids:
        sess_by_id = {
            s.id: s
            for s in (
                await db.scalars(
                    select(SessionRow)
                    .where(
                        SessionRow.user_id == owner,
                        SessionRow.id.in_(target_session_uuids),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
        }
        if len(sess_by_id) != len(target_session_uuids) or any(
            s.status != "scheduled" for s in sess_by_id.values()
        ):
            _raise_stale_target()
        active_run_on_targets = await db.scalar(
            select(SessionRun.id)
            .where(
                SessionRun.user_id == owner,
                SessionRun.session_id.in_(target_session_uuids),
                SessionRun.run_state.in_(("running", "paused")),
            )
            .execution_options(populate_existing=True)
            .limit(1)
        )
        if active_run_on_targets is not None:
            _raise_stale_target()

        target_step_uuids = {s.step_id for s in sess_by_id.values()}
        step_by_id = {
            st.id: st
            for st in (
                await db.scalars(
                    select(StepRow)
                    .where(StepRow.user_id == owner, StepRow.id.in_(target_step_uuids))
                    .execution_options(populate_existing=True)
                )
            ).all()
        }
        if len(step_by_id) != len(target_step_uuids) or any(
            st.status in terminal_step_task_statuses for st in step_by_id.values()
        ):
            _raise_stale_target()

        target_task_uuids = {st.task_id for st in step_by_id.values()}
        task_by_id = {
            t.id: t
            for t in (
                await db.scalars(
                    select(TaskRow)
                    .where(TaskRow.user_id == owner, TaskRow.id.in_(target_task_uuids))
                    .execution_options(populate_existing=True)
                )
            ).all()
        }
        if len(task_by_id) != len(target_task_uuids) or any(
            t.status in terminal_step_task_statuses for t in task_by_id.values()
        ):
            _raise_stale_target()

    if changes.sessions_to_add:
        add_target_step_uuids: set[UUID] = set()
        for a_item in changes.sessions_to_add:
            step_uuid = _parse_uuid_or_stale(a_item.after.step_id)
            if step_uuid not in added_step_ids:
                add_target_step_uuids.add(step_uuid)
        if add_target_step_uuids:
            add_steps_by_id = {
                st.id: st
                for st in (
                    await db.scalars(
                        select(StepRow)
                        .where(
                            StepRow.user_id == owner,
                            StepRow.id.in_(add_target_step_uuids),
                        )
                        .execution_options(populate_existing=True)
                    )
                ).all()
            }
            if len(add_steps_by_id) != len(add_target_step_uuids) or any(
                st.status in terminal_step_task_statuses for st in add_steps_by_id.values()
            ):
                _raise_stale_target()

            add_task_uuids = {st.task_id for st in add_steps_by_id.values()}
            add_tasks_by_id = {
                t.id: t
                for t in (
                    await db.scalars(
                        select(TaskRow)
                        .where(TaskRow.user_id == owner, TaskRow.id.in_(add_task_uuids))
                        .execution_options(populate_existing=True)
                    )
                ).all()
            }
            if len(add_tasks_by_id) != len(add_task_uuids) or any(
                t.status in terminal_step_task_statuses for t in add_tasks_by_id.values()
            ):
                _raise_stale_target()
        if not await _validate_postpone_replacements_live(db, owner, changes):
            _raise_stale_target()

    if changes.steps_to_skip:
        skip_step_uuids_guard: set[UUID] = {
            _parse_uuid_or_stale(sk.step_id) for sk in changes.steps_to_skip
        }
        skip_steps_by_id = {
            st.id: st
            for st in (
                await db.scalars(
                    select(StepRow)
                    .where(StepRow.user_id == owner, StepRow.id.in_(skip_step_uuids_guard))
                    .execution_options(populate_existing=True)
                )
            ).all()
        }
        if len(skip_steps_by_id) != len(skip_step_uuids_guard) or any(
            st.status in terminal_step_task_statuses for st in skip_steps_by_id.values()
        ):
            _raise_stale_target()
        skip_task_uuids_guard = {st.task_id for st in skip_steps_by_id.values()}
        skip_tasks_by_id = {
            t.id: t
            for t in (
                await db.scalars(
                    select(TaskRow)
                    .where(TaskRow.user_id == owner, TaskRow.id.in_(skip_task_uuids_guard))
                    .execution_options(populate_existing=True)
                )
            ).all()
        }
        if len(skip_tasks_by_id) != len(skip_task_uuids_guard) or any(
            t.status in terminal_step_task_statuses for t in skip_tasks_by_id.values()
        ):
            _raise_stale_target()
        live_in_progress_on_skip = await db.scalar(
            select(SessionRow.id)
            .where(
                SessionRow.user_id == owner,
                SessionRow.step_id.in_(skip_step_uuids_guard),
                SessionRow.status == "in_progress",
            )
            .execution_options(populate_existing=True)
            .limit(1)
        )
        if live_in_progress_on_skip is not None:
            _raise_stale_target()
        active_run_on_skip = await db.scalar(
            select(SessionRun.id)
            .join(SessionRow, SessionRow.id == SessionRun.session_id)
            .where(
                SessionRun.user_id == owner,
                SessionRow.user_id == owner,
                SessionRow.step_id.in_(skip_step_uuids_guard),
                SessionRun.run_state.in_(("running", "paused")),
            )
            .execution_options(populate_existing=True)
            .limit(1)
        )
        if active_run_on_skip is not None:
            _raise_stale_target()

    if changes.proposed_time_constraint is not None or changes.proposed_availability is not None:
        persist_target_tid_guard: UUID | None = row.target_task_id
        if persist_target_tid_guard is None:
            if len(row.allowed_task_ids or []) == 1:
                persist_target_tid_guard = _parse_uuid_or_stale(row.allowed_task_ids[0])
            else:
                _raise_stale_target()
        target_task_guard = await db.scalar(
            select(TaskRow)
            .where(
                TaskRow.user_id == owner,
                TaskRow.id == persist_target_tid_guard,
            )
            .execution_options(populate_existing=True)
        )
        if target_task_guard is None or target_task_guard.status in terminal_step_task_statuses:
            _raise_stale_target()

    if app_env is None:
        await _revalidate_normal_proposal_live_under_lock(
            db,
            owner,
            row=row,
            changes=changes,
            approve_now=approve_now,
            current_sched_rev=current_sched_rev,
        )

    next_version = row.base_schedule_revision + 1
    pref_row = await db.scalar(
        select(UserPreferenceRow).where(UserPreferenceRow.user_id == owner)
    )
    pending_req_offsets = (
        pref_row.requested_changes.get("reminder_offsets")
        if pref_row is not None
        and pref_row.pending_proposal_id == row.id
        and isinstance(pref_row.requested_changes, dict)
        else None
    )
    reminder_offsets = (
        list(pending_req_offsets)
        if pending_req_offsets
        else (
            pref_row.reminder_offsets
            if pref_row is not None and pref_row.reminder_offsets
            else [900, 600, 300]
        )
    )

    # 1. Áp dụng steps_to_add (nếu có)
    pending_req_prefs = (
        pref_row.requested_changes
        if pref_row is not None
        and pref_row.pending_proposal_id == row.id
        and isinstance(pref_row.requested_changes, dict)
        else {}
    )
    raw_pending_buf = pending_req_prefs.get("buffer_multiplier")
    has_pending_buffer_change = raw_pending_buf is not None
    old_buffer = (
        float(pref_row.buffer_multiplier)
        if pref_row is not None and pref_row.buffer_multiplier
        else 1.2
    )
    eff_buf = float(raw_pending_buf) if has_pending_buffer_change else old_buffer
    for st_item in changes.steps_to_add:
        st_uuid = UUID(st_item.step_id)
        existing_st = await db.scalar(
            select(StepRow).where(StepRow.id == st_uuid, StepRow.user_id == owner)
        )
        if existing_st is None:
            db.add(
                StepRow(
                    id=st_uuid,
                    user_id=owner,
                    task_id=UUID(st_item.task_id),
                    order_index=st_item.order_index,
                    title=st_item.title,
                    expected_output=st_item.expected_output or st_item.title,
                    estimated_base_seconds=st_item.estimated_base_seconds,
                    remaining_base_seconds=st_item.estimated_base_seconds,
                    buffer_multiplier=eff_buf,
                    estimate_source="reschedule",
                    status="pending",
                )
            )
    expanded_task_uuids: set[UUID] = set()
    if row.trigger_reason == "expand_next_horizon":
        if row.target_task_id is not None:
            expanded_task_uuids.add(row.target_task_id)
        for st_item in changes.steps_to_add:
            try:
                expanded_task_uuids.add(UUID(st_item.task_id))
            except ValueError:
                pass
        if changes.steps_to_add:
            raw_feas = row.feasibility if isinstance(row.feasibility, dict) else {}
            raw_preview = raw_feas.get("next_horizon_preview")
            next_unexpanded: str | None = None
            if isinstance(raw_preview, dict) and "unexpanded_scope" in raw_preview:
                raw_rem = raw_preview.get("unexpanded_scope")
                if isinstance(raw_rem, str) and raw_rem.strip():
                    next_unexpanded = raw_rem.strip()
            for exp_tid in expanded_task_uuids:
                exp_task = await db.scalar(
                    select(TaskRow).where(TaskRow.id == exp_tid, TaskRow.user_id == owner)
                )
                if exp_task is not None:
                    exp_task.unexpanded_scope = next_unexpanded
    await db.flush()

    # 2. Áp dụng sessions_to_cancel (BUG-04: không trừ công khi resegment UF7 hoặc thay thế postpone)
    steps_with_replacements: set[UUID] = set()
    for a_item in changes.sessions_to_add:
        try:
            steps_with_replacements.add(UUID(str(a_item.after.step_id)))
        except ValueError:
            pass
    skipped_step_uuids: set[UUID] = set()
    for sk_item in changes.steps_to_skip:
        try:
            skipped_step_uuids.add(UUID(str(sk_item.step_id)))
        except ValueError:
            pass

    cancelled_rows: list[SessionRow] = []
    manual_cancelled_by_step: dict[UUID, list[SessionRow]] = {}
    for c_item in changes.sessions_to_cancel:
        c_uuid = _uuid_or_404(c_item.session_id)
        s_row = await db.scalar(
            select(SessionRow).where(SessionRow.id == c_uuid, SessionRow.user_id == owner)
        )
        if s_row is not None:
            s_row.status = "cancelled"
            s_row.start_state = "superseded"
            s_row.schedule_revision = next_version
            s_row.updated_at = approve_now
            cancelled_rows.append(s_row)
            if (
                c_item.reason == "user_manual_cancel"
                and c_item.reason not in ("resegmented_by_settings_change", "replaced_by_postpone")
                and s_row.step_id not in steps_with_replacements
                and s_row.step_id not in skipped_step_uuids
            ):
                manual_cancelled_by_step.setdefault(s_row.step_id, []).append(s_row)
            old_rems = (
                await db.scalars(
                    select(Reminder).where(
                        Reminder.user_id == owner,
                        Reminder.session_id == s_row.id,
                        Reminder.delivery_state.in_(("scheduled", "snoozed")),
                    )
                )
            ).all()
            for rem in old_rems:
                rem.delivery_state = "cancelled"
                rem.updated_at = approve_now

    await db.flush()

    # 2b. Trừ remaining_base_seconds cho phiên hủy thủ công (user_manual_cancel) bằng math.floor
    tasks_to_check_status: set[UUID] = set()
    skipped_task_uuids: set[UUID] = set()
    for st_u, cancelled_list in manual_cancelled_by_step.items():
        st_row = await db.scalar(
            select(StepRow)
            .where(StepRow.id == st_u, StepRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if st_row is None:
            continue
        rem_active = list(
            (
                await db.scalars(
                    select(SessionRow)
                    .where(
                        SessionRow.user_id == owner,
                        SessionRow.step_id == st_u,
                        SessionRow.status.in_(("scheduled", "in_progress")),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
        )
        if not rem_active:
            st_row.remaining_base_seconds = 0
        else:
            rem_active_work = sum(int(s.work_seconds) for s in rem_active)
            work_multiplier = max(1.0, float(st_row.buffer_multiplier or 1.0)) * st_row.pace_multiplier
            base_deduct = sum(
                math.floor(int(s.work_seconds) / work_multiplier) for s in cancelled_list
            )
            st_row.remaining_base_seconds = max(
                0,
                min(
                    int(st_row.remaining_base_seconds) - base_deduct,
                    math.floor(rem_active_work / work_multiplier),
                ),
            )
        st_row.revision += 1
        st_row.updated_at = approve_now
        tasks_to_check_status.add(st_row.task_id)

    # 2c. Áp dụng steps_to_skip (đặt StepRow.status='skipped', remaining_base_seconds=0)
    for sk_item in changes.steps_to_skip:
        sk_uuid = _uuid_or_404(sk_item.step_id)
        st_row = await db.scalar(
            select(StepRow)
            .where(StepRow.id == sk_uuid, StepRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if st_row is not None:
            st_row.status = "skipped"
            st_row.remaining_base_seconds = 0
            st_row.revision += 1
            st_row.updated_at = approve_now
            tasks_to_check_status.add(st_row.task_id)
            skipped_task_uuids.add(st_row.task_id)
    if manual_cancelled_by_step or changes.steps_to_skip:
        await db.flush()

    # 3. Áp dụng sessions_to_add (bao gồm phiên Continuation)
    added_rows: list[SessionRow] = []
    continuation_session_row: SessionRow | None = None
    actual_cont_end: datetime | None = None

    for a_item in changes.sessions_to_add:
        after = a_item.after
        add_start = _ensure_aware(after.start)
        if payload.start_continuation and approve_now > add_start:
            add_start = approve_now
        add_end = add_start + timedelta(seconds=after.duration_seconds)

        is_cont_start = bool(
            payload.start_continuation
            and a_item.action == "create_continuation_session"
        )
        if a_item.action == "create_continuation_session":
            actual_cont_end = add_end
        new_sess = SessionRow(
            id=uuid4(),
            user_id=owner,
            step_id=UUID(after.step_id),
            scheduled_start=add_start,
            scheduled_end=add_end,
            title=after.title,
            session_goal=after.session_goal,
            expected_output=after.expected_output,
            micro_task_text=after.micro_task_text
            or "Mở tài liệu và bắt đầu 2 phút đầu tiên.",
            micro_task_seconds=after.micro_task_seconds,
            work_seconds=after.work_seconds,
            rest_seconds=after.rest_seconds,
            segments=[seg.model_dump() for seg in after.segments]
            if after.segments
            else [{"order_index": 0, "kind": "work", "duration_seconds": after.work_seconds}],
            duration_seconds=after.duration_seconds,
            schedule_revision=next_version,
            status="in_progress" if is_cont_start else "scheduled",
            start_state="started" if is_cont_start else "waiting",
            start_decision_due_at=add_start + timedelta(seconds=START_GRACE_SECONDS),
        )
        db.add(new_sess)
        added_rows.append(new_sess)
        if is_cont_start:
            continuation_session_row = new_sess
        else:
            for offset in reminder_offsets:
                fire_at = add_start - timedelta(seconds=offset)
                if fire_at < approve_now:
                    continue
                db.add(
                    Reminder(
                        user_id=owner,
                        session_id=new_sess.id,
                        schedule_revision=next_version,
                        kind="pre_session",
                        fire_at=fire_at,
                        dedupe_key=f"session:{new_sess.id}:version:{next_version}:reminder:{offset}",
                        delivery_state="scheduled",
                    )
                )
    await db.flush()

    applied_ids: dict[str, str] = {}
    for a_item, new_sess in zip(changes.sessions_to_add, added_rows, strict=False):
        ref = (
            getattr(a_item, "temp_session_id", None)
            or getattr(a_item, "session_ref", None)
            or getattr(a_item, "id", None)
        )
        if ref:
            applied_ids[str(ref)] = str(new_sess.id)
    if applied_ids:
        changes_dict = (
            dict(row.proposed_changes)
            if isinstance(row.proposed_changes, dict)
            else {}
        )
        changes_dict["applied_session_ids"] = applied_ids
        row.proposed_changes = changes_dict

    # 4. Áp dụng sessions_to_move
    moved_rows: list[SessionRow] = []
    min_break_after_cont = (
        app_env.continuation_min_break_after_seconds
        if app_env is not None
        else STANDARD_INTER_SESSION_GAP_SECONDS
    )
    is_continuation_shift = app_env is not None and actual_cont_end is not None
    prev_shifted_end = actual_cont_end if is_continuation_shift else None

    for idx, m_item in enumerate(changes.sessions_to_move):
        m_uuid = _uuid_or_404(m_item.session_id)
        s_row = await db.scalar(
            select(SessionRow).where(SessionRow.id == m_uuid, SessionRow.user_id == owner)
        )
        if s_row is None:
            continue
        target_start = m_item.to_start or (m_item.after.start if m_item.after else None)
        target_end = m_item.to_end or (m_item.after.end if m_item.after else None)
        if target_start is None or target_end is None:
            continue
        new_start = _ensure_aware(target_start)
        new_end = _ensure_aware(target_end)

        # Nếu bấm duyệt trễ hợp lệ trong start_window làm actual_cont_end nhích lên, đẩy nhẹ phiên kế tiếp
        if is_continuation_shift and prev_shifted_end is not None:
            req_gap = (
                min_break_after_cont if idx == 0 else STANDARD_INTER_SESSION_GAP_SECONDS
            )
            min_allowed = prev_shifted_end + timedelta(seconds=req_gap)
            if new_start < min_allowed:
                new_start = min_allowed
                new_end = new_start + timedelta(seconds=s_row.duration_seconds)

        # Chỉ áp dụng phần làm tròn đã hiển thị trong đề xuất. Giữ nguyên các
        # đề xuất cũ có thời lượng lẻ và không đụng tới phiên đang chạy.
        proposed_seconds = (new_end - new_start).total_seconds()
        if proposed_seconds != s_row.duration_seconds:
            moved_work = _moved_work_seconds(s_row)
            if s_row.status != "scheduled" or proposed_seconds != moved_work + s_row.rest_seconds:
                raise AppError(
                    status_code=409,
                    code="PREVIEW_STALE",
                    message="Thời lượng phiên đã thay đổi. Vui lòng tính lại đề xuất.",
                    next_action="rebuild_and_review",
                )
            s_row.segments = [seg.model_dump() for seg in _moved_segments(s_row)]
            s_row.work_seconds = moved_work
            s_row.duration_seconds = moved_work + s_row.rest_seconds
        s_row.scheduled_start = new_start
        s_row.scheduled_end = new_end
        s_row.schedule_revision = next_version
        if s_row.status == "scheduled":
            s_row.start_state = "waiting"
            s_row.start_decision_due_at = new_start + timedelta(seconds=START_GRACE_SECONDS)
        s_row.updated_at = approve_now
        moved_rows.append(s_row)
        if is_continuation_shift:
            prev_shifted_end = new_end

        # Hủy reminder cũ và tạo reminder mới cho phiên bản lịch mới
        old_rems = (
            await db.scalars(
                select(Reminder).where(
                    Reminder.user_id == owner,
                    Reminder.session_id == s_row.id,
                    Reminder.delivery_state.in_(("scheduled", "snoozed")),
                )
            )
        ).all()
        for rem in old_rems:
            rem.delivery_state = "cancelled"
            rem.updated_at = approve_now

        for offset in reminder_offsets:
            fire_at = new_start - timedelta(seconds=offset)
            if fire_at < approve_now:
                continue
            db.add(
                Reminder(
                    user_id=owner,
                    session_id=s_row.id,
                    schedule_revision=next_version,
                    kind="pre_session",
                    fire_at=fire_at,
                    dedupe_key=f"session:{s_row.id}:version:{next_version}:reminder:{offset}",
                    delivery_state="scheduled",
                )
            )
    await db.flush()

    # 4b. Cập nhật decomposition_state cho expand_next_horizon SAU khi đã flush toàn bộ sessions mới (UF6-BUG-08)
    if row.trigger_reason == "expand_next_horizon" and expanded_task_uuids:
        for exp_tid in expanded_task_uuids:
            exp_task = await db.scalar(
                select(TaskRow).where(TaskRow.id == exp_tid, TaskRow.user_id == owner)
            )
            if exp_task is not None:
                exp_default_buf = (
                    float(pref_row.buffer_multiplier)
                    if pref_row is not None and pref_row.buffer_multiplier > 0
                    else 1.2
                )
                remaining_pending = await _get_unscheduled_pending_steps(
                    db, owner, exp_tid, default_buffer=exp_default_buf
                )
                has_unexpanded = bool(
                    exp_task.unexpanded_scope and exp_task.unexpanded_scope.strip()
                )
                if not remaining_pending and not has_unexpanded:
                    exp_task.decomposition_state = "complete"
                    exp_task.extension_candidate_at = None
                else:
                    exp_task.decomposition_state = "partial"
                    latest_end = await db.scalar(
                        select(func.max(SessionRow.scheduled_end))
                        .join(StepRow, StepRow.id == SessionRow.step_id)
                        .where(
                            StepRow.user_id == owner,
                            StepRow.task_id == exp_tid,
                            SessionRow.status.notin_(("cancelled", "skipped")),
                        )
                    )
                    exp_task.extension_candidate_at = (
                        _ensure_aware(latest_end) if latest_end is not None else None
                    )
                exp_task.revision += 1
                exp_task.updated_at = approve_now
        await db.flush()

    # 4c. Lưu proposed_time_constraint / proposed_availability & cuộn trạng thái TaskRow (BUG-04: dùng 'skipped', không 'cancelled')
    mutated_task_rows: dict[UUID, TaskRow] = {}
    persist_target_tid: UUID | None = row.target_task_id
    if persist_target_tid is None and len(row.allowed_task_ids or []) == 1:
        try:
            persist_target_tid = UUID(str(row.allowed_task_ids[0]))
        except ValueError:
            persist_target_tid = None
    if persist_target_tid is not None and (
        changes.proposed_time_constraint is not None or changes.proposed_availability is not None
    ):
        target_t_row = await db.scalar(
            select(TaskRow)
            .where(TaskRow.id == persist_target_tid, TaskRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if target_t_row is not None:
            if changes.proposed_time_constraint is not None:
                target_t_row.time_constraint = changes.proposed_time_constraint.model_dump(
                    mode="json"
                )
            if changes.proposed_availability is not None:
                target_t_row.availability = changes.proposed_availability.model_dump(mode="json")
            mutated_task_rows[target_t_row.id] = target_t_row

    for t_chk_uuid in tasks_to_check_status:
        t_chk_row = mutated_task_rows.get(t_chk_uuid) or await db.scalar(
            select(TaskRow)
            .where(TaskRow.id == t_chk_uuid, TaskRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if t_chk_row is None:
            continue
        all_t_steps = list(
            (
                await db.scalars(
                    select(StepRow)
                    .where(StepRow.user_id == owner, StepRow.task_id == t_chk_uuid)
                    .execution_options(populate_existing=True)
                )
            ).all()
        )
        if (
            all_t_steps
            and all(st.status in ("completed", "skipped") for st in all_t_steps)
            and not (t_chk_row.unexpanded_scope and t_chk_row.unexpanded_scope.strip())
        ):
            if any(st.status == "completed" for st in all_t_steps):
                t_chk_row.status = "completed"
            else:
                t_chk_row.status = "skipped"
            mutated_task_rows[t_chk_row.id] = t_chk_row
        elif t_chk_uuid in skipped_task_uuids:
            mutated_task_rows[t_chk_row.id] = t_chk_row

    for m_t_row in mutated_task_rows.values():
        m_t_row.revision += 1
        m_t_row.updated_at = approve_now
    if mutated_task_rows:
        await db.flush()

    # 5. Đồng bộ Google Calendar Outbox trong cùng transaction
    cal_summary, job_enqueued = await _sync_calendar_on_approve(
        db,
        owner,
        added_sessions=added_rows,
        moved_sessions=moved_rows,
        cancelled_sessions=cancelled_rows,
        version=next_version,
    )
    await db.flush()

    # 6. Khởi tạo SessionRun nếu start_continuation=True
    cont_run_schema = None
    if payload.start_continuation and continuation_session_row is not None and source_run is not None:
        eff_rev = pref_row.effective_revision if pref_row is not None else 1
        link_id = await db.scalar(
            select(CalendarEventLink.id).where(
                CalendarEventLink.user_id == owner,
                CalendarEventLink.session_id == continuation_session_row.id,
                CalendarEventLink.is_current.is_(True),
            )
        )
        snapshot_metadata: dict[str, Any] = {}
        cont_task_id, cont_task_title, cont_is_last = (
            await run_service.resolve_session_snapshot_context(
                db,
                owner,
                continuation_session_row,
                exclude_remaining_session_ids=(source_run.session_id,),
                snapshot_metadata=snapshot_metadata,
            )
        )
        snap_model = SettingsSnapshot(
            effective_revision=eff_rev,
            session=SessionSnapshot(
                session_id=str(continuation_session_row.id),
                step_id=str(continuation_session_row.step_id),
                task_id=cont_task_id,
                task_title=cont_task_title,
                is_last_session_of_step=cont_is_last,
                scheduled_start=_ensure_aware(continuation_session_row.scheduled_start),
                scheduled_end=_ensure_aware(continuation_session_row.scheduled_end),
                title=continuation_session_row.title,
                session_goal=continuation_session_row.session_goal,
                expected_output=continuation_session_row.expected_output,
                micro_task_text=continuation_session_row.micro_task_text,
                micro_task_seconds=continuation_session_row.micro_task_seconds,
                work_seconds=continuation_session_row.work_seconds,
                rest_seconds=continuation_session_row.rest_seconds,
                segments=[
                    SessionSegment.model_validate(seg)
                    for seg in continuation_session_row.segments
                ],
                duration_seconds=continuation_session_row.duration_seconds,
                schedule_revision=next_version,
                status="in_progress",
                calendar_event_link_id=str(link_id) if link_id else None,
                start_state="started",
                start_decision_due_at=_ensure_aware(
                    continuation_session_row.start_decision_due_at
                    or (
                        continuation_session_row.scheduled_start
                        + timedelta(seconds=START_GRACE_SECONDS)
                    )
                ),
            ),
        )
        raw_snap = {**snap_model.model_dump(mode="json"), **snapshot_metadata}
        raw_snap["_continuation_of_run_id"] = str(source_run.id)

        cont_run_row = SessionRun(
            id=uuid4(),
            user_id=owner,
            session_id=continuation_session_row.id,
            device_id=str(payload.device_id),
            started_at=_ensure_aware(continuation_session_row.scheduled_start),
            ended_at=None,
            run_state="running",
            active_phase="work",
            segment_index=0,
            work_elapsed_seconds=0,
            rest_elapsed_seconds=0,
            actual_work_seconds=None,
            actual_source=None,
            outcome="unknown",
            checkin_timeout_at=None,
            dnd_release_at=None,
            settings_snapshot=raw_snap,
        )
        db.add(cont_run_row)
        await db.flush()

        db.add(
            RunEvent(
                id=uuid4(),
                user_id=owner,
                run_id=cont_run_row.id,
                client_event_id=str(payload.event_id),
                event_type="session_started",
                occurred_at=_ensure_aware(continuation_session_row.scheduled_start),
                payload={
                    "segment_index": 0,
                    "work_elapsed_seconds": 0,
                    "rest_elapsed_seconds": 0,
                    "continuation_of_run_id": str(source_run.id),
                },
            )
        )
        await db.flush()
        cont_run_schema = await run_service._run_to_schema(
            db, cont_run_row, settings_snapshot=snap_model, paused_seconds=0
        )

    # 7. Tạo ScheduleVersion mới
    version_row = ScheduleVersionRow(
        user_id=owner,
        version_number=next_version,
        base_version=row.base_schedule_revision,
        approved_at=approve_now,
        affected_task_ids=[str(x) for x in (row.affected_task_ids or [])],
        min_inter_session_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
        alarm_sync_state="pending",
    )
    db.add(version_row)

    # 8. Cập nhật trạng thái RescheduleProposal -> approved
    row.status = "approved"
    row.updated_at = approve_now

    await apply_linked_settings(
        db, owner=owner, row=row, pref_row=pref_row, approve_now=approve_now,
        handled_session_ids={s.id for s in [*added_rows, *moved_rows, *cancelled_rows]},
    )

    # 10. Chuẩn bị danh sách SessionData đầu ra
    output_session_rows = [*added_rows, *moved_rows]
    if not output_session_rows:
        output_session_rows = list(
            (
                await db.scalars(
                    select(SessionRow)
                    .where(
                        SessionRow.user_id == owner,
                        SessionRow.status.in_(("scheduled", "in_progress")),
                    )
                    .order_by(SessionRow.scheduled_start.asc())
                )
            ).all()
        )
    output_session_rows.sort(key=lambda s: _ensure_aware(s.scheduled_start))

    sess_ids = [s.id for s in output_session_rows]
    link_map: dict[UUID, str] = {}
    if sess_ids:
        links = (
            await db.scalars(
                select(CalendarEventLink).where(
                    CalendarEventLink.user_id == owner,
                    CalendarEventLink.session_id.in_(sess_ids),
                    CalendarEventLink.is_current.is_(True),
                )
            )
        ).all()
        link_map = {lk.session_id: str(lk.id) for lk in links}

    return ApproveProposalData(
        proposal_id=str(row.id),
        status="approved",
        schedule_version=ScheduleVersionData(
            version_number=next_version,
            base_version=row.base_schedule_revision,
            approved_at=approve_now,
            affected_task_ids=[str(x) for x in (row.affected_task_ids or [])],
            min_inter_session_gap_seconds=STANDARD_INTER_SESSION_GAP_SECONDS,
            alarm_sync_state="pending",
            calendar_sync_summary=cal_summary,
        ),
        updated_schedule_revision=next_version,
        sessions=[_session_row_to_schema(s, link_map.get(s.id)) for s in output_session_rows],
        continuation_session_id=str(continuation_session_row.id)
        if continuation_session_row is not None
        else None,
        continuation_run=cont_run_schema,
        calendar_sync_job_enqueued=job_enqueued,
    )


async def apply_linked_settings(
    db: AsyncSession,
    *,
    owner: UUID,
    row: RescheduleProposal,
    pref_row: UserPreferenceRow | None,
    approve_now: datetime,
    handled_session_ids: set[UUID],
) -> None:
    """Áp dụng UF7 và đồng bộ nhắc nhở. Không sửa lịch hay snapshot của lượt đang chạy."""
    pending = (
        pref_row.requested_changes
        if pref_row is not None and pref_row.pending_proposal_id == row.id
        and isinstance(pref_row.requested_changes, dict)
        else {}
    )
    pending_req_offsets = pending.get("reminder_offsets")
    has_pending_buffer_change = pending.get("buffer_multiplier") is not None
    if pref_row is not None and pref_row.pending_proposal_id == row.id:
        req_changes = pref_row.requested_changes or {}
        if isinstance(req_changes, dict):
            if "work_interval_seconds" in req_changes:
                pref_row.work_interval_seconds = int(req_changes["work_interval_seconds"])
            if "rest_interval_seconds" in req_changes:
                pref_row.rest_interval_seconds = int(req_changes["rest_interval_seconds"])
            if "micro_task_seconds" in req_changes:
                pref_row.micro_task_seconds = int(req_changes["micro_task_seconds"])
            if "reminder_offsets" in req_changes:
                pref_row.reminder_offsets = list(req_changes["reminder_offsets"])
            if "buffer_multiplier" in req_changes:
                pref_row.buffer_multiplier = float(req_changes["buffer_multiplier"])
            if "reminder_style" in req_changes:
                pref_row.reminder_style = str(req_changes["reminder_style"])
        pref_row.effective_revision = pref_row.requested_revision or (
            pref_row.effective_revision + 1
        )
        pref_row.requested_revision = None
        pref_row.requested_changes = None
        pref_row.pending_proposal_id = None
        pref_row.updated_at = approve_now

    # H1-07: Khi duyệt đổi reminder_offsets qua UF7->UF6, tái tạo Reminder cho các phiên tương lai chưa được động tới
    if pending_req_offsets is not None and pref_row is not None:
        reminder_offsets = pref_row.reminder_offsets
        untouched_stmt = select(SessionRow).where(
            SessionRow.user_id == owner,
            SessionRow.status == "scheduled",
            SessionRow.scheduled_start > approve_now,
        )
        if handled_session_ids:
            untouched_stmt = untouched_stmt.where(SessionRow.id.notin_(handled_session_ids))
        untouched_sessions = list((await db.scalars(untouched_stmt)).all())
        if untouched_sessions:
            existing_rems = list(
                (
                    await db.scalars(
                        select(Reminder).where(
                            Reminder.user_id == owner,
                            Reminder.session_id.in_([s.id for s in untouched_sessions]),
                            Reminder.delivery_state.in_(("scheduled", "snoozed")),
                        )
                    )
                ).all()
            )
            for rem in existing_rems:
                rem.delivery_state = "cancelled"
                rem.updated_at = approve_now
            for s in untouched_sessions:
                s_start_aware = _ensure_aware(s.scheduled_start)
                for offset in reminder_offsets:
                    fire_at = s_start_aware - timedelta(seconds=offset)
                    if fire_at < approve_now:
                        continue
                    key = (
                        f"session:{s.id}:version:{s.schedule_revision}"
                        f":reminder:{offset}:pref:{pref_row.effective_revision}"
                    )
                    try:
                        async with db.begin_nested():
                            db.add(
                                Reminder(
                                    user_id=owner,
                                    session_id=s.id,
                                    schedule_revision=s.schedule_revision,
                                    kind="pre_session",
                                    fire_at=fire_at,
                                    dedupe_key=key,
                                    delivery_state="scheduled",
                                )
                            )
                            await db.flush()
                    except IntegrityError:
                        pass

    setting_reqs = (
        await db.scalars(
            select(SettingChangeRequest).where(
                SettingChangeRequest.user_id == owner,
                SettingChangeRequest.pending_proposal_id == row.id,
                SettingChangeRequest.application_state.in_(
                    ("pending_review", "pending_proposal")
                ),
            )
        )
    ).all()
    linked_sugg_ids: set[UUID] = set()
    for s_req in setting_reqs:
        s_req.application_state = "applied"
        if pref_row is not None:
            s_req.effective_revision = pref_row.effective_revision
        s_req.requested_revision = None
        if isinstance(s_req.requested_changes, dict):
            raw_sid = s_req.requested_changes.get("suggestion_id")
            if raw_sid:
                try:
                    linked_sugg_ids.add(UUID(str(raw_sid)))
                except ValueError:
                    pass
            req_avail = s_req.requested_changes.get("availability")
            req_task_id = s_req.requested_changes.get("target_task_id")
            if req_avail is not None and req_task_id:
                try:
                    t_uuid = UUID(str(req_task_id))
                    t_row = await db.scalar(
                        select(TaskRow).where(
                            TaskRow.id == t_uuid,
                            TaskRow.user_id == owner,
                            TaskRow.status != "cancelled",
                        )
                    )
                    if t_row is not None:
                        t_row.availability = req_avail
                        t_row.revision = s_req.requested_availability_revision or (
                            t_row.revision + 1
                        )
                        t_row.updated_at = approve_now
                        s_req.effective_availability_revision = t_row.revision
                        s_req.requested_availability_revision = None
                except ValueError:
                    pass
        s_req.updated_at = approve_now

    meta_sid = _unpack_suggestion_id(
        row.proposed_changes if isinstance(row.proposed_changes, dict) else None
    )
    if meta_sid:
        try:
            linked_sugg_ids.add(UUID(meta_sid))
        except ValueError:
            pass

    for sugg_uuid in linked_sugg_ids:
        sugg_row = await db.scalar(
            select(AdaptationSuggestion).where(
                AdaptationSuggestion.id == sugg_uuid,
                AdaptationSuggestion.user_id == owner,
            )
        )
        if sugg_row is not None and sugg_row.status == "pending":
            sugg_row.status = "accepted"
            sugg_row.revision += 1
            sugg_row.updated_at = approve_now

    if has_pending_buffer_change and pref_row is not None:
        await sync_active_steps_buffer_multiplier(
            db, owner=owner, new_buffer=float(pref_row.buffer_multiplier), now=approve_now
        )
        other_pending_stmt = select(AdaptationSuggestion).where(
            AdaptationSuggestion.user_id == owner,
            AdaptationSuggestion.kind == "buffer_multiplier",
            AdaptationSuggestion.status == "pending",
        )
        if linked_sugg_ids:
            other_pending_stmt = other_pending_stmt.where(
                AdaptationSuggestion.id.notin_(linked_sugg_ids)
            )
        other_pending_suggs = (await db.scalars(other_pending_stmt)).all()
        for other_sugg in other_pending_suggs:
            other_sugg.status = "superseded"
            other_sugg.revision += 1
            other_sugg.updated_at = approve_now

    await db.flush()

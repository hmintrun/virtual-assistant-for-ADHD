"""Duyệt đề xuất UF6 nguyên tử (`approve_proposal`) và đồng bộ Google Calendar outbox."""

from __future__ import annotations

import logging
from datetime import datetime, timedelta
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
)
from app.services import command_service, draft_service, run_service
from app.services.plan.enrichment import build_calendar_event_text
from app.services.reschedule._facade import current_utc_now
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _ensure_aware,
    _get_current_schedule_revision,
    _uuid_or_404,
    _validation_error,
)
from app.services.reschedule.constants import (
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
from app.services.reschedule.planner import _get_unscheduled_pending_steps
from app.services.reschedule.settings_bridge import sync_active_steps_buffer_multiplier
from app.services.reschedule.staleness import _validate_postpone_replacements_live

logger = logging.getLogger(__name__)

async def _next_session_google_event_id(
    db: AsyncSession,
    *,
    connection_id: UUID,
    calendar_id: str,
    session_id: UUID,
) -> str:
    """Sinh google_event_id hợp chuẩn base32hex ([a-v0-9]) không trùng link lịch sử (UF6-BUG-03 / RG06)."""
    base_id = f"session{session_id.hex}"
    used_ids = set(
        (
            await db.scalars(
                select(CalendarEventLink.google_event_id).where(
                    CalendarEventLink.connection_id == connection_id,
                    CalendarEventLink.google_calendar_id == calendar_id,
                    CalendarEventLink.google_event_id.like(f"{base_id}%"),
                )
            )
        ).all()
    )
    if base_id not in used_ids:
        return base_id
    gen = 2
    while True:
        candidate = f"{base_id}v{gen}"
        if candidate not in used_ids:
            return candidate
        gen += 1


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
    if all_step_ids:
        st_pairs = (
            await db.execute(
                select(StepRow.id, StepRow.title).where(
                    StepRow.user_id == owner,
                    StepRow.id.in_(all_step_ids),
                )
            )
        ).all()
        step_titles = {st_id: st_title for st_id, st_title in st_pairs}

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
        payload_snapshot: dict[str, Any] = {
            "id": event_id,
            "summary": summary,
            "start": {
                "dateTime": _ensure_aware(sess.scheduled_start).isoformat(),
                "timeZone": "Asia/Ho_Chi_Minh",
            },
            "end": {
                "dateTime": _ensure_aware(sess.scheduled_end).isoformat(),
                "timeZone": "Asia/Ho_Chi_Minh",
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
        existing_link: CalendarEventLink | None = None
        for lk in all_current_links:
            if (
                lk.connection_id == conn.id
                and lk.google_calendar_id == conn.write_calendar_id
            ):
                existing_link = lk
            else:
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
        payload_snapshot: dict[str, Any] = {
            "id": event_id,
            "summary": summary,
            "start": {
                "dateTime": _ensure_aware(sess.scheduled_start).isoformat(),
                "timeZone": "Asia/Ho_Chi_Minh",
            },
            "end": {
                "dateTime": _ensure_aware(sess.scheduled_end).isoformat(),
                "timeZone": "Asia/Ho_Chi_Minh",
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
        select(SessionRun).where(
            SessionRun.user_id == owner,
            SessionRun.run_state.in_(("running", "paused")),
        )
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
    terminal_step_task_statuses = ("completed", "skipped", "cancelled")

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

    # 2. Áp dụng sessions_to_cancel
    cancelled_rows: list[SessionRow] = []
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
                remaining_pending = await _get_unscheduled_pending_steps(db, owner, exp_tid)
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
        snap_model = SettingsSnapshot(
            effective_revision=eff_rev,
            session=SessionSnapshot(
                session_id=str(continuation_session_row.id),
                step_id=str(continuation_session_row.step_id),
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
        raw_snap = snap_model.model_dump(mode="json")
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

    # 9. Nếu có SettingChangeRequest / UserPreference.pending_proposal_id liên kết (UF7 -> UF6)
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
        handled_session_ids = (
            {s.id for s in added_rows}
            | {s.id for s in moved_rows}
            | {s.id for s in cancelled_rows}
        )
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

    if has_pending_buffer_change:
        await sync_active_steps_buffer_multiplier(
            db, owner=owner, new_buffer=eff_buf, now=approve_now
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

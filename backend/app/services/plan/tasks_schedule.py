"""Truy vấn/xóa Task chính thức, Schedule và CommandResult."""

from __future__ import annotations

from datetime import UTC, datetime
from typing import Any, Literal
from uuid import UUID, uuid4

from pydantic import ValidationError
from sqlalchemy import and_, case, exists, or_, select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import (
    CalendarConnection,
    CalendarEventLink,
    CalendarSyncJob,
    PlanningContext,
)
from app.models.execution import CheckIn, SessionRun
from app.models.planning import PlanningDraft as DraftRow
from app.models.planning import ScheduleVersion as VersionRow
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.settings import SettingChangeRequest
from app.models.step import Step as StepRow
from app.models.system import CommandReceipt, Reminder
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as PreferenceRow
from app.schemas.common import (
    CommandResult,
    TimeInterval,
)
from app.schemas.schedule import ScheduleData
from app.schemas.task import (
    Step,
    Task,
    TaskDeleteResult,
    TaskListData,
    TaskMetadataUpdateRequest,
)
from app.services import command_service, draft_service
from app.services.plan._facade import datetime_cls
from app.services.plan.helpers import (
    _error,
    _hash,
    _invalid,
    _lock_user,
    _read_draft,
    _receipt,
    _record,
    _schedule_revision,
    _session_schema,
    _uuid,
)


async def _enqueue_calendar_deletes_for_task(
    db: AsyncSession,
    owner: UUID,
    session_ids: list[UUID],
    version: int,
    now: datetime,
) -> Literal["not_integrated", "pending", "synced", "failed"]:
    """Đóng job create chưa đồng bộ hoặc xếp hàng job delete khi hủy Task."""
    if not session_ids:
        return "not_integrated"

    links = (
        await db.scalars(
            select(CalendarEventLink)
            .where(
                CalendarEventLink.user_id == owner,
                CalendarEventLink.session_id.in_(session_ids),
                CalendarEventLink.is_current.is_(True),
            )
            .order_by(CalendarEventLink.id)
            .execution_options(populate_existing=True)
        )
    ).all()
    if not links:
        return "not_integrated"

    for link in links:
        queued_jobs = (
            await db.scalars(
                select(CalendarSyncJob)
                .where(
                    CalendarSyncJob.user_id == owner,
                    CalendarSyncJob.event_link_id == link.id,
                    CalendarSyncJob.job_state == "queued",
                )
                .order_by(CalendarSyncJob.created_at, CalendarSyncJob.id)
                .execution_options(populate_existing=True)
            )
        ).all()

        unleased_jobs = [
            job
            for job in queued_jobs
            if job.lease_expires_at is None or job.lease_expires_at <= now
        ]
        leased_jobs = [
            job
            for job in queued_jobs
            if job.lease_expires_at is not None and job.lease_expires_at > now
        ]

        if unleased_jobs:
            await db.execute(
                update(CalendarSyncJob)
                .where(
                    CalendarSyncJob.id.in_([job.id for job in unleased_jobs]),
                    CalendarSyncJob.job_state == "queued",
                    or_(
                        CalendarSyncJob.lease_expires_at.is_(None),
                        CalendarSyncJob.lease_expires_at <= now,
                    ),
                )
                .values(
                    job_state="completed",
                    last_error_code=None,
                    lease_expires_at=None,
                    updated_at=now,
                    revision=CalendarSyncJob.revision + 1,
                )
                .execution_options(synchronize_session="fetch")
            )

        is_unattempted_create = (
            link.synced_schedule_revision is None
            and not leased_jobs
            and any(job.operation == "create" for job in unleased_jobs)
            and all(
                job.attempt_count == 0
                for job in unleased_jobs
                if job.operation == "create"
            )
        )

        if is_unattempted_create or link.google_event_id is None:
            await db.execute(
                update(CalendarEventLink)
                .where(CalendarEventLink.id == link.id)
                .values(
                    is_current=False,
                    sync_state="deleted",
                    desired_schedule_revision=version,
                    updated_at=now,
                    revision=CalendarEventLink.revision + 1,
                )
                .execution_options(synchronize_session="fetch")
            )
        else:
            await db.execute(
                update(CalendarEventLink)
                .where(CalendarEventLink.id == link.id)
                .values(
                    desired_schedule_revision=version,
                    sync_state="pending",
                    updated_at=now,
                    revision=CalendarEventLink.revision + 1,
                )
                .execution_options(synchronize_session="fetch")
            )
            db.add(
                CalendarSyncJob(
                    id=uuid4(),
                    user_id=owner,
                    connection_id=link.connection_id,
                    event_link_id=link.id,
                    target_kind="session_event",
                    target_ref=str(link.session_id),
                    operation="delete",
                    target_schedule_revision=version,
                    expected_google_etag=link.google_etag,
                    payload_snapshot={
                        "id": link.google_event_id,
                        "google_calendar_id": link.google_calendar_id,
                    },
                    idempotency_key=(
                        f"sync_session:{link.session_id}:v{version}:delete:{link.id.hex[:8]}"
                    ),
                    job_state="queued",
                    attempt_count=0,
                )
            )

    await db.flush()
    state = await _calendar_state(db, owner, version)
    if state == "not_integrated":
        return "not_integrated"
    if state == "pending":
        return "pending"
    if state == "synced":
        return "synced"
    if state == "failed":
        return "failed"
    return "pending"

def _aggregate(states: list[str], *, scheduling: bool = False) -> str:
    initial = "not_scheduled" if scheduling else "not_started"
    if not states or all(state == initial for state in states):
        return initial
    return "complete" if all(state == "complete" for state in states) else "partial"


async def get_task_by_id(*, user_id: str, task_id: str, db: AsyncSession) -> Task:
    owner = draft_service.resolve_user_uuid(user_id)
    row = await db.scalar(
        select(TaskRow)
        .where(
            TaskRow.id == _uuid(task_id),
            TaskRow.user_id == owner,
            TaskRow.status != "cancelled",
        )
        .execution_options(populate_existing=True)
    )
    if row is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy công việc.", 404, "reload")
    if row.source_draft_id is None or row.source_summary is None:
        raise _error("SOURCE_CHANGED", "Công việc thiếu snapshot nguồn theo hợp đồng hiện hành.")
    _, draft = await _read_draft(db, user_id, str(row.source_draft_id))
    step_rows = (
        await db.scalars(
            select(StepRow)
            .where(StepRow.task_id == row.id, StepRow.user_id == owner)
            .order_by(StepRow.order_index)
        )
    ).all()
    session_rows = (
        await db.scalars(
            select(SessionRow)
            .join(StepRow, StepRow.id == SessionRow.step_id)
            .where(StepRow.task_id == row.id, SessionRow.user_id == owner)
            .order_by(SessionRow.scheduled_start)
        )
    ).all()
    links = (
        (
            await db.scalars(
                select(CalendarEventLink)
                .where(
                    CalendarEventLink.user_id == owner,
                    CalendarEventLink.session_id.in_([item.id for item in session_rows]),
                    CalendarEventLink.is_current.is_(True),
                )
                .order_by(CalendarEventLink.id)
            )
        ).all()
        if session_rows
        else []
    )
    link_ids = {item.session_id: str(item.id) for item in links}
    from app.services.task_state_service import get_task_planning_states

    state = (await get_task_planning_states(db, owner, [row.id]))[row.id]
    from app.services import reschedule_service

    source_revs, _ = await reschedule_service._compute_db_source_revisions(
        db, owner, target_task_id=str(row.id)
    )
    steps = [
        Step.model_validate(
            dict(
                step_id=str(step.id),
                task_id=task_id,
                title=step.title,
                expected_output=step.expected_output,
                order_index=step.order_index,
                estimated_base_seconds=step.estimated_base_seconds,
                remaining_base_seconds=step.remaining_base_seconds,
                buffer_multiplier=step.buffer_multiplier,
                estimation_basis=step.estimation_basis,
                estimate_source=step.estimate_source,
                status=step.status,
            )
        )
        for step in step_rows
    ]
    return Task.model_validate(
        dict(
            task_id=str(row.id),
            title=row.title,
            description=row.description,
            scope=row.scope,
            extra_requirements=row.extra_requirements or [],
            time_constraint=row.time_constraint,
            importance=row.importance,
            status=row.status,
            source_draft_id=draft.draft_id,
            decomposition_state=state.decomposition_state,
            scheduling_state=state.scheduling_state,
            availability_ref=row.availability_ref,
            revision=row.revision,
            availability=row.availability,
            source_summary_revision=row.source_summary_revision,
            source_planning_input_revision=row.source_planning_input_revision,
            unexpanded_scope=row.unexpanded_scope,
            extension_candidate_at=row.extension_candidate_at,
            steps=steps,
            sessions=[_session_schema(item, link_ids.get(item.id)) for item in session_rows],
            source_summary=row.source_summary,
            source_revisions=source_revs,
        )
    )


def _page(
    items: list[Any], limit: int, cursor: str | None, key: str
) -> tuple[list[Any], str | None]:
    start = 0
    if cursor is not None:
        positions = [index for index, item in enumerate(items) if str(getattr(item, key)) == cursor]
        if not positions:
            raise _invalid("Con trỏ phân trang không hợp lệ.", "cursor")
        start = positions[0] + 1
    result = items[start : start + limit]
    return result, str(getattr(result[-1], key)) if result and start + limit < len(items) else None


async def _compute_list_tasks_base_revisions(
    db: AsyncSession,
    owner: UUID,
) -> tuple[int, int, int, int]:
    """Đọc 4 revision nguồn dùng chung cho toàn trang list_tasks trong 1 query duy nhất."""
    row = (
        await db.execute(
            select(
                select(VersionRow.version_number)
                .where(VersionRow.user_id == owner)
                .order_by(VersionRow.version_number.desc())
                .limit(1)
                .scalar_subquery()
                .label("ver_rev"),
                select(SessionRow.schedule_revision)
                .where(SessionRow.user_id == owner)
                .order_by(SessionRow.schedule_revision.desc())
                .limit(1)
                .scalar_subquery()
                .label("sess_rev"),
                select(
                    case(
                        (AvailabilityRow.confirmed_at.is_not(None), AvailabilityRow.revision),
                        else_=0,
                    )
                )
                .where(AvailabilityRow.user_id == owner)
                .order_by(AvailabilityRow.revision.desc())
                .limit(1)
                .scalar_subquery()
                .label("avail_rev"),
                select(PreferenceRow.effective_revision)
                .where(PreferenceRow.user_id == owner)
                .limit(1)
                .scalar_subquery()
                .label("settings_rev"),
                select(PlanningContext.revision)
                .where(PlanningContext.user_id == owner)
                .order_by(PlanningContext.created_at.desc())
                .limit(1)
                .scalar_subquery()
                .label("ctx_rev"),
                select(CalendarConnection.revision)
                .where(CalendarConnection.user_id == owner)
                .order_by(CalendarConnection.created_at.desc())
                .limit(1)
                .scalar_subquery()
                .label("conn_rev"),
            )
        )
    ).one()
    schedule_rev = max(int(row.ver_rev or 0), int(row.sess_rev or 0))
    avail_rev = int(row.avail_rev or 0)
    settings_rev = int(row.settings_rev) if row.settings_rev is not None else 1
    calendar_rev = (
        int(row.ctx_rev)
        if row.ctx_rev is not None
        else (int(row.conn_rev) if row.conn_rev is not None else 0)
    )
    return schedule_rev, avail_rev, settings_rev, calendar_rev


async def list_tasks(
    *, user_id: str, db: AsyncSession, limit: int = 20, cursor: str | None = None
) -> TaskListData:
    owner = draft_service.resolve_user_uuid(user_id)
    rows = (
        await db.scalars(
            select(TaskRow)
            .where(TaskRow.user_id == owner, TaskRow.status != "cancelled")
            .order_by(TaskRow.created_at, TaskRow.id)
            .execution_options(populate_existing=True)
        )
    ).all()
    page, next_cursor = _page(list(rows), limit, cursor, "id")
    if not page:
        return TaskListData(items=[], next_cursor=None)

    for row in page:
        if row.source_draft_id is None or row.source_summary is None:
            raise _error(
                "SOURCE_CHANGED", "Công việc thiếu snapshot nguồn theo hợp đồng hiện hành."
            )
    task_ids = [item.id for item in page]
    draft_ids = [item.source_draft_id for item in page]

    # Batch 1: Drafts
    draft_rows = (
        (
            await db.scalars(
                select(DraftRow)
                .where(DraftRow.id.in_(draft_ids), DraftRow.user_id == owner)
                .execution_options(populate_existing=True)
            )
        ).all()
        if draft_ids
        else []
    )
    drafts_by_id = {
        row.id: draft_service._row_to_schema(row, fallback_draft_id=str(row.id))
        for row in draft_rows
    }

    # Batch 2: Steps
    all_steps = (
        await db.scalars(
            select(StepRow)
            .where(StepRow.task_id.in_(task_ids), StepRow.user_id == owner)
            .order_by(StepRow.order_index)
        )
    ).all()
    steps_by_task: dict[UUID, list[StepRow]] = {tid: [] for tid in task_ids}
    for s in all_steps:
        steps_by_task.setdefault(s.task_id, []).append(s)

    # Batch 3: Sessions
    all_sessions = (
        await db.scalars(
            select(SessionRow)
            .join(StepRow, StepRow.id == SessionRow.step_id)
            .where(StepRow.task_id.in_(task_ids), SessionRow.user_id == owner)
            .order_by(SessionRow.scheduled_start)
        )
    ).all()
    step_to_task = {s.id: s.task_id for s in all_steps}
    sessions_by_task: dict[UUID, list[SessionRow]] = {tid: [] for tid in task_ids}
    for sess in all_sessions:
        tid = step_to_task.get(sess.step_id)
        if tid is not None:
            sessions_by_task.setdefault(tid, []).append(sess)

    # Batch 4: Calendar links
    session_ids = [s.id for s in all_sessions]
    all_links = (
        (
            await db.scalars(
                select(CalendarEventLink)
                .where(
                    CalendarEventLink.user_id == owner,
                    CalendarEventLink.session_id.in_(session_ids),
                    CalendarEventLink.is_current.is_(True),
                )
                .order_by(CalendarEventLink.id)
            )
        ).all()
        if session_ids
        else []
    )
    link_ids = {item.session_id: str(item.id) for item in all_links}

    # Batch 5: Task planning states & shared source revisions (1 query, 0 N+1)
    from app.schemas.reschedule import ProposalSourceRevisions
    from app.services.task_state_service import get_task_planning_states

    task_states = await get_task_planning_states(db, owner, task_ids)
    sched_rev, avail_rev, settings_rev, cal_rev = await _compute_list_tasks_base_revisions(
        db, owner
    )

    # Construct Task DTOs in-memory without extra DB queries
    tasks: list[Task] = []
    for row in page:
        task_id = str(row.id)
        draft = drafts_by_id.get(row.source_draft_id)
        if draft is None:
            raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy bản nháp.", 404, "reload")
        step_rows = steps_by_task.get(row.id, [])
        session_rows = sessions_by_task.get(row.id, [])
        state = task_states[row.id]
        task_source_revs = ProposalSourceRevisions(
            task=int(row.revision),
            schedule=sched_rev,
            availability=avail_rev,
            settings=settings_rev,
            calendar=cal_rev,
        )

        steps = [
            Step.model_validate(
                dict(
                    step_id=str(step.id),
                    task_id=task_id,
                    title=step.title,
                    expected_output=step.expected_output,
                    order_index=step.order_index,
                    estimated_base_seconds=step.estimated_base_seconds,
                    remaining_base_seconds=step.remaining_base_seconds,
                    buffer_multiplier=step.buffer_multiplier,
                    estimation_basis=step.estimation_basis,
                    estimate_source=step.estimate_source,
                    status=step.status,
                )
            )
            for step in step_rows
        ]
        tasks.append(
            Task.model_validate(
                dict(
                    task_id=task_id,
                    title=row.title,
                    description=row.description,
                    scope=row.scope,
                    extra_requirements=row.extra_requirements or [],
                    time_constraint=row.time_constraint,
                    importance=row.importance,
                    status=row.status,
                    source_draft_id=draft.draft_id,
                    decomposition_state=state.decomposition_state,
                    scheduling_state=state.scheduling_state,
                    availability_ref=row.availability_ref,
                    revision=row.revision,
                    availability=row.availability,
                    source_summary_revision=row.source_summary_revision,
                    source_planning_input_revision=row.source_planning_input_revision,
                    unexpanded_scope=row.unexpanded_scope,
                    extension_candidate_at=row.extension_candidate_at,
                    steps=steps,
                    sessions=[
                        _session_schema(item, link_ids.get(item.id)) for item in session_rows
                    ],
                    source_summary=row.source_summary,
                    source_revisions=task_source_revs,
                )
            )
        )

    return TaskListData(
        items=tasks,
        next_cursor=next_cursor,
    )


@command_service.durable_command("update_task_metadata", Task, resource_arg="task_id")
async def update_task_metadata(
    *,
    user_id: str,
    task_id: str,
    idempotency_key: str,
    payload: TaskMetadataUpdateRequest,
    db: AsyncSession,
) -> Task:
    """Sửa metadata nhẹ (title, description, importance) không chạm lịch của công việc đã chốt."""
    owner = draft_service.resolve_user_uuid(user_id)
    task_uuid = _uuid(task_id)
    row = await db.scalar(
        select(TaskRow)
        .where(
            TaskRow.id == task_uuid,
            TaskRow.user_id == owner,
            TaskRow.status != "cancelled",
        )
        .execution_options(populate_existing=True)
    )
    if row is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy công việc.", 404, "reload")
    if row.revision != payload.expected_task_revision:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Công việc đã thay đổi.",
            current_revisions={"task": row.revision},
            next_action="reload_and_review",
        )

    updates = payload.model_dump(exclude_unset=True, exclude={"expected_task_revision"})
    for field_name, value in updates.items():
        setattr(row, field_name, value)
    row.revision += 1
    row.updated_at = datetime_cls().now(UTC)
    await db.flush()
    return await get_task_by_id(user_id=user_id, task_id=task_id, db=db)


async def delete_task(
    *,
    user_id: str,
    task_id: str,
    db: AsyncSession,
    idempotency_key: str | None = None,
    expected_task_revision: int | None = None,
) -> TaskDeleteResult:
    """Hủy mềm công việc chính thức: đóng bước/phiên/nhắc nhở còn mở và xếp hàng xóa Google Calendar."""
    digest = (
        _hash("delete_task", task_id, {"expected_task_revision": expected_task_revision})
        if idempotency_key
        else ""
    )
    await db.rollback()
    async with db.begin():
        await _lock_user(db, user_id)
        if idempotency_key:
            saved = await _receipt(db, user_id, idempotency_key, digest)
            if saved is not None:
                return TaskDeleteResult.model_validate(saved)

        owner = draft_service.resolve_user_uuid(user_id)
        task_uuid = _uuid(task_id)
        row = await db.scalar(
            select(TaskRow)
            .where(TaskRow.id == task_uuid, TaskRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        if row is None or row.status == "cancelled":
            raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy công việc.", 404, "reload")
        if expected_task_revision is not None and row.revision != expected_task_revision:
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Công việc đã thay đổi.",
                current_revisions={"task": row.revision},
                next_action="reload_and_review",
            )

        step_rows = (
            await db.scalars(
                select(StepRow)
                .where(StepRow.task_id == row.id, StepRow.user_id == owner)
                .order_by(StepRow.order_index, StepRow.id)
                .execution_options(populate_existing=True)
            )
        ).all()
        session_rows = (
            await db.scalars(
                select(SessionRow)
                .join(StepRow, StepRow.id == SessionRow.step_id)
                .where(StepRow.task_id == row.id, SessionRow.user_id == owner)
                .order_by(SessionRow.scheduled_start, SessionRow.id)
                .execution_options(populate_existing=True)
            )
        ).all()
        all_session_uuids = [sess.id for sess in session_rows]

        now = datetime_cls().now(UTC)
        # Focus Mode guard nhất quán với approve_proposal: running/paused khóa toàn user
        # để bảo vệ ScheduleVersion; awaiting_checkin chỉ khóa trong phạm vi task đang xóa.
        live_run_id = await db.scalar(
            select(SessionRun.id)
            .where(
                SessionRun.user_id == owner,
                SessionRun.run_state.in_(("running", "paused")),
            )
            .limit(1)
        )
        awaiting_run_id = (
            await db.scalar(
                select(SessionRun.id)
                .where(
                    SessionRun.user_id == owner,
                    SessionRun.session_id.in_(all_session_uuids),
                    SessionRun.run_state == "awaiting_checkin",
                    or_(
                        SessionRun.checkin_timeout_at.is_(None),
                        SessionRun.checkin_timeout_at > now,
                    ),
                    ~exists(
                        select(CheckIn.id).where(
                            CheckIn.run_id == SessionRun.id,
                            CheckIn.kind == "final",
                            CheckIn.response_state.in_(("answered", "no_respond")),
                        )
                    ),
                )
                .limit(1)
            )
            if all_session_uuids
            else None
        )
        if live_run_id is not None or awaiting_run_id is not None:
            raise _error(
                "ACTIVE_RUN_EXISTS",
                "Đang có phiên tập trung hoạt động hoặc chờ check-in; vui lòng hoàn tất trước khi xóa công việc.",
                409,
                "finish_active_run",
            )

        current_version = await _schedule_revision(db, owner)
        next_version = current_version + 1

        row.status = "cancelled"
        row.unexpanded_scope = None
        row.revision += 1
        row.updated_at = now

        for step in step_rows:
            if step.status not in ("completed", "skipped", "cancelled"):
                step.status = "cancelled"
                step.revision += 1
                step.updated_at = now

        cancelled_session_ids: list[str] = []
        cancelled_session_uuids: list[UUID] = []
        for sess in session_rows:
            if sess.status not in ("completed", "skipped", "cancelled", "incomplete"):
                sess.status = "cancelled"
                sess.start_state = "superseded"
                sess.schedule_revision = next_version
                sess.revision += 1
                sess.updated_at = now
                cancelled_session_ids.append(str(sess.id))
                cancelled_session_uuids.append(sess.id)

        cancelled_reminders = 0
        if all_session_uuids:
            reminder_rows = (
                await db.scalars(
                    select(Reminder)
                    .where(
                        Reminder.user_id == owner,
                        Reminder.session_id.in_(all_session_uuids),
                        Reminder.delivery_state.in_(("scheduled", "snoozed")),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            for rem in reminder_rows:
                rem.delivery_state = "cancelled"
                rem.updated_at = now
                rem.revision += 1
                cancelled_reminders += 1

        calendar_summary = await _enqueue_calendar_deletes_for_task(
            db, owner, cancelled_session_uuids, next_version, now
        )

        pref_row = await db.scalar(
            select(PreferenceRow)
            .where(PreferenceRow.user_id == owner)
            .execution_options(populate_existing=True)
        )
        linked_proposal_id = pref_row.pending_proposal_id if pref_row is not None else None
        pending_proposals = (
            await db.scalars(
                select(RescheduleProposal)
                .where(
                    RescheduleProposal.user_id == owner,
                    RescheduleProposal.status == "pending",
                    RescheduleProposal.target_task_id == row.id,
                )
                .execution_options(populate_existing=True)
            )
        ).all()
        for prop in pending_proposals:
            if linked_proposal_id is not None and prop.id == linked_proposal_id:
                continue
            prop.status = "superseded"
            prop.revision += 1
            prop.updated_at = now
            linked_setting_reqs = (
                await db.scalars(
                    select(SettingChangeRequest)
                    .where(
                        SettingChangeRequest.user_id == owner,
                        SettingChangeRequest.pending_proposal_id == prop.id,
                        SettingChangeRequest.application_state.in_(
                            ("pending_review", "pending_proposal")
                        ),
                    )
                    .execution_options(populate_existing=True)
                )
            ).all()
            for s_req in linked_setting_reqs:
                s_req.application_state = "cancelled"
                s_req.requested_revision = None
                s_req.requested_availability_revision = None
                s_req.updated_at = now
                s_req.revision += 1

        alarm_state: Literal["pending", "not_required"] = (
            "pending" if (cancelled_session_ids or cancelled_reminders > 0) else "not_required"
        )
        db.add(
            VersionRow(
                user_id=owner,
                version_number=next_version,
                base_version=current_version if current_version > 0 else None,
                approved_at=now,
                affected_task_ids=[str(row.id)],
                min_inter_session_gap_seconds=900,
                alarm_sync_state=alarm_state,
            )
        )
        await db.flush()

        result = TaskDeleteResult(
            task_id=str(row.id),
            deleted=True,
            status="cancelled",
            task_revision=row.revision,
            schedule_revision=next_version,
            cancelled_session_ids=cancelled_session_ids,
            alarm_sync_state=alarm_state,
            calendar_sync_summary=calendar_summary,
        )
        if idempotency_key:
            _record(
                db,
                user_id,
                idempotency_key,
                digest,
                "delete_task",
                result,
                task_id=str(row.id),
            )
    return result


async def _calendar_state(db: AsyncSession, owner: UUID, version: int) -> str:
    states = (
        await db.scalars(
            select(CalendarSyncJob.job_state).where(
                CalendarSyncJob.user_id == owner,
                CalendarSyncJob.target_schedule_revision == version,
                CalendarSyncJob.job_state != "cancelled",
            )
        )
    ).all()
    if not states:
        return "not_integrated"
    if any(state == "failed" for state in states):
        return "failed"
    return "synced" if all(state == "completed" for state in states) else "pending"


async def get_schedule(
    *,
    user_id: str,
    from_at: datetime,
    to_at: datetime,
    db: AsyncSession,
    limit: int = 50,
    cursor: str | None = None,
) -> ScheduleData:
    try:
        TimeInterval(start_at=from_at, end_at=to_at)
    except ValidationError as exc:
        raise _invalid("Cần cặp from/to có múi giờ và bắt đầu trước kết thúc.", "from") from exc
    owner = draft_service.resolve_user_uuid(user_id)
    from app.services import run_service

    await run_service.reconcile_expired_checkins(db, user_id, commit_if_read=True)
    rows = (
        await db.scalars(
            select(SessionRow)
            .join(StepRow, StepRow.id == SessionRow.step_id)
            .join(TaskRow, TaskRow.id == StepRow.task_id)
            .where(
                SessionRow.user_id == owner,
                SessionRow.scheduled_start < to_at,
                SessionRow.scheduled_end > from_at,
                SessionRow.status != "cancelled",
                or_(
                    SessionRow.status != "scheduled",
                    and_(
                        StepRow.status.notin_(("completed", "skipped", "cancelled")),
                        TaskRow.status.notin_(("completed", "skipped", "cancelled")),
                    ),
                ),
            )
            .order_by(SessionRow.scheduled_start, SessionRow.id)
            .execution_options(populate_existing=True)
        )
    ).all()
    page, next_cursor = _page(list(rows), limit, cursor, "id")
    links = (
        (
            await db.scalars(
                select(CalendarEventLink)
                .where(
                    CalendarEventLink.user_id == owner,
                    CalendarEventLink.session_id.in_([item.id for item in page]),
                    CalendarEventLink.is_current.is_(True),
                )
                .order_by(CalendarEventLink.id)
            )
        ).all()
        if page
        else []
    )
    link_ids = {item.session_id: str(item.id) for item in links}
    version = await _schedule_revision(db, owner)
    latest = await db.scalar(
        select(VersionRow).where(VersionRow.user_id == owner, VersionRow.version_number == version)
    )
    return ScheduleData(
        schedule_revision=version,
        items=[_session_schema(item, link_ids.get(item.id)) for item in page],
        next_cursor=next_cursor,
        alarm_sync_state=latest.alarm_sync_state if latest else "not_required",
        calendar_sync_summary=await _calendar_state(db, owner, version),
    )


async def get_command_result(*, user_id: str, command_id: str, db: AsyncSession) -> CommandResult:
    row = await db.scalar(
        select(CommandReceipt).where(
            CommandReceipt.user_id == draft_service.resolve_user_uuid(user_id),
            CommandReceipt.command_id == command_id,
        )
    )
    if row is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy biên nhận lệnh.", 404, "reload")
    refs = {
        key: value
        for key, value in (row.result_reference or {}).items()
        if not key.startswith("_") and isinstance(value, str)
    }
    return CommandResult(
        command_id=row.command_id,
        command_type=row.command_type,
        state=row.state,
        result_reference=refs,
        applied_at=row.applied_at,
    )

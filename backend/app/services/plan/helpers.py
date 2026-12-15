"""Tiện ích lõi, receipt idempotency, đọc draft/preferences/availability cho Planning UF2."""

from __future__ import annotations

import asyncio
import hashlib
import json
from collections.abc import Collection
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import UUID
from weakref import WeakValueDictionary

from sqlalchemy import func, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.core.errors import AppError
from app.models.planning import PlanningDraft as DraftRow
from app.models.planning import ScheduleVersion as VersionRow
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.models.settings import Availability as AvailabilityRow
from app.models.settings import SettingChangeRequest
from app.models.system import CommandReceipt
from app.models.user import User
from app.models.user import UserPreference as PreferenceRow
from app.schemas.availability import Availability, DraftAvailability
from app.schemas.calendar import (
    CalendarContext,
)
from app.schemas.common import (
    FieldError,
    SourceRevisions,
    TimeInterval,
)
from app.schemas.draft import PlanningDraft
from app.schemas.settings import UserPreference
from app.schemas.task import (
    Session,
)
from app.services import draft_service
from app.services.plan._facade import datetime_cls
from app.services.planning.durations import round_up_to_minute_dt


@dataclass(frozen=True)
class PlanningSources:
    availability: Availability | DraftAvailability
    preferences: UserPreference
    context: CalendarContext
    revisions: SourceRevisions
    fixed_sessions: list[Session]
    proactive_event_ids: frozenset[str] = frozenset()


def _error(
    code: str, message: str, status: int = 409, action: str = "reload_and_review"
) -> AppError:
    return AppError(status_code=status, code=code, message=message, next_action=action)


def _invalid(message: str, field: str = "planning") -> AppError:
    return AppError(
        status_code=422,
        code="VALIDATION_ERROR",
        message=message,
        field_errors=[FieldError(field_path=field, message=message)],
        next_action="fix_fields",
    )


def _uuid(value: str) -> UUID:
    try:
        return UUID(value)
    except ValueError:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy tài nguyên.", 404, "reload") from None


def _hash(operation: str, resource: str, payload: Any) -> str:
    encoded = json.dumps(
        {"operation": operation, "resource": resource, "body": payload},
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    )
    return hashlib.sha256(encoded.encode()).hexdigest()


async def _receipt(
    db: AsyncSession,
    user_id: str,
    key: str,
    digest: str,
    *,
    accepted_digests: Collection[str] | None = None,
) -> dict[str, Any] | None:
    row = await db.scalar(
        select(CommandReceipt).where(
            CommandReceipt.user_id == draft_service.resolve_user_uuid(user_id),
            CommandReceipt.command_id == key,
        )
    )
    if row is None:
        return None
    valid_digests = {digest, *(accepted_digests or ())}
    if row.payload_hash not in valid_digests:
        raise _error(
            "IDEMPOTENCY_KEY_REUSED",
            "Mã lệnh đã được dùng với nội dung khác.",
            action="use_original_payload_or_new_command",
        )
    return (row.result_reference or {}).get("_response")


def _record(
    db: AsyncSession,
    user_id: str,
    key: str,
    digest: str,
    operation: str,
    response: Any,
    **refs: str,
) -> None:
    db.add(
        CommandReceipt(
            user_id=draft_service.resolve_user_uuid(user_id),
            command_id=key,
            command_type=operation,
            payload_hash=digest,
            expected_revision=None,
            state="applied",
            result_reference={**refs, "_response": response.model_dump(mode="json")},
            applied_at=datetime_cls().now(UTC),
        )
    )


_candidate_locks: WeakValueDictionary[tuple[UUID, UUID], asyncio.Lock] = WeakValueDictionary()


def _candidate_lock(user_id: str, resource_id: UUID) -> asyncio.Lock:
    # Serialize duplicate requests in the API process without a DB transaction
    # during the LLM call. Waiting callers keep the lock alive until they finish.
    return _candidate_locks.setdefault(
        (draft_service.resolve_user_uuid(user_id), resource_id), asyncio.Lock()
    )


async def _lock_user(db: AsyncSession, user_id: str) -> None:
    # Khóa cùng một dòng trước mọi lệnh ghi UF2; không gọi AI/Google trong transaction này.
    # UPDATE không đổi revision tương thích cả SQLite và PostgreSQL.
    found = await db.scalar(
        update(User)
        .where(User.id == draft_service.resolve_user_uuid(user_id))
        .values(revision=User.revision)
        .returning(User.id)
        .execution_options(synchronize_session=False)
    )
    if found is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy người dùng.", 404, "reload")


async def _read_draft(
    db: AsyncSession, user_id: str, draft_id: str
) -> tuple[DraftRow, PlanningDraft]:
    row = await db.scalar(
        select(DraftRow)
        .where(
            DraftRow.id == draft_service.resolve_draft_uuid(draft_id),
            DraftRow.user_id == draft_service.resolve_user_uuid(user_id),
        )
        .execution_options(populate_existing=True)
    )
    if row is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy bản nháp.", 404, "reload")
    return row, draft_service._row_to_schema(row, fallback_draft_id=draft_id)


def _require_draft(draft: PlanningDraft, summary_revision: int, input_revision: int) -> None:
    if (
        draft.summary_revision != summary_revision
        or draft.planning_input_revision != input_revision
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Bản nháp đã thay đổi.",
            current_revisions={
                "summary_revision": draft.summary_revision,
                "planning_input_revision": draft.planning_input_revision,
            },
            next_action="reload_and_review",
        )
    if draft.summary_confirmed_revision != draft.summary_revision or draft.confirmed_task_id:
        raise _error(
            "PLAN_NOT_CONFIRMABLE", "Cần xác nhận UF1 hiện tại và chưa lưu Task từ bản nháp này."
        )
    if any(issue.blocking for issue in draft.summary.clarification_issues):
        raise _error("PLAN_NOT_CONFIRMABLE", "Bản nháp còn thông tin cần làm rõ.")


async def get_preferences(
    *, user_id: str, db: AsyncSession, commit_if_created: bool = False
) -> UserPreference:
    owner_uuid = draft_service.resolve_user_uuid(user_id)
    row = await db.scalar(
        select(PreferenceRow)
        .where(PreferenceRow.user_id == owner_uuid)
        .execution_options(populate_existing=True)
    )
    if row is None:
        created = False
        new_row = PreferenceRow(
            user_id=owner_uuid,
            revision=1,
            effective_revision=1,
            work_interval_seconds=settings.DEFAULT_WORK_INTERVAL_SECONDS,
            rest_interval_seconds=settings.DEFAULT_REST_INTERVAL_SECONDS,
            micro_task_seconds=settings.DEFAULT_MICRO_TASK_SECONDS,
            reminder_offsets=[900, 600, 300],
            buffer_multiplier=settings.DEFAULT_BUFFER_MULTIPLIER,
            reminder_style="gentle",
        )
        try:
            if not db.in_transaction():
                await db.begin()
            async with db.begin_nested():
                db.add(new_row)
                await db.flush()
            row = new_row
            created = True
        except IntegrityError:
            row = await db.scalar(
                select(PreferenceRow)
                .where(PreferenceRow.user_id == owner_uuid)
                .execution_options(populate_existing=True)
            )
            if row is None:
                # Lỗi ràng buộc toàn vẹn khác (ví dụ FK user_id không tồn tại), không che giấu bằng default giả.
                raise
        if created and commit_if_created:
            await db.commit()
    pending_change_req = await db.scalar(
        select(SettingChangeRequest)
        .outerjoin(
            RescheduleProposal,
            RescheduleProposal.id == SettingChangeRequest.pending_proposal_id,
        )
        .where(
            SettingChangeRequest.user_id == owner_uuid,
            SettingChangeRequest.application_state.in_(
                ("pending_review", "pending_proposal")
            ),
            (SettingChangeRequest.pending_proposal_id.is_(None))
            | (RescheduleProposal.status == "pending"),
        )
        .order_by(
            SettingChangeRequest.revision.desc(),
            SettingChangeRequest.created_at.desc(),
            SettingChangeRequest.id.desc(),
        )
        .limit(1)
        .execution_options(populate_existing=True)
    )
    return UserPreference(
        revision=row.revision,
        effective_revision=row.effective_revision,
        requested_revision=row.requested_revision,
        work_interval_seconds=row.work_interval_seconds,
        rest_interval_seconds=row.rest_interval_seconds,
        micro_task_seconds=row.micro_task_seconds if row.micro_task_seconds is not None else 120,
        reminder_offsets=row.reminder_offsets,
        buffer_multiplier=row.buffer_multiplier,
        reminder_style=row.reminder_style,
        requested_changes=row.requested_changes,
        pending_proposal_id=str(row.pending_proposal_id) if row.pending_proposal_id else None,
        pending_change_request_id=(
            str(pending_change_req.id) if pending_change_req is not None else None
        ),
        pending_change_request_revision=(
            int(pending_change_req.revision) if pending_change_req is not None else None
        ),
    )


async def _availability(db: AsyncSession, user_id: str, *, for_update: bool = True) -> Availability:
    stmt = (
        select(AvailabilityRow)
        .where(AvailabilityRow.user_id == draft_service.resolve_user_uuid(user_id))
        .execution_options(populate_existing=True)
    )
    if for_update:
        stmt = stmt.with_for_update()
    row = await db.scalar(stmt)
    if row is None:
        raise _error("SOURCE_CHANGED", "Không tìm thấy nguồn giờ rảnh đã chọn.")
    return Availability(
        availability_id=str(row.id),
        revision=row.revision,
        timezone=row.timezone,
        weekly_rules=row.weekly_rules,
        date_overrides=row.date_overrides,
        task_limits=row.task_limits,
        source=row.source,
        confirmed_at=row.confirmed_at,
        effective_intervals=None,
        calendar_context=None,
    )

async def _schedule_revision(db: AsyncSession, owner: UUID) -> int:
    version = await db.scalar(
        select(func.max(VersionRow.version_number)).where(VersionRow.user_id == owner)
    )
    session_version = await db.scalar(
        select(func.max(SessionRow.schedule_revision)).where(SessionRow.user_id == owner)
    )
    return max(version or 1, session_version or 1)


def _session_schema(row: SessionRow, link_id: str | None = None) -> Session:
    return Session(
        session_id=str(row.id),
        step_id=str(row.step_id),
        scheduled_start=row.scheduled_start,
        scheduled_end=row.scheduled_end,
        title=row.title,
        session_goal=row.session_goal,
        expected_output=row.expected_output,
        micro_task_text=row.micro_task_text or "Chuẩn bị cho phiên làm việc",
        micro_task_seconds=row.micro_task_seconds,
        work_seconds=row.work_seconds,
        rest_seconds=row.rest_seconds,
        segments=row.segments,
        duration_seconds=row.duration_seconds,
        schedule_revision=row.schedule_revision,
        status=row.status,
        start_state=row.start_state,
        start_decision_due_at=row.start_decision_due_at
        or row.scheduled_start + timedelta(seconds=900),
        calendar_event_link_id=link_id,
    )

def _horizon(draft: PlanningDraft, requested: TimeInterval | None) -> TimeInterval:
    tc = draft.summary.time_constraint
    if tc is None:
        raise _invalid("Thiếu ràng buộc thời gian.")
    terminal = tc.deadline_at if tc.kind == "deadline" else tc.finish_by_at
    if terminal is None:
        raise _invalid("Thiếu mốc kết thúc.")
    # Giữ thời gian xem/duyệt và khởi động trước phiên đầu; không tự chốt lịch đã quá giờ.
    start = round_up_to_minute_dt(
        max(
            tc.start_at,
            datetime_cls().now(UTC) + timedelta(seconds=settings.PLANNING_REVIEW_LEAD_SECONDS),
        )
    )
    end = min(terminal, start + timedelta(days=settings.DEFAULT_PLANNING_HORIZON_DAYS))
    if requested is not None:
        start = round_up_to_minute_dt(max(start, requested.start_at))
        end = min(
            terminal,
            requested.end_at,
            start + timedelta(days=settings.MAX_PLANNING_HORIZON_DAYS),
        )
    if start >= end:
        raise _invalid("Phạm vi lập lịch không còn thời gian hợp lệ.", "planning_horizon")
    return TimeInterval(start_at=start, end_at=end)


def _full_project_end(draft: PlanningDraft) -> datetime:
    tc = draft.summary.time_constraint
    if tc is None:
        raise _invalid("Thiếu ràng buộc thời gian.")
    terminal = tc.deadline_at if tc.kind == "deadline" else tc.finish_by_at
    if terminal is None:
        raise _invalid("Thiếu mốc kết thúc.")
    return terminal.astimezone(UTC)

async def _update_draft(db: AsyncSession, row: DraftRow, draft: PlanningDraft) -> None:
    changed = await db.scalar(
        update(DraftRow)
        .where(
            DraftRow.id == row.id,
            DraftRow.user_id == row.user_id,
            DraftRow.revision == row.revision,
        )
        .values(
            summary=draft_service._serialize_summary_payload(draft),
            stage=draft.stage,
            revision=DraftRow.revision + 1,
        )
        .returning(DraftRow.id)
        .execution_options(synchronize_session=False)
    )
    if changed is None:
        raise _error("REVISION_CONFLICT", "Bản nháp đã thay đổi trong lúc xử lý.")

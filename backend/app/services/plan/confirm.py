"""Duyệt Candidate UF2 nguyên tử (confirm_candidate) và enqueue Google Calendar sync."""

from __future__ import annotations

import json
from datetime import UTC, timedelta
from typing import Any
from uuid import UUID, uuid4

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.calendar import (
    CalendarConnection,
    CalendarEventLink,
    CalendarSyncJob,
)
from app.models.planning import ScheduleVersion as VersionRow
from app.models.session import Session as SessionRow
from app.models.step import Step as StepRow
from app.models.system import Reminder
from app.models.task import Task as TaskRow
from app.schemas.draft import PlanningDraft
from app.schemas.planning import (
    ConfirmCandidateRequest,
    ConfirmCandidateResult,
    KeyMapping,
    PlanCandidate,
    ScheduleVersion,
)
from app.services import draft_service
from app.services.calendar_service import _validate_iana_timezone, next_session_google_event_id
from app.services.plan._facade import (
    datetime_cls,
    get_concrete_issues_fn,
    get_sources_fn,
    get_task_by_id_fn,
)
from app.services.plan.candidates import _read_candidate
from app.services.plan.enrichment import _enrich_candidate_sessions, build_calendar_event_text
from app.services.plan.helpers import (
    PlanningSources,
    _candidate_lock,
    _error,
    _hash,
    _lock_user,
    _read_draft,
    _receipt,
    _record,
    _require_draft,
    _update_draft,
    _uuid,
)

# BUG-01: Allowlist cột SQLAlchemy cố định để không bao giờ truyền field DTO mới (estimation_rationale, slot_rationale...) vào ORM constructor.
_STEP_ROW_PERSISTED_FIELDS = frozenset(
    {
        "title",
        "expected_output",
        "order_index",
        "estimated_base_seconds",
        "remaining_base_seconds",
        "buffer_multiplier",
        "estimation_basis",
        "estimate_source",
        "status",
    }
)
_SESSION_ROW_PERSISTED_FIELDS = frozenset(
    {
        "scheduled_start",
        "scheduled_end",
        "title",
        "session_goal",
        "expected_output",
        "micro_task_text",
        "micro_task_seconds",
        "work_seconds",
        "rest_seconds",
        "duration_seconds",
        "start_state",
        "start_decision_due_at",
    }
)


async def _enqueue_calendar(
    db: AsyncSession,
    owner: UUID,
    sessions: list[SessionRow],
    version: int,
    *,
    step_titles: dict[UUID, str] | None = None,
    time_zone: str = "Asia/Ho_Chi_Minh",
) -> str:
    """Tạo CalendarEventLink và CalendarSyncJob trong cùng transaction khi chốt lịch UF2."""
    stmt = (
        select(CalendarConnection)
        .where(
            CalendarConnection.user_id == owner,
            CalendarConnection.connection_state == "connected",
            CalendarConnection.write_calendar_id.is_not(None),
        )
        .order_by(CalendarConnection.created_at.desc())
        .limit(1)
    )
    conn = (await db.execute(stmt)).scalar_one_or_none()
    if not conn or not conn.write_calendar_id:
        return "not_integrated"

    resolved_tz = _validate_iana_timezone(time_zone)

    for session in sessions:
        event_id = await next_session_google_event_id(
            db,
            connection_id=conn.id,
            calendar_id=conn.write_calendar_id,
            session_id=session.id,
        )
        link = CalendarEventLink(
            id=uuid4(),
            user_id=owner,
            session_id=session.id,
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

        step_title = step_titles.get(session.step_id) if step_titles else None
        summary, description = build_calendar_event_text(
            session.title,
            step_title,
            session.session_goal,
            session.expected_output,
        )
        payload_snapshot: dict[str, Any] = {
            "id": event_id,
            "summary": summary,
            "start": {
                "dateTime": session.scheduled_start.isoformat(),
                "timeZone": resolved_tz,
            },
            "end": {
                "dateTime": session.scheduled_end.isoformat(),
                "timeZone": resolved_tz,
            },
            "transparency": "opaque",
            "reminders": {"useDefault": False, "overrides": []},
            "extendedProperties": {
                "private": {
                    "proactive_session_id": str(session.id),
                    "proactive_schedule_revision": str(version),
                }
            },
        }
        if description is not None:
            payload_snapshot["description"] = description

        job = CalendarSyncJob(
            id=uuid4(),
            user_id=owner,
            connection_id=conn.id,
            event_link_id=link.id,
            target_kind="session_event",
            target_ref=str(session.id),
            operation="create",
            target_schedule_revision=version,
            expected_google_etag=None,
            payload_snapshot=payload_snapshot,
            idempotency_key=f"sync_session:{session.id}:v{version}:create",
            job_state="queued",
            attempt_count=0,
        )
        db.add(job)

    return "pending"

def _confirmed_payload(saved: dict[str, Any]) -> dict[str, Any]:
    data = json.loads(json.dumps(saved, default=str))
    task = data["task"]
    task.pop("planning_parts", None)
    task.setdefault("revision", 1)
    task.setdefault("availability", task.get("source_summary", {}).get("availability"))
    for step in task.get("steps", []):
        step.pop("planning_part_id", None)
    data.get("key_mapping", {}).pop("planning_parts", None)
    return data


async def _confirmable_candidate(
    db: AsyncSession, user_id: str, candidate_id: str, payload: ConfirmCandidateRequest
) -> tuple[PlanningDraft, PlanCandidate, PlanningSources]:
    _, draft, candidate = await _read_candidate(db, user_id, candidate_id)
    if candidate.stale:
        raise _error("SOURCE_CHANGED", "Phương án cũ cần tạo lại theo hợp đồng mới.")
    _require_draft(
        draft, payload.expected_summary_revision, payload.expected_planning_input_revision
    )
    if candidate.review_revision != payload.expected_review_revision:
        raise _error("REVISION_CONFLICT", "Phương án đã đổi phiên bản.")
    if (
        candidate.source_summary_revision != draft.summary_revision
        or candidate.source_planning_input_revision != draft.planning_input_revision
    ):
        raise _error("SOURCE_CHANGED", "Phương án không còn khớp bản nháp nguồn.")
    source = await get_sources_fn()(
        db,
        user_id,
        draft,
        candidate.planning_horizon,
        context_ref=candidate.source_revisions.calendar_context,
    )
    if (
        candidate.source_revisions != source.revisions
        or payload.expected_source_revisions != source.revisions
    ):
        raise _error(
            "SOURCE_CHANGED",
            "Nguồn lịch, giờ rảnh hoặc cấu hình đã đổi; cần tạo phương án mới.",
        )
    issues = get_concrete_issues_fn()(candidate, source)
    if any(issue.code == "PAST_SESSION" for issue in issues):
        raise _error(
            "CANDIDATE_EXPIRED",
            "Giờ bắt đầu đã qua. Hãy tạo lại phương án và xem lịch mới trước khi xác nhận.",
            action="regenerate_candidate",
        )
    if payload.allow_partial:
        blocking_issues = [
            issue for issue in issues if issue.code != "UNSCHEDULED_WORK"
        ]
        if not candidate.sessions or blocking_issues:
            raise _error(
                "PLAN_NOT_CONFIRMABLE",
                "Chưa có lịch cụ thể thỏa giờ rảnh, thứ tự bước, thời hạn và khoảng nghỉ 15 phút.",
                action="review_feasibility",
            )
    elif (
        candidate.feasibility.status != "feasible"
        or not candidate.feasibility.fully_scheduled
        or issues
    ):
        raise _error(
            "PLAN_NOT_CONFIRMABLE",
            "Chưa có lịch cụ thể thỏa giờ rảnh, thứ tự bước, thời hạn và khoảng nghỉ 15 phút.",
            action="review_feasibility",
        )
    return draft, candidate, source


async def confirm_candidate(
    *,
    user_id: str,
    candidate_id: str,
    idempotency_key: str,
    payload: ConfirmCandidateRequest,
    db: AsyncSession,
) -> ConfirmCandidateResult:
    if db.in_transaction():
        await db.rollback()
    async with _candidate_lock(user_id, _uuid(candidate_id)):
        return await _confirm_candidate(
            user_id=user_id,
            candidate_id=candidate_id,
            idempotency_key=idempotency_key,
            payload=payload,
            db=db,
        )


async def _confirm_candidate(
    *,
    user_id: str,
    candidate_id: str,
    idempotency_key: str,
    payload: ConfirmCandidateRequest,
    db: AsyncSession,
) -> ConfirmCandidateResult:
    canonical_digest = _hash(
        "confirm_candidate",
        candidate_id,
        payload.model_dump(mode="json"),
    )
    if not payload.allow_partial:
        legacy_digest = _hash(
            "confirm_candidate",
            candidate_id,
            payload.model_dump(mode="json", exclude={"allow_partial"}),
        )
        digest = legacy_digest
        accepted_digests: tuple[str, ...] = (legacy_digest, canonical_digest)
    else:
        digest = canonical_digest
        accepted_digests = (canonical_digest,)
    try:
        saved = await _receipt(
            db, user_id, idempotency_key, digest, accepted_digests=accepted_digests
        )
        if saved is not None:
            return ConfirmCandidateResult.model_validate(_confirmed_payload(saved))
        draft, preview, _ = await _confirmable_candidate(db, user_id, candidate_id, payload)
    finally:
        await db.rollback()

    enriched = None
    # Phiên đã sửa có thể chứa nội dung người dùng nhập, cần giữ nguyên khi chốt.
    if preview.review_revision == 1 and len(preview.sessions) > len(
        {item.client_step_key for item in preview.sessions}
    ):
        enriched = await _enrich_candidate_sessions(
            preview, draft.summary.title or draft.summary.description or "", allow_llm=True
        )

    async with db.begin():
        await _lock_user(db, user_id)
        saved = await _receipt(
            db, user_id, idempotency_key, digest, accepted_digests=accepted_digests
        )
        if saved is not None:
            return ConfirmCandidateResult.model_validate(_confirmed_payload(saved))
        draft, candidate, source = await _confirmable_candidate(db, user_id, candidate_id, payload)
        if enriched is not None:
            candidate = candidate.model_copy(update={"sessions": enriched.sessions})
        existing = await db.scalar(
            select(TaskRow.id).where(
                TaskRow.source_draft_id == draft_service.resolve_draft_uuid(draft.draft_id)
            )
        )
        if existing is not None:
            raise _error("PLAN_NOT_CONFIRMABLE", "Bản nháp đã được lưu thành công việc.")
        tc, availability_ref = draft.summary.time_constraint, draft.summary.availability_ref
        if tc is None:
            raise _error("PLAN_NOT_CONFIRMABLE", "Thiếu ràng buộc thời gian.")
        owner, task_id = draft_service.resolve_user_uuid(user_id), uuid4()
        next_version = source.revisions.schedule + 1
        effective_decomposition_state = (
            "partial"
            if (
                candidate.decomposition_state == "partial"
                or not candidate.feasibility.fully_scheduled
            )
            else candidate.decomposition_state
        )
        extension_candidate_at = candidate.feasibility.extension_candidate_at
        if (
            extension_candidate_at is None
            and effective_decomposition_state == "partial"
            and candidate.sessions
        ):
            extension_candidate_at = max(item.scheduled_end for item in candidate.sessions)
        db.add(
            TaskRow(
                id=task_id,
                user_id=owner,
                title=draft.summary.title,
                description=draft.summary.description or draft.summary.goal,
                scope=draft.summary.scope,
                extra_requirements=draft.summary.extra_requirements,
                time_constraint=tc.model_dump(mode="json"),
                importance=draft.summary.importance,
                status="pending",
                source_draft_id=draft_service.resolve_draft_uuid(draft.draft_id),
                availability_ref=availability_ref.model_dump(mode="json")
                if availability_ref
                else None,
                availability=draft.summary.availability.model_dump(mode="json")
                if draft.summary.availability
                else None,
                source_summary=draft.summary.model_dump(mode="json"),
                source_summary_revision=draft.summary_revision,
                source_planning_input_revision=draft.planning_input_revision,
                decomposition_state=effective_decomposition_state,
                unexpanded_scope=candidate.unexpanded_scope,
                extension_candidate_at=extension_candidate_at,
            )
        )
        await db.flush()
        step_ids = {step.client_step_key: uuid4() for step in candidate.steps}
        for step in candidate.steps:
            step_data = {
                k: v for k, v in step.model_dump().items() if k in _STEP_ROW_PERSISTED_FIELDS
            }
            db.add(
                StepRow(
                    id=step_ids[step.client_step_key],
                    user_id=owner,
                    task_id=task_id,
                    **step_data,
                )
            )
        await db.flush()
        session_ids = {item.client_session_key: uuid4() for item in candidate.sessions}
        persisted_sessions = []
        for item in candidate.sessions:
            data = {
                k: v for k, v in item.model_dump().items() if k in _SESSION_ROW_PERSISTED_FIELDS
            }
            session = SessionRow(
                id=session_ids[item.client_session_key],
                user_id=owner,
                step_id=step_ids[item.client_step_key],
                schedule_revision=next_version,
                segments=[segment.model_dump() for segment in item.segments],
                status="scheduled",
                **data,
            )
            db.add(session)
            persisted_sessions.append(session)
        await db.flush()
        approved_at = datetime_cls().now(UTC)
        for session in persisted_sessions:
            for offset in source.preferences.reminder_offsets:
                fire_at = session.scheduled_start - timedelta(seconds=offset)
                if fire_at < approved_at:
                    continue
                db.add(
                    Reminder(
                        user_id=owner,
                        session_id=session.id,
                        schedule_revision=next_version,
                        kind="pre_session",
                        fire_at=fire_at,
                        dedupe_key=f"session:{session.id}:version:{next_version}:reminder:{offset}",
                        delivery_state="scheduled",
                    )
                )
        step_titles = {step_ids[step.client_step_key]: step.title for step in candidate.steps}
        resolved_cal_tz = _validate_iana_timezone(
            (draft.summary.availability.timezone if draft.summary.availability else None)
            or tc.input_timezone
            or source.availability.timezone
        )
        calendar_state = await _enqueue_calendar(
            db,
            owner,
            persisted_sessions,
            next_version,
            step_titles=step_titles,
            time_zone=resolved_cal_tz,
        )
        db.add(
            VersionRow(
                user_id=owner,
                version_number=next_version,
                base_version=source.revisions.schedule,
                approved_at=approved_at,
                affected_task_ids=[str(task_id)],
                min_inter_session_gap_seconds=900,
                alarm_sync_state="pending",
            )
        )
        draft_row, current = await _read_draft(db, user_id, draft.draft_id)
        _require_draft(current, draft.summary_revision, draft.planning_input_revision)
        await _update_draft(
            db,
            draft_row,
            current.model_copy(update={"confirmed_task_id": str(task_id), "stage": "confirmed"}),
        )
        await db.flush()
        task = await get_task_by_id_fn()(user_id=user_id, task_id=str(task_id), db=db)
        result = ConfirmCandidateResult(
            app_save_state="saved",
            task=task,
            key_mapping=KeyMapping(
                steps={key: str(value) for key, value in step_ids.items()},
                sessions={key: str(value) for key, value in session_ids.items()},
            ),
            schedule_version=ScheduleVersion(
                version_number=next_version,
                base_version=source.revisions.schedule,
                approved_at=approved_at,
                affected_task_ids=[str(task_id)],
                min_inter_session_gap_seconds=900,
                alarm_sync_state="pending",
                calendar_sync_summary=calendar_state,
            ),
            alarm_sync_state="pending",
            calendar_sync_summary=calendar_state,
        )
        _record(
            db,
            user_id,
            idempotency_key,
            digest,
            "confirm_candidate",
            result,
            task_id=str(task_id),
            candidate_id=candidate_id,
        )
    return result

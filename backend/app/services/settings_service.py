# Service nghiệp vụ UF7: cài đặt request/effective, hủy yêu cầu pending và gợi ý thích ứng A20.
from __future__ import annotations

import math
from collections.abc import Iterable
from datetime import UTC, datetime, timedelta
from decimal import Decimal
from typing import Any
from uuid import UUID

from pydantic import ValidationError
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.execution import CheckIn
from app.models.execution import SessionRun as SessionRunRow
from app.models.schedule_proposal import RescheduleProposal as ProposalRow
from app.models.session import Session as SessionRow
from app.models.settings import AdaptationSuggestion as SuggestionRow
from app.models.settings import SettingChangeRequest as SettingChangeRow
from app.models.step import Step as StepRow
from app.models.system import Reminder
from app.models.task import Task as TaskRow
from app.models.user import UserPreference as PreferenceRow
from app.schemas.availability import DraftAvailability
from app.schemas.draft import UpdateDraftRequest
from app.schemas.settings import (
    SUPPORTED_REMINDER_STYLES,
    AdaptationSuggestionData,
    CancelSettingsChangeRequest,
    CancelSettingsChangeResult,
    SettingsChangeRequest,
    SettingsChangeResult,
    SuggestionKind,
    SuggestionResponseRequest,
    SuggestionResponseResult,
    SuggestionStatus,
    validate_strict_descending_offsets,
)
from app.services import command_service, draft_service, reschedule_service
from app.services.command_service import durable_command, owner_uuid
from app.services.scheduler_engine import evaluate_buffer_adaptation

DEFAULT_WORK_INTERVAL_SECONDS = 1500
DEFAULT_REST_INTERVAL_SECONDS = 300
DEFAULT_MICRO_TASK_SECONDS = 120
DEFAULT_REMINDER_OFFSETS = [900, 600, 300]
DEFAULT_BUFFER_MULTIPLIER = 1.2
DEFAULT_REMINDER_STYLE = "gentle"

BUFFER_POLICY_MIN = 1.0
BUFFER_POLICY_MAX = 2.0
BUFFER_DELTA_THRESHOLD = 0.2
SUGGESTION_MIN_SAMPLES = 7
SUGGESTION_SLIDING_WINDOW = 10
SUGGESTION_COOLDOWN_SECONDS = 7 * 24 * 3600
ANNOYANCE_COOLDOWN_SECONDS = 14 * 24 * 3600

_SCHEDULE_IMPACT_PREF_FIELDS = frozenset(
    {
        "work_interval_seconds",
        "rest_interval_seconds",
        "buffer_multiplier",
    }
)
_ALLOWED_CHANGE_GROUPS = frozenset({"availability", "preferences"})
_ALLOWED_PREF_FIELDS = frozenset(
    {
        "work_interval_seconds",
        "rest_interval_seconds",
        "reminder_offsets",
        "buffer_multiplier",
        "reminder_style",
    }
)
_CANCELLABLE_CHANGE_STATES = frozenset({"pending_review", "pending_proposal"})


def _utc_now(now: datetime | None = None) -> datetime:
    if now is None:
        return datetime.now(UTC)
    if now.tzinfo is None:
        return now.replace(tzinfo=UTC)
    return now.astimezone(UTC)


def _as_utc(value: datetime | None) -> datetime | None:
    if value is None:
        return None
    if value.tzinfo is None:
        return value.replace(tzinfo=UTC)
    return value.astimezone(UTC)


def _parse_uuid(raw_id: str) -> UUID:
    try:
        return UUID(raw_id)
    except ValueError as exc:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy tài nguyên trong phạm vi bạn được phép truy cập.",
            next_action="reload",
        ) from exc


def _suggestion_to_schema(row: SuggestionRow) -> AdaptationSuggestionData:
    kind: SuggestionKind = (
        "reminder_offset" if row.kind == "reminder_offset" else "buffer_multiplier"
    )
    status: SuggestionStatus
    if row.status in ("pending", "accepted", "rejected", "superseded"):
        status = row.status  # type: ignore[assignment]
    else:
        status = "pending"
    return AdaptationSuggestionData(
        suggestion_id=str(row.id),
        suggestion_revision=row.revision,
        kind=kind,
        sample_count=row.sample_count,
        current_value=row.current_value,
        suggested_value=row.suggested_value,
        reason=row.reason,
        policy_revision=row.policy_revision,
        sample_refs=list(row.sample_refs or []),
        model_revision=row.model_revision,
        status=status,
        supersedes_suggestion_id=(
            str(row.supersedes_suggestion_id) if row.supersedes_suggestion_id else None
        ),
    )


def _dump_availability_payload(avail_raw: Any) -> dict[str, Any] | None:
    if avail_raw is None:
        return None
    if isinstance(avail_raw, dict):
        return avail_raw
    if hasattr(avail_raw, "model_dump"):
        return avail_raw.model_dump(mode="json", exclude_none=True)
    return None


def _dump_changes_payload(changes_raw: Any) -> dict[str, Any]:
    if changes_raw is None:
        return {}
    if isinstance(changes_raw, dict):
        return changes_raw
    if hasattr(changes_raw, "model_dump"):
        return changes_raw.model_dump(mode="json", exclude_none=True)
    return {}


async def _has_future_confirmed_sessions(
    db: AsyncSession,
    owner: UUID,
    *,
    task_id: UUID | None = None,
) -> bool:
    stmt = (
        select(SessionRow.id)
        .join(StepRow, SessionRow.step_id == StepRow.id)
        .join(TaskRow, StepRow.task_id == TaskRow.id)
        .where(
            SessionRow.user_id == owner,
            SessionRow.status == "scheduled",
            TaskRow.user_id == owner,
            TaskRow.status.not_in(("completed", "cancelled", "skipped")),
        )
        .limit(1)
    )
    if task_id is not None:
        stmt = stmt.where(TaskRow.id == task_id)
    return (await db.scalar(stmt)) is not None


async def _ensure_preference_row(
    db: AsyncSession,
    owner: UUID,
    *,
    now: datetime,
) -> PreferenceRow:
    existing = await db.scalar(select(PreferenceRow).where(PreferenceRow.user_id == owner))
    if existing is not None:
        return existing
    created = PreferenceRow(
        user_id=owner,
        work_interval_seconds=DEFAULT_WORK_INTERVAL_SECONDS,
        rest_interval_seconds=DEFAULT_REST_INTERVAL_SECONDS,
        micro_task_seconds=DEFAULT_MICRO_TASK_SECONDS,
        reminder_offsets=list(DEFAULT_REMINDER_OFFSETS),
        effective_revision=1,
        buffer_multiplier=DEFAULT_BUFFER_MULTIPLIER,
        reminder_style=DEFAULT_REMINDER_STYLE,
        created_at=now,
        updated_at=now,
    )
    db.add(created)
    await db.flush()
    return created


async def _bump_pref_revision_and_sync_pending_proposal(
    db: AsyncSession,
    *,
    owner: UUID,
    preferences: PreferenceRow,
    now: datetime,
    updated_keys: Iterable[str] = (),
) -> None:
    """Tăng effective_revision khi đổi cấu hình không ảnh hưởng lịch; đồng bộ proposal/change_request pending."""
    if preferences.pending_proposal_id is None:
        preferences.effective_revision += 1
        preferences.updated_at = now
        return

    updated_key_set = set(updated_keys)
    if updated_key_set and isinstance(preferences.requested_changes, dict):
        if any(k in preferences.requested_changes for k in updated_key_set):
            preferences.requested_changes = {
                k: v
                for k, v in preferences.requested_changes.items()
                if k not in updated_key_set
            }

    new_eff_rev = max(preferences.effective_revision, preferences.requested_revision or 0) + 1
    preferences.effective_revision = new_eff_rev
    if preferences.requested_revision is not None and preferences.requested_revision <= new_eff_rev:
        preferences.requested_revision = new_eff_rev + 1
    preferences.updated_at = now

    linked_proposal = await db.scalar(
        select(ProposalRow).where(
            ProposalRow.id == preferences.pending_proposal_id,
            ProposalRow.user_id == owner,
            ProposalRow.status == "pending",
        )
    )
    if linked_proposal is not None and isinstance(linked_proposal.source_revisions, dict):
        linked_proposal.source_revisions = {
            **linked_proposal.source_revisions,
            "settings": new_eff_rev,
        }
        linked_proposal.updated_at = now

    active_reqs = list(
        await db.scalars(
            select(SettingChangeRow).where(
                SettingChangeRow.user_id == owner,
                SettingChangeRow.pending_proposal_id == preferences.pending_proposal_id,
                SettingChangeRow.application_state.in_(("pending_review", "pending_proposal")),
            )
        )
    )
    for s_req in active_reqs:
        s_req.effective_revision = new_eff_rev
        if s_req.requested_revision is not None:
            s_req.requested_revision = preferences.requested_revision
        s_req.updated_at = now


def _validate_preferences_payload(
    *,
    values: dict[str, Any],
    preferences: PreferenceRow | None,
) -> None:
    required = {
        "work_interval_seconds",
        "rest_interval_seconds",
        "buffer_multiplier",
        "reminder_offsets",
        "reminder_style",
    }
    if preferences is None and not required.issubset(values):
        raise AppError(
            status_code=422,
            code="VALIDATION_ERROR",
            message="Lần đầu cần đủ cấu hình làm/nghỉ, buffer và nhắc.",
            next_action="fix_fields",
        )
    work = values.get(
        "work_interval_seconds",
        preferences.work_interval_seconds if preferences else 0,
    )
    rest = values.get(
        "rest_interval_seconds",
        preferences.rest_interval_seconds if preferences else 0,
    )
    buffer = values.get(
        "buffer_multiplier",
        preferences.buffer_multiplier if preferences else 0,
    )
    offsets = values.get(
        "reminder_offsets",
        preferences.reminder_offsets if preferences else [],
    )
    style = values.get(
        "reminder_style",
        preferences.reminder_style if preferences else "",
    )
    cleaned_style = style.strip() if isinstance(style, str) else ""
    valid_offsets = True
    try:
        validate_strict_descending_offsets(offsets)
    except Exception:
        valid_offsets = False

    if (
        isinstance(work, bool)
        or isinstance(rest, bool)
        or isinstance(buffer, bool)
        or isinstance(offsets, bool)
        or not isinstance(work, int)
        or not isinstance(rest, int)
        or not isinstance(buffer, (int, float))
        or work <= 0
        or rest < 0
        or not (1.0 <= buffer <= 2.0)
        or not math.isfinite(buffer)
        or not valid_offsets
        or not isinstance(style, str)
        or not (1 <= len(cleaned_style) <= 32)
        or cleaned_style not in SUPPORTED_REMINDER_STYLES
    ):
        raise AppError(
            status_code=422,
            code="VALIDATION_ERROR",
            message="Cấu hình không hợp lệ.",
            next_action="fix_fields",
        )
    if "reminder_style" in values and isinstance(values["reminder_style"], str):
        values["reminder_style"] = cleaned_style


async def _execute_apply_settings_change_phase_b(
    *,
    user_id: str,
    idempotency_key: str,
    payload: SettingsChangeRequest,
    db: AsyncSession,
    owner: UUID,
    now: datetime,
    pref_values: dict[str, Any],
    avail_changes: Any,
    avail_impacts_schedule: bool,
    avail_dump_for_proposal: dict[str, Any] | None,
    proposal_target_id: str | None,
    allowed_ids: list[str] | None,
    precomputed_empathy: tuple[str, Any] | None,
    pre_revs: Any,
    pre_present: dict[str, bool] | None,
    pre_sched_rev: int | None,
    deferred: bool,
    pre_has_schedule_diff: bool | None = None,
    pre_feasibility: Any = None,
) -> SettingsChangeResult:
    preferences = await db.scalar(
        select(PreferenceRow)
        .where(PreferenceRow.user_id == owner)
        .execution_options(populate_existing=True)
    )
    pref_revision = preferences.effective_revision if preferences else 0
    if (
        payload.expected_preferences_revision is not None
        and payload.expected_preferences_revision != pref_revision
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Cấu hình đã thay đổi.",
            current_revisions={"preferences": pref_revision},
            next_action="reload_and_review",
        )

    updated_draft = None
    target_task: TaskRow | None = None
    if avail_changes is not None:
        if payload.target_task_id is not None:
            task_uuid = _parse_uuid(payload.target_task_id)
            target_task = await db.scalar(
                select(TaskRow)
                .where(
                    TaskRow.id == task_uuid,
                    TaskRow.user_id == owner,
                    TaskRow.status.not_in(("cancelled", "skipped")),
                )
                .execution_options(populate_existing=True)
            )
            if target_task is None:
                raise AppError(
                    status_code=404,
                    code="RESOURCE_NOT_FOUND",
                    message="Không tìm thấy công việc mục tiêu.",
                    next_action="reload",
                )
            if target_task.revision != payload.expected_task_revision:
                raise AppError(
                    status_code=409,
                    code="REVISION_CONFLICT",
                    message="Task đã thay đổi.",
                    current_revisions={"task": target_task.revision},
                    next_action="reload_and_review",
                )
        else:
            if (
                payload.target_draft_id is None
                or payload.expected_summary_revision is None
                or payload.expected_planning_input_revision is None
            ):
                raise AppError(
                    status_code=422,
                    code="VALIDATION_ERROR",
                    message="Cần Draft và revision để chỉnh giờ.",
                    next_action="fix_fields",
                )
            draft_check = await draft_service.get_draft_by_id(
                user_id=user_id, draft_id=payload.target_draft_id, db=db
            )
            if draft_check.confirmed_task_id is not None:
                raise AppError(
                    status_code=409,
                    code="PLAN_NOT_CONFIRMABLE",
                    message="Draft đã thành Task; cần chỉnh Task qua xem tác động.",
                    next_action="review_task",
                )
            avail_dump = _dump_availability_payload(avail_changes)
            if avail_dump is None:
                raise AppError(
                    status_code=422,
                    code="VALIDATION_ERROR",
                    message="Thiếu availability trong changes khi sửa draft.",
                    next_action="fix_fields",
                )
            updated_draft = await draft_service.patch_draft(
                user_id=user_id,
                draft_id=payload.target_draft_id,
                idempotency_key=f"{idempotency_key}:draft_patch",
                payload=UpdateDraftRequest(
                    expected_summary_revision=payload.expected_summary_revision,
                    expected_planning_input_revision=payload.expected_planning_input_revision,
                    changes={
                        "summary": {
                            "availability": avail_dump
                        }
                    },
                ),
                db=db,
            )

    pref_impacts_schedule = False
    if pref_values:
        touches_schedule_field = any(
            k in _SCHEDULE_IMPACT_PREF_FIELDS
            and (preferences is None or getattr(preferences, k) != v)
            for k, v in pref_values.items()
        )
        if touches_schedule_field:
            pref_impacts_schedule = await _has_future_confirmed_sessions(db, owner)

    if avail_impacts_schedule or pref_impacts_schedule:
        if precomputed_empathy is None:
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Lịch chính thức đã thay đổi trong lúc xử lý cài đặt. Vui lòng thử lại.",
                current_revisions={"preferences": pref_revision},
                retryable=True,
                next_action="reload_and_review",
            )
        db_revs_2, present_2, current_sched_rev_2 = (
            await reschedule_service.compute_settings_change_revisions(
                db,
                owner=owner,
                target_task_id=proposal_target_id,
                allowed_task_ids=allowed_ids,
            )
        )
        if not deferred and (
            db_revs_2 != pre_revs
            or present_2 != pre_present
            or current_sched_rev_2 != pre_sched_rev
        ):
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Dữ liệu nguồn đã thay đổi trong lúc chuẩn bị đề xuất cài đặt.",
                current_revisions=db_revs_2.model_dump(),
                retryable=True,
                next_action="reload_and_review",
            )

        # Tạo RescheduleProposal trước khi ghi requested_* lên UserPreference vì helper bên dưới sẽ dọn proposal pending cũ.
        proposal = await reschedule_service.create_settings_change_proposal(
            db,
            owner=owner,
            target_task_id=proposal_target_id,
            allowed_task_ids=allowed_ids,
            request_text="Đề xuất điều chỉnh lịch do thay đổi cài đặt UF7",
            override_preferences=dict(pref_values) if pref_values else None,
            override_availability=avail_dump_for_proposal,
            now=now,
            precomputed_empathy=precomputed_empathy,
            precomputed_has_schedule_diff=pre_has_schedule_diff,
            precomputed_feasibility=pre_feasibility,
        )
        proposal_uuid = UUID(proposal.proposal_id)

        requested_rev: int | None = None
        if pref_values:
            preferences = await _ensure_preference_row(db, owner, now=now)
            requested_rev = preferences.effective_revision + 1
            preferences.requested_revision = requested_rev
            preferences.requested_changes = dict(pref_values)
            preferences.pending_proposal_id = proposal_uuid
            preferences.updated_at = now
            effective_rev = preferences.effective_revision
        else:
            effective_rev = preferences.effective_revision if preferences else 0

        req_avail_rev = (target_task.revision + 1) if target_task is not None else None
        eff_avail_rev = target_task.revision if target_task is not None else None

        stored_changes: dict[str, Any] = {}
        if avail_dump_for_proposal is not None:
            stored_changes["availability"] = avail_dump_for_proposal
        if payload.target_task_id is not None:
            stored_changes["target_task_id"] = payload.target_task_id
        if payload.target_draft_id is not None:
            stored_changes["target_draft_id"] = payload.target_draft_id
        if pref_values:
            stored_changes["preferences"] = dict(pref_values)

        change = SettingChangeRow(
            user_id=owner,
            application_state="pending_review",
            requested_revision=requested_rev,
            effective_revision=effective_rev,
            requested_availability_revision=req_avail_rev,
            effective_availability_revision=eff_avail_rev,
            requested_changes=stored_changes,
            pending_proposal_id=proposal_uuid,
            created_at=now,
            updated_at=now,
        )
        db.add(change)
        await db.flush()
        return SettingsChangeResult(
            change_request_id=str(change.id),
            request_revision=change.revision,
            application_state=change.application_state,
            requested_revision=change.requested_revision,
            effective_revision=change.effective_revision,
            requested_availability_revision=change.requested_availability_revision,
            effective_availability_revision=change.effective_availability_revision,
            requested_changes=payload.changes,
            pending_proposal_id=proposal.proposal_id,
            target_draft_id=payload.target_draft_id,
            target_task_id=payload.target_task_id,
            summary_revision=updated_draft.summary_revision if updated_draft else None,
            planning_input_revision=(
                updated_draft.planning_input_revision if updated_draft else None
            ),
        )

    # Nhánh không ảnh hưởng lịch tương lai: áp dụng ngay cho Draft hoặc từ phiên tiếp theo (giữ nguyên settings_snapshot của phiên đang chạy).
    if pref_values:
        preferences_created = False
        old_buffer = float(preferences.buffer_multiplier) if preferences is not None else None
        old_offsets = (
            list(preferences.reminder_offsets)
            if preferences and preferences.reminder_offsets
            else []
        )
        if preferences is None:
            preferences_created = True
            preferences = PreferenceRow(
                user_id=owner,
                effective_revision=1,
                micro_task_seconds=DEFAULT_MICRO_TASK_SECONDS,
                created_at=now,
                updated_at=now,
                **pref_values,
            )
            db.add(preferences)
        else:
            has_pending_override = (
                preferences.pending_proposal_id is not None
                and isinstance(preferences.requested_changes, dict)
                and any(k in preferences.requested_changes for k in pref_values)
            )
            if (
                any(getattr(preferences, k) != v for k, v in pref_values.items())
                or has_pending_override
            ):
                for k, v in pref_values.items():
                    setattr(preferences, k, v)
                await _bump_pref_revision_and_sync_pending_proposal(
                    db,
                    owner=owner,
                    preferences=preferences,
                    now=now,
                    updated_keys=pref_values.keys(),
                )

        if "buffer_multiplier" in pref_values:
            new_buf = float(preferences.buffer_multiplier)
            await reschedule_service.sync_active_steps_buffer_multiplier(
                db, owner=owner, new_buffer=new_buf, now=now
            )
            if preferences_created or old_buffer is None or abs(old_buffer - new_buf) > 1e-9:
                old_buf_suggs = (
                    await db.scalars(
                        select(SuggestionRow).where(
                            SuggestionRow.user_id == owner,
                            SuggestionRow.kind == "buffer_multiplier",
                            SuggestionRow.status == "pending",
                        )
                    )
                ).all()
                for old_sugg in old_buf_suggs:
                    old_sugg.status = "superseded"
                    old_sugg.revision += 1
                    old_sugg.updated_at = now

        new_offsets = pref_values.get("reminder_offsets")
        offsets_actually_changed = (
            "reminder_offsets" in pref_values
            and (preferences_created or new_offsets != old_offsets)
        )
        if offsets_actually_changed and isinstance(new_offsets, list):
            future_sessions = list(
                await db.scalars(
                    select(SessionRow)
                    .where(
                        SessionRow.user_id == owner,
                        SessionRow.status == "scheduled",
                        SessionRow.scheduled_start > now,
                    )
                )
            )
            if future_sessions:
                existing_rems = list(
                    await db.scalars(
                        select(Reminder)
                        .where(
                            Reminder.user_id == owner,
                            Reminder.session_id.in_([s.id for s in future_sessions]),
                            Reminder.delivery_state.in_(("scheduled", "snoozed")),
                        )
                    )
                )
                for r in existing_rems:
                    r.delivery_state = "cancelled"
                    r.updated_at = now
                for s in future_sessions:
                    for offset in new_offsets:
                        fire_at = s.scheduled_start - timedelta(seconds=offset)
                        if fire_at < now:
                            continue
                        key = f"session:{s.id}:version:{s.schedule_revision}:reminder:{offset}:pref:{preferences.effective_revision}"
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
        await db.flush()

    effective_rev = preferences.effective_revision if preferences else 0
    change = SettingChangeRow(
        user_id=owner,
        application_state=(
            "applied_to_draft" if updated_draft is not None else "effective_from_next_session"
        ),
        requested_revision=None,
        effective_revision=effective_rev,
        requested_availability_revision=None,
        effective_availability_revision=None,
        requested_changes=_dump_changes_payload(payload.changes),
        pending_proposal_id=None,
        created_at=now,
        updated_at=now,
    )
    db.add(change)
    await db.flush()
    return SettingsChangeResult(
        change_request_id=str(change.id),
        request_revision=change.revision,
        application_state=change.application_state,
        requested_revision=None,
        effective_revision=change.effective_revision,
        requested_availability_revision=None,
        effective_availability_revision=None,
        requested_changes=payload.changes,
        pending_proposal_id=None,
        target_draft_id=payload.target_draft_id,
        target_task_id=payload.target_task_id,
        summary_revision=updated_draft.summary_revision if updated_draft else None,
        planning_input_revision=(
            updated_draft.planning_input_revision if updated_draft else None
        ),
    )


async def _replay_on_phase_a_conflict[ReplayModelT: (SettingsChangeResult, SuggestionResponseResult)](
    db: AsyncSession,
    *,
    deferred: bool,
    user_id: str,
    idempotency_key: str,
    digest: str,
    model_cls: type[ReplayModelT],
) -> ReplayModelT | None:
    """Thử replay command receipt khi Phase A phát hiện xung đột revision/state do request đồng thời commit trước."""
    if deferred:
        return None
    await db.rollback()
    saved = await command_service.replay(db, user_id, idempotency_key, digest)
    if saved is not None:
        await db.rollback()
        return model_cls.model_validate(saved)
    return None


async def apply_settings_change(
    *,
    user_id: str,
    idempotency_key: str,
    payload: SettingsChangeRequest,
    db: AsyncSession,
) -> SettingsChangeResult:
    """Xử lý yêu cầu đổi cài đặt hoặc availability theo đúng ranh giới Requested vs Effective (2 pha lock-free AI)."""
    deferred = bool(db.info.get("defer_command_commit"))
    digest = ""
    if not deferred:
        digest = command_service.command_hash(
            "settings_change",
            "",
            payload.model_dump(mode="json", exclude_unset=True),
        )
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return SettingsChangeResult.model_validate(saved)

    # Phase A (100% Read-only, Lock-free)
    now = _utc_now()
    owner = owner_uuid(user_id)
    preferences = await db.scalar(select(PreferenceRow).where(PreferenceRow.user_id == owner))
    pref_revision = preferences.effective_revision if preferences else 0
    if (
        payload.expected_preferences_revision is not None
        and payload.expected_preferences_revision != pref_revision
    ):
        replayed = await _replay_on_phase_a_conflict(
            db,
            deferred=deferred,
            user_id=user_id,
            idempotency_key=idempotency_key,
            digest=digest,
            model_cls=SettingsChangeResult,
        )
        if replayed is not None:
            return replayed
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Cấu hình đã thay đổi.",
            current_revisions={"preferences": pref_revision},
            next_action="reload_and_review",
        )

    if isinstance(payload.changes, dict):
        if (
            not payload.changes
            or any(k not in _ALLOWED_CHANGE_GROUPS for k in payload.changes)
            or any(v is None for v in payload.changes.values())
        ):
            if not deferred:
                await db.rollback()
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Cần ít nhất một nhóm thay đổi hợp lệ và không chứa null.",
                next_action="fix_fields",
            )

    pref_changes = getattr(payload.changes, "preferences", None)
    if pref_changes is None and isinstance(payload.changes, dict):
        pref_changes = payload.changes.get("preferences")

    if (payload.target_task_id is not None or payload.target_draft_id is not None) and pref_changes is not None:
        touches_global_sched = any(
            (pref_changes.get(k) if isinstance(pref_changes, dict) else getattr(pref_changes, k, None)) is not None
            for k in _SCHEDULE_IMPACT_PREF_FIELDS
        )
        if touches_global_sched:
            if not deferred:
                await db.rollback()
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Không thể đổi cấu hình làm/nghỉ/buffer toàn cục kèm target_task_id; hãy tách thành yêu cầu toàn cục và yêu cầu sửa giờ riêng của công việc.",
                next_action="fix_fields",
            )

    pref_values: dict[str, Any] = {}
    if pref_changes is not None:
        pref_values = (
            pref_changes.model_dump(exclude_unset=True)
            if hasattr(pref_changes, "model_dump")
            else dict(pref_changes)
        )
        if (
            not pref_values
            or any(k not in _ALLOWED_PREF_FIELDS for k in pref_values)
            or any(v is None for v in pref_values.values())
        ):
            if not deferred:
                await db.rollback()
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Trường cài đặt ưu tiên không hợp lệ hoặc có giá trị null.",
                next_action="fix_fields",
            )
        try:
            _validate_preferences_payload(values=pref_values, preferences=preferences)
        except AppError:
            if not deferred:
                await db.rollback()
            raise

    avail_impacts_schedule = False
    avail_changes = getattr(payload.changes, "availability", None)
    if avail_changes is None and isinstance(payload.changes, dict):
        avail_changes = payload.changes.get("availability")

    if avail_changes is not None:
        if payload.target_task_id is not None:
            if payload.expected_task_revision is None:
                if not deferred:
                    await db.rollback()
                raise AppError(
                    status_code=422,
                    code="VALIDATION_ERROR",
                    message="Cần expected_task_revision khi sửa availability cho task.",
                    next_action="fix_fields",
                )
            if isinstance(avail_changes, dict):
                try:
                    avail_changes = DraftAvailability.model_validate(avail_changes)
                except ValidationError as exc:
                    if not deferred:
                        await db.rollback()
                    raise AppError(
                        status_code=422,
                        code="VALIDATION_ERROR",
                        message="Cấu hình giờ rảnh availability không hợp lệ.",
                        next_action="fix_fields",
                    ) from exc
            task_uuid = _parse_uuid(payload.target_task_id)
            target_task = await db.scalar(
                select(TaskRow).where(
                    TaskRow.id == task_uuid,
                    TaskRow.user_id == owner,
                    TaskRow.status.not_in(("cancelled", "skipped")),
                )
            )
            if target_task is None:
                if not deferred:
                    await db.rollback()
                raise AppError(
                    status_code=404,
                    code="RESOURCE_NOT_FOUND",
                    message="Không tìm thấy công việc mục tiêu.",
                    next_action="reload",
                )
            if target_task.revision != payload.expected_task_revision:
                task_rev = target_task.revision
                replayed = await _replay_on_phase_a_conflict(
                    db,
                    deferred=deferred,
                    user_id=user_id,
                    idempotency_key=idempotency_key,
                    digest=digest,
                    model_cls=SettingsChangeResult,
                )
                if replayed is not None:
                    return replayed
                raise AppError(
                    status_code=409,
                    code="REVISION_CONFLICT",
                    message="Task đã thay đổi.",
                    current_revisions={"task": task_rev},
                    next_action="reload_and_review",
                )
            avail_impacts_schedule = True
        else:
            if (
                payload.target_draft_id is None
                or payload.expected_summary_revision is None
                or payload.expected_planning_input_revision is None
            ):
                if not deferred:
                    await db.rollback()
                raise AppError(
                    status_code=422,
                    code="VALIDATION_ERROR",
                    message="Cần Draft và revision để chỉnh giờ.",
                    next_action="fix_fields",
                )
            if isinstance(avail_changes, dict):
                try:
                    avail_changes = DraftAvailability.model_validate(avail_changes)
                except ValidationError as exc:
                    if not deferred:
                        await db.rollback()
                    raise AppError(
                        status_code=422,
                        code="VALIDATION_ERROR",
                        message="Cấu hình giờ rảnh availability không hợp lệ.",
                        next_action="fix_fields",
                    ) from exc
            try:
                draft = await draft_service.get_draft_by_id(
                    user_id=user_id, draft_id=payload.target_draft_id, db=db
                )
            except AppError:
                if not deferred:
                    await db.rollback()
                raise
            if draft.confirmed_task_id is not None:
                replayed = await _replay_on_phase_a_conflict(
                    db,
                    deferred=deferred,
                    user_id=user_id,
                    idempotency_key=idempotency_key,
                    digest=digest,
                    model_cls=SettingsChangeResult,
                )
                if replayed is not None:
                    return replayed
                raise AppError(
                    status_code=409,
                    code="PLAN_NOT_CONFIRMABLE",
                    message="Draft đã thành Task; cần chỉnh Task qua xem tác động.",
                    next_action="review_task",
                )
            if (
                payload.expected_summary_revision != draft.summary_revision
                or payload.expected_planning_input_revision != draft.planning_input_revision
            ):
                draft_sum_rev = draft.summary_revision
                draft_plan_rev = draft.planning_input_revision
                replayed = await _replay_on_phase_a_conflict(
                    db,
                    deferred=deferred,
                    user_id=user_id,
                    idempotency_key=idempotency_key,
                    digest=digest,
                    model_cls=SettingsChangeResult,
                )
                if replayed is not None:
                    return replayed
                raise AppError(
                    status_code=409,
                    code="REVISION_CONFLICT",
                    message=(
                        "Dữ liệu đã thay đổi so với phiên bản gửi lên. "
                        "Tải bản hiện tại và xem lại trước khi gửi yêu cầu mới."
                    ),
                    current_revisions={
                        "summary_revision": draft_sum_rev,
                        "planning_input_revision": draft_plan_rev,
                    },
                    next_action="reload_and_review",
                )
            avail_dump = _dump_availability_payload(avail_changes)
            if avail_dump is None:
                if not deferred:
                    await db.rollback()
                raise AppError(
                    status_code=422,
                    code="VALIDATION_ERROR",
                    message="Thiếu availability trong changes khi sửa draft.",
                    next_action="fix_fields",
                )

    pref_impacts_schedule = False
    if pref_values:
        touches_schedule_field = any(
            k in _SCHEDULE_IMPACT_PREF_FIELDS
            and (preferences is None or getattr(preferences, k) != v)
            for k, v in pref_values.items()
        )
        if touches_schedule_field:
            pref_impacts_schedule = await _has_future_confirmed_sessions(db, owner)

    avail_dump_for_proposal = _dump_availability_payload(avail_changes)
    proposal_target_id = payload.target_task_id if avail_impacts_schedule else None
    allowed_ids = [payload.target_task_id] if payload.target_task_id is not None else None

    precomputed_empathy: tuple[str, Any] | None = None
    pre_revs = None
    pre_present: dict[str, bool] | None = None
    pre_sched_rev: int | None = None
    pre_has_schedule_diff: bool | None = None
    pre_feasibility: Any = None
    if avail_impacts_schedule or pref_impacts_schedule:
        pre_revs, pre_present, pre_sched_rev, pre_feasibility, pre_has_schedule_diff = (
            await reschedule_service.preview_settings_change_context(
                db,
                owner=owner,
                target_task_id=proposal_target_id,
                allowed_task_ids=allowed_ids,
                request_text="Đề xuất điều chỉnh lịch do thay đổi cài đặt UF7",
                override_preferences=dict(pref_values) if pref_values else None,
                override_availability=avail_dump_for_proposal,
                now=now,
            )
        )
        if not deferred:
            await db.rollback()
        precomputed_empathy = await reschedule_service.generate_settings_change_empathy(
            pre_feasibility,
            has_schedule_diff=pre_has_schedule_diff,
        )
    elif not deferred:
        await db.rollback()

    if deferred:
        return await _execute_apply_settings_change_phase_b(
            user_id=user_id,
            idempotency_key=idempotency_key,
            payload=payload,
            db=db,
            owner=owner,
            now=now,
            pref_values=pref_values,
            avail_changes=avail_changes,
            avail_impacts_schedule=avail_impacts_schedule,
            avail_dump_for_proposal=avail_dump_for_proposal,
            proposal_target_id=proposal_target_id,
            allowed_ids=allowed_ids,
            precomputed_empathy=precomputed_empathy,
            pre_revs=pre_revs,
            pre_present=pre_present,
            pre_sched_rev=pre_sched_rev,
            deferred=True,
            pre_has_schedule_diff=pre_has_schedule_diff,
            pre_feasibility=pre_feasibility,
        )

    # Phase B (Short locked atomic write)
    db.info["defer_command_commit"] = True
    try:
        await command_service.lock_owner(db, user_id)
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return SettingsChangeResult.model_validate(saved)

        result = await _execute_apply_settings_change_phase_b(
            user_id=user_id,
            idempotency_key=idempotency_key,
            payload=payload,
            db=db,
            owner=owner,
            now=now,
            pref_values=pref_values,
            avail_changes=avail_changes,
            avail_impacts_schedule=avail_impacts_schedule,
            avail_dump_for_proposal=avail_dump_for_proposal,
            proposal_target_id=proposal_target_id,
            allowed_ids=allowed_ids,
            precomputed_empathy=precomputed_empathy,
            pre_revs=pre_revs,
            pre_present=pre_present,
            pre_sched_rev=pre_sched_rev,
            deferred=False,
            pre_has_schedule_diff=pre_has_schedule_diff,
            pre_feasibility=pre_feasibility,
        )
        command_service.record(db, user_id, idempotency_key, digest, "settings_change", result)
        await db.commit()
        return result
    except (IntegrityError, AppError):
        await db.rollback()
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            return SettingsChangeResult.model_validate(saved)
        raise
    except Exception:
        await db.rollback()
        raise
    finally:
        db.info.pop("defer_command_commit", None)
        db.info.pop("command_result_meta", None)


@durable_command("cancel_settings_change", CancelSettingsChangeResult, resource_arg="change_request_id")
async def cancel_settings_change(
    *,
    user_id: str,
    idempotency_key: str,
    change_request_id: str,
    payload: CancelSettingsChangeRequest,
    db: AsyncSession,
) -> CancelSettingsChangeResult:
    """Hủy yêu cầu đổi cài đặt đang chờ duyệt; cấm hoàn tác cấu hình đã có hiệu lực."""
    del idempotency_key
    now = _utc_now()
    owner = owner_uuid(user_id)
    req_uuid = _parse_uuid(change_request_id)

    change = await db.scalar(
        select(SettingChangeRow).where(
            SettingChangeRow.id == req_uuid,
            SettingChangeRow.user_id == owner,
        )
    )
    if change is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy tài nguyên trong phạm vi bạn được phép truy cập.",
            next_action="reload",
        )

    if payload.expected_request_revision != change.revision:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Dữ liệu đã thay đổi so với phiên bản gửi lên. Tải bản hiện tại và xem lại trước khi gửi yêu cầu mới.",
            current_revisions={"request_revision": change.revision},
            next_action="reload_and_review",
        )

    if change.application_state not in _CANCELLABLE_CHANGE_STATES:
        raise AppError(
            status_code=409,
            code="SETTINGS_CHANGE_NOT_CANCELLABLE",
            message="Yêu cầu đã được xử lý hoặc đã có hiệu lực nên không thể hủy.",
            current_revisions={"request_revision": change.revision},
            next_action="reload",
        )

    linked_proposal_id = change.pending_proposal_id
    change.application_state = "cancelled"
    change.revision += 1
    change.requested_revision = None
    change.requested_availability_revision = None
    change.updated_at = now

    if linked_proposal_id is not None:
        proposal = await db.scalar(
            select(ProposalRow).where(
                ProposalRow.id == linked_proposal_id,
                ProposalRow.user_id == owner,
            )
        )
        if proposal is not None and proposal.status == "pending":
            proposal.status = "rejected"
            proposal.proposal_revision += 1
            proposal.revision += 1
            proposal.updated_at = now

    preferences = await db.scalar(select(PreferenceRow).where(PreferenceRow.user_id == owner))
    if (
        preferences is not None
        and linked_proposal_id is not None
        and preferences.pending_proposal_id == linked_proposal_id
    ):
        preferences.requested_revision = None
        preferences.requested_changes = None
        preferences.pending_proposal_id = None
        preferences.updated_at = now

    await db.flush()
    effective_rev = preferences.effective_revision if preferences else change.effective_revision
    return CancelSettingsChangeResult(
        change_request_id=str(change.id),
        application_state="cancelled",
        effective_revision=effective_rev,
    )


async def collect_buffer_step_samples(
    db: AsyncSession,
    *,
    owner: UUID,
) -> list[dict[str, Any]]:
    """Tổng hợp mẫu Step hoàn thành sạch (actual từ SessionRun đã kết thúc) theo thứ tự cũ -> mới."""
    step_rows = (
        await db.scalars(
            select(StepRow)
            .join(TaskRow, StepRow.task_id == TaskRow.id)
            .where(
                StepRow.user_id == owner,
                StepRow.status == "completed",
                StepRow.estimated_base_seconds > 0,
                TaskRow.user_id == owner,
                TaskRow.status != "cancelled",
            )
            .order_by(StepRow.created_at.asc(), StepRow.id.asc())
        )
    ).all()
    if not step_rows:
        return []

    step_ids = [s.id for s in step_rows]
    session_rows = (
        await db.scalars(
            select(SessionRow).where(
                SessionRow.user_id == owner,
                SessionRow.step_id.in_(step_ids),
            )
        )
    ).all()
    if not session_rows:
        return []

    session_to_step = {sess.id: sess.step_id for sess in session_rows}
    session_ids = list(session_to_step.keys())
    run_rows = (
        await db.scalars(
            select(SessionRunRow)
            .where(
                SessionRunRow.user_id == owner,
                SessionRunRow.session_id.in_(session_ids),
            )
            .order_by(SessionRunRow.created_at.asc())
        )
    ).all()

    run_ids = [r.id for r in run_rows]
    final_checkins = (
        await db.scalars(
            select(CheckIn)
            .where(
                CheckIn.user_id == owner,
                CheckIn.run_id.in_(run_ids),
                CheckIn.kind == "final",
            )
            .order_by(CheckIn.responded_at.desc(), CheckIn.updated_at.desc())
        )
    ).all() if run_ids else []

    final_ci_by_run_id: dict[UUID, CheckIn] = {}
    for ci in final_checkins:
        if ci.run_id not in final_ci_by_run_id:
            final_ci_by_run_id[ci.run_id] = ci

    runs_by_step: dict[UUID, list[SessionRunRow]] = {}
    for run in run_rows:
        step_id = session_to_step.get(run.session_id)
        if step_id is None:
            continue
        if run.ended_at is None or run.run_state in ("running", "paused", "awaiting_checkin"):
            continue
        if run.outcome in ("cancelled", "unknown", "no_response", "skipped"):
            continue
        if run.actual_work_seconds is None or run.actual_work_seconds <= 0:
            continue
        if run.actual_source not in ("timer_proxy", "self_report"):
            continue
        final_ci = final_ci_by_run_id.get(run.id)
        if final_ci is not None:
            if final_ci.response_state != "answered":
                continue
        else:
            if not (run.run_state in ("closed", "ended") and run.outcome == "completed"):
                continue
        runs_by_step.setdefault(step_id, []).append(run)

    ordered_entries: list[tuple[datetime, dict[str, Any]]] = []
    for step in step_rows:
        valid_runs = runs_by_step.get(step.id)
        if not valid_runs:
            continue
        total_actual = sum(int(r.actual_work_seconds or 0) for r in valid_runs)
        if total_actual <= 0:
            continue
        source = (
            "self_report"
            if any(r.actual_source == "self_report" for r in valid_runs)
            else "timer_proxy"
        )
        completion_stamps = [
            _as_utc(r.ended_at or r.updated_at) for r in valid_runs if (r.ended_at or r.updated_at)
        ]
        completed_at = (
            max(st for st in completion_stamps if st is not None)
            if completion_stamps
            else (_as_utc(step.updated_at) or datetime.now(UTC))
        )
        ordered_entries.append(
            (
                completed_at,
                {
                    "step_id": str(step.id),
                    "status": step.status,
                    "estimated_base_seconds": step.estimated_base_seconds,
                    "actual_work_seconds": total_actual,
                    "scope_modified": step.estimate_source == "scope_modified",
                    "actual_source": source,
                },
            )
        )

    ordered_entries.sort(key=lambda item: item[0])
    return [item[1] for item in ordered_entries]


async def _get_in_flight_suggestion_ids(db: AsyncSession, owner: UUID) -> set[UUID]:
    rows = (
        await db.scalars(
            select(SettingChangeRow.requested_changes)
            .outerjoin(ProposalRow, ProposalRow.id == SettingChangeRow.pending_proposal_id)
            .where(
                SettingChangeRow.user_id == owner,
                SettingChangeRow.application_state.in_(("pending_review", "pending_proposal")),
                (SettingChangeRow.pending_proposal_id.is_(None))
                | (ProposalRow.status == "pending"),
            )
        )
    ).all()
    in_flight: set[UUID] = set()
    for req_changes in rows:
        if not isinstance(req_changes, dict):
            continue
        raw_sid = req_changes.get("suggestion_id")
        if not raw_sid:
            continue
        try:
            in_flight.add(UUID(str(raw_sid)))
        except ValueError:
            continue
    return in_flight


async def get_current_suggestion(
    db: AsyncSession,
    *,
    user_id: str,
    kind: SuggestionKind | None = None,
    now: datetime | None = None,
    commit_if_created: bool = False,
) -> AdaptationSuggestionData | None:
    """Đọc gợi ý pending hiện hành hoặc đánh giá A20 từ các mẫu Step hoàn thành sạch."""
    calc_now = _utc_now(now)
    owner = owner_uuid(user_id)

    pending_stmt = select(SuggestionRow).where(
        SuggestionRow.user_id == owner,
        SuggestionRow.status == "pending",
    )
    if kind is not None:
        pending_stmt = pending_stmt.where(SuggestionRow.kind == kind)
    ordered_pending_stmt = pending_stmt.order_by(
        SuggestionRow.created_at.desc(),
        SuggestionRow.id.desc(),
    )
    pending_rows = (await db.scalars(ordered_pending_stmt)).all()
    if pending_rows:
        in_flight_ids = await _get_in_flight_suggestion_ids(db, owner)
        for row in pending_rows:
            if row.id not in in_flight_ids:
                return _suggestion_to_schema(row)
        return None

    if kind not in (None, "buffer_multiplier"):
        return None

    preferences = await db.scalar(
        select(PreferenceRow)
        .where(PreferenceRow.user_id == owner)
        .with_for_update()
        .execution_options(populate_existing=True)
    )
    pref_created = False
    if preferences is None:
        # Đảm bảo luôn có PreferenceRow để SELECT ... FOR UPDATE thực sự khóa được row trên PostgreSQL.
        new_pref = PreferenceRow(
            user_id=owner,
            work_interval_seconds=DEFAULT_WORK_INTERVAL_SECONDS,
            rest_interval_seconds=DEFAULT_REST_INTERVAL_SECONDS,
            micro_task_seconds=DEFAULT_MICRO_TASK_SECONDS,
            reminder_offsets=list(DEFAULT_REMINDER_OFFSETS),
            effective_revision=1,
            buffer_multiplier=DEFAULT_BUFFER_MULTIPLIER,
            reminder_style=DEFAULT_REMINDER_STYLE,
            created_at=calc_now,
            updated_at=calc_now,
        )
        try:
            async with db.begin_nested():
                db.add(new_pref)
                await db.flush()
            pref_created = True
        except IntegrityError:
            existing_pref = await db.scalar(
                select(PreferenceRow.user_id).where(PreferenceRow.user_id == owner)
            )
            if existing_pref is None:
                raise
        preferences = await db.scalar(
            select(PreferenceRow)
            .where(PreferenceRow.user_id == owner)
            .with_for_update()
            .execution_options(populate_existing=True)
        )
    # Kiểm tra lại sau khi khóa hàng PreferenceRow để tránh tạo trùng pending suggestion đồng thời.
    pending_rows = (
        await db.scalars(
            ordered_pending_stmt.execution_options(populate_existing=True)
        )
    ).all()
    if pending_rows:
        in_flight_ids = await _get_in_flight_suggestion_ids(db, owner)
        for row in pending_rows:
            if row.id not in in_flight_ids:
                if pref_created and commit_if_created:
                    await db.commit()
                return _suggestion_to_schema(row)
        if pref_created and commit_if_created:
            await db.commit()
        return None
    if preferences is not None:
        cooldown_until = _as_utc(preferences.suggestion_cooldown_until)
        if cooldown_until is not None and cooldown_until > calc_now:
            if pref_created and commit_if_created:
                await db.commit()
            return None

    last_rejected = await db.scalar(
        select(SuggestionRow)
        .where(
            SuggestionRow.user_id == owner,
            SuggestionRow.kind == "buffer_multiplier",
            SuggestionRow.status == "rejected",
        )
        .order_by(SuggestionRow.updated_at.desc())
        .limit(1)
    )
    last_rejected_at = _as_utc(last_rejected.updated_at) if last_rejected is not None else None
    if last_rejected_at is not None and last_rejected_at > calc_now:
        if pref_created and commit_if_created:
            await db.commit()
        return None

    samples = await collect_buffer_step_samples(db, owner=owner)
    current_buffer = preferences.buffer_multiplier if preferences else DEFAULT_BUFFER_MULTIPLIER
    eval_result = evaluate_buffer_adaptation(
        step_samples=samples,
        current_buffer_multiplier=current_buffer,
        min_sample_count=SUGGESTION_MIN_SAMPLES,
        policy_min=BUFFER_POLICY_MIN,
        policy_max=BUFFER_POLICY_MAX,
        delta_threshold=BUFFER_DELTA_THRESHOLD,
        sliding_window_steps=SUGGESTION_SLIDING_WINDOW,
        step_increment=0.05,
        last_suggestion_at=last_rejected_at,
        current_time=calc_now,
        cooldown_seconds=SUGGESTION_COOLDOWN_SECONDS,
    )
    if eval_result is None:
        if pref_created and commit_if_created:
            await db.commit()
        return None

    # Quy tắc UF7 (A20): chỉ tạo gợi ý khi |k_user - k_history| > 0.2.
    diff = abs(Decimal(str(eval_result["suggested_value"])) - Decimal(str(current_buffer)))
    if diff <= Decimal(str(BUFFER_DELTA_THRESHOLD)):
        if pref_created and commit_if_created:
            await db.commit()
        return None

    created = SuggestionRow(
        user_id=owner,
        kind=eval_result["kind"],
        sample_count=int(eval_result["sample_count"]),
        current_value=eval_result["current_value"],
        suggested_value=eval_result["suggested_value"],
        reason=eval_result["reason"],
        policy_revision=eval_result["policy_revision"],
        sample_refs=list(eval_result["sample_refs"]),
        model_revision=eval_result["model_revision"],
        status="pending",
        supersedes_suggestion_id=None,
        created_at=calc_now,
        updated_at=calc_now,
    )
    async with db.begin_nested():
        db.add(created)
        await db.flush()
    if commit_if_created:
        await db.commit()
    await db.refresh(created)
    return _suggestion_to_schema(created)


def _validate_accepted_suggestion_value(
    *,
    kind: str,
    raw_value: Any,
) -> float | list[int]:
    if kind == "buffer_multiplier":
        if isinstance(raw_value, bool) or not isinstance(raw_value, (int, float)):
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Hệ số đệm phải là số thực nằm trong [1.0, 2.0].",
                next_action="fix_fields",
            )
        numeric = float(raw_value)
        if not math.isfinite(numeric) or numeric < BUFFER_POLICY_MIN or numeric > BUFFER_POLICY_MAX:
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Hệ số đệm phải nằm trong khoảng [1.0, 2.0].",
                next_action="fix_fields",
            )
        return round(numeric, 4)

    if kind == "reminder_offset":
        if isinstance(raw_value, bool):
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Mốc nhắc phải gồm 1–3 số nguyên không âm giảm dần nghiêm ngặt.",
                next_action="fix_fields",
            )
        try:
            res = validate_strict_descending_offsets(raw_value)
            if res is None:
                raise ValueError()
            return res
        except Exception as err:
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Mốc nhắc phải gồm 1–3 số nguyên không âm giảm dần nghiêm ngặt.",
                next_action="fix_fields",
            ) from err

    raise AppError(
        status_code=422,
        code="VALIDATION_ERROR",
        message="Loại gợi ý không được hỗ trợ.",
        next_action="fix_fields",
    )


async def _execute_respond_to_suggestion_phase_b(
    *,
    owner: UUID,
    sugg_uuid: UUID,
    payload: SuggestionResponseRequest,
    db: AsyncSession,
    now: datetime,
    precomputed_empathy: tuple[str, Any] | None,
    pre_revs: Any,
    pre_present: dict[str, bool] | None,
    pre_sched_rev: int | None,
    deferred: bool,
    pre_has_schedule_diff: bool | None = None,
    pre_feasibility: Any = None,
) -> SuggestionResponseResult:
    suggestion = await db.scalar(
        select(SuggestionRow)
        .where(
            SuggestionRow.id == sugg_uuid,
            SuggestionRow.user_id == owner,
        )
        .execution_options(populate_existing=True)
    )
    if suggestion is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy tài nguyên trong phạm vi bạn được phép truy cập.",
            next_action="reload",
        )

    in_flight_ids = await _get_in_flight_suggestion_ids(db, owner)
    if suggestion.status != "pending" or suggestion.id in in_flight_ids:
        raise AppError(
            status_code=409,
            code="SUGGESTION_CHANGED",
            message=(
                "Gợi ý đang có đề xuất điều chỉnh lịch chờ duyệt."
                if suggestion.id in in_flight_ids and suggestion.status == "pending"
                else "Gợi ý đã được xử lý hoặc thay thế."
            ),
            current_revisions={"suggestion_revision": suggestion.revision},
            next_action="reload",
        )

    if payload.expected_suggestion_revision != suggestion.revision:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản nguồn đã đổi. Tải bản hiện tại trước khi sửa.",
            current_revisions={"suggestion_revision": suggestion.revision},
            next_action="reload_and_review",
        )

    preferences = await db.scalar(
        select(PreferenceRow)
        .where(PreferenceRow.user_id == owner)
        .execution_options(populate_existing=True)
    )
    current_pref_rev = preferences.effective_revision if preferences else 0
    if (
        payload.expected_preference_revision is not None
        and payload.expected_preference_revision != current_pref_rev
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản cài đặt đã thay đổi.",
            current_revisions={"preferences": current_pref_rev},
            next_action="reload_and_review",
        )

    kind: SuggestionKind = (
        "reminder_offset" if suggestion.kind == "reminder_offset" else "buffer_multiplier"
    )

    if payload.action == "reject":
        pref_row = await _ensure_preference_row(db, owner, now=now)
        cooldown_secs = (
            ANNOYANCE_COOLDOWN_SECONDS
            if payload.annoyance_feedback is not None
            else SUGGESTION_COOLDOWN_SECONDS
        )
        pref_row.suggestion_cooldown_until = now + timedelta(seconds=cooldown_secs)
        pref_row.updated_at = now
        suggestion.status = "rejected"
        suggestion.revision += 1
        suggestion.updated_at = now
        await db.flush()
        return SuggestionResponseResult(
            suggestion_id=str(suggestion.id),
            suggestion_revision=suggestion.revision,
            kind=kind,
            action="reject",
            status="rejected",
            accepted_value=None,
            application_state="not_applied",
            effective_revision=pref_row.effective_revision,
            requested_revision=None,
            change_request_id=None,
            pending_proposal_id=None,
        )

    raw_target = payload.edited_value if payload.action == "edit" else suggestion.suggested_value
    accepted_value = _validate_accepted_suggestion_value(kind=kind, raw_value=raw_target)
    pref_field = "reminder_offsets" if kind == "reminder_offset" else "buffer_multiplier"
    pref_delta: dict[str, Any] = {pref_field: accepted_value}

    pref_row = await _ensure_preference_row(db, owner, now=now)
    has_future_sessions = await _has_future_confirmed_sessions(db, owner)

    if not has_future_sessions or kind == "reminder_offset":
        suggestion.status = "accepted"
        suggestion.revision += 1
        suggestion.updated_at = now
        setattr(pref_row, pref_field, accepted_value)
        await _bump_pref_revision_and_sync_pending_proposal(
            db,
            owner=owner,
            preferences=pref_row,
            now=now,
            updated_keys=(pref_field,),
        )
        if kind == "buffer_multiplier" and isinstance(accepted_value, (int, float)):
            await reschedule_service.sync_active_steps_buffer_multiplier(
                db,
                owner=owner,
                new_buffer=float(accepted_value),
                now=now,
            )
            other_buf_suggs = (
                await db.scalars(
                    select(SuggestionRow).where(
                        SuggestionRow.user_id == owner,
                        SuggestionRow.kind == "buffer_multiplier",
                        SuggestionRow.status == "pending",
                        SuggestionRow.id != suggestion.id,
                    )
                )
            ).all()
            for other_sugg in other_buf_suggs:
                other_sugg.status = "superseded"
                other_sugg.revision += 1
                other_sugg.updated_at = now

        if kind == "reminder_offset" and isinstance(accepted_value, list):
            future_sessions = list(
                await db.scalars(
                    select(SessionRow)
                    .where(
                        SessionRow.user_id == owner,
                        SessionRow.status == "scheduled",
                        SessionRow.scheduled_start > now,
                    )
                )
            )
            if future_sessions:
                existing_rems = list(
                    await db.scalars(
                        select(Reminder)
                        .where(
                            Reminder.user_id == owner,
                            Reminder.session_id.in_([s.id for s in future_sessions]),
                            Reminder.delivery_state.in_(("scheduled", "snoozed")),
                        )
                    )
                )
                for r in existing_rems:
                    r.delivery_state = "cancelled"
                    r.updated_at = now
                for s in future_sessions:
                    for offset in accepted_value:
                        fire_at = s.scheduled_start - timedelta(seconds=offset)
                        if fire_at < now:
                            continue
                        key = f"session:{s.id}:version:{s.schedule_revision}:reminder:{offset}:pref:{pref_row.effective_revision}"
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

        change = SettingChangeRow(
            user_id=owner,
            application_state="effective_from_next_session",
            requested_revision=None,
            effective_revision=pref_row.effective_revision,
            requested_availability_revision=None,
            effective_availability_revision=None,
            requested_changes={"preferences": pref_delta, "suggestion_id": str(suggestion.id)},
            pending_proposal_id=None,
            created_at=now,
            updated_at=now,
        )
        db.add(change)
        await db.flush()
        return SuggestionResponseResult(
            suggestion_id=str(suggestion.id),
            suggestion_revision=suggestion.revision,
            kind=kind,
            action=payload.action,
            status="accepted",
            accepted_value=accepted_value,
            application_state="effective_from_next_session",
            effective_revision=pref_row.effective_revision,
            requested_revision=None,
            change_request_id=str(change.id),
            pending_proposal_id=None,
        )

    # R08: Khi đã có phiên tương lai, kiểm tra precomputed_empathy và source revisions trước khi tạo proposal.
    if precomputed_empathy is None:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Lịch chính thức đã thay đổi trong lúc xử lý gợi ý. Vui lòng thử lại.",
            current_revisions={"preferences": pref_row.effective_revision},
            retryable=True,
            next_action="reload_and_review",
        )
    db_revs_2, present_2, current_sched_rev_2 = (
        await reschedule_service.compute_settings_change_revisions(
            db,
            owner=owner,
        )
    )
    if not deferred and (
        db_revs_2 != pre_revs
        or present_2 != pre_present
        or current_sched_rev_2 != pre_sched_rev
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Dữ liệu nguồn đã thay đổi trong lúc chuẩn bị đề xuất gợi ý.",
            current_revisions=db_revs_2.model_dump(),
            retryable=True,
            next_action="reload_and_review",
        )

    # Trì hoãn chuyển SuggestionRow.status = "accepted" tới lúc approve_proposal trên UF6 (BE-UF7-02).
    proposal = await reschedule_service.create_settings_change_proposal(
        db,
        owner=owner,
        request_text=f"Cập nhật {kind} từ gợi ý trợ lý",
        override_preferences=dict(pref_delta),
        suggestion_id=str(suggestion.id),
        now=now,
        precomputed_empathy=precomputed_empathy,
        precomputed_has_schedule_diff=pre_has_schedule_diff,
        precomputed_feasibility=pre_feasibility,
    )
    proposal_uuid = UUID(proposal.proposal_id)
    req_rev = pref_row.effective_revision + 1
    pref_row.requested_revision = req_rev
    pref_row.requested_changes = dict(pref_delta)
    pref_row.pending_proposal_id = proposal_uuid
    pref_row.updated_at = now

    change = SettingChangeRow(
        user_id=owner,
        application_state="pending_review",
        requested_revision=req_rev,
        effective_revision=pref_row.effective_revision,
        requested_availability_revision=None,
        effective_availability_revision=None,
        requested_changes={
            "preferences": pref_delta,
            "suggestion_id": str(suggestion.id),
            "suggestion_action": payload.action,
            "suggestion_revision": suggestion.revision,
        },
        pending_proposal_id=proposal_uuid,
        created_at=now,
        updated_at=now,
    )
    db.add(change)
    await db.flush()
    return SuggestionResponseResult(
        suggestion_id=str(suggestion.id),
        suggestion_revision=suggestion.revision,
        kind=kind,
        action=payload.action,
        status="accepted",
        accepted_value=accepted_value,
        application_state="pending_review",
        effective_revision=pref_row.effective_revision,
        requested_revision=req_rev,
        change_request_id=str(change.id),
        pending_proposal_id=proposal.proposal_id,
    )


async def respond_to_suggestion(
    *,
    user_id: str,
    idempotency_key: str,
    suggestion_id: str,
    payload: SuggestionResponseRequest,
    db: AsyncSession,
) -> SuggestionResponseResult:
    """Phản hồi gợi ý trợ lý (accept/edit/reject) và nối UF6 khi ảnh hưởng lịch tương lai (2 pha lock-free AI)."""
    deferred = bool(db.info.get("defer_command_commit"))
    digest = ""
    if not deferred:
        digest = command_service.command_hash(
            "respond_to_suggestion",
            str(suggestion_id),
            payload.model_dump(mode="json", exclude_unset=True),
        )
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return SuggestionResponseResult.model_validate(saved)

    # Phase A (100% Read-only, Lock-free)
    now = _utc_now()
    owner = owner_uuid(user_id)
    try:
        sugg_uuid = _parse_uuid(suggestion_id)
    except AppError:
        if not deferred:
            await db.rollback()
        raise

    suggestion = await db.scalar(
        select(SuggestionRow).where(
            SuggestionRow.id == sugg_uuid,
            SuggestionRow.user_id == owner,
        )
    )
    if suggestion is None:
        if not deferred:
            await db.rollback()
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy tài nguyên trong phạm vi bạn được phép truy cập.",
            next_action="reload",
        )

    in_flight_ids = await _get_in_flight_suggestion_ids(db, owner)
    sugg_rev = suggestion.revision
    sugg_status = suggestion.status
    is_in_flight = suggestion.id in in_flight_ids
    if sugg_status != "pending" or is_in_flight:
        replayed = await _replay_on_phase_a_conflict(
            db,
            deferred=deferred,
            user_id=user_id,
            idempotency_key=idempotency_key,
            digest=digest,
            model_cls=SuggestionResponseResult,
        )
        if replayed is not None:
            return replayed
        raise AppError(
            status_code=409,
            code="SUGGESTION_CHANGED",
            message=(
                "Gợi ý đang có đề xuất điều chỉnh lịch chờ duyệt."
                if is_in_flight and sugg_status == "pending"
                else "Gợi ý đã được xử lý hoặc thay thế."
            ),
            current_revisions={"suggestion_revision": sugg_rev},
            next_action="reload",
        )

    if payload.expected_suggestion_revision != sugg_rev:
        replayed = await _replay_on_phase_a_conflict(
            db,
            deferred=deferred,
            user_id=user_id,
            idempotency_key=idempotency_key,
            digest=digest,
            model_cls=SuggestionResponseResult,
        )
        if replayed is not None:
            return replayed
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản nguồn đã đổi. Tải bản hiện tại trước khi sửa.",
            current_revisions={"suggestion_revision": sugg_rev},
            next_action="reload_and_review",
        )

    preferences = await db.scalar(select(PreferenceRow).where(PreferenceRow.user_id == owner))
    current_pref_rev = preferences.effective_revision if preferences else 0
    if (
        payload.expected_preference_revision is not None
        and payload.expected_preference_revision != current_pref_rev
    ):
        replayed = await _replay_on_phase_a_conflict(
            db,
            deferred=deferred,
            user_id=user_id,
            idempotency_key=idempotency_key,
            digest=digest,
            model_cls=SuggestionResponseResult,
        )
        if replayed is not None:
            return replayed
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản cài đặt đã thay đổi.",
            current_revisions={"preferences": current_pref_rev},
            next_action="reload_and_review",
        )

    kind: SuggestionKind = (
        "reminder_offset" if suggestion.kind == "reminder_offset" else "buffer_multiplier"
    )
    accepted_value: Any = None
    if payload.action != "reject":
        raw_target = payload.edited_value if payload.action == "edit" else suggestion.suggested_value
        try:
            accepted_value = _validate_accepted_suggestion_value(kind=kind, raw_value=raw_target)
        except AppError:
            if not deferred:
                await db.rollback()
            raise

    precomputed_empathy: tuple[str, Any] | None = None
    pre_revs = None
    pre_present: dict[str, bool] | None = None
    pre_sched_rev: int | None = None
    pre_has_schedule_diff: bool | None = None
    pre_feasibility: Any = None
    if (
        payload.action in ("accept", "edit")
        and kind == "buffer_multiplier"
        and await _has_future_confirmed_sessions(db, owner)
    ):
        pre_revs, pre_present, pre_sched_rev, pre_feasibility, pre_has_schedule_diff = (
            await reschedule_service.preview_settings_change_context(
                db,
                owner=owner,
                request_text=f"Cập nhật {kind} từ gợi ý trợ lý",
                override_preferences={"buffer_multiplier": accepted_value},
                now=now,
            )
        )
        if not deferred:
            await db.rollback()
        precomputed_empathy = await reschedule_service.generate_settings_change_empathy(
            pre_feasibility,
            has_schedule_diff=pre_has_schedule_diff,
        )
    elif not deferred:
        await db.rollback()

    if deferred:
        return await _execute_respond_to_suggestion_phase_b(
            owner=owner,
            sugg_uuid=sugg_uuid,
            payload=payload,
            db=db,
            now=now,
            precomputed_empathy=precomputed_empathy,
            pre_revs=pre_revs,
            pre_present=pre_present,
            pre_sched_rev=pre_sched_rev,
            deferred=True,
            pre_has_schedule_diff=pre_has_schedule_diff,
            pre_feasibility=pre_feasibility,
        )

    # Phase B (Short locked atomic write)
    db.info["defer_command_commit"] = True
    try:
        await command_service.lock_owner(db, user_id)
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return SuggestionResponseResult.model_validate(saved)

        result = await _execute_respond_to_suggestion_phase_b(
            owner=owner,
            sugg_uuid=sugg_uuid,
            payload=payload,
            db=db,
            now=now,
            precomputed_empathy=precomputed_empathy,
            pre_revs=pre_revs,
            pre_present=pre_present,
            pre_sched_rev=pre_sched_rev,
            deferred=False,
            pre_has_schedule_diff=pre_has_schedule_diff,
            pre_feasibility=pre_feasibility,
        )
        command_service.record(
            db, user_id, idempotency_key, digest, "respond_to_suggestion", result
        )
        await db.commit()
        return result
    except (IntegrityError, AppError):
        await db.rollback()
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            return SuggestionResponseResult.model_validate(saved)
        raise
    except Exception:
        await db.rollback()
        raise
    finally:
        db.info.pop("defer_command_commit", None)
        db.info.pop("command_result_meta", None)

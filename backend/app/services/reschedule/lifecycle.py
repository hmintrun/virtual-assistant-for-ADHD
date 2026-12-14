"""Vòng đời đề xuất UF6: create, get current/detail, rebuild và reject."""

from __future__ import annotations

import logging
from datetime import datetime
from uuid import UUID, uuid4

from sqlalchemy import select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.execution import SessionRun
from app.models.schedule_proposal import RescheduleProposal
from app.models.settings import SettingChangeRequest
from app.models.user import UserPreference as UserPreferenceRow
from app.schemas.reschedule import (
    CreateProposalRequest,
    ProposalData,
    RebuildProposalRequest,
    RejectProposalData,
    RejectProposalRequest,
)
from app.services import command_service, draft_service
from app.services.reschedule._facade import current_utc_now, get_call_uf6_fn
from app.services.reschedule.approval import apply_linked_settings
from app.services.reschedule.availability import (
    _compute_db_source_revisions,
    _get_current_schedule_revision,
    _uuid_or_404,
    _validation_error,
)
from app.services.reschedule.constants import GenerationTier, SourceRevisions
from app.services.reschedule.continuation import (
    _build_continuation_plan,
    _pack_proposed_changes,
    _unpack_manual_edits,
    _unpack_proposal_meta,
    _unpack_settings_overrides,
    _unpack_suggestion_id,
)
from app.services.reschedule.empathy import _has_schedule_diff
from app.services.reschedule.planner import (
    _build_normal_proposal_plan,
    _validate_create_source_revisions,
)
from app.services.reschedule.settings_bridge import (
    _cancel_linked_setting_requests,
    _supersede_existing_pending_proposal,
)
from app.services.reschedule.staleness import _proposal_row_to_schema

logger = logging.getLogger(__name__)

async def create_proposal(
    db: AsyncSession,
    *,
    user_id: str,
    idempotency_key: str,
    payload: CreateProposalRequest,
    now: datetime | None = None,
) -> ProposalData:
    """Dòng 33 trên API Sheet: POST /api/v1/proposals (Risk 3: tách pha AI không giữ khóa DB)."""
    calc_now = current_utc_now(now)
    owner = draft_service.resolve_user_uuid(user_id)
    deferred = bool(db.info.get("defer_command_commit"))
    digest = ""

    # Phase A (Lock-free replay & read/plan computation)
    if not deferred:
        digest = command_service.command_hash(
            "create_proposal",
            "",
            payload.model_dump(mode="json", exclude_unset=True),
        )
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return ProposalData.model_validate(saved)

    current_sched_rev = await _get_current_schedule_revision(db, owner)
    db_revs, present = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=payload.target_task_id,
        allowed_task_ids=payload.allowed_task_ids,
        fallback_revisions=payload.expected_source_revisions,
    )
    _validate_create_source_revisions(
        payload,
        current_sched_rev=current_sched_rev,
        db_revs=db_revs,
        present=present,
    )

    base_sched_rev = (
        current_sched_rev if present["schedule"] else payload.expected_base_schedule_revision
    )
    trigger_reason = payload.trigger_reason

    if payload.continuation_request is not None:
        if payload.manual_edits is not None:
            raise _validation_error(
                "Không thể dùng đồng thời continuation_request và manual_edits.",
                "manual_edits",
            )
        (
            target_uuid,
            affected_tasks,
            changes,
            gap_exceptions,
            start_window,
            approval_envelope,
            feasibility,
            explanation,
        ) = await _build_continuation_plan(
            db,
            owner,
            cont_req=payload.continuation_request,
            allowed_task_ids=payload.allowed_task_ids,
            calc_now=calc_now,
        )
        effective_allowed = list(
            dict.fromkeys(
                payload.continuation_request.allowed_task_ids
                if payload.continuation_request.allowed_task_ids is not None
                else (payload.allowed_task_ids or [str(target_uuid)])
            )
        )
        packed_changes = _pack_proposed_changes(
            changes,
            calculated_at=calc_now,
            continuation_request=payload.continuation_request,
            gap_exceptions=gap_exceptions,
            start_window=start_window,
            approval_envelope=approval_envelope,
            request_text=payload.request_text,
        )
        gen_tier: GenerationTier = "python_fallback"
        if not deferred:
            await db.rollback()
    else:
        (
            target_uuid,
            affected_tasks,
            changes,
            feasibility,
            explanation,
        ) = await _build_normal_proposal_plan(
            db,
            owner,
            trigger_reason=trigger_reason,
            target_task_id=payload.target_task_id,
            allowed_task_ids=payload.allowed_task_ids,
            request_text=payload.request_text,
            calc_now=calc_now,
            manual_edits=payload.manual_edits,
            allow_ai_rollback=not deferred,
        )
        effective_allowed = list(dict.fromkeys(payload.allowed_task_ids))
        if target_uuid is not None and str(target_uuid) not in effective_allowed:
            effective_allowed.append(str(target_uuid))
        packed_changes = _pack_proposed_changes(
            changes,
            calculated_at=calc_now,
            continuation_request=None,
            gap_exceptions=[],
            start_window=None,
            approval_envelope=None,
            request_text=payload.request_text,
            manual_edits=payload.manual_edits,
        )
        if not deferred:
            # Giải phóng toàn bộ transaction/lock DB trước khi gọi AI empathy
            await db.rollback()
        explanation, gen_tier = await get_call_uf6_fn()(
            trigger_reason,
            feasibility,
            has_schedule_diff=_has_schedule_diff(changes),
        )

    if deferred:
        supersedes_id = await _supersede_existing_pending_proposal(db, owner, calc_now)
        new_proposal = RescheduleProposal(
            id=uuid4(),
            user_id=owner,
            created_at=calc_now,
            updated_at=calc_now,
            trigger_reason=trigger_reason,
            target_task_id=target_uuid,
            allowed_task_ids=effective_allowed,
            affected_task_ids=affected_tasks,
            base_schedule_revision=base_sched_rev,
            source_revisions=db_revs.model_dump(mode="json"),
            proposal_revision=1,
            status="pending",
            supersedes_proposal_id=supersedes_id,
            proposed_changes=packed_changes,
            feasibility=feasibility.model_dump(mode="json", by_alias=True),
            explanation=explanation,
            generation_tier=gen_tier,
            pending_notification_state="pending",
            pending_notification_sent_at=None,
        )
        db.add(new_proposal)
        await db.flush()
        return await _proposal_row_to_schema(db, owner, new_proposal, calc_now)

    # Phase B (Short locked atomic write)
    db.info["defer_command_commit"] = True
    try:
        await command_service.lock_owner(db, user_id)
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return ProposalData.model_validate(saved)

        current_sched_rev_2 = await _get_current_schedule_revision(db, owner)
        db_revs_2, present_2 = await _compute_db_source_revisions(
            db,
            owner,
            target_task_id=payload.target_task_id,
            allowed_task_ids=payload.allowed_task_ids,
            fallback_revisions=payload.expected_source_revisions,
        )
        _validate_create_source_revisions(
            payload,
            current_sched_rev=current_sched_rev_2,
            db_revs=db_revs_2,
            present=present_2,
        )
        if db_revs_2 != db_revs or present_2 != present:
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Dữ liệu nguồn đã thay đổi trong lúc tính toán đề xuất.",
                current_revisions=db_revs_2.model_dump(),
                next_action="reload_and_review",
            )
        base_sched_rev_2 = (
            current_sched_rev_2
            if present_2["schedule"]
            else payload.expected_base_schedule_revision
        )

        # Duy trì tối đa 1 proposal pending / user: supersede bản cũ trước khi insert bản mới
        supersedes_id = await _supersede_existing_pending_proposal(db, owner, calc_now)

        new_proposal = RescheduleProposal(
            id=uuid4(),
            user_id=owner,
            created_at=calc_now,
            updated_at=calc_now,
            trigger_reason=trigger_reason,
            target_task_id=target_uuid,
            allowed_task_ids=effective_allowed,
            affected_task_ids=affected_tasks,
            base_schedule_revision=base_sched_rev_2,
            source_revisions=db_revs_2.model_dump(mode="json"),
            proposal_revision=1,
            status="pending",
            supersedes_proposal_id=supersedes_id,
            proposed_changes=packed_changes,
            feasibility=feasibility.model_dump(mode="json", by_alias=True),
            explanation=explanation,
            generation_tier=gen_tier,
            pending_notification_state="pending",
            pending_notification_sent_at=None,
        )
        db.add(new_proposal)
        await db.flush()

        result = await _proposal_row_to_schema(db, owner, new_proposal, calc_now)
        command_service.record(
            db, user_id, idempotency_key, digest, "create_proposal", result
        )
        await db.commit()
        return result
    except (IntegrityError, AppError):
        await db.rollback()
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            return ProposalData.model_validate(saved)
        raise
    except Exception:
        await db.rollback()
        raise
    finally:
        db.info.pop("defer_command_commit", None)
        db.info.pop("command_result_meta", None)

async def _mark_proposal_notification_sent_atomic(
    db: AsyncSession,
    *,
    proposal_id: UUID,
    owner: UUID,
    sent_at: datetime,
) -> None:
    """Cập nhật pending_notification_state='sent' bằng Core SQL atomic, tránh StaleDataError/SQLite lock."""
    in_command_tx = bool(db.info.get("defer_command_commit"))
    if not in_command_tx and db.in_transaction():
        await db.rollback()
    await db.execute(
        update(RescheduleProposal)
        .where(
            RescheduleProposal.id == proposal_id,
            RescheduleProposal.user_id == owner,
            RescheduleProposal.status == "pending",
            RescheduleProposal.pending_notification_state.in_(("pending", "not_sent")),
        )
        .values(
            pending_notification_state="sent",
            pending_notification_sent_at=sent_at,
            updated_at=sent_at,
            revision=RescheduleProposal.revision + 1,
        )
        .execution_options(synchronize_session=False)
    )
    if not in_command_tx:
        await db.commit()
    else:
        await db.flush()


async def get_current_proposal(
    db: AsyncSession,
    *,
    user_id: str,
    now: datetime | None = None,
) -> ProposalData | None:
    """Dòng 34 trên API Sheet: GET /api/v1/proposals/current."""
    calc_now = current_utc_now(now)
    owner = draft_service.resolve_user_uuid(user_id)
    row = await db.scalar(
        select(RescheduleProposal).where(
            RescheduleProposal.user_id == owner,
            RescheduleProposal.status == "pending",
        )
    )
    if row is None:
        return None
    if row.pending_notification_state in ("pending", "not_sent"):
        proposal_uuid = row.id
        await _mark_proposal_notification_sent_atomic(
            db,
            proposal_id=proposal_uuid,
            owner=owner,
            sent_at=calc_now,
        )
        row = await db.scalar(
            select(RescheduleProposal)
            .where(
                RescheduleProposal.id == proposal_uuid,
                RescheduleProposal.user_id == owner,
            )
            .execution_options(populate_existing=True)
        )
        if row is None:
            return None
    return await _proposal_row_to_schema(db, owner, row, calc_now)


async def get_proposal_detail(
    db: AsyncSession,
    *,
    user_id: str,
    proposal_id: str,
    now: datetime | None = None,
) -> ProposalData:
    """Dòng 35 trên API Sheet: GET /api/v1/proposals/{proposal_id}."""
    calc_now = current_utc_now(now)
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
    if row.status == "pending" and row.pending_notification_state in ("pending", "not_sent"):
        proposal_uuid = row.id
        await _mark_proposal_notification_sent_atomic(
            db,
            proposal_id=proposal_uuid,
            owner=owner,
            sent_at=calc_now,
        )
        row = await db.scalar(
            select(RescheduleProposal)
            .where(
                RescheduleProposal.id == proposal_uuid,
                RescheduleProposal.user_id == owner,
            )
            .execution_options(populate_existing=True)
        )
        if row is None:
            raise AppError(
                status_code=404,
                code="RESOURCE_NOT_FOUND",
                message="Không tìm thấy đề xuất điều chỉnh lịch.",
                next_action="reload",
            )
    return await _proposal_row_to_schema(db, owner, row, calc_now)


async def rebuild_proposal(
    db: AsyncSession,
    *,
    user_id: str,
    proposal_id: str,
    idempotency_key: str,
    payload: RebuildProposalRequest,
    now: datetime | None = None,
) -> ProposalData:
    """Dòng 36 trên API Sheet: POST /api/v1/proposals/{proposal_id}/rebuild (Risk 3: tách pha AI không giữ khóa DB)."""
    calc_now = current_utc_now(now)
    owner = draft_service.resolve_user_uuid(user_id)
    deferred = bool(db.info.get("defer_command_commit"))
    digest = ""

    # Phase A (Lock-free replay & read/plan computation)
    if not deferred:
        digest = command_service.command_hash(
            "rebuild_proposal",
            str(proposal_id),
            payload.model_dump(mode="json", exclude_unset=True),
        )
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return ProposalData.model_validate(saved)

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
            message="Chỉ có thể tính toán lại đề xuất đang ở trạng thái chờ duyệt.",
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

    # Tách toàn bộ dữ liệu thuần Python/Pydantic trước khi gọi rollback (không giữ ORM object qua rollback)
    row_trigger_reason = row.trigger_reason
    row_target_task_id = str(row.target_task_id) if row.target_task_id else None
    row_allowed_task_ids = list(row.allowed_task_ids or [])
    row_base_schedule_revision = row.base_schedule_revision
    row_source_revisions_dict = dict(row.source_revisions or {})
    row_proposed_changes_dict = dict(row.proposed_changes or {})

    old_suggestion_id = _unpack_suggestion_id(row_proposed_changes_dict)
    _, _, cont_req, _, _, _, old_req_text = _unpack_proposal_meta(row_proposed_changes_dict)
    effective_req_text = (
        payload.request_text if payload.request_text is not None else old_req_text
    )

    current_sched_rev = await _get_current_schedule_revision(db, owner)
    old_revs = SourceRevisions.model_validate(row_source_revisions_dict)
    db_revs, present = await _compute_db_source_revisions(
        db,
        owner,
        target_task_id=row_target_task_id,
        allowed_task_ids=row_allowed_task_ids,
        fallback_revisions=old_revs,
    )
    base_sched_rev = (
        current_sched_rev if present["schedule"] else row_base_schedule_revision
    )

    new_target_uuid: UUID | None = None
    if cont_req is not None:
        if payload.manual_edits is not None:
            raise _validation_error(
                "Không thể dùng đồng thời continuation_request và manual_edits.",
                "manual_edits",
            )
        # Cập nhật expected_run_revision theo revision hiện tại của source_run khi rebuild
        s_run = await db.scalar(
            select(SessionRun).where(
                SessionRun.id == _uuid_or_404(cont_req.source_run_id),
                SessionRun.user_id == owner,
            )
        )
        updated_cont_req = (
            cont_req.model_copy(update={"expected_run_revision": s_run.revision})
            if s_run is not None
            else cont_req
        )
        (
            target_uuid,
            affected_tasks,
            changes,
            gap_exceptions,
            start_window,
            approval_envelope,
            feasibility,
            explanation,
        ) = await _build_continuation_plan(
            db,
            owner,
            cont_req=updated_cont_req,
            allowed_task_ids=row_allowed_task_ids,
            calc_now=calc_now,
        )
        packed_changes = _pack_proposed_changes(
            changes,
            calculated_at=calc_now,
            continuation_request=updated_cont_req,
            gap_exceptions=gap_exceptions,
            start_window=start_window,
            approval_envelope=approval_envelope,
            request_text=effective_req_text,
            suggestion_id=old_suggestion_id,
        )
        new_target_uuid = target_uuid
        gen_tier: GenerationTier = "python_fallback"
        if not deferred:
            await db.rollback()
    else:
        override_prefs, override_avail = _unpack_settings_overrides(row_proposed_changes_dict)
        old_manual_edits = _unpack_manual_edits(row_proposed_changes_dict)
        effective_manual_edits = (
            payload.manual_edits if payload.manual_edits is not None else old_manual_edits
        )
        (
            resolved_target_uuid,
            affected_tasks,
            changes,
            feasibility,
            explanation,
        ) = await _build_normal_proposal_plan(
            db,
            owner,
            trigger_reason=row_trigger_reason,
            target_task_id=row_target_task_id,
            allowed_task_ids=row_allowed_task_ids,
            request_text=effective_req_text,
            calc_now=calc_now,
            override_preferences=override_prefs,
            override_availability=override_avail,
            manual_edits=effective_manual_edits,
            allow_ai_rollback=not deferred,
        )
        new_target_uuid = resolved_target_uuid
        packed_changes = _pack_proposed_changes(
            changes,
            calculated_at=calc_now,
            continuation_request=None,
            gap_exceptions=[],
            start_window=None,
            approval_envelope=None,
            request_text=effective_req_text,
            override_preferences=override_prefs,
            override_availability=override_avail,
            suggestion_id=old_suggestion_id,
            manual_edits=effective_manual_edits,
        )
        if not deferred:
            # Giải phóng toàn bộ transaction/lock DB trước khi gọi AI empathy
            await db.rollback()
        explanation, gen_tier = await get_call_uf6_fn()(
            row_trigger_reason,
            feasibility,
            has_schedule_diff=_has_schedule_diff(changes),
        )

    if deferred:
        if new_target_uuid is not None and (cont_req is not None or row.target_task_id is None):
            row.target_task_id = new_target_uuid
        row.affected_task_ids = affected_tasks
        row.base_schedule_revision = base_sched_rev
        row.source_revisions = db_revs.model_dump(mode="json")
        row.proposal_revision += 1
        row.updated_at = calc_now
        row.proposed_changes = packed_changes
        row.feasibility = feasibility.model_dump(mode="json", by_alias=True)
        row.explanation = explanation
        row.generation_tier = gen_tier
        await db.flush()
        return await _proposal_row_to_schema(db, owner, row, calc_now)

    # Phase B (Short locked atomic write)
    db.info["defer_command_commit"] = True
    try:
        await command_service.lock_owner(db, user_id)
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            await db.rollback()
            return ProposalData.model_validate(saved)

        fresh_row = await db.scalar(
            select(RescheduleProposal)
            .where(
                RescheduleProposal.id == prop_uuid,
                RescheduleProposal.user_id == owner,
            )
            .execution_options(populate_existing=True)
        )
        if fresh_row is None:
            raise AppError(
                status_code=404,
                code="RESOURCE_NOT_FOUND",
                message="Không tìm thấy đề xuất điều chỉnh lịch.",
                next_action="reload",
            )
        if fresh_row.status != "pending":
            raise AppError(
                status_code=409,
                code="PROPOSAL_CHANGED",
                message="Chỉ có thể tính toán lại đề xuất đang ở trạng thái chờ duyệt.",
                current_revisions={"proposal_revision": fresh_row.proposal_revision},
                next_action="reload_and_review",
            )
        if fresh_row.proposal_revision != payload.expected_proposal_revision:
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Phiên bản đề xuất đã thay đổi.",
                current_revisions={"proposal_revision": fresh_row.proposal_revision},
                next_action="reload_and_review",
            )

        current_sched_rev_2 = await _get_current_schedule_revision(db, owner)
        db_revs_2, present_2 = await _compute_db_source_revisions(
            db,
            owner,
            target_task_id=str(fresh_row.target_task_id) if fresh_row.target_task_id else None,
            allowed_task_ids=list(fresh_row.allowed_task_ids or []),
            fallback_revisions=old_revs,
        )
        if (
            db_revs_2 != db_revs
            or present_2 != present
            or current_sched_rev_2 != current_sched_rev
        ):
            raise AppError(
                status_code=409,
                code="REVISION_CONFLICT",
                message="Dữ liệu nguồn đã thay đổi trong lúc tính toán lại đề xuất.",
                current_revisions=db_revs_2.model_dump(),
                next_action="reload_and_review",
            )

        if new_target_uuid is not None and (
            cont_req is not None or fresh_row.target_task_id is None
        ):
            fresh_row.target_task_id = new_target_uuid
        fresh_row.affected_task_ids = affected_tasks
        fresh_row.base_schedule_revision = base_sched_rev
        fresh_row.source_revisions = db_revs_2.model_dump(mode="json")
        fresh_row.proposal_revision += 1
        fresh_row.updated_at = calc_now
        fresh_row.proposed_changes = packed_changes
        fresh_row.feasibility = feasibility.model_dump(mode="json", by_alias=True)
        fresh_row.explanation = explanation
        fresh_row.generation_tier = gen_tier
        await db.flush()

        result = await _proposal_row_to_schema(db, owner, fresh_row, calc_now)
        command_service.record(
            db, user_id, idempotency_key, digest, "rebuild_proposal", result
        )
        await db.commit()
        return result
    except (IntegrityError, AppError):
        await db.rollback()
        saved = await command_service.replay(db, user_id, idempotency_key, digest)
        if saved is not None:
            return ProposalData.model_validate(saved)
        raise
    except Exception:
        await db.rollback()
        raise
    finally:
        db.info.pop("defer_command_commit", None)
        db.info.pop("command_result_meta", None)

@command_service.durable_command("reject_proposal", RejectProposalData, resource_arg="proposal_id")
async def reject_proposal(
    db: AsyncSession,
    *,
    user_id: str,
    proposal_id: str,
    idempotency_key: str,
    payload: RejectProposalRequest,
    now: datetime | None = None,
) -> RejectProposalData:
    """Dòng 38 trên API Sheet: POST /api/v1/proposals/{proposal_id}/reject."""
    reject_now = current_utc_now(now)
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

    pref_row = await db.scalar(
        select(UserPreferenceRow).where(UserPreferenceRow.user_id == owner).with_for_update()
    )
    if payload.save_preferences:
        # Chỉ chấp nhận cài đặt chung của đúng đề xuất đang chờ. Không áp dụng
        # giờ rảnh riêng của một việc khi người dùng yêu cầu giữ lịch cũ.
        change = await db.scalar(select(SettingChangeRequest).where(
            SettingChangeRequest.user_id == owner,
            SettingChangeRequest.pending_proposal_id == row.id,
            SettingChangeRequest.application_state.in_(("pending_review", "pending_proposal")),
        ))
        if (
            row.trigger_reason != "settings_change"
            or row.target_task_id is not None
            or change is None
            or not isinstance(change.requested_changes, dict)
            or change.requested_changes.get("availability") is not None
            or pref_row is None
            or pref_row.pending_proposal_id != row.id
            or not pref_row.requested_changes
            or pref_row.requested_revision is None
            or pref_row.requested_revision != change.requested_revision
            or pref_row.effective_revision != change.effective_revision
            or (row.source_revisions or {}).get("settings") != pref_row.effective_revision
        ):
            raise AppError(
                status_code=409, code="PROPOSAL_CHANGED",
                message="Cài đặt chờ lưu đã thay đổi. Hãy tải lại trước khi giữ lịch.",
                next_action="reload_and_review",
            )
        row.status = "rejected"
        row.updated_at = reject_now
        await apply_linked_settings(
            db, owner=owner, row=row, pref_row=pref_row, approve_now=reject_now,
            handled_session_ids=set(),
        )
        return RejectProposalData(
            proposal_id=str(row.id), requested_state="preferences_applied",
        )

    # Phiên bản cũ và lựa chọn hủy vẫn bỏ cả yêu cầu UF7.
    row.status = "rejected"
    row.updated_at = reject_now
    if pref_row is not None and pref_row.pending_proposal_id == row.id:
        pref_row.requested_revision = None
        pref_row.requested_changes = None
        pref_row.pending_proposal_id = None
        pref_row.updated_at = reject_now

    await _cancel_linked_setting_requests(db, owner, row.id, reject_now)

    await db.flush()

    return RejectProposalData(
        proposal_id=str(row.id),
        status="rejected",
        requested_state="unchanged",
    )

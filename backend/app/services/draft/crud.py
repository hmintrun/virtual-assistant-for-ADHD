"""CRUD bản nháp UF1, PATCH mở khóa và confirm-summary."""

from __future__ import annotations

from typing import Any
from uuid import uuid4

from sqlalchemy import delete, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import PlanningContext as PlanningContextModel
from app.models.planning import PlanCandidate as PlanCandidateModel
from app.models.planning import PlanningDraft as PlanningDraftModel
from app.models.task import Task as TaskModel
from app.schemas.common import (
    AvailabilityRef,
    FieldError,
    FieldSource,
)
from app.schemas.draft import (
    ConfirmSummaryRequest,
    ConfirmSummaryResult,
    CreateDraftRequest,
    DraftListData,
    PlanningDraft,
    TaskSummary,
    UpdateDraftRequest,
)
from app.services.command_service import durable_command
from app.services.draft._facade import get_lock_owner
from app.services.draft.calendar_review import validate_selections
from app.services.draft.evaluation import (
    _assert_draft_not_confirmed,
    _build_initial_summary,
    _evaluate_summary_for_user,
)
from app.services.draft.issue_dedup import (
    _canonical_uf1_issue_field_path,
    _summary_change_canonical_root,
)
from app.services.draft.persistence import (
    _CURRENT_AVAILABILITY_REVISIONS,
    _persist_draft_to_db,
    _row_to_schema,
    ensure_dev_seed_in_db,
    resolve_draft_uuid,
    resolve_user_uuid,
)


@durable_command("create_draft", PlanningDraft)
async def create_draft(
    *,
    user_id: str,
    idempotency_key: str,
    payload: CreateDraftRequest,
    db: AsyncSession | None = None,
) -> PlanningDraft:
    """Dòng 2 (POST /api/v1/drafts): Tạo bản nháp mới, chống nhân bản qua Idempotency-Key và client_draft_id."""
    if db is None:
        raise AppError(
            status_code=500,
            code="DATABASE_REQUIRED",
            message="Thao tác yêu cầu kết nối cơ sở dữ liệu.",
            next_action="reload",
        )
    await ensure_dev_seed_in_db(db)

    uid = resolve_user_uuid(user_id)
    stmt = select(PlanningDraftModel).where(
        PlanningDraftModel.user_id == uid,
        PlanningDraftModel.client_draft_id == payload.client_draft_id,
    )
    existing_row = (await db.execute(stmt)).scalar_one_or_none()
    if existing_row is not None:
        return _row_to_schema(existing_row)

    new_draft_id = f"draft_{uuid4().hex}"
    summary = _build_initial_summary(payload.raw_input, payload.summary)
    issues, can_plan = await _evaluate_summary_for_user(summary, user_id, db)
    summary = summary.model_copy(update={"clarification_issues": issues, "can_plan": can_plan})
    stage = "summary_review" if summary.can_plan else "collecting"
    if payload.calendar_selections:
        await validate_selections(db, uid, summary.availability, payload.calendar_selections)
    new_draft = PlanningDraft(
        calendar_selections=payload.calendar_selections,
        draft_id=new_draft_id,
        client_draft_id=payload.client_draft_id,
        stage=stage,
        raw_input=payload.raw_input,
        input_source=payload.input_source,
        summary=summary,
        summary_revision=1,
        summary_confirmed_revision=None,
        candidate_ref=None,
        source_thought_id=payload.source_thought_id,
        confirmed_task_id=None,
        user_step_proposal=None,
        planning_input_revision=1,
    )
    await _persist_draft_to_db(db, user_id, new_draft)
    return new_draft


async def list_drafts(
    *,
    user_id: str,
    limit: int = 20,
    cursor: str | None = None,
    db: AsyncSession | None = None,
) -> DraftListData:
    """Dòng 3 (GET /api/v1/drafts): Liệt kê các bản nháp thuộc về user_id có phân trang."""
    if db is None:
        raise AppError(
            status_code=500,
            code="DATABASE_REQUIRED",
            message="Thao tác yêu cầu kết nối cơ sở dữ liệu.",
            next_action="reload",
        )
    await ensure_dev_seed_in_db(db)
    uid = resolve_user_uuid(user_id)
    rows = (
        (
            await db.execute(
                select(PlanningDraftModel)
                .where(PlanningDraftModel.user_id == uid)
                .order_by(PlanningDraftModel.created_at.asc(), PlanningDraftModel.id.asc())
            )
        )
        .scalars()
        .all()
    )
    user_drafts = [_row_to_schema(row) for row in rows]
    start_index = 0
    if cursor is not None:
        for idx, draft in enumerate(user_drafts):
            if draft.draft_id == cursor:
                start_index = idx + 1
                break
        else:
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Tham số lọc không hợp lệ.",
                next_action="fix_request",
            )

    sliced = user_drafts[start_index : start_index + limit]
    next_cursor = (
        sliced[-1].draft_id if (start_index + limit) < len(user_drafts) and sliced else None
    )
    return DraftListData(items=sliced, next_cursor=next_cursor)


async def get_draft_by_id(
    *,
    user_id: str,
    draft_id: str,
    db: AsyncSession | None = None,
) -> PlanningDraft:
    """Tìm bản nháp trong phạm vi của user_id qua cơ sở dữ liệu. Không tồn tại hoặc khác chủ sở hữu đều trả 404."""
    if db is None:
        raise AppError(
            status_code=500,
            code="DATABASE_REQUIRED",
            message="Thao tác yêu cầu kết nối cơ sở dữ liệu.",
            next_action="reload",
        )
    await ensure_dev_seed_in_db(db)
    did = resolve_draft_uuid(draft_id)
    uid = resolve_user_uuid(user_id)
    row = (
        await db.execute(
            select(PlanningDraftModel)
            .where(
                PlanningDraftModel.id == did,
                PlanningDraftModel.user_id == uid,
            )
            .execution_options(populate_existing=True)
        )
    ).scalar_one_or_none()
    if row is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy tài nguyên trong phạm vi bạn được phép truy cập.",
            next_action="reload",
        )
    return _row_to_schema(row, fallback_draft_id=draft_id)

async def delete_draft(
    *,
    user_id: str,
    draft_id: str,
    db: AsyncSession | None = None,
) -> dict[str, Any]:
    """Xóa vĩnh viễn bản nháp UF1 chưa chốt thành Task chính thức."""
    if db is None:
        raise AppError(
            status_code=500,
            code="DATABASE_REQUIRED",
            message="Thao tác yêu cầu kết nối cơ sở dữ liệu.",
            next_action="reload",
        )
    await ensure_dev_seed_in_db(db)
    did = resolve_draft_uuid(draft_id)
    uid = resolve_user_uuid(user_id)
    deferred = bool(db.info.get("defer_command_commit"))
    if not deferred and db.in_transaction():
        await db.rollback()
    await get_lock_owner()(db, user_id)

    row = (
        await db.execute(
            select(PlanningDraftModel)
            .where(
                PlanningDraftModel.id == did,
                PlanningDraftModel.user_id == uid,
            )
            .execution_options(populate_existing=True)
        )
    ).scalar_one_or_none()
    if row is None:
        if not deferred:
            await db.rollback()
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy bản nháp.",
            next_action="reload",
        )

    draft_schema = _row_to_schema(row, fallback_draft_id=draft_id)
    has_task = (
        await db.scalar(
            select(TaskModel.id)
            .where(TaskModel.user_id == uid, TaskModel.source_draft_id == row.id)
            .limit(1)
        )
    ) is not None
    if (
        row.stage == "confirmed"
        or draft_schema.confirmed_task_id is not None
        or has_task
    ):
        if not deferred:
            await db.rollback()
        raise AppError(
            status_code=409,
            code="INVALID_STATE_TRANSITION",
            message="Bản nháp đã chốt thành công việc chính thức, không thể xóa.",
            next_action="reload_and_review",
        )

    try:
        await db.execute(
            delete(PlanningContextModel).where(
                PlanningContextModel.user_id == uid,
                PlanningContextModel.source_draft_id == row.id,
            )
        )
        await db.execute(
            delete(PlanCandidateModel).where(
                PlanCandidateModel.user_id == uid,
                PlanCandidateModel.draft_id == row.id,
            )
        )
        await db.delete(row)
        if not deferred:
            await db.commit()
        else:
            await db.flush()
    except IntegrityError as exc:
        await db.rollback()
        raise AppError(
            status_code=409,
            code="INVALID_STATE_TRANSITION",
            message="Bản nháp đang được xử lý hoặc đã chốt thành công việc chính thức, không thể xóa.",
            next_action="reload_and_review",
        ) from exc
    return {"draft_id": draft_schema.draft_id, "deleted": True}


@durable_command("patch_draft", PlanningDraft)
async def patch_draft(
    *,
    user_id: str,
    draft_id: str,
    idempotency_key: str,
    payload: UpdateDraftRequest,
    db: AsyncSession | None = None,
) -> PlanningDraft:
    """Dòng 6 (PATCH /api/v1/drafts/{draft_id}): Sửa đúng trường gửi lên, kiểm revision và cập nhật trạng thái."""
    draft = await get_draft_by_id(user_id=user_id, draft_id=draft_id, db=db)
    _assert_draft_not_confirmed(draft)

    # Kiểm tra xung đột revision (409 REVISION_CONFLICT)
    summary_rev_mismatch = (
        payload.expected_summary_revision is not None
        and payload.expected_summary_revision != draft.summary_revision
    )
    input_rev_mismatch = payload.expected_planning_input_revision != draft.planning_input_revision
    if summary_rev_mismatch or input_rev_mismatch:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message=(
                "Dữ liệu đã thay đổi so với phiên bản gửi lên. "
                "Tải bản hiện tại và xem lại trước khi gửi yêu cầu mới."
            ),
            current_revisions={
                "summary_revision": draft.summary_revision,
                "planning_input_revision": draft.planning_input_revision,
            },
            next_action="reload_and_review",
        )

    changes_fields = payload.changes.model_fields_set
    new_raw_input = draft.raw_input
    raw_input_changed = False
    if "raw_input" in changes_fields and payload.changes.raw_input != draft.raw_input:
        new_raw_input = payload.changes.raw_input
        raw_input_changed = True

    new_user_step_proposal = draft.user_step_proposal
    proposal_changed = False
    if (
        "user_step_proposal" in changes_fields
        and payload.changes.user_step_proposal != draft.user_step_proposal
    ):
        new_user_step_proposal = payload.changes.user_step_proposal
        proposal_changed = True

    new_summary = draft.summary
    summary_changed = False
    if "summary" in changes_fields and payload.changes.summary is not None:
        summary_patch = {
            k: getattr(payload.changes.summary, k) for k in payload.changes.summary.model_fields_set
        }
        if "availability" in summary_patch:
            # User sửa/xóa giờ riêng không có nghĩa đồng ý quay về giờ chung cũ.
            summary_patch["availability_ref"] = None
        updated_fields: list[str] = []
        for field_name, new_val in summary_patch.items():
            if field_name == "extra_requirements" and new_val is None:
                new_val = []
            current_val = getattr(draft.summary, field_name, None)
            if current_val != new_val:
                updated_fields.append(field_name)
                summary_changed = True

        # User có thể chọn giữ giá trị cũ khi trả lời câu hỏi review của AI.
        review_issue_roots = {
            _canonical_uf1_issue_field_path(issue, code=issue.code).split(".")[0]
            for issue in draft.summary.clarification_issues
            if issue.code.startswith("AI_")
            and (
                issue.code.endswith("_REVIEW_REQUIRED")
                or issue.code
                in {
                    "AI_SCOPE_CHOICE_REQUIRED",
                    "AI_TITLE_CONFIRMATION_REQUIRED",
                    "AI_DEADLINE_CONFIRMATION_NEEDED",
                }
            )
        }
        sent_canonical_roots = {
            _summary_change_canonical_root(field_name)
            for field_name in payload.changes.summary.model_fields_set
        }
        all_sent_fields_under_review = bool(sent_canonical_roots) and (
            sent_canonical_roots <= review_issue_roots
        )
        reviewed_canonical_roots: set[str] = set()
        reviewed_summary_fields: set[str] = set()
        for issue in draft.summary.clarification_issues:
            if not issue.code.startswith("AI_"):
                continue
            canonical_root = _canonical_uf1_issue_field_path(issue, code=issue.code).split(".")[0]
            matched_patch_key: str | None = None
            if canonical_root in summary_patch:
                matched_patch_key = canonical_root
            elif canonical_root == "availability" and "availability_ref" in summary_patch:
                matched_patch_key = "availability_ref"
            if matched_patch_key is None:
                continue
            patched_val = summary_patch[matched_patch_key]
            if matched_patch_key == "extra_requirements" and patched_val is None:
                patched_val = []
            if (
                len(payload.changes.summary.model_fields_set) == 1
                or all_sent_fields_under_review
                or patched_val != getattr(draft.summary, matched_patch_key, None)
            ):
                reviewed_canonical_roots.add(canonical_root)
                reviewed_summary_fields.add(matched_patch_key)
        if reviewed_canonical_roots:
            summary_changed = True
            updated_fields.extend(
                reviewed_summary_fields - set(updated_fields)
            )

        if summary_changed:
            next_summary_rev = draft.summary_revision + 1
            new_field_sources = dict(draft.summary.field_sources)
            for field_name in updated_fields:
                new_field_sources[field_name] = FieldSource(
                    source="user_confirmed",
                    source_ref=f"summary_revision:{next_summary_rev}",
                )
            merged_summary = TaskSummary.model_validate(
                {
                    **draft.summary.model_dump(),
                    **{
                        k: ([] if k == "extra_requirements" and v is None else v)
                        for k, v in summary_patch.items()
                    },
                    "field_sources": new_field_sources,
                }
            )
            issues, can_plan = await _evaluate_summary_for_user(merged_summary, user_id, db)
            # Recompute structural errors, but keep unreviewed field-specific AI issues.
            # Generic AI_CLARIFICATION/AI_CONFLICT prompts clear once the user completes all 4 UF1 fields.
            retained_field_ai_issues = [
                issue
                for issue in draft.summary.clarification_issues
                if issue.code.startswith("AI_")
                and _canonical_uf1_issue_field_path(issue, code=issue.code).split(".")[0]
                not in reviewed_canonical_roots
                and not (
                    (
                        issue.code == "AI_CLARIFICATION"
                        and issue.field_path.startswith("clarification_questions[")
                    )
                    or (issue.code == "AI_CONFLICT" and issue.field_path == "summary")
                )
            ]
            has_unreviewed_field_blocker = any(
                issue.blocking for issue in retained_field_ai_issues
            )
            issues.extend(retained_field_ai_issues)
            if not (can_plan and not has_unreviewed_field_blocker):
                issues.extend(
                    issue
                    for issue in draft.summary.clarification_issues
                    if (
                        issue.code == "AI_CLARIFICATION"
                        and issue.field_path.startswith("clarification_questions[")
                    )
                    or (issue.code == "AI_CONFLICT" and issue.field_path == "summary")
                )
            can_plan = can_plan and not any(issue.blocking for issue in issues)
            new_summary = merged_summary.model_copy(
                update={
                    "clarification_issues": issues,
                    "can_plan": can_plan,
                }
            )

    selections = draft.calendar_selections
    if "calendar_selections" in changes_fields:
        selections = payload.changes.calendar_selections
        if selections:
            assert db is not None
            await validate_selections(db, resolve_user_uuid(user_id), new_summary.availability, selections)
        summary_changed = summary_changed or selections != draft.calendar_selections

    # Quy tắc tăng revision đúng một lần cho mỗi lần ghi thực sự thay đổi đầu vào
    any_input_changed = raw_input_changed or summary_changed or proposal_changed
    new_planning_input_revision = (
        draft.planning_input_revision + 1 if any_input_changed else draft.planning_input_revision
    )

    if summary_changed:
        new_summary_revision = draft.summary_revision + 1
    elif raw_input_changed:
        new_summary_revision = draft.summary_revision + 1
    else:
        new_summary_revision = draft.summary_revision

    # Sửa raw_input hoặc summary làm mất xác nhận UF1; chỉ sửa user_step_proposal giữ nguyên xác nhận UF1
    if raw_input_changed or summary_changed:
        new_summary_confirmed_revision = None
        new_stage = "summary_review" if new_summary.can_plan else "collecting"
    else:
        new_summary_confirmed_revision = draft.summary_confirmed_revision
        new_stage = draft.stage

    next_context = dict(draft.ai_context)
    if payload.changes.summary is not None:
        edited = payload.changes.summary.model_fields_set
        if "time_constraint" in edited:
            next_context.pop("time_constraint", None)
            next_context.pop("time_constraint_proposal", None)
        if "availability" in edited or "availability_ref" in edited:
            next_context.pop("availability_windows", None)
            next_context.pop("availability_proposal", None)
        if isinstance(next_context.get("field_proposals"), dict):
            fp = dict(next_context["field_proposals"])
            for f_name in ("title", "description", "goal", "scope"):
                if f_name in edited:
                    fp.pop(f_name, None)
            if fp:
                next_context["field_proposals"] = fp
            else:
                next_context.pop("field_proposals", None)
    updated_draft = draft.model_copy(
        update={
            "calendar_selections": selections,
            "raw_input": new_raw_input,
            "ai_context": next_context,
            "summary": new_summary,
            "user_step_proposal": new_user_step_proposal,
            "summary_revision": new_summary_revision,
            "summary_confirmed_revision": new_summary_confirmed_revision,
            "planning_input_revision": new_planning_input_revision,
            "stage": new_stage,
        }
    )
    await _persist_draft_to_db(db, user_id, updated_draft, expected=draft)
    return updated_draft


@durable_command("confirm_draft_summary", ConfirmSummaryResult)
async def confirm_draft_summary(
    *,
    user_id: str,
    draft_id: str,
    idempotency_key: str,
    payload: ConfirmSummaryRequest,
    db: AsyncSession | None = None,
) -> ConfirmSummaryResult:
    """Dòng 7 (POST /api/v1/drafts/{draft_id}/confirm-summary): Xác nhận bảng tóm tắt UF1 (A02.2, T04)."""
    draft = await get_draft_by_id(user_id=user_id, draft_id=draft_id, db=db)
    _assert_draft_not_confirmed(draft)

    # 1. Kiểm tra phiên bản bảng tóm tắt người dùng đang xem (409 REVISION_CONFLICT)
    if payload.expected_summary_revision != draft.summary_revision:
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message="Phiên bản nguồn đã đổi. Tải bản hiện tại trước khi sửa.",
            current_revisions={"summary_revision": draft.summary_revision},
            next_action="reload_and_review",
        )

    # 2. Kiểm tra điều kiện đủ 4 thông tin bắt buộc của UF1 (A02.2)
    issues, can_plan = await _evaluate_summary_for_user(draft.summary, user_id, db)
    issues.extend(
        issue for issue in draft.summary.clarification_issues if issue.code.startswith("AI_")
    )
    if any(issue.code == "SOURCE_CHANGED" for issue in issues):
        raise AppError(
            status_code=409,
            code="SOURCE_CHANGED",
            message="Bộ giờ rảnh đã thay đổi. Hãy chọn lại trước khi xác nhận.",
            next_action="rebuild_and_review",
        )
    if not can_plan or any(issue.blocking for issue in issues):
        raise AppError(
            status_code=422,
            code="VALIDATION_ERROR",
            message="Bảng tóm tắt chưa đủ 4 thông tin bắt buộc để chuyển sang lập kế hoạch UF2.",
            field_errors=[
                FieldError(
                    field_path=issue.field_path,
                    code=issue.code,
                    message=issue.message,
                )
                for issue in issues
                if issue.blocking
            ],
            next_action="fix_fields",
        )

    # 3. Kiểm tra nguồn giờ rảnh (availability_ref) có bị lệch revision hiện tại không (409 SOURCE_CHANGED)
    avail_ref = draft.summary.availability_ref
    if db is None and avail_ref is not None:
        # Nháp legacy có thể giữ dict; chuẩn hóa trước khi đọc ID/revision.
        avail_ref = AvailabilityRef.model_validate(avail_ref)
        current_avail_rev = _CURRENT_AVAILABILITY_REVISIONS.get(
            (
                user_id,
                avail_ref.availability_id
                if hasattr(avail_ref, "availability_id")
                else avail_ref["availability_id"],
            )
        )
        ref_rev = avail_ref.revision if hasattr(avail_ref, "revision") else avail_ref["revision"]
        if current_avail_rev is not None and ref_rev != current_avail_rev:
            raise AppError(
                status_code=409,
                code="SOURCE_CHANGED",
                message="Bảng tóm tắt đã được sửa. Hãy tải bản mới trước khi xác nhận.",
                current_revisions={"availability": current_avail_rev},
                next_action="rebuild_and_review",
            )

    # 4. Đóng dấu xác nhận UF1 (T04: Chỉ cập nhật summary_confirmed_revision và stage, TUYỆT ĐỐI chưa tạo Task)
    confirmed_summary = draft.summary
    if draft.summary.availability is not None:
        confirmed_summary = draft.summary.model_copy(
            update={
                "field_sources": {
                    **draft.summary.field_sources,
                    "availability": FieldSource(
                        source="user_confirmed",
                        source_ref=f"summary_revision:{draft.summary_revision}",
                    ),
                }
            }
        )
    confirmed_draft = draft.model_copy(
        update={
            "summary": confirmed_summary,
            "stage": "summary_confirmed",
            "summary_confirmed_revision": draft.summary_revision,
        }
    )
    await _persist_draft_to_db(db, user_id, confirmed_draft, expected=draft)

    result = ConfirmSummaryResult(
        draft_id=confirmed_draft.draft_id,
        stage=confirmed_draft.stage,
        summary_confirmed_revision=confirmed_draft.summary_revision,
        summary_revision=confirmed_draft.summary_revision,
        planning_input_revision=confirmed_draft.planning_input_revision,
    )
    return result

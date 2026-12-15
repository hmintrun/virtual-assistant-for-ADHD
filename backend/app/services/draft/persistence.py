"""Khởi tạo DB seed, đọc/lưu PlanningDraft và tiện ích UUID cho UF1."""

from __future__ import annotations

from datetime import datetime
from typing import Any, Literal, cast
from uuid import NAMESPACE_DNS, UUID, uuid5

from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.core.security import dev_seed_enabled
from app.models.base import Base
from app.models.planning import PlanCandidate as PlanCandidateModel
from app.models.planning import PlanningDraft as PlanningDraftModel
from app.models.settings import Availability as AvailabilityModel
from app.models.user import User as UserModel
from app.models.user import UserPreference as UserPreferenceModel
from app.schemas.availability import (
    Availability,
)
from app.schemas.common import (
    AvailabilityRef,
    CandidateRef,
    ClarificationIssue,
    FieldSource,
    TimeConstraint,
)
from app.schemas.draft import (
    PlanningDraft,
    TaskSummary,
)
from app.services.ai_service import (
    UF1_FALLBACK_NOTICE,
    UF1_FALLBACK_QUESTIONS,
)
from app.services.command_service import command_hash
from app.services.draft._facade import get_lock_owner


def _build_seed_draft(draft_id: str, client_draft_id: str) -> PlanningDraft:
    """Tạo dữ liệu mẫu chuẩn theo Dòng 4 trên API Sheet (dùng tạm trước khi ghép DB ở Bước 5.1)."""
    return PlanningDraft(
        draft_id=draft_id,
        client_draft_id=client_draft_id,
        stage="summary_review",
        raw_input="Tìm tài liệu và viết bản nháp, chỉ làm vào giờ rảnh đã xác nhận.",
        input_source="text",
        summary=TaskSummary(
            title="Viết báo cáo môn học",
            description="Tìm tài liệu và viết bản nháp báo cáo môn học.",
            goal="Có bản nháp báo cáo để nhóm review.",
            scope="Tìm tài liệu và viết bản nháp; không làm slide.",
            extra_requirements=["Giữ trích dẫn nguồn tài liệu."],
            time_constraint=TimeConstraint(
                kind="window",
                start_at=datetime.fromisoformat("2026-10-30T07:00:00+07:00"),
                finish_by_at=datetime.fromisoformat("2026-11-13T07:00:00+07:00"),
                deadline_at=None,
                input_timezone="Asia/Ho_Chi_Minh",
            ),
            availability_ref=AvailabilityRef(
                availability_id="availability_1",
                revision=2,
            ),
            importance=None,
            clarification_issues=[],
            can_plan=True,
            field_sources={
                "title": FieldSource(source="user_confirmed", source_ref="summary_revision:5"),
                "scope": FieldSource(source="user_confirmed", source_ref="summary_revision:5"),
                "time_constraint": FieldSource(
                    source="user_confirmed", source_ref="summary_revision:5"
                ),
                "availability_ref": FieldSource(
                    source="user_confirmed", source_ref="availability_revision:2"
                ),
                "description": FieldSource(
                    source="user_confirmed", source_ref="summary_revision:5"
                ),
                "goal": FieldSource(source="user_confirmed", source_ref="summary_revision:5"),
                "extra_requirements": FieldSource(
                    source="user_confirmed", source_ref="summary_revision:5"
                ),
            },
        ),
        summary_revision=5,
        summary_confirmed_revision=None,
        candidate_ref=None,
        source_thought_id=None,
        confirmed_task_id=None,
        user_step_proposal=None,
        planning_input_revision=5,
    )


# Phiên bản nguồn giờ rảnh hiện tại theo từng chủ sở hữu (user_id, availability_id) -> revision
_CURRENT_AVAILABILITY_REVISIONS: dict[tuple[str, str], int] = {
    ("user_a", "availability_1"): 2,
    ("user_b", "availability_b_1"): 1,
}

_INITIALIZED_ENGINES: set[int] = set()


def resolve_user_uuid(user_id: str) -> UUID:
    """Ánh xạ nhất quán mã user_id chuỗi (ví dụ 'user_a') sang UUID khóa chính của bảng users."""
    try:
        return UUID(user_id)
    except ValueError:
        return uuid5(NAMESPACE_DNS, f"proplan.user:{user_id}")


def resolve_draft_uuid(draft_id: str) -> UUID:
    """Ánh xạ nhất quán mã draft_id chuỗi (ví dụ 'draft_025') sang UUID khóa chính của bảng planning_drafts."""
    try:
        return UUID(draft_id)
    except ValueError:
        return uuid5(NAMESPACE_DNS, f"proplan.draft:{draft_id}")


def _serialize_summary_payload(draft: PlanningDraft) -> dict[str, Any]:
    """Đóng gói TaskSummary kèm metadata API vào cột JSON summary của bảng planning_drafts."""
    summary_dict = draft.summary.model_dump(mode="json")
    summary_dict["_api_meta"] = {
        "ai_context": draft.ai_context,
        "calendar_selections": [item.model_dump(mode="json") for item in draft.calendar_selections],
        "draft_id": draft.draft_id,
        "candidate_ref": (
            draft.candidate_ref.model_dump(mode="json") if draft.candidate_ref is not None else None
        ),
        "confirmed_task_id": draft.confirmed_task_id,
    }
    return summary_dict


def _fallback_notice() -> ClarificationIssue:
    return ClarificationIssue(
        code="AI_FALLBACK_NOTICE",
        field_path="summary",
        message="AI đang tạm gián đoạn. Bạn vẫn có thể kiểm tra và xác nhận trên biểu mẫu.",
        question=UF1_FALLBACK_NOTICE,
        blocking=False,
    )


def _restore_summary(raw_summary: dict[str, Any]) -> TaskSummary:
    summary = TaskSummary.model_validate(raw_summary)
    issues: list[ClarificationIssue] = []
    restored = False
    for issue in summary.clarification_issues:
        if issue.code == "AI_CLARIFICATION" and issue.field_path.startswith(
            "clarification_questions["
        ):
            if issue.question in UF1_FALLBACK_QUESTIONS.values():
                # Các câu hỏi này đã có bản tương ứng do validator UF1 tạo.
                restored = True
                continue
            if issue.question == UF1_FALLBACK_NOTICE:
                issue = _fallback_notice()
                restored = True
        if issue not in issues:
            issues.append(issue)
    if restored:
        return summary.model_copy(
            update={"clarification_issues": issues, "can_plan": not any(i.blocking for i in issues)}
        )
    return summary


def _row_to_schema(row: PlanningDraftModel, fallback_draft_id: str | None = None) -> PlanningDraft:
    """Chuyển dòng SQLAlchemy PlanningDraftModel thành DTO PlanningDraft chuẩn hợp đồng."""
    raw_summary = dict(row.summary or {})
    api_meta = raw_summary.pop("_api_meta", {})
    if not isinstance(api_meta, dict):
        api_meta = {}
    draft_id_str = str(api_meta.get("draft_id") or fallback_draft_id or row.id)
    cand_ref_raw = api_meta.get("candidate_ref")
    cand_ref = CandidateRef.model_validate(cand_ref_raw) if isinstance(cand_ref_raw, dict) else None
    confirmed_task_id = api_meta.get("confirmed_task_id")
    source_thought_id = (
        str(row.source_thought_id) if row.source_thought_id else api_meta.get("source_thought_id")
    )
    return PlanningDraft(
        ai_context=api_meta.get("ai_context") or {},
        calendar_selections=api_meta.get("calendar_selections") or [],
        draft_id=draft_id_str,
        client_draft_id=row.client_draft_id,
        stage=row.stage,
        raw_input=row.raw_input,
        input_source=cast(Literal["text", "voice", "thought"], row.input_source),
        summary=_restore_summary(raw_summary),
        summary_revision=row.summary_revision,
        summary_confirmed_revision=row.summary_confirmed_revision,
        candidate_ref=cand_ref,
        source_thought_id=source_thought_id,
        confirmed_task_id=confirmed_task_id,
        user_step_proposal=row.user_step_proposal,
        planning_input_revision=row.planning_input_revision,
    )


async def ensure_dev_seed_in_db(db: AsyncSession) -> None:
    """Bước 5.1 (F07, T23): Khởi tạo bảng và seed idempotent cho User A, User B cùng các Draft mẫu."""
    if not dev_seed_enabled():
        return
    if db.info.get("dev_seed_ready"):
        return
    bind = db.get_bind()
    engine_key = id(bind)
    if engine_key not in _INITIALIZED_ENGINES:
        conn = await db.connection()
        await conn.run_sync(Base.metadata.create_all)
        _INITIALIZED_ENGINES.add(engine_key)

    seed_users = (
        ("user_a", "user_a@proplan.local", "User A (Dev)"),
        ("user_b", "user_b@proplan.local", "User B (Dev)"),
    )
    changed = False
    for raw_uid, email, display_name in seed_users:
        uid = resolve_user_uuid(raw_uid)
        existing_user = await db.get(UserModel, uid)
        if existing_user is None:
            db.add(
                UserModel(
                    id=uid,
                    email=email,
                    display_name=display_name,
                    is_active=True,
                )
            )
            changed = True

        existing_pref = await db.scalar(
            select(UserPreferenceModel).where(UserPreferenceModel.user_id == uid)
        )
        if existing_pref is None:
            db.add(
                UserPreferenceModel(
                    user_id=uid,
                    work_interval_seconds=1500,
                    rest_interval_seconds=300,
                    effective_revision=1,
                    buffer_multiplier=1.2,
                    reminder_style="gentle",
                    micro_task_seconds=120,
                    reminder_offsets=[900, 600, 300],
                )
            )
            changed = True

    if changed:
        await db.flush()

    seed_drafts = (
        ("user_a", "draft_1", "draft_may_1"),
        ("user_a", "draft_025", "draft_may_025"),
        ("user_b", "draft_b_1", "draft_may_b_1"),
    )
    for raw_uid, raw_did, client_did in seed_drafts:
        did = resolve_draft_uuid(raw_did)
        existing_draft = await db.get(PlanningDraftModel, did)
        if existing_draft is None:
            seed_dto = _build_seed_draft(raw_did, client_did)
            db.add(
                PlanningDraftModel(
                    id=did,
                    user_id=resolve_user_uuid(raw_uid),
                    client_draft_id=seed_dto.client_draft_id,
                    stage=seed_dto.stage,
                    raw_input=seed_dto.raw_input,
                    input_source=seed_dto.input_source,
                    summary=_serialize_summary_payload(seed_dto),
                    summary_revision=seed_dto.summary_revision,
                    summary_confirmed_revision=seed_dto.summary_confirmed_revision,
                    planning_input_revision=seed_dto.planning_input_revision,
                    user_step_proposal=seed_dto.user_step_proposal,
                )
            )
            changed = True

    if changed:
        await db.commit()
    db.info["dev_seed_ready"] = True


async def _validate_source_thought(
    db: AsyncSession, user_id: str, draft_id: str, source_thought_id: str | None
) -> UUID | None:
    if source_thought_id is None:
        return None
    try:
        thought_id = UUID(source_thought_id)
    except (ValueError, TypeError):
        thought_id = None
    if thought_id is None:
        raise AppError(
            status_code=404,
            code="RESOURCE_NOT_FOUND",
            message="Không tìm thấy suy nghĩ nguồn.",
            next_action="reload",
        )
    owner = resolve_user_uuid(user_id)
    from app.services import thought_service

    thought = await thought_service.ensure_thought_eligible_for_draft_conversion(
        db, owner, thought_id, current_draft_id=resolve_draft_uuid(draft_id)
    )
    return thought.id


def decomposition_fingerprint(draft: PlanningDraft) -> str:
    semantic_fields = draft.summary.model_dump(
        mode="json",
        include={"title", "description", "scope", "goal", "extra_requirements"},
    )
    semantic_fields["extra_requirements"] = [
        " ".join(item.split()) for item in draft.summary.extra_requirements
    ]
    semantic_fields["user_step_proposal"] = draft.user_step_proposal
    return command_hash("decompose_candidate", draft.draft_id, semantic_fields)


async def _preserve_legacy_candidate_fingerprint(
    db: AsyncSession, owner: UUID, draft_id: UUID, source: PlanningDraft
) -> None:
    ref = source.candidate_ref
    if ref is None:
        return
    candidate = await db.scalar(
        select(PlanCandidateModel).where(
            PlanCandidateModel.id == UUID(ref.candidate_id),
            PlanCandidateModel.user_id == owner,
            PlanCandidateModel.draft_id == draft_id,
            PlanCandidateModel.schema_version == 2,
            PlanCandidateModel.source_summary_revision == source.summary_revision,
            PlanCandidateModel.user_step_proposal == source.user_step_proposal,
        )
    )
    if candidate is not None and "_decomposition_fingerprint" not in candidate.feasibility:
        candidate.feasibility = {
            **candidate.feasibility,
            "_decomposition_fingerprint": decomposition_fingerprint(source),
        }


async def _persist_draft_to_db(
    db: AsyncSession | None,
    user_id: str,
    draft: PlanningDraft,
    *,
    expected: PlanningDraft | None = None,
) -> None:
    """Ghi DB trước khi cập nhật cache; kiểm phiên bản ngay trong câu UPDATE."""
    if db is not None:
        await ensure_dev_seed_in_db(db)
        did = resolve_draft_uuid(draft.draft_id)
        uid = resolve_user_uuid(user_id)
        previous_candidate_source = (
            expected
            if expected is not None
            and expected.candidate_ref is not None
            and (
                expected.summary_revision != draft.summary_revision
                or expected.user_step_proposal != draft.user_step_proposal
            )
            else None
        )
        if draft.source_thought_id is not None or previous_candidate_source is not None:
            await get_lock_owner()(db, user_id)
        source_thought_id = await _validate_source_thought(
            db, user_id, draft.draft_id, draft.source_thought_id
        )
        if source_thought_id is not None:
            draft.source_thought_id = str(source_thought_id)
        if draft.calendar_selections:
            # Phân tích lại hoặc sửa tay có thể thay đổi một phần các khung.
            from app.services.draft.calendar_review import retained_selections

            draft.calendar_selections = retained_selections(
                draft.summary.availability, draft.calendar_selections
            )
        values = {
            "stage": draft.stage,
            "raw_input": draft.raw_input,
            "input_source": draft.input_source,
            "summary": _serialize_summary_payload(draft),
            "summary_revision": draft.summary_revision,
            "summary_confirmed_revision": draft.summary_confirmed_revision,
            "planning_input_revision": draft.planning_input_revision,
            "user_step_proposal": draft.user_step_proposal,
            "source_thought_id": source_thought_id,
        }
        if expected is not None:
            where_clauses = [
                PlanningDraftModel.id == did,
                PlanningDraftModel.user_id == uid,
                PlanningDraftModel.summary_revision == expected.summary_revision,
                PlanningDraftModel.planning_input_revision == expected.planning_input_revision,
                PlanningDraftModel.summary_confirmed_revision.is_(None)
                if expected.summary_confirmed_revision is None
                else PlanningDraftModel.summary_confirmed_revision
                == expected.summary_confirmed_revision,
                PlanningDraftModel.stage == expected.stage,
            ]
            if draft.stage != "confirmed":
                where_clauses.append(PlanningDraftModel.stage != "confirmed")
            written_id = await db.scalar(
                update(PlanningDraftModel)
                .where(*where_clauses)
                .values(**values, revision=PlanningDraftModel.revision + 1)
                .returning(PlanningDraftModel.id)
                .execution_options(synchronize_session=False)
            )
            if written_id is None:
                await db.rollback()
                latest_row = await db.scalar(
                    select(PlanningDraftModel)
                    .where(
                        PlanningDraftModel.id == did,
                        PlanningDraftModel.user_id == uid,
                    )
                    .execution_options(populate_existing=True)
                )
                latest_stage = latest_row.stage if latest_row is not None else None
                latest_sum_rev = (
                    latest_row.summary_revision if latest_row is not None else draft.summary_revision
                )
                latest_plan_rev = (
                    latest_row.planning_input_revision
                    if latest_row is not None
                    else draft.planning_input_revision
                )
                latest_confirmed_task_id = (
                    _row_to_schema(latest_row, fallback_draft_id=draft.draft_id).confirmed_task_id
                    if latest_row is not None
                    else None
                )
                await db.rollback()
                if latest_stage == "confirmed" or latest_confirmed_task_id is not None:
                    raise AppError(
                        status_code=409,
                        code="INVALID_STATE_TRANSITION",
                        message="Bản nháp đã chốt thành công việc chính thức, không thể chỉnh sửa hoặc phân tích lại.",
                        current_revisions={
                            "summary_revision": latest_sum_rev,
                            "planning_input_revision": latest_plan_rev,
                        },
                        next_action="review_task",
                    )
                raise AppError(
                    status_code=409,
                    code="REVISION_CONFLICT",
                    message="Bản nháp đã thay đổi. Hãy tải lại trước khi thực hiện tiếp.",
                    next_action="reload_and_review",
                )
            if previous_candidate_source is not None:
                await _preserve_legacy_candidate_fingerprint(db, uid, did, previous_candidate_source)
        else:
            row = await db.get(PlanningDraftModel, did)
            if row is None:
                db.add(
                    PlanningDraftModel(
                        id=did, user_id=uid, client_draft_id=draft.client_draft_id, **values
                    )
                )
            else:
                if row.user_id != uid:
                    raise AppError(
                        status_code=404,
                        code="RESOURCE_NOT_FOUND",
                        message="Không tìm thấy bản nháp.",
                        next_action="reload",
                    )
                for name, value in values.items():
                    setattr(row, name, value)
        if not db.info.get("defer_command_commit"):
            await db.commit()
        else:
            await db.flush()


async def get_user_availability(user_id: str, db: AsyncSession) -> Availability | None:
    """Đọc nguồn giờ rảnh thật dùng chung cho GET /availability và phép kiểm UF1."""
    await ensure_dev_seed_in_db(db)
    row = await db.scalar(
        select(AvailabilityModel)
        .where(AvailabilityModel.user_id == resolve_user_uuid(user_id))
        .execution_options(populate_existing=True)
    )
    if row is None:
        return None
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

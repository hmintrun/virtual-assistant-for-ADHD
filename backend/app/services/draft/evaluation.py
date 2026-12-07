"""Đánh giá đủ 4 thông tin bắt buộc UF1 và tạo summary khởi đầu."""

from __future__ import annotations

from datetime import UTC

from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.schemas.common import (
    ClarificationIssue,
    FieldSource,
)
from app.schemas.draft import (
    PlanningDraft,
    SummaryInput,
    TaskSummary,
)
from app.services.draft._facade import datetime_cls
from app.services.draft.availability_merge import _summary_availability
from app.services.scheduler_engine import validate_planning_prerequisites


async def _evaluate_summary_for_user(
    summary: TaskSummary,
    user_id: str,
    db: AsyncSession | None,
) -> tuple[list[ClarificationIssue], bool]:
    if db is None:
        return _evaluate_summary_issues(summary)
    availability = await _summary_availability(summary, user_id, db)
    can_plan, issues = validate_planning_prerequisites(
        summary.model_copy(update={"clarification_issues": []}),
        availability,
        reference_now=datetime_cls().now(UTC),
    )
    if (
        availability is not None
        and summary.availability_ref is not None
        and summary.availability_ref.revision != availability.revision
    ):
        issues.append(
            ClarificationIssue(
                code="SOURCE_CHANGED",
                field_path="availability_ref.revision",
                message="Bộ giờ rảnh đã thay đổi so với bản đang chọn.",
                question="Bạn kiểm tra và chọn lại phiên bản giờ rảnh hiện tại nhé?",
                blocking=True,
            )
        )
    return issues, can_plan and not any(issue.blocking for issue in issues)


def _evaluate_summary_issues(summary: TaskSummary) -> tuple[list[ClarificationIssue], bool]:
    """Kiểm tra 4 thông tin bắt buộc của UF1 (Nội dung, Phạm vi, Khung giờ rảnh, Thời hạn) để lập danh sách câu hỏi."""
    if summary.availability is not None:
        can_plan, issues = validate_planning_prerequisites(
            summary.model_copy(update={"clarification_issues": []}),
            None,
            reference_now=datetime_cls().now(UTC),
        )
        return issues, can_plan
    issues: list[ClarificationIssue] = []
    if not summary.description and not summary.title:
        issues.append(
            ClarificationIssue(
                code="DESCRIPTION_REQUIRED",
                field_path="description",
                message="Chưa có nội dung công việc cần thực hiện.",
                question="Bạn muốn thực hiện công việc cụ thể nào?",
                blocking=True,
            )
        )
    if not summary.scope:
        issues.append(
            ClarificationIssue(
                code="SCOPE_REQUIRED",
                field_path="scope",
                message="Chưa rõ đầu ra cần đạt.",
                question="Kết quả cụ thể bạn muốn có là gì?",
                blocking=True,
            )
        )
    if summary.time_constraint is None:
        issues.append(
            ClarificationIssue(
                code="TIME_CONSTRAINT_REQUIRED",
                field_path="time_constraint",
                message="Chưa có mốc bắt đầu và hoàn tất.",
                question="Bạn muốn bắt đầu khi nào và cần xong trước lúc nào?",
                blocking=True,
            )
        )
    if summary.availability_ref is None:
        issues.append(
            ClarificationIssue(
                code="AVAILABILITY_REQUIRED",
                field_path="availability_ref",
                message="Chưa có bộ giờ rảnh do người dùng xác nhận.",
                question="Bạn có thể làm công việc vào những khoảng nào?",
                blocking=True,
            )
        )
    can_plan = not any(issue.blocking for issue in issues)
    return issues, can_plan


def _build_initial_summary(raw_input: str | None, summary_in: SummaryInput | None) -> TaskSummary:
    """Khởi tạo TaskSummary từ dữ liệu người dùng nhập khi gọi POST /drafts."""
    field_sources: dict[str, FieldSource] = {}
    if summary_in is not None:
        for field_name in (
            "title",
            "description",
            "goal",
            "scope",
            "time_constraint",
            "availability",
            "availability_ref",
            "importance",
        ):
            if getattr(summary_in, field_name) is not None:
                field_sources[field_name] = FieldSource(
                    source="user_input", source_ref="draft_create"
                )
        if summary_in.extra_requirements:
            field_sources["extra_requirements"] = FieldSource(
                source="user_input", source_ref="draft_create"
            )
        base_summary = TaskSummary(
            title=summary_in.title,
            description=summary_in.description or raw_input,
            goal=summary_in.goal,
            scope=summary_in.scope,
            extra_requirements=list(summary_in.extra_requirements),
            time_constraint=summary_in.time_constraint,
            availability=summary_in.availability,
            availability_ref=summary_in.availability_ref
            if summary_in.availability is None
            else None,
            importance=summary_in.importance,
            clarification_issues=[],
            can_plan=False,
            field_sources=field_sources,
        )
    else:
        if raw_input is not None:
            field_sources["description"] = FieldSource(source="user_input", source_ref="raw_input")
        base_summary = TaskSummary(
            title=None,
            description=raw_input,
            goal=None,
            scope=None,
            extra_requirements=[],
            time_constraint=None,
            availability_ref=None,
            importance=None,
            clarification_issues=[],
            can_plan=False,
            field_sources=field_sources,
        )

    issues, can_plan = _evaluate_summary_issues(base_summary)
    return base_summary.model_copy(
        update={
            "clarification_issues": issues,
            "can_plan": can_plan,
        }
    )

def _assert_draft_not_confirmed(draft: PlanningDraft) -> None:
    if draft.stage == "confirmed" or draft.confirmed_task_id is not None:
        raise AppError(
            status_code=409,
            code="INVALID_STATE_TRANSITION",
            message="Bản nháp đã chốt thành công việc chính thức, không thể chỉnh sửa hoặc phân tích lại.",
            current_revisions={
                "summary_revision": draft.summary_revision,
                "planning_input_revision": draft.planning_input_revision,
            },
            next_action="review_task",
        )

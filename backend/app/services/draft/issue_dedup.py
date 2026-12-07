"""Chuẩn hóa field_path và nhận diện vấn đề làm rõ/chặn của UF1."""

from __future__ import annotations

from app.schemas.common import (
    ClarificationIssue,
)

_UF1_FORCE_BLOCKING_AI_CODES: frozenset[str] = frozenset(
    {
        "AI_MISSING_TITLE",
        "AI_TITLE_REQUIRED",
        "AI_TITLE_CONFIRMATION_REQUIRED",
        "AI_AVAILABILITY_INCOMPLETE",
        "AI_DEADLINE_CONFIRMATION_NEEDED",
        "AI_SCOPE_CHOICE_REQUIRED",
    }
)

def _is_availability_clarification_issue(
    issue: ClarificationIssue,
    *,
    code: str | None = None,
) -> bool:
    """Nhận diện issue làm rõ thuộc phạm vi giờ rảnh (không chạm vào issue hạn chót)."""
    normalized_code = code or (issue.code if issue.code.startswith("AI_") else f"AI_{issue.code}")
    fp_low = (issue.field_path or "").strip().lower()
    is_avail_field_path = fp_low in {
        "availability",
        "availability_ref",
        "structured_free_windows",
        "free_time_slots",
    } or fp_low.startswith(
        (
            "availability.",
            "availability[",
            "structured_free_windows.",
            "structured_free_windows[",
            "free_time_slots.",
            "free_time_slots[",
        )
    )
    is_avail_ambiguous_time = (
        normalized_code == "AI_AMBIGUOUS_TIME"
        and fp_low != "time_constraint"
        and not fp_low.startswith("time_constraint.")
        and (
            is_avail_field_path
            or any(
                kw in f"{issue.message} {issue.question}".lower()
                for kw in ("giờ rảnh", "thời gian rảnh", "khung giờ", "rảnh")
            )
        )
    )
    return is_avail_field_path or is_avail_ambiguous_time or normalized_code in {
        "AI_AVAILABILITY_INCOMPLETE",
        "AI_MISSING_AVAILABILITY",
        "AI_MISSING_FREE_TIME",
        "AI_AMBIGUOUS_FREE_TIME",
        "AI_AMBIGUOUS_AVAILABILITY",
        "AI_EMPTY_AVAILABILITY",
        "AI_MISSING_TIME_WINDOW",
        "AI_AMBIGUOUS_TIME_WINDOW",
        "AI_INCOMPLETE_TIME_WINDOW",
    }


def _canonical_uf1_issue_field_path(
    issue: ClarificationIssue,
    *,
    code: str | None = None,
) -> str:
    """Chuẩn hóa field_path của ClarificationIssue UF1 về tên trường schema chuẩn."""
    raw_fp = (issue.field_path or "").strip()
    fp_low = raw_fp.lower()
    if fp_low.startswith("summary."):
        raw_fp = raw_fp[len("summary.") :].strip()
        fp_low = raw_fp.lower()
    if fp_low == "availability_ref.revision":
        return "availability_ref.revision"
    if (
        fp_low in {"time_constraint", "deadline", "deadline_at", "finish_by_at", "start_at"}
        or fp_low.startswith("time_constraint.")
    ):
        return "time_constraint"
    stripped_issue = (
        issue.model_copy(update={"field_path": raw_fp}) if raw_fp != issue.field_path else issue
    )
    if _is_availability_clarification_issue(stripped_issue, code=code):
        return "availability"
    if fp_low == "content":
        return "description"
    if fp_low in {"title", "description", "goal", "scope"}:
        return fp_low
    return raw_fp


def _summary_change_canonical_root(field_name: str) -> str:
    return "availability" if field_name == "availability_ref" else field_name

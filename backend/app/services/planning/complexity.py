"""Phân loại độ phức tạp công việc (UF2) và hiệu chỉnh chống thổi phồng cho việc đơn giản."""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Literal

from app.schemas.task import StepPromptItem, TaskDecompositionResult

TaskComplexity = Literal["easy", "medium", "hard"]


@dataclass(frozen=True, slots=True)
class TaskComplexityProfile:
    """Khung tham chiếu bước và thời lượng gốc kỳ vọng theo mức độ phức tạp công việc."""

    tier: TaskComplexity
    min_steps: int
    max_steps: int
    target_total_minutes_min: int
    target_total_minutes_max: int
    inflation_ceiling_minutes: int | None
    reason: str


_HARD_KEYWORD_RE = re.compile(
    r"(khóa\s*luận|khoá\s*luận|luận\s*văn|đồ\s*án|hệ\s*thống|ứng\s*dụng|"
    r"full[\s-]*stack|capstone|thesis|nghiên\s*cứu\s*khoa\s*học|"
    r"từ\s*đầu\s*đến\s*cuối|kiến\s*trúc\s*(?:phần\s*mềm|hệ\s*thống))",
    re.IGNORECASE,
)
_HARD_PAGES_RE = re.compile(r"\b(\d+)\s*trang\b", re.IGNORECASE)
_HARD_CHAPTERS_RE = re.compile(r"\b(\d+)\s*chương\b", re.IGNORECASE)
_HARD_SLIDES_RE = re.compile(r"\b(\d+)\s*slides?\b", re.IGNORECASE)
_HARD_PROBLEMS_RE = re.compile(r"\b(\d+)\s*(?:bài\s*tập|bài|câu)\b", re.IGNORECASE)
_HOURS_RE = re.compile(r"\b(\d+(?:[.,]\d+)?)\s*(?:tiếng|giờ|h)\b", re.IGNORECASE)
_MINUTES_RE = re.compile(r"\b(\d+)\s*(?:phút|p)\b", re.IGNORECASE)

_MEDIUM_LEGACY_OR_STUDY_RE = re.compile(
    r"(báo\s*cáo|ôn\s*thi|bài\s*tập\s*tuần|thuật\s*toán|nghiên\s*cứu|"
    r"dọn\s*dẹp\s*phòng|dọn\s*dẹp\s+và\s+sắp\s*xếp|thuyết\s*trình|bảo\s*vệ\s*slide)",
    re.IGNORECASE,
)

_EASY_ATOMIC_RE = re.compile(
    r"(?:^|\b)(?:gửi|viết|trả\s*lời|reply)\s*(?:email|mail|thư)|"
    r"điền\s*(?:form|biểu\s*mẫu|đơn)|"
    r"đăng\s*ký\s*(?:môn|học\s*phần|thi|tài\s*khoản|lịch)|"
    r"(?:thanh\s*toán|đóng\s*học\s*phí|chuyển\s*khoản|nộp\s*lệ\s*phí)|"
    r"(?:đặt\s*lịch|book\s*lịch|đặt\s*vé|gia\s*hạn)|"
    r"(?:cập\s*nhật|chỉnh\s*sửa|sửa\s*nhanh)\s*cv|"
    r"nộp\s*(?:đơn|hồ\s*sơ\s*ngắn)|"
    r"(?:đọc|tóm\s*tắt|xem)\s*(?:1|một)\s*(?:bài|video|tài\s*liệu\s*ngắn)|"
    r"(?:sửa|fix)\s*(?:1|một)\s*(?:lỗi|bug)|"
    r"(?:nhắn\s*tin|gọi\s*điện)\s*xác\s*nhận|"
    r"mua\s*(?:đồ|vật\s*dụng|vé)",
    re.IGNORECASE,
)
_EASY_SMALL_SCALE_RE = re.compile(
    r"(\b1\s*trang\b|\b(?:1|2)\s*(?:câu|bài)\b|\b(?:đơn\s*giản|nhanh\s*gọn|việc\s*nhỏ)\b)",
    re.IGNORECASE,
)


def _max_numeric_match(pattern: re.Pattern[str], text: str) -> int:
    values: list[int] = []
    for raw in pattern.findall(text):
        try:
            values.append(int(raw))
        except ValueError:
            continue
    return max(values) if values else 0


def _explicit_duration_minutes(text: str) -> list[int]:
    vals: list[int] = []
    for raw in _HOURS_RE.findall(text):
        try:
            vals.append(round(float(raw.replace(",", ".")) * 60))
        except ValueError:
            continue
    for raw in _MINUTES_RE.findall(text):
        try:
            vals.append(int(raw))
        except ValueError:
            continue
    return [v for v in vals if v > 0]


def classify_task_complexity(
    *,
    task_title: str,
    scope: str | None = None,
    total_project_days: int | None = None,
) -> TaskComplexityProfile:
    """
    Phân loại độ phức tạp từ `task_title` và `scope` (KHÔNG đọc `goal` hay `T_free`).

    Bảo toàn tương thích ngược: các tiêu đề ngắn/mơ hồ không có tín hiệu atomic đều mặc định `medium`.
    """
    combined = " ".join(part.strip() for part in (task_title, scope or "") if part and part.strip())
    explicit_mins = _explicit_duration_minutes(combined)
    max_explicit_min = max(explicit_mins) if explicit_mins else 0

    max_pages = _max_numeric_match(_HARD_PAGES_RE, combined)
    max_chapters = _max_numeric_match(_HARD_CHAPTERS_RE, combined)
    max_slides = _max_numeric_match(_HARD_SLIDES_RE, combined)
    max_problems = _max_numeric_match(_HARD_PROBLEMS_RE, combined)

    is_hard = (
        bool(_HARD_KEYWORD_RE.search(combined))
        or max_pages >= 10
        or max_chapters >= 3
        or max_slides >= 15
        or max_problems >= 10
        or max_explicit_min >= 180
    )
    if is_hard:
        if (total_project_days or 0) > 14:
            return TaskComplexityProfile(
                tier="hard",
                min_steps=6,
                max_steps=18,
                target_total_minutes_min=240,
                target_total_minutes_max=1440,
                inflation_ceiling_minutes=None,
                reason="Phạm vi lớn/dài hạn (>14 ngày hoặc khối lượng lớn).",
            )
        return TaskComplexityProfile(
            tier="hard",
            min_steps=4,
            max_steps=7,
            target_total_minutes_min=150,
            target_total_minutes_max=480,
            inflation_ceiling_minutes=None,
            reason="Phạm vi nhiều phần việc/chuyên sâu.",
        )

    has_medium_blocker = (
        bool(_MEDIUM_LEGACY_OR_STUDY_RE.search(combined))
        or max_pages >= 2
        or max_chapters >= 1
        or max_slides >= 5
        or max_problems >= 3
        or max_explicit_min > 45
    )
    has_easy_cue = bool(_EASY_ATOMIC_RE.search(combined)) or bool(
        _EASY_SMALL_SCALE_RE.search(combined)
    ) or (0 < max_explicit_min <= 45)

    if has_easy_cue and not has_medium_blocker:
        return TaskComplexityProfile(
            tier="easy",
            min_steps=1,
            max_steps=2,
            target_total_minutes_min=15,
            target_total_minutes_max=45,
            inflation_ceiling_minutes=45,
            reason="Tác vụ đơn giản/hành động gọn trong <= 45 phút.",
        )

    return TaskComplexityProfile(
        tier="medium",
        min_steps=2,
        max_steps=5,
        target_total_minutes_min=45,
        target_total_minutes_max=150,
        inflation_ceiling_minutes=None,
        reason="Phạm vi trung bình hoặc mặc định an toàn theo tác vụ chuẩn.",
    )


def _clamp_str(text: str, *, fallback: str, min_len: int, max_len: int) -> str:
    cleaned = text.strip()
    if len(cleaned) < min_len:
        cleaned = fallback.strip()
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].strip()
    if len(cleaned) < min_len:
        cleaned = fallback.strip()[:max_len].strip()
    return cleaned


def _anchor_expected_output_to_goal(
    base_output: str,
    *,
    task_title: str,
    goal: str | None,
) -> str:
    base = _clamp_str(
        base_output,
        fallback=f"Hoàn thành xong {task_title}.",
        min_len=3,
        max_len=500,
    )
    cleaned_goal = (goal or "").strip()
    if not cleaned_goal:
        return base
    if cleaned_goal.lower() in base.lower():
        return base
    combined = f"{base[:280].rstrip('.')} — đạt mục tiêu: {cleaned_goal[:180]}"
    return _clamp_str(combined, fallback=base, min_len=3, max_len=500)


def calibrate_decomposition_for_complexity(
    result: TaskDecompositionResult,
    *,
    profile: TaskComplexityProfile,
    goal: str | None = None,
    user_step_proposal: str | None = None,
) -> TaskDecompositionResult:
    """
    Hiệu chỉnh sau LLM chỉ dành cho tác vụ `easy` bị thổi phồng thời lượng hoặc số bước.

    Tuyệt đối KHÔNG cắt giảm khối lượng thật của tác vụ `medium`/`hard` và KHÔNG đọc `T_free`.
    """
    if user_step_proposal and user_step_proposal.strip():
        return result
    if result.requires_clarification or not result.steps:
        return result
    if profile.tier != "easy" or profile.inflation_ceiling_minutes is None:
        return result

    total_minutes = sum(step.estimated_minutes for step in result.steps)
    exceeds_budget = total_minutes > profile.inflation_ceiling_minutes
    exceeds_step_count = len(result.steps) > 4
    if not (exceeds_budget or exceeds_step_count):
        return result

    orig_steps = result.steps
    ceiling = profile.inflation_ceiling_minutes

    if len(orig_steps) == 1:
        sole = orig_steps[0]
        calibrated_min = max(15, min(ceiling, sole.estimated_minutes))
        sole_out = _anchor_expected_output_to_goal(
            sole.expected_output or f"Hoàn tất {result.task_title}.",
            task_title=result.task_title,
            goal=goal,
        )
        calibrated_steps = [
            StepPromptItem(
                order_index=1,
                title=_clamp_str(
                    sole.title,
                    fallback=result.task_title,
                    min_len=1,
                    max_len=255,
                ),
                expected_output=sole_out,
                estimated_minutes=calibrated_min,
                micro_task_prompt=_clamp_str(
                    sole.micro_task_prompt,
                    fallback=f"Mở công cụ và bắt đầu ngay: {result.task_title[:160]}",
                    min_len=3,
                    max_len=300,
                ),
                cognitive_load="light",
            )
        ]
    else:
        first = orig_steps[0]
        last = orig_steps[-1]
        target_total = (
            max(20, min(ceiling, round(total_minutes * 0.6)))
            if total_minutes <= 75
            else 35
        )
        first_weight = max(1, first.estimated_minutes)
        rest_weight = max(1, sum(step.estimated_minutes for step in orig_steps[1:]))
        d1 = round(target_total * first_weight / (first_weight + rest_weight))
        d1 = max(5, min(target_total - 5, d1))
        d2 = target_total - d1
        if d2 < 5:
            d2 = 5
            d1 = max(5, target_total - d2)

        step1_out = _clamp_str(
            first.expected_output or f"Chuẩn bị đủ thông tin mở đầu cho {result.task_title}.",
            fallback="Chuẩn bị xong thông tin mở đầu.",
            min_len=3,
            max_len=500,
        )
        step2_out = _anchor_expected_output_to_goal(
            last.expected_output or f"Hoàn tất và kiểm tra xong {result.task_title}.",
            task_title=result.task_title,
            goal=goal,
        )
        step2_load = (
            "medium"
            if last.cognitive_load == "heavy"
            else (last.cognitive_load or "medium")
        )
        calibrated_steps = [
            StepPromptItem(
                order_index=1,
                title=_clamp_str(
                    first.title,
                    fallback=f"Mở công cụ và chuẩn bị: {result.task_title}",
                    min_len=1,
                    max_len=255,
                ),
                expected_output=step1_out,
                estimated_minutes=d1,
                micro_task_prompt=_clamp_str(
                    first.micro_task_prompt,
                    fallback=f"Mở màn hình và chuẩn bị bước đầu cho '{result.task_title[:120]}'.",
                    min_len=3,
                    max_len=300,
                ),
                cognitive_load="light",
            ),
            StepPromptItem(
                order_index=2,
                title=_clamp_str(
                    last.title,
                    fallback=f"Thực hiện và hoàn tất: {result.task_title}",
                    min_len=1,
                    max_len=255,
                ),
                expected_output=step2_out,
                estimated_minutes=d2,
                micro_task_prompt=_clamp_str(
                    last.micro_task_prompt,
                    fallback=f"Thực hiện phần chính và kiểm tra kết quả '{result.task_title[:120]}'.",
                    min_len=3,
                    max_len=300,
                ),
                cognitive_load=step2_load,
            ),
        ]

    note = " Đã hiệu chỉnh gọn thành tối đa 2 bước (15–45 phút) phù hợp việc đơn giản."
    updated_reasoning = f"{result.reasoning.strip()}{note}"
    return TaskDecompositionResult.model_validate(
        {
            "task_title": result.task_title,
            "unexpanded_scope": None,
            "requires_clarification": False,
            "clarification_question": None,
            "steps": [step.model_dump() for step in calibrated_steps],
            "reasoning": updated_reasoning,
            "generation_tier": result.generation_tier,
        }
    )

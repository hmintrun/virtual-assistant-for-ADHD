"""Phân loại độ phức tạp công việc (UF2) và hiệu chỉnh chống thổi phồng cho việc đơn giản."""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Literal

from app.schemas.task import StepPromptItem, TaskDecompositionResult
from app.services.ai.sanitization import sanitize_uf2_estimation_rationale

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

_VN_DURATION_NUMBERS: dict[str, int] = {
    "một": 1,
    "hai": 2,
    "ba": 3,
    "bốn": 4,
    "tư": 4,
    "năm": 5,
    "sáu": 6,
    "bảy": 7,
    "bẩy": 7,
    "tám": 8,
    "chín": 9,
    "mười": 10,
    "mười một": 11,
    "mười hai": 12,
}
_VN_NUM_TOKEN_PATTERN = (
    r"\d+|mười\s+(?:một|hai)|một|hai|ba|bốn|tư|năm|sáu|bảy|bẩy|tám|chín|mười"
)
_AVAIL_PREFIX_TAIL_RE = re.compile(
    rf"\b(?:rảnh|trống)(?:\s+(?:(?:sáng|trưa|chiều|tối|đêm)(?:\s+(?:nay|mai))?|hôm\s+nay|ngày\s+mai|mai))?"
    rf"(?:\s+(?:được|thêm|từ|khoảng|tầm|cỡ))*"
    rf"(?:\s+(?:\d+(?:[.,]\d+)?|{_VN_NUM_TOKEN_PATTERN})\s*(?:(?:giờ|h)\s*(?:rưỡi|\d+\s*(?:phút|p)?)|tiếng(?:\s+rưỡi|\s+\d+\s*(?:phút|p)?)?|phút|p)?\s*(?:đến|tới|-|–)\s*(?:(?:khoảng|tầm|cỡ)\s*)?)?\s*$",
    re.IGNORECASE,
)
_DURATION_CUE_WORDS = (
    r"trong(?:\s+vòng)?|mất|tốn|kéo\s+dài|dự\s+kiến|ước\s+tính|"
    r"làm\s+được|cần|dành|hết|tổng(?:\s+cộng)?"
)
_AMBIGUOUS_SCHEDULE_CUES = frozenset({"cần", "dự kiến", "ước tính"})
_DURATION_CUE_PREFIX = rf"(?P<cue>{_DURATION_CUE_WORDS})(?:\s+(?:khoảng|tầm|cỡ))?"
_TIENG_NON_DURATION_FOLLOWERS = (
    r"rưỡi|anh|việt|nhật|pháp|trung|hàn|đức|nga|tây|hoa|bồ|ý|thái|lào|khmer|ả|"
    r"động|nổ|chuông|còi|vang|sấm|sét"
)
_CLOCK_SUFFIX_NEG = (
    rf"(?!\s*(?:[-–~:/]|(?:đến|tới)\s*(?:\d|(?:{_VN_NUM_TOKEN_PATTERN})\s*(?:(?:giờ|h)(?:\s+rưỡi)?|rưỡi)\b)|"
    r"(?:rưỡi|sáng|trưa|chiều|tối|đêm|khuya|kém|hơn)\b))"
)
_SCHEDULE_VERB_SUFFIX_RE = re.compile(
    r"^\s*(?:nộp|họp|gửi|bắt\s*đầu|kết\s*thúc|có\s*mặt|xong|về|đi|ra|vào)\b",
    re.IGNORECASE,
)
_STRONG_DURATION_PREFIX_TAIL_RE = re.compile(
    r"\b(?:mất|tốn|kéo\s+dài|dành|hết|trong(?:\s+vòng)?|làm\s+được|tổng(?:\s+cộng)?|khoảng|tầm|cỡ)\s*$",
    re.IGNORECASE,
)
_CLOCK_PREFIX_TAIL_RE = re.compile(
    rf"(?:{_VN_NUM_TOKEN_PATTERN})\s*(?:giờ|h|g|:)\s*(?:(?:kém|hơn)\s*)?$",
    re.IGNORECASE,
)
_COMPACT_H_MIN_CLOCK_PREFIX_RE = re.compile(
    r"(?:\b(?:trước|lúc|sau|vào|từ|đến|tới|chậm\s+nhất\s*:?)"
    r"|\b(?:hạn|mốc|deadline)(?:\s+(?:chót|nộp|cuối|chậm\s+nhất|dự\s+kiến|ước\s+tính|bài|hồ\s+sơ|email|báo\s+cáo|hôm\s+nay|ngày\s+mai|mai|tối\s+nay|chiều\s+nay|sáng\s+nay|tuần\s+này|là)){0,4}\s*:?"
    r"|(?:\b\d{1,2}\s*(?:giờ|h|g|:)\s*\d{1,2}(?:\s*p(?:hút)?)?|\b\d+(?:[.,]\d+)?\s*(?:giờ|h|g|p|phút))\s*[-–~]\s*"
    r")(?:\s*(?:dự\s+kiến|ước\s+tính|khoảng))?\s*$",
    re.IGNORECASE,
)
_HALF_DURATION_RE = re.compile(r"(?<!\d)\bnửa\s+(?:tiếng|giờ)\b", re.IGNORECASE)
_DECIMAL_TIENG_RE = re.compile(
    r"(?<!\d)(\d+)[.,](\d+)\s*(?:tiếng(?:\s+đồng\s+hồ)?|giờ\s+đồng\s+hồ)"
    rf"(?!\s+(?:{_TIENG_NON_DURATION_FOLLOWERS})\b)\b",
    re.IGNORECASE,
)
_DECIMAL_H_DURATION_RE = re.compile(
    rf"(?<!\d)(?P<int>\d+)[.,](?P<frac>\d+)\s*(?:h|giờ\s+đồng\s+hồ)\b{_CLOCK_SUFFIX_NEG}",
    re.IGNORECASE,
)
_HALF_TIENG_RE = re.compile(
    rf"(?<![\d.,])\b(?:(?P<num>{_VN_NUM_TOKEN_PATTERN})\s+)?tiếng\s+rưỡi"
    rf"(?!\s+(?:anh|việt|nhật|pháp|trung|hàn|đức|nga)\b)\b",
    re.IGNORECASE,
)
_HALF_GIO_DH_RE = re.compile(
    rf"(?<![\d.,])(?:\b{_DURATION_CUE_PREFIX}\s+(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*giờ\s+rưỡi\b"
    rf"|\b(?P<num_dh>{_VN_NUM_TOKEN_PATTERN})\s*giờ\s+rưỡi\s+đồng\s+hồ\b)"
    rf"{_CLOCK_SUFFIX_NEG}",
    re.IGNORECASE,
)
_TIENG_RE = re.compile(
    rf"(?<![\d.,])\b(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*tiếng(?:\s+đồng\s+hồ)?"
    r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b)?"
    rf"(?!\s*(?:{_TIENG_NON_DURATION_FOLLOWERS})\b)\b",
    re.IGNORECASE,
)
_GIO_DH_RE = re.compile(
    rf"(?<![\d.,])\b(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*giờ\s+đồng\s+hồ"
    r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b)?",
    re.IGNORECASE,
)
_DECIMAL_GIO_CUE_RE = re.compile(
    rf"\b{_DURATION_CUE_PREFIX}\s+(?P<int>\d+)[.,](?P<frac>\d+)\s*(?P<unit>giờ|h)\b"
    rf"{_CLOCK_SUFFIX_NEG}",
    re.IGNORECASE,
)
_GIO_CUE_RE = re.compile(
    rf"(?<![\d.,])\b{_DURATION_CUE_PREFIX}\s+(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*(?P<unit>giờ|h)"
    r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b|\s*(?P<half>rưỡi)\b|\b(?!\s*(?:\d|rưỡi\b)))"
    rf"{_CLOCK_SUFFIX_NEG}",
    re.IGNORECASE,
)
_COMPACT_H_MIN_RE = re.compile(
    rf"\b(?P<hours>\d{{1,2}})\s*h\s*(?P<mins>\d{{1,2}})\s*p(?:hút)?\b{_CLOCK_SUFFIX_NEG}",
    re.IGNORECASE,
)
_MINUTES_RE = re.compile(r"(?<![\d.,])(\d+)\s*(?:phút|p)\b", re.IGNORECASE)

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


def _parse_vn_duration_number(token: str | None) -> int | None:
    if not token:
        return None
    cleaned = " ".join(token.strip().lower().split())
    if cleaned.isdigit():
        return int(cleaned)
    return _VN_DURATION_NUMBERS.get(cleaned)


def _overlaps_spans(start: int, end: int, spans: list[tuple[int, int]]) -> bool:
    return any(not (end <= s or start >= e) for s, e in spans)


def _explicit_duration_minutes(text: str) -> list[int]:
    """Trích xuất thời lượng làm việc (phút), cô lập hoàn toàn khỏi mốc giờ & khung rảnh `T_free`."""
    if not text or not text.strip():
        return []
    text_low = text.strip().lower()
    vals: list[int] = []
    consumed_spans: list[tuple[int, int]] = []

    for m in _DECIMAL_TIENG_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice):
            consumed_spans.append(m.span())
            continue
        mins = round(float(f"{m.group(1)}.{m.group(2)}") * 60)
        if 1 <= mins <= 960:
            vals.append(mins)
            consumed_spans.append(m.span())

    for m in _HALF_DURATION_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _CLOCK_PREFIX_TAIL_RE.search(prefix_slice) or _AVAIL_PREFIX_TAIL_RE.search(prefix_slice):
            consumed_spans.append(m.span())
            continue
        vals.append(30)
        consumed_spans.append(m.span())

    for m in _HALF_TIENG_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice):
            consumed_spans.append(m.span())
            continue
        raw_num = m.group("num")
        n_val = _parse_vn_duration_number(raw_num) if raw_num else 1
        if n_val is not None:
            mins = n_val * 60 + 30
            if 1 <= mins <= 960:
                vals.append(mins)
                consumed_spans.append(m.span())

    for m in _HALF_GIO_DH_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice) or _COMPACT_H_MIN_CLOCK_PREFIX_RE.search(
            prefix_slice
        ):
            consumed_spans.append(m.span())
            continue
        cue_norm = " ".join((m.group("cue") or "").strip().lower().split())
        if cue_norm in _AMBIGUOUS_SCHEDULE_CUES and _SCHEDULE_VERB_SUFFIX_RE.search(
            text_low[m.end() : m.end() + 32]
        ):
            consumed_spans.append(m.span())
            continue
        raw_num = m.group("num") or m.group("num_dh")
        n_val = _parse_vn_duration_number(raw_num)
        if n_val is not None:
            mins = n_val * 60 + 30
            if 1 <= mins <= 960:
                vals.append(mins)
                consumed_spans.append(m.span())

    for m in _TIENG_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice):
            consumed_spans.append(m.span())
            continue
        n_val = _parse_vn_duration_number(m.group("num"))
        if n_val is not None:
            extra_m = int(m.group("mins")) if m.group("mins") else 0
            mins = n_val * 60 + extra_m
            if 1 <= mins <= 960:
                vals.append(mins)
                consumed_spans.append(m.span())

    for m in _GIO_DH_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice):
            consumed_spans.append(m.span())
            continue
        n_val = _parse_vn_duration_number(m.group("num"))
        if n_val is not None:
            extra_m = int(m.group("mins")) if m.group("mins") else 0
            mins = n_val * 60 + extra_m
            if 1 <= mins <= 960:
                vals.append(mins)
                consumed_spans.append(m.span())

    for m in _DECIMAL_GIO_CUE_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice) or _COMPACT_H_MIN_CLOCK_PREFIX_RE.search(
            prefix_slice
        ):
            consumed_spans.append(m.span())
            continue
        cue_norm = " ".join((m.group("cue") or "").strip().lower().split())
        if cue_norm in _AMBIGUOUS_SCHEDULE_CUES and _SCHEDULE_VERB_SUFFIX_RE.search(
            text_low[m.end() : m.end() + 32]
        ):
            consumed_spans.append(m.span())
            continue
        mins = round(float(f"{m.group('int')}.{m.group('frac')}") * 60)
        if 1 <= mins <= 960:
            vals.append(mins)
            consumed_spans.append(m.span())

    for m in _GIO_CUE_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _AVAIL_PREFIX_TAIL_RE.search(prefix_slice) or _COMPACT_H_MIN_CLOCK_PREFIX_RE.search(
            prefix_slice
        ):
            consumed_spans.append(m.span())
            continue
        n_val = _parse_vn_duration_number(m.group("num"))
        if n_val is None:
            continue
        cue_norm = " ".join((m.group("cue") or "").strip().lower().split())
        unit_norm = (m.group("unit") or "").strip().lower()
        has_extra = bool(m.group("half") or m.group("mins"))
        if cue_norm in _AMBIGUOUS_SCHEDULE_CUES:
            if _SCHEDULE_VERB_SUFFIX_RE.search(text_low[m.end() : m.end() + 32]):
                consumed_spans.append(m.span())
                continue
            if not has_extra and n_val >= 6:
                consumed_spans.append(m.span())
                continue
        if unit_norm == "h" and not has_extra and n_val >= 12:
            consumed_spans.append(m.span())
            continue
        extra_m = 30 if m.group("half") else (int(m.group("mins")) if m.group("mins") else 0)
        mins = n_val * 60 + extra_m
        if 1 <= mins <= 960:
            vals.append(mins)
            consumed_spans.append(m.span())

    for m in _DECIMAL_H_DURATION_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _COMPACT_H_MIN_CLOCK_PREFIX_RE.search(prefix_slice) or _AVAIL_PREFIX_TAIL_RE.search(
            prefix_slice
        ):
            consumed_spans.append(m.span())
            continue
        mins = round(float(f"{m.group('int')}.{m.group('frac')}") * 60)
        if 1 <= mins <= 960:
            vals.append(mins)
            consumed_spans.append(m.span())

    for m in _COMPACT_H_MIN_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if _overlaps_spans(*m.span(), consumed_spans):
            continue
        if _COMPACT_H_MIN_CLOCK_PREFIX_RE.search(prefix_slice) or _AVAIL_PREFIX_TAIL_RE.search(
            prefix_slice
        ):
            consumed_spans.append(m.span())
            continue
        hrs = int(m.group("hours"))
        extra_m = int(m.group("mins"))
        if (
            hrs >= 6
            and _SCHEDULE_VERB_SUFFIX_RE.search(text_low[m.end() : m.end() + 32])
            and not _STRONG_DURATION_PREFIX_TAIL_RE.search(prefix_slice)
        ):
            consumed_spans.append(m.span())
            continue
        if hrs <= 12 and 0 <= extra_m < 60:
            mins = hrs * 60 + extra_m
            if 1 <= mins <= 960:
                vals.append(mins)
                consumed_spans.append(m.span())

    for m in _MINUTES_RE.finditer(text_low):
        prefix_slice = text_low[max(0, m.start() - 96) : m.start()]
        if (
            _overlaps_spans(*m.span(), consumed_spans)
            or _CLOCK_PREFIX_TAIL_RE.search(prefix_slice)
            or _AVAIL_PREFIX_TAIL_RE.search(prefix_slice)
        ):
            continue
        try:
            mins = int(m.group(1))
        except ValueError:
            continue
        if 1 <= mins <= 960:
            vals.append(mins)

    return vals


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
    suffix = f" — đạt mục tiêu: {cleaned_goal[:180]}"
    max_base = max(40, 500 - len(suffix))
    combined = f"{base[:max_base].rstrip('.')}{suffix}"
    return _clamp_str(combined, fallback=base, min_len=3, max_len=500)


def _merge_middle_deliverables(
    *,
    first: StepPromptItem,
    middle: list[StepPromptItem],
    last: StepPromptItem,
    task_title: str,
    goal: str | None,
) -> tuple[str, str, str | None, bool]:
    """Bảo toàn đầu ra bắt buộc của các bước ở giữa khi rút gọn kế hoạch `easy` về 2 bước."""
    first_title_low = first.title.strip().lower()
    last_title = last.title.strip()
    last_title_low = last_title.lower()

    unique_mid_titles: list[str] = []
    seen_titles: set[str] = {first_title_low, last_title_low}
    for step in middle:
        t = step.title.strip()
        t_low = t.lower()
        if t and t_low not in seen_titles:
            seen_titles.add(t_low)
            unique_mid_titles.append(t)

    merged_title = last_title or f"Thực hiện và hoàn tất: {task_title}"
    if unique_mid_titles:
        candidate_parts = [*unique_mid_titles, merged_title]
        candidate_title = "; ".join(p for p in candidate_parts if p)
        if len(candidate_title) <= 255:
            merged_title = candidate_title
        else:
            # Giữ theo đúng thứ tự các bước giữa vừa ngân sách 255 ký tự trước tiêu đề bước cuối
            kept_titles: list[str] = []
            tail_reserve = len(merged_title) + 2
            cur_len = 0
            for t in unique_mid_titles:
                sep = 2 if kept_titles else 0
                if cur_len + sep + len(t) + tail_reserve <= 255:
                    kept_titles.append(t)
                    cur_len += sep + len(t)
                else:
                    rem = 255 - cur_len - sep - tail_reserve
                    if rem >= 12:
                        kept_titles.append(f"{t[: rem - 1].rstrip()}…")
                    break
            if kept_titles:
                merged_title = f"{'; '.join(kept_titles)}; {merged_title}"

    last_out = _clamp_str(
        last.expected_output or f"Hoàn tất và kiểm tra xong {task_title}.",
        fallback=f"Hoàn tất và kiểm tra xong {task_title}.",
        min_len=3,
        max_len=500,
    )

    cleaned_goal = (goal or "").strip()
    goal_reserve = 0
    if cleaned_goal and cleaned_goal.lower() not in last_out.lower():
        goal_reserve = len(" — đạt mục tiêu: ") + min(len(cleaned_goal), 180)
    output_budget = max(80, 500 - goal_reserve)

    first_out_low = (first.expected_output or "").strip().rstrip(".").lower()
    last_out_low = last_out.rstrip(".").lower()
    seen_outs: set[str] = {first_out_low, last_out_low}
    mid_deliverables: list[str] = []
    compact_middle_mode = len(middle) > 2
    for step in middle:
        raw_title = step.title.strip()
        raw_out = (step.expected_output or "").strip()
        raw_out_clean = raw_out.rstrip(".")
        raw_out_low = raw_out_clean.lower()
        title_clean = raw_title.rstrip(".")
        if compact_middle_mode:
            item = raw_out_clean or title_clean
        elif raw_out_clean and title_clean and title_clean.lower() not in raw_out_low:
            item = f"{title_clean} ({raw_out_clean})"
        else:
            item = raw_out_clean or title_clean
        item_clean = item.strip().rstrip(".")
        item_low = item_clean.lower()
        if item_clean and item_low in last_out_low and title_clean and title_clean.lower() not in last_out_low:
            item_clean = title_clean
            item_low = title_clean.lower()
        if item_clean and item_low not in seen_outs and item_low not in last_out_low:
            seen_outs.add(item_low)
            mid_deliverables.append(item_clean)

    packed_mids: list[str] = []
    overflow_mids: list[str] = []
    reserved_for_last = len(last_out) + (2 if mid_deliverables else 0)
    used = 0
    for idx, item in enumerate(mid_deliverables):
        sep = 2 if packed_mids else 0
        if not overflow_mids and used + sep + len(item) + reserved_for_last <= output_budget:
            packed_mids.append(item)
            used += sep + len(item)
        else:
            overflow_mids.extend(mid_deliverables[idx:])
            break

    if packed_mids:
        raw_step2_out = f"{'; '.join(packed_mids)}; {last_out}"
    else:
        raw_step2_out = last_out

    step2_out = _anchor_expected_output_to_goal(
        raw_step2_out,
        task_title=task_title,
        goal=goal,
    )
    full_unexpanded = (
        f"Các hạng mục bắt buộc bổ sung cần hoàn tất: {'; '.join(overflow_mids)}".strip()
        if overflow_mids
        else None
    )
    is_lossy = bool(full_unexpanded is not None and len(full_unexpanded) > 1000)
    unexpanded = None if is_lossy else full_unexpanded
    return merged_title, step2_out, unexpanded, is_lossy


def calibrate_decomposition_for_complexity(
    result: TaskDecompositionResult,
    *,
    profile: TaskComplexityProfile,
    goal: str | None = None,
    user_step_proposal: str | None = None,
    rationale_grounding: tuple[str, ...] = (),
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
                estimation_rationale=sanitize_uf2_estimation_rationale(
                    None,
                    title=sole.title,
                    expected_output=sole_out,
                    estimated_base_seconds=calibrated_min * 60,
                    grounding=rationale_grounding,
                ),
                complexity_tier="easy",
            )
        ]
        calibrated_unexpanded: str | None = result.unexpanded_scope
    else:
        first = orig_steps[0]
        middle = orig_steps[1:-1]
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
        step2_title, step2_out, calibrated_unexpanded, is_lossy = _merge_middle_deliverables(
            first=first,
            middle=middle,
            last=last,
            task_title=result.task_title,
            goal=goal,
        )
        if is_lossy:
            return result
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
                estimation_rationale=sanitize_uf2_estimation_rationale(
                    first.estimation_rationale if d1 == first.estimated_minutes else None,
                    title=first.title,
                    expected_output=step1_out,
                    estimated_base_seconds=d1 * 60,
                    grounding=rationale_grounding,
                ),
                complexity_tier="easy",
            ),
            StepPromptItem(
                order_index=2,
                title=_clamp_str(
                    step2_title,
                    fallback=f"Thực hiện và hoàn tất: {result.task_title}",
                    min_len=1,
                    max_len=255,
                ),
                expected_output=step2_out,
                estimated_minutes=d2,
                micro_task_prompt=_clamp_str(
                    (middle[0].micro_task_prompt if middle else None) or last.micro_task_prompt,
                    fallback=f"Thực hiện phần chính và kiểm tra kết quả '{result.task_title[:120]}'.",
                    min_len=3,
                    max_len=300,
                ),
                cognitive_load=step2_load,
                estimation_rationale=sanitize_uf2_estimation_rationale(
                    None,
                    title=step2_title,
                    expected_output=step2_out,
                    estimated_base_seconds=d2 * 60,
                    grounding=rationale_grounding,
                ),
                complexity_tier="easy",
            ),
        ]

    note = " Đã hiệu chỉnh gọn thành tối đa 2 bước (15–45 phút) phù hợp việc đơn giản."
    updated_reasoning = f"{result.reasoning.strip()}{note}"
    return TaskDecompositionResult.model_validate(
        {
            "task_title": result.task_title,
            "unexpanded_scope": calibrated_unexpanded,
            "requires_clarification": False,
            "clarification_question": None,
            "steps": [step.model_dump() for step in calibrated_steps],
            "reasoning": updated_reasoning,
            "generation_tier": result.generation_tier,
        }
    )

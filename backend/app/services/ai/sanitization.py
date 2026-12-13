"""Chuẩn hóa văn bản tiếng Việt, scope, duration và audio hints cho UF1/UF2."""

from __future__ import annotations

import logging
import re
import unicodedata
from decimal import Decimal

from app.schemas.common import ClarificationIssue
from app.schemas.task import (
    LLMTaskExtractionPayload,
)
from app.utils.vietnamese_itn import normalize_vietnamese_transcript

logger = logging.getLogger(__name__)


_UF1_AUDIO_INLINE_MAX_BYTES = 18 * 1024 * 1024
_UF1_AUDIO_MIME_ALIASES: dict[str, str] = {
    "audio/x-m4a": "audio/m4a",
    "audio/mp4": "audio/m4a",
    "audio/x-wav": "audio/wav",
    "audio/wave": "audio/wav",
    "audio/mpeg": "audio/mp3",
}
_UF1_AUDIO_NO_SPEECH_SENTINEL_RE = re.compile(
    r"^[\s\"'“”`.,!?;:\-–—…()]*\[\s*(?:no[_\s-]*speech|silence|inaudible)\s*\][\s\"'“”`.,!?;:\-–—…()]*$",
    re.IGNORECASE,
)
_UF1_HINT_UNSAFE_RE = re.compile(r"[\x00-\x1f\x7f\r\n\t`\"'\[\]{}<>|\\#]+")
_UF1_MAX_HINT_CHARS = 400


def _uf1_question_key(question: str) -> str:
    """So sánh câu hỏi qua khác biệt về kiểu chữ, khoảng trắng và dấu câu."""
    return " ".join(re.findall(r"\w+", unicodedata.normalize("NFC", question).casefold()))


def _uf1_abandoned_question_terms(
    source: str, abandoned_phrases: list[str]
) -> tuple[str, ...]:
    """Tìm cụm đã hủy trong lượt này và loại cụm được dùng lại sau khi tự sửa."""
    repair = re.search(
        r"\b(?:à\s+nhầm|à\s+quên|thôi\s+đổi|sửa\s+lại|đính\s+chính|thay\s+vì)\b",
        source,
        re.IGNORECASE,
    )
    if not repair or not abandoned_phrases:
        return ()
    old_text = f" {_uf1_question_key(normalize_vietnamese_transcript(source[:repair.start()]))} "
    new_text = f" {_uf1_question_key(normalize_vietnamese_transcript(source[repair.end():]))} "
    terms: list[str] = []
    for phrase in abandoned_phrases:
        key = _uf1_question_key(normalize_vietnamese_transcript(phrase))
        term = re.sub(r"^(?:mình )?(?:rảnh|hạn chót|hạn)(?: là)? ", "", key)
        if len(term.split()) >= 2 and f" {key} " in old_text and f" {term} " not in new_text:
            terms.append(term)
    return tuple(terms)


def _uf1_question_mentions_abandoned(question: str, terms: tuple[str, ...]) -> bool:
    if not terms:
        return False
    key = f" {_uf1_question_key(normalize_vietnamese_transcript(question))} "
    return any(f" {term} " in key for term in terms)


_UF1_MISSING_POINTS = {
    "description": {"MISSING_CONTENT", "CONTENT_MISSING", "MISSING_DESCRIPTION", "DESCRIPTION_REQUIRED"},
    "title": {"MISSING_TITLE", "TITLE_MISSING", "TITLE_REQUIRED"},
    "scope": {"MISSING_SCOPE", "SCOPE_MISSING", "SCOPE_REQUIRED"},
    "availability": {
        "MISSING_AVAILABILITY", "AVAILABILITY_REQUIRED", "EMPTY_AVAILABILITY",
        "MISSING_FREE_TIME", "AVAILABILITY_MISSING", "MISSING_FREE_WINDOW",
    },
    "deadline": {"MISSING_TIME_CONSTRAINT", "TIME_CONSTRAINT_REQUIRED", "MISSING_DEADLINE", "DEADLINE_MISSING", "MISSING_END_TIME"},
    "start": {"MISSING_START_TIME"},
}
_UF1_CONFLICT_POINTS = {
    "busy": {"CONFLICTS_WITH_BUSY_EVENT", "CALENDAR_CONFLICT", "AVAILABILITY_CONFLICTS_WITH_BUSY_EVENT"},
    "outside": {"AVAILABILITY_OUTSIDE_TIME_CONSTRAINT", "AVAILABILITY_AFTER_DEADLINE"},
    "past": {"END_TIME_PASSED", "DEADLINE_PASSED", "PAST_DEADLINE"},
    "order": {"INVALID_TIME_ORDER"},
}


def _uf1_question_point(question: str) -> str | None:
    """Nhận diện câu hỏi chung và xung đột có quy tắc đối chiếu rõ ràng."""
    q = _uf1_question_key(question)
    if re.search(r"trùng.*(?:lịch|giờ bận|cuộc họp)|(?:lịch|giờ) bận.*trùng|kín lịch|bận.*khung giờ.*khác", q):
        return "busy"
    if re.search(
        r"(?:rảnh|khung giờ).*sau.*(?:hạn chót|deadline)"
        r"|(?:hạn chót|deadline).*trước.*(?:rảnh|khung giờ)"
        r"|(?:hạn chót|deadline).*(?:giờ rảnh|thời gian rảnh|khung giờ).*mâu thuẫn"
        r"|(?:giờ rảnh|khung giờ).*nằm ngoài.*(?:khoảng thực hiện|thời gian thực hiện)"
        r"|đổi (?:hạn chót|hạn) (?:hay|hoặc) (?:giờ rảnh|khung giờ)"
        r"|đổi giờ rảnh hay điều chỉnh thời gian thực hiện",
        q,
    ):
        return "outside"
    if re.search(r"(?:hạn|hoàn tất|hoàn thành).*(?:đã qua|quá khứ)", q):
        return "past"
    if re.search(r"bắt đầu.*(?:hay|sau|muộn hơn).*(?:hạn chót|deadline)|(?:hạn chót|deadline).*trước.*bắt đầu", q):
        return "order"
    if re.search(
        r"\b(?:hay|hoặc|nào trong hai|định dạng|format|công cụ|mẫu nào|mâu thuẫn"
        r"|xác nhận|không khớp|cụ thể từ|buổi|thứ|ngày \d+|\d+ giờ)\b", q,
    ):
        return None
    if re.search(
        r"\b(?:giờ rảnh|thời gian rảnh|rảnh (?:ngày|khi|lúc|vào|khung)|khung giờ (?:cụ thể )?nào)\b"
        r"|\b(?:khi|lúc) nào.*\brảnh\b", q,
    ):
        return "availability"
    if re.search(
        r"\b(?:hạn chót|deadline)\b|\b(?:hoàn thành|hoàn tất).*\b(?:khi|lúc|ngày) nào\b", q
    ):
        return "deadline"
    if re.search(r"\bbắt đầu.*(?:khi nào|lúc nào)\b", q):
        return "start"
    if re.search(r"\b(?:phạm vi|đầu ra|kết quả|sản phẩm).*\bgì\b|\b(?:bao nhiêu|mấy) (?:trang|slide|bài|chương|phần)\b", q):
        return "scope"
    if re.search(r"\b(?:tên|đặt tên) (?:cho )?(?:công việc|việc này)\b", q):
        return "title"
    if re.search(r"\b(?:công việc cụ thể nào|nội dung.*gì|muốn làm việc gì)\b", q):
        return "description"
    return None


def _uf1_asks_about_availability_slot(question: str) -> bool:
    """Nhận diện câu hỏi về một buổi hoặc các mốc giờ của khung rảnh."""
    return bool(re.search(
        r"\b(?:chủ nhật|thứ (?:[2-7]|hai|ba|tư|năm|sáu|bảy)|buổi (?:sáng|trưa|chiều|tối|đêm)"
        r"|(?:khung|rảnh) (?:sáng|trưa|chiều|tối|đêm)|ngày \d+|giờ (?:bắt đầu|kết thúc)"
        r"|từ mấy giờ|đến mấy giờ)\b",
        _uf1_question_key(question),
    ))


def _uf1_issue_point(issue: ClarificationIssue) -> str | None:
    code = issue.code.upper().removeprefix("AI_")
    if code.endswith(("_REVIEW_REQUIRED", "_CONFIRMATION_REQUIRED")):
        return None
    point = _uf1_question_point(issue.question)
    message_point = _uf1_question_point(issue.message)
    if message_point in _UF1_CONFLICT_POINTS:
        return message_point
    if point in _UF1_CONFLICT_POINTS or code == "CLARIFICATION":
        return point
    for known_point, codes in (_UF1_MISSING_POINTS | _UF1_CONFLICT_POINTS).items():
        if code in codes:
            return known_point
    return None


def _normalize_audio_mime_type(mime_type: str) -> str:
    cleaned = (mime_type or "").split(";", 1)[0].strip().lower()
    cleaned = _UF1_AUDIO_MIME_ALIASES.get(cleaned, cleaned)
    if not cleaned.startswith("audio/"):
        raise ValueError(f"Unsupported audio mime_type: {cleaned or 'empty'}")
    parts = cleaned.split("/", 1)
    if len(parts) != 2 or not parts[1].strip():
        raise ValueError(f"Unsupported audio mime_type: {cleaned or 'empty'}")
    return cleaned


def _sanitize_audio_contextual_hints(
    contextual_hints: list[str] | None,
    *,
    max_items: int = 30,
    max_chars: int = _UF1_MAX_HINT_CHARS,
) -> list[str]:
    if not contextual_hints or max_items <= 0 or max_chars <= 0:
        return []
    seen: set[str] = set()
    cleaned_list: list[str] = []
    total_chars = 0
    for raw_item in contextual_hints:
        if not isinstance(raw_item, str):
            continue
        cleaned = " ".join(_UF1_HINT_UNSAFE_RE.sub(" ", raw_item).split()).strip(" ,.;:-–—")
        if not cleaned:
            continue
        folded = cleaned.casefold()
        if folded in seen:
            continue
        if len(cleaned) > max_chars:
            cleaned = cleaned[:max_chars].rstrip()
        sep_cost = 2 if cleaned_list else 0
        if total_chars + sep_cost + len(cleaned) > max_chars:
            break
        seen.add(folded)
        cleaned_list.append(cleaned)
        total_chars += sep_cost + len(cleaned)
        if len(cleaned_list) >= max_items:
            break
    return cleaned_list


_UF1_RELATIVE_DATE_RE = re.compile(r"\b(?:hôm\s+nay|ngày\s+mai|mai|mốt|tuần\s+(?:này|sau)|cuối\s+tuần)\b", re.IGNORECASE)
_UF1_EXCEPTION_RE = re.compile(r"\b(?:riêng|ngoại\s+lệ|trừ|chỉ\s+khi|bù\s+lại)\b", re.IGNORECASE)
_UF1_CORRECTION_RE = re.compile(r"\b(?:à\s+nhầm|đính\s+chính|sửa\s+lại|thay\s+vì)\b", re.IGNORECASE)
_UF1_TIME_RANGE_RE = re.compile(
    r"\b\d{1,2}\s*(?::\d{2}|h(?:\d{2})?|giờ)\s*(?:–|-|đến|tới)\s*"
    r"\d{1,2}\s*(?::\d{2}|h(?:\d{2})?|giờ)\b",
    re.IGNORECASE,
)
_UF1_WEEKDAY_RE = re.compile(
    r"(?<!\w)(?:thứ\s*(?:[2-7]|hai|ba|tư|bốn|năm|lăm|sáu|bảy|bẩy)|chủ\s+nhật|cn)(?!\w)",
    re.IGNORECASE,
)
_UF1_DEFAULT_SCHED_RE = re.compile(
    r"(?:(?:dùng|sử\s+dụng|lấy|áp\s+dụng|theo|giống)\s+(?:lại\s+)?(?:khung\s+)?(?:lịch|giờ(?:\s+(?:rảnh|rãnh))?)\s+mặc\s+định"
    r"|(?:lịch|giờ(?:\s+(?:rảnh|rãnh))?|khung(?:\s+giờ(?:\s+(?:rảnh|rãnh))?)?)\s+mặc\s+định(?:\s+(?:của\s+(?:mình|tôi)|đã\s+lưu|nhé|nha|đi))?)",
    re.IGNORECASE,
)
_UF1_DEFAULT_AVAIL_EXCLUDE_RE = re.compile(
    r"giữ\s+nguyên|chỉ\s+dùng\s+cho|không\s+(?:dùng|lấy|đụng|đổi).*mặc\s+định",
    re.IGNORECASE,
)
_I1_DEADLINE_CUE_RE = re.compile(
    r"\b(?:hạn(?:\s+chót)?|deadline"
    r"|nộp(?:\s+(?:bài|trước|vào|lúc|ngày|hôm|mai|mốt|thứ|cuối|\d))"
    r"|hoàn\s+thành(?:\s+(?:trước|vào|lúc|ngày))?"
    r"|kết\s+thúc|xong\s+trước"
    r"|trước\s+(?:ngày|thứ|chủ\s+nhật|cn|hôm|mai|mốt|cuối\s+tuần|\d{1,2}(?:/|h|giờ|:)))\b",
    re.IGNORECASE,
)
_I3_EVENING_PERIOD_RE = re.compile(
    r"(?<!\w)(?:chiều(?!(?:\s+(?:dài|rộng|cao|sâu|hướng))\b)|tối(?!(?:\s+(?:đa|thiểu|ưu|hậu))\b))(?!\w)",
    re.IGNORECASE,
)
_I3_MORNING_PERIOD_RE = re.compile(
    r"(?<!\w)(?:sáng(?!(?:\s+(?:tạo|kiến|suốt|lập|chế))\b)|trưa)(?!\w)",
    re.IGNORECASE,
)
_I3_SINGLE_DAY_DEICTIC_RE = re.compile(
    r"(?<!\w)(?:hôm\s+nay|(?:sáng|trưa|chiều|tối|đêm|khuya)\s+(?:nay|mai)|ngày\s+mai|ngày\s+mốt)(?!\w)",
    re.IGNORECASE,
)
_I5_SCOPE_TIME_SPAN_RE = re.compile(r"\d{1,2}:\d{2}\s*(?:đến|tới|-|–)\s*\d{1,2}:\d{2}")
_I5_SCOPE_STRIP_SPAN_RE = re.compile(
    r"(?:(?:rảnh|từ|lúc|vào|khoảng|tầm|cỡ)\s+)*"
    r"(?:(?:buổi\s+)?(?:sáng|trưa|chiều|tối|đêm|khuya)\s+)?"
    r"(?P<sh>\d{1,2}):(?P<sm>\d{2})\s*(?:đến|tới|-|–)\s*"
    r"(?:(?:buổi\s+)?(?:sáng|trưa|chiều|tối|đêm|khuya|khoảng|tầm|cỡ)\s+)*"
    r"(?P<eh>\d{1,2}):(?P<em>\d{2})"
    r"(?:\s+(?:hằng\s+ngày|hàng\s+ngày|mỗi\s+ngày|hôm\s+nay|ngày\s+mai|ngày\s+mốt|mai|mốt))?",
    re.IGNORECASE,
)
_I5_SCOPE_CUE_RE = re.compile(
    r"\b(?:rảnh|từ|lúc|vào|buổi|sáng|trưa|chiều|tối|đêm|khuya|hằng\s+ngày|hàng\s+ngày|mỗi\s+ngày)\b",
    re.IGNORECASE,
)
_I5_SCOPE_EDGE_JUNK_RE = re.compile(
    r"^(?:[,;.\s\-–]+|\b(?:và|với|lúc|từ|vào|rảnh)\b[,;.\s]*)+|"
    r"(?:[,;.\s\-–]+|\b(?:và|với|lúc|từ|vào|rảnh)\b[,;.\s]*)+$",
    re.IGNORECASE,
)
_VI_FUNCTION_STOPWORDS: frozenset[str] = frozenset(
    {
        "của",
        "và",
        "hoặc",
        "hay",
        "nhưng",
        "mà",
        "thì",
        "là",
        "với",
        "cho",
        "vào",
        "lúc",
        "từ",
        "đến",
        "tới",
        "trong",
        "ngoài",
        "trên",
        "dưới",
        "về",
        "theo",
        "tại",
        "ở",
        "để",
        "khi",
        "nào",
        "trước",
        "sau",
        "cần",
        "phải",
        "muốn",
        "nên",
        "mình",
        "bạn",
        "tôi",
        "em",
        "anh",
        "chị",
        "nhé",
        "nha",
        "ạ",
        "ơi",
        "này",
        "kia",
        "đó",
        "các",
        "những",
        "một",
        "có",
        "không",
        "chưa",
        "đã",
        "đang",
        "sẽ",
        "được",
        "hãy",
        "giúp",
        "xin",
        "cái",
        "như",
        "vì",
        "rất",
        "quá",
        "lắm",
        "cũng",
        "đều",
        "mới",
        "chỉ",
        "vừa",
        "bị",
        "do",
        "tuy",
        "nhiên",
        "nếu",
        "thôi",
        "hết",
        "nữa",
        "thêm",
        "rảnh",
        "hạn",
        "deadline",
    }
)
_ALPHA_WORD_RE = re.compile(r"[^\W\d_]+", re.UNICODE)
_TOKEN_RE = re.compile(r"[^\W\d_]+|\d+", re.UNICODE)
_SAME_TIME_INHERIT_RE = re.compile(
    r"\b(?:cũng\s+giờ\s+đó|cùng\s+giờ\s+đó|khung\s+giờ\s+đó|giờ\s+đó|như\s+trên|y\s+như\s+vậy)\b",
    re.IGNORECASE,
)
_COORD_CONNECTOR_RE = re.compile(r"^(?:\s*(?:và|với|hoặc|hay)\b|\s)+$", re.IGNORECASE)
_UF1_FOLLOWUP_FIELDS = (
    re.compile(r"\b(?:phạm\s+vi|đầu\s+ra|\d+\s*(?:trang|slide|chương|mục|endpoint))\b", re.IGNORECASE),
    re.compile(r"\b(?:rảnh|bận|khung\s+giờ)\b", re.IGNORECASE),
    re.compile(r"\b(?:hạn(?:\s+chót)?|deadline|bắt\s+đầu|mốc\s+kết\s+thúc)\b", re.IGNORECASE),
)

_TIER3_CLAUSE_SPLIT_RE = re.compile(r"[,;\n]+|\.(?=\s|$)")
_TIER3_DAILY_RE = re.compile(r"\b(?:hằng\s+ngày|hàng\s+ngày|mỗi\s+ngày)\b", re.IGNORECASE)
_TIER3_WEEKDAYS_RE = re.compile(
    r"\bthứ\s*(?:2|hai)\s*(?:đến|tới|-|–)\s*thứ\s*(?:6|sáu)\b", re.IGNORECASE
)
_TIER3_WEEKEND_RE = re.compile(r"\bcuối\s+tuần\b", re.IGNORECASE)
_TIER3_BUSY_HINT_RE = re.compile(
    r"\b(?:bận|kẹt|trừ|ngoại\s+trừ|nghỉ|họp|không\s+rảnh)\b", re.IGNORECASE
)
_EXPLICIT_DEADLINE_WORD_RE = re.compile(r"\b(?:hạn(?:\s+chót)?|deadline)\b", re.IGNORECASE)
_T19_DEADLINE_KEYWORD_RE = re.compile(
    r"\b(?:hạn(?:\s+chót)?|deadline|nộp|chậm\s+nhất|trước|hoàn\s+thành|kết\s+thúc|xong)\b",
    re.IGNORECASE,
)
_T02_SINGLE_WINDOW_COMPLETION_RE = re.compile(
    r"\blàm\s+(?:gọn|một\s+lèo|xong(?:\s+luôn)?|dứt\s+điểm)\b[^,.;!?\n]{0,25}\b(?:trong|vào)\s+(?:đúng\s+)?(?:buổi|sáng|trưa|chiều|tối|đêm|khuya|hôm|ngày|thứ|chủ\s+nhật|cn|khung|phiên|\d)",
    re.IGNORECASE,
)
_SCOPE_INDECISION_RE = re.compile(
    r"\b(?:phân\s+vân|chưa\s+chốt|chưa\s+biết\s+(?:nên|chọn)|không\s+biết\s+nên|hay\s+là|hoặc)\b",
    re.IGNORECASE,
)
_SCOPE_DISJUNCTION_HAY_RE = re.compile(
    r"\b(?:\d+|một|hai|ba|bốn|tư|năm|sáu|bảy|bẩy|tám|chín|mười)\s+[^\W\d_]+[^,.;!?\n]{0,25}\bhay\b"
    r"|\bhay\s+(?:làm|viết|soạn|chọn|là|\d+|một|hai|ba|bốn|tư|năm|sáu|bảy|bẩy|tám|chín|mười)\b",
    re.IGNORECASE,
)
_SCOPE_CARDINAL_NUM_PAT = (
    r"(?:100|[1-9]\d?"
    r"|một\s+trăm"
    r"|(?:hai|ba|bốn|năm|sáu|bảy|bẩy|tám|chín)\s+mươi(?:\s+(?:mốt|một|hai|ba|tư|bốn|lăm|năm|sáu|bảy|bẩy|tám|chín))?"
    r"|mười(?:\s+(?:một|hai|ba|bốn|lăm|năm|sáu|bảy|bẩy|tám|chín))?"
    r"|một|hai|ba|bốn|năm|sáu|bảy|bẩy|tám|chín)"
)
_SCOPE_UNIT_PAT = (
    r"(?:trang|slide|câu(?:\s+hỏi)?|bài(?:\s+(?:tập|lab|luận|báo\s+cáo|viết|thuyết\s+trình))?"
    r"|chương|phần|video|màn\s+hình|biểu\s+mẫu|bảng|tập|kệ|hóa\s+đơn"
    r"|đề(?:\s+thi)?|module|unit\s+test|mục|mẫu|phim|clip|ảnh|tờ|cuốn|quyển)"
)
_SCOPE_QUANTITATIVE_RE = re.compile(
    rf"(?<![\w/:.\-])(?P<num>{_SCOPE_CARDINAL_NUM_PAT})(?![\d/:hHgG])\s+(?P<unit>{_SCOPE_UNIT_PAT})\b"
    r"(?P<tail>(?:\s+(?!(?:trong|vào|từ|đến|tới|trước|sau|hạn|hẹn|hạng|rảnh|bận|kẹt|nhưng|trừ|ngoại|mà|và|hay|hoặc|cho|với|để|về|ở|tại|lúc|ngày|hôm|mai|mốt|tối|sáng|trưa|chiều|đêm|khuya|thứ|chủ|cn|tuần|tháng|năm|nhé|nha|ạ)\b)[^\W\d_]+){0,6})",
    re.IGNORECASE,
)
_SCOPE_ORDINAL_PREFIX_RE = re.compile(
    r"\b(?:thứ|lần|bước|chương|phần|bài|mục|câu|hạng|ngày|tháng|năm)\s+$",
    re.IGNORECASE,
)
_VI_CARDINAL_DIGIT_MAP: dict[str, int] = {
    "một": 1,
    "mốt": 1,
    "hai": 2,
    "ba": 3,
    "bốn": 4,
    "tư": 4,
    "năm": 5,
    "lăm": 5,
    "sáu": 6,
    "bảy": 7,
    "bẩy": 7,
    "tám": 8,
    "chín": 9,
}


def _parse_scope_cardinal_value(raw_num: str) -> int | None:
    cleaned = " ".join(raw_num.strip().lower().split())
    if cleaned.isdigit():
        val = int(cleaned)
        return val if 1 <= val <= 100 else None
    if cleaned == "một trăm":
        return 100
    if cleaned == "mười":
        return 10
    if cleaned.startswith("mười "):
        ones = _VI_CARDINAL_DIGIT_MAP.get(cleaned.split(" ", 1)[1])
        return (10 + ones) if ones is not None else None
    if " mươi" in cleaned:
        parts = cleaned.split(" mươi", 1)
        tens = _VI_CARDINAL_DIGIT_MAP.get(parts[0].strip())
        if tens is None:
            return None
        rest = parts[1].strip()
        if not rest:
            return tens * 10
        ones = _VI_CARDINAL_DIGIT_MAP.get(rest)
        return (tens * 10 + ones) if ones is not None else None
    return _VI_CARDINAL_DIGIT_MAP.get(cleaned)


def _extract_grounded_quantitative_scope(
    *,
    title: str | None,
    content: str | None,
    user_input: str,
) -> str | None:
    """Khôi phục scope định lượng chuẩn ngữ pháp (<số 1..100> <đơn vị>) khi có thật ở cả title/content lẫn user_input."""
    if not user_input or not user_input.strip():
        return None
    norm_input = normalize_vietnamese_transcript(user_input)
    for txt in (user_input, norm_input, content or "", title or ""):
        if txt and (_SCOPE_INDECISION_RE.search(txt) or _SCOPE_DISJUNCTION_HAY_RE.search(txt)):
            return None

    def _find_matches(src: str) -> list[tuple[int, str, str]]:
        found: list[tuple[int, str, str]] = []
        if not src or not src.strip():
            return found
        for m in _SCOPE_QUANTITATIVE_RE.finditer(src):
            prefix = src[max(0, m.start() - 20) : m.start()]
            if _SCOPE_ORDINAL_PREFIX_RE.search(prefix):
                continue
            num_val = _parse_scope_cardinal_value(m.group("num"))
            if num_val is None:
                continue
            unit_key = " ".join(m.group("unit").strip().lower().split())
            phrase = " ".join(m.group(0).split()).strip(" ,.;:!?-–—")
            if phrase:
                found.append((num_val, unit_key, phrase))
        return found

    input_pairs: set[tuple[int, str]] = set()
    for src_in in (user_input, norm_input):
        for num_val, unit_key, _ in _find_matches(src_in):
            input_pairs.add((num_val, unit_key))
            input_pairs.add((num_val, unit_key.split(" ", 1)[0]))
    if not input_pairs:
        return None

    for candidate_src in (content or "", title or ""):
        for num_val, unit_key, phrase in _find_matches(candidate_src):
            if (num_val, unit_key) in input_pairs or (
                num_val,
                unit_key.split(" ", 1)[0],
            ) in input_pairs:
                return phrase
    return None
_TIER3_DEADLINE_PREFIX_RE = re.compile(r"\b(?:hạn(?:\s+chót)?|trước|deadline)\b", re.IGNORECASE)
_TIER3_NON_WEEKDAY_ORDINAL_RE = re.compile(
    r"\b(?:lần|bước|chương|phần|tuần|ngày|buổi|mục|câu|bài|phương\s+án|ý|hạng|tập|vị\s+trí)\s+thứ\s*"
    r"(?:\d+|nhất|hai|ba|tư|bốn|năm|sáu|bảy|bẩy)\b",
    re.IGNORECASE,
)
_TIER3_EXPLICIT_DMY_RE = re.compile(r"(?<!\d)(\d{1,2})/(\d{1,2})/(\d{4})(?!\d)")
_TIER3_EXPLICIT_TIME_RE = re.compile(
    r"(?<!\d)(\d{1,2})\s*(?:(?::|h|g)\s*(\d{2})?|giờ\s*(\d{2})?)(?!\d)",
    re.IGNORECASE,
)
_TIER3_EXTRA_REQ_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(
        r"\btối\s+đa\s+\d+\s*(?:phút|p|giờ|tiếng)(?:\s*/\s*ngày|\s+mỗi\s+ngày)?\b",
        re.IGNORECASE,
    ),
    re.compile(r"\bít\s+nhất\s+\d+\s*(?:phút|p)\s+trống\s+liền\b", re.IGNORECASE),
    re.compile(r"\bưu\s+tiên\s+sau\s+\d{1,2}\s*(?:h|:|g)\s*\d{0,2}\b", re.IGNORECASE),
)


def _requests_default_availability(text: str | None) -> bool:
    if not text or not text.strip():
        return False
    if _UF1_DEFAULT_AVAIL_EXCLUDE_RE.search(text):
        return False
    return bool(_UF1_DEFAULT_SCHED_RE.search(text))


def _shift_hhmm_plus_12h(hhmm: str | None) -> str | None:
    if not hhmm or ":" not in hhmm:
        return hhmm
    parts = hhmm.split(":", 1)
    try:
        hh = int(parts[0])
        mm = int(parts[1])
    except ValueError:
        return hhmm
    if 1 <= hh <= 11 and 0 <= mm <= 59:
        return f"{hh + 12:02d}:{mm:02d}"
    return hhmm


_UF1_DURATION_WORD_MAP: dict[str, int] = {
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
_UF1_DURATION_NUM_PAT = r"\d+|mười\s+một|mười\s+hai|một|hai|ba|bốn|tư|năm|sáu|bảy|bẩy|tám|chín|mười"
_UF1_TIENG_NON_DURATION_FOLLOWERS = (
    r"rưỡi|anh|việt|nhật|pháp|trung|hàn|đức|nga|tây|hoa|bồ|ý|thái|lào|khmer|ả|"
    r"động|nổ|chuông|còi|vang|sấm|sét"
)
_UF1_DURATION_CLOCK_PREFIX_RE = re.compile(
    rf"(?:{_UF1_DURATION_NUM_PAT})\s*(?:giờ|h|g|:)\s*(?:(?:kém|hơn)\s*)?$",
    re.IGNORECASE,
)


def _parse_uf1_duration_num(token: str) -> int | None:
    cleaned = " ".join(token.strip().lower().split())
    if cleaned.isdigit():
        return int(cleaned)
    return _UF1_DURATION_WORD_MAP.get(cleaned)


def _extract_explicit_duration_minutes(text: str | None) -> int | None:
    """Trích thời lượng tường minh (1..960 phút) từ câu nói hoặc văn bản đã qua ITN."""
    if not text or not text.strip():
        return None
    normalized = normalize_vietnamese_transcript(text).strip().lower()
    for candidate_text in (text.strip().lower(), normalized):
        minutes: int | None = None
        if re.search(r"\bnửa\s+(?:tiếng|giờ)\b", candidate_text):
            minutes = 30
        elif m_dec := re.search(
            r"(?<!\d)(\d+)[.,](\d+)\s*(?:tiếng(?:\s+đồng\s+hồ)?|giờ\s+đồng\s+hồ)"
            rf"(?!\s+(?:{_UF1_TIENG_NON_DURATION_FOLLOWERS})\b)\b",
            candidate_text,
        ):
            minutes = int(round(float(f"{m_dec.group(1)}.{m_dec.group(2)}") * 60))
        elif m_half_hr := re.search(
            rf"\b(?:(?P<num>{_UF1_DURATION_NUM_PAT})\s+)?tiếng\s+rưỡi"
            rf"(?!\s+(?:anh|việt|nhật|pháp|trung|hàn|đức|nga)\b)\b",
            candidate_text,
        ):
            raw_num = m_half_hr.group("num")
            n_val = _parse_uf1_duration_num(raw_num) if raw_num else 1
            if n_val is not None:
                minutes = n_val * 60 + 30
        elif m_tieng := re.search(
            rf"(?<![\d.,])\b(?P<num>{_UF1_DURATION_NUM_PAT})\s*tiếng(?:\s+đồng\s+hồ)?"
            rf"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b)?(?!\s*(?:{_UF1_TIENG_NON_DURATION_FOLLOWERS})\b)",
            candidate_text,
        ):
            n_val = _parse_uf1_duration_num(m_tieng.group("num"))
            if n_val is not None:
                extra_m = int(m_tieng.group("mins")) if m_tieng.group("mins") else 0
                minutes = n_val * 60 + extra_m
        elif m_gio_dh := re.search(
            rf"\b(?P<num>{_UF1_DURATION_NUM_PAT})\s*giờ\s+đồng\s+hồ"
            r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b)?",
            candidate_text,
        ):
            n_val = _parse_uf1_duration_num(m_gio_dh.group("num"))
            if n_val is not None:
                extra_m = int(m_gio_dh.group("mins")) if m_gio_dh.group("mins") else 0
                minutes = n_val * 60 + extra_m
        elif m_gio_ctx := re.search(
            r"\b(?:làm(?:\s+được)?|rảnh(?:\s+được)?|kéo\s+dài|trong(?:\s+vòng)?|khoảng|tầm|cỡ)\s+"
            rf"(?P<num>{_UF1_DURATION_NUM_PAT})\s*giờ"
            r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b|\s+(?P<ruoi>rưỡi)\b|\b(?!\s*(?:\d|rưỡi\b)))"
            r"(?!\s*(?:[-–~:]|(?:\d|h|p|phút|sáng|trưa|chiều|tối|đêm|khuya|kém|hơn|đến|tới)\b))",
            candidate_text,
        ):
            n_val = _parse_uf1_duration_num(m_gio_ctx.group("num"))
            if n_val is not None:
                extra_m = 30 if m_gio_ctx.group("ruoi") else (
                    int(m_gio_ctx.group("mins")) if m_gio_ctx.group("mins") else 0
                )
                minutes = n_val * 60 + extra_m
        else:
            for m_min in re.finditer(r"(?<!\d)(\d+)\s*(?:phút|p)\b", candidate_text):
                if _UF1_DURATION_CLOCK_PREFIX_RE.search(candidate_text[: m_min.start()]):
                    continue
                minutes = int(m_min.group(1))
                break
        if minutes is not None and 1 <= minutes <= 960:
            return minutes
    return None


def _fold_vietnamese_ascii(token: str) -> str:
    decomposed = unicodedata.normalize("NFD", token.replace("đ", "d").replace("Đ", "d"))
    return "".join(ch for ch in decomposed if unicodedata.category(ch) != "Mn")


def _content_word_tokens(text: str) -> set[str]:
    normalized = unicodedata.normalize("NFC", text).lower()
    alpha_tokens = _ALPHA_WORD_RE.findall(normalized)
    filtered = {
        _fold_vietnamese_ascii(tok)
        for tok in alpha_tokens
        if tok not in _VI_FUNCTION_STOPWORDS and len(tok) >= 2
    }
    if filtered:
        return filtered
    if alpha_tokens:
        single_alpha = {
            _fold_vietnamese_ascii(tok)
            for tok in alpha_tokens
            if tok not in _VI_FUNCTION_STOPWORDS and len(tok) >= 1
        }
        return single_alpha or {_fold_vietnamese_ascii(tok) for tok in alpha_tokens}
    raw_tokens = _TOKEN_RE.findall(normalized)
    return {_fold_vietnamese_ascii(tok) for tok in raw_tokens if len(tok) >= 2}

# UF2: giới hạn lượng phần con trong phạm vi đã xác nhận của người dùng.
_UF2_RATIONALE_LIMIT = 160
_UF2_DIGITS = r"\d+(?:[.,]\d+)?"
_UF2_NUMBER_WORDS = (
    r"(?:một|hai|ba|bốn|năm|sáu|bảy|bẩy|tám|chín)\s+(?:trăm|nghìn|ngàn|triệu|tỷ)|"
    rf"{_SCOPE_CARDINAL_NUM_PAT}|nửa|vài|mấy|hàng\s+(?:chục|trăm|nghìn|ngàn)"
)
_UF2_NUMBER_RE = re.compile(
    r"\btrang\s+(?P<first>\d+)\s*(?:đến|tới|[-–—])\s*(?:hết\s+)?(?:trang\s+)?"
    r"(?P<last>\d+)\b(?![.,]\d)|"
    rf"(?<!\w)(?:{_UF2_DIGITS}|(?:{_UF2_NUMBER_WORDS})(?!\w))", re.IGNORECASE
)
_UF2_NON_COUNT_RE = re.compile(
    r"\b(?:(?:vật|đầu|tâm|riêng|công|văn|tương)\s+tư|"
    r"tư\s+(?:vấn|duy|liệu|pháp)|cùng\s+một|ba\s+mẹ|"
    r"năm\s+(?:tài\s+chính|nay|ngoái)|(?:hằng|hàng|cuối|đầu|mỗi)\s+năm)\b",
    re.IGNORECASE,
)
_UF2_DURATION_RE = re.compile(
    rf"(?<!\w)(?P<number>{_UF2_DIGITS}|(?:{_UF2_NUMBER_WORDS})(?=\s))\s*"
    r"(?P<unit>giờ|tiếng|h|phút|p|giây)(?![^\W\d_])"
    r"(?:\s*(?P<extra>\d{1,2})(?:\s*(?:phút|p)\b)?|\s+(?P<half>rưỡi)\b)?",
    re.IGNORECASE,
)
_UF2_BUFFER_RE = re.compile(
    r"\b(?:k[\s_-]*buffer|\w*buffer\w*|đệm|hệ\s+số|phần\s+trăm|"
    r"thời\s+gian\s+(?:dự\s+phòng|nghỉ)|cộng\s+thêm|đã\s+nhân)\b|%",
    re.IGNORECASE,
)
_UF2_SOURCE_FACT_RE = re.compile(
    r"\b(?:ưu\s+đãi|khuyến\s+m[ãạ]i|chiết\s+khấu|giảm\s+giá|"
    r"(?:chuyến\s+đi|lần|kỳ|đợt)\s+trước(?:\s+đó)?|đã\s+được\s+(?:phê\s+)?duyệt)\b",
    re.IGNORECASE,
)
_UF2_UNIT_RE = re.compile(rf"\s*({_SCOPE_UNIT_PAT}|[^\W\d_]+)\b", re.IGNORECASE)
# Phân biệt số thứ tự "chương 3" với số lượng "3 chương".
_UF2_CHAPTER_LABEL = "số thứ tự chương"
_UF2_CHAPTER_PREFIX_RE = re.compile(r"\bchương\s+(?:(?:thứ|số)\s+)?$", re.IGNORECASE)
_UF2_CHAPTER_JOIN_RE = re.compile(r"\s*(?:,|và|đến|tới|[-–—])\s*", re.IGNORECASE)
_UF2_EMPTY_CHAPTER_PAIR_RE = re.compile(r"\bchương\s+(?:và|đến|tới)\s+chương\b", re.IGNORECASE)
_UF2_SENTENCE_BREAK_RE = re.compile(r"[!?;]+|(?<!\d)\.(?=\s|$)|(?<=\d)\.(?!\d)")
_UF2_LIMIT_PREFIX_RE = re.compile(
    r"\b(?:tối\s+(?:thiểu|đa)|(?:ít|nhiều)\s+(?:nhất|hơn)|"
    r"không\s+(?:quá|dưới|trên|vượt\s+quá))(?:\s+là)?\s*[:=]?\s*$",
    re.IGNORECASE,
)
_UF2_DURATION_QUALIFIER_RE = re.compile(
    r"\b(?:ít nhất|tối thiểu|tối đa|hơn|dưới|dao động|mỗi|đến|tới)\s*$"
    r"|^\s*(?:(?:cho |trên )?mỗi\b|/)",
    re.IGNORECASE,
)
_UF2_GENERIC_WORDS = frozenset(
    token
    for word in (
        "dành ước lượng thời phút giờ tiếng giây gốc khoảng dùng mất đủ cần nhiều "
        "bước việc công khó phức tạp chiếm phần chính tiếp theo thực hiện hoàn thành "
        "hay lý do phù hợp trung bình dự kiến làm kỹ tập trung hiệu quả lượng"
    ).split()
    for token in (word, _fold_vietnamese_ascii(word))
)
_UF2_WORK_FACTORS = (
    (r"\b(?:so sánh|đối chiếu|chênh lệch|dự toán|ngân sách)\b", "đối chiếu các phương án và kiểm tra chênh lệch"),
    (r"\b(?:sổ tay|lỗi sai)\b", "phân loại lỗi và ghi dấu hiệu nhận biết"),
    (r"\b(?:lịch đăng|lịch nội dung)\b", "chia chủ đề theo kênh và rà thứ tự đăng"),
    (r"\b(?:chọn ảnh|danh sách ảnh)\b", "đối chiếu ảnh với chủ đề và sắp thứ tự"),
    (r"\b(?:luyện|tập thử|diễn tập)\b", "tập thử và chỉnh chỗ chuyển ý"),
    (r"\b(?:kiểm thử|chạy thử|demo|chạy lại)\b", "chạy thử và rà kết quả"),
    (r"\b(?:slide|trình chiếu|bố cục)\b", "chọn nội dung và cân đối bố cục"),
    (r"\b(?:bảng|tệp|dữ liệu|số liệu)\b", "sắp xếp thông tin và rà tính nhất quán"),
    (r"\b(?:bài tập|đề thi|lời giải)\b", "lập lời giải và kiểm tra cách làm"),
    (r"\btóm tắt\b", "chọn ý chính và diễn đạt ngắn gọn theo mạch nội dung"),
    (r"\b(?:ghi chú|gạch chân)\b", "xác định và đánh dấu các ý quan trọng"),
    (r"\bđọc\b", "đọc hiểu và kết nối các ý trong đoạn văn"),
    (r"\b(?:tài liệu|bản thảo|bản nháp|báo cáo|email|thư|đoạn)\b", "chọn ý, viết và đọc lại nội dung"),
    (r"\b(?:kiến trúc|sơ đồ|thiết kế)\b", "cân nhắc phương án và ghi lại các lựa chọn"),
    (r"\b(?:api|đăng nhập|xác thực|luồng)\b", "kết nối các thao tác và chạy thử luồng"),
    (r"\b(?:rà soát|kiểm tra|đánh giá)\b", "soát các chi tiết cần đạt và chỉnh chỗ chưa khớp"),
)


def _uf2_count_key(number: str, unit: str) -> tuple[str, str]:
    words = " ".join(number.lower().split())
    value = _parse_scope_cardinal_value(words)
    label = " ".join(unit.lower().split())
    if label == "slides":
        label = "slide"
    return (str(value) if value is not None else words.replace(",", "."), label)


def _uf2_quantity_matches(text: str) -> list[tuple[re.Match[str], tuple[str, str]]]:
    non_count_spans = [match.span() for match in _UF2_NON_COUNT_RE.finditer(text)]
    matches = []
    chapter_end: int | None = None
    for match in _UF2_NUMBER_RE.finditer(text):
        if any(start <= match.start() < end for start, end in non_count_spans):
            continue
        if match["first"]:
            # Giữ cả khoảng như một đơn vị, không hiểu số cuối là số trang cần đọc.
            matches.append((match, (f"{match['first']}–{match['last']}", "trang")))
            continue
        unit = _UF2_UNIT_RE.match(text, match.end())
        label = unit[1] if unit else ""
        # "chương 2 và 3" dùng chung danh từ. Không coi "10 trang" là số chương.
        follows_chapter = (
            chapter_end is not None
            and _UF2_CHAPTER_JOIN_RE.fullmatch(text, chapter_end, match.start())
            and not re.fullmatch(_SCOPE_UNIT_PAT, label, re.IGNORECASE)
            and not _UF2_DURATION_RE.match(text, match.start())
        )
        if _UF2_CHAPTER_PREFIX_RE.search(text, 0, match.start()) or follows_chapter:
            label = _UF2_CHAPTER_LABEL
            chapter_end = match.end()
        matches.append((match, _uf2_count_key(match.group(), label)))
    return matches


def _uf2_step_quantities(
    grounding: tuple[str, ...], title: str, expected_output: str
) -> set[tuple[str, str]]:
    """Chỉ mở rộng số lượng đã xác nhận bằng phần con kiểm chứng được của bước."""
    allowed: set[tuple[str, str]] = set()
    limits: dict[str, int] = {}
    bounds: set[tuple[int, int]] = set()
    named_chapters: set[str] = set()
    for source in grounding:
        for match, key in _uf2_quantity_matches(source):
            number, unit = key
            if unit == _UF2_CHAPTER_LABEL:
                named_chapters.add(number)
                continue
            if match["first"]:
                start, end = int(match["first"]), int(match["last"])
                if 0 < start <= end:
                    bounds.add((start, end))
                    allowed.add((str(end - start + 1), "trang"))
                else:
                    continue
            elif number.isdigit() and re.fullmatch(_SCOPE_UNIT_PAT, unit):
                limits[unit] = max(limits.get(unit, 0), int(number))
            allowed.add(key)

    # Khoảng gốc có thể bắt đầu ở trang khác 1. Không suy ra trang 1..N từ độ dài.
    if not bounds and "trang" in limits:
        bounds.add((1, limits["trang"]))
    if bounds:
        limits["trang"] = max(end - start + 1 for start, end in bounds)

    title_matches = _uf2_quantity_matches(title)
    output_matches = _uf2_quantity_matches(expected_output)
    # Giới hạn theo chương trong tiêu đề trước, rồi mới xét đầu ra của bước.
    # Danh sách chương do người dùng nêu cụ thể ưu tiên hơn tổng số chương.
    for matches in (title_matches, output_matches):
        chapters = {n for _, (n, unit) in matches if unit == _UF2_CHAPTER_LABEL}
        if chapters:
            for n in chapters:
                if n.isdigit() and int(n) > 0 and (
                    n in named_chapters if named_chapters else int(n) <= limits.get("chương", 0)
                ):
                    allowed.add((n, _UF2_CHAPTER_LABEL))
            break

    step = title_matches + output_matches
    spans = {(int(m["first"]), int(m["last"]), key) for m, key in step if m["first"]}
    if spans:
        # Khoảng trang cụ thể quyết định độ dài, không tin số khác trong đầu ra AI.
        limits.pop("trang", None)
        if len(spans) == 1:
            start, end, key = spans.pop()
            if any(lo <= start <= end <= hi for lo, hi in bounds):
                allowed.update({key, (str(end - start + 1), "trang")})

    # Tiêu đề được xét trước đầu ra. Không mở rộng số phút, mã số hay đơn vị tự do.
    for _, key in step:
        number, unit = key
        if number.isdigit() and 0 < int(number) < limits.get(unit, 0):
            allowed.add(key)
            limits.pop(unit)
    return allowed


def _uf2_rationale_numbers_match(
    rationale: str,
    estimated_base_seconds: int,
    quantities: set[tuple[str, str]],
) -> bool:
    duration_spans = []
    for match in _UF2_DURATION_RE.finditer(rationale):
        number, unit, extra, half = match.groups()
        numeric = _uf2_count_key(number, unit)[0]
        if not re.fullmatch(r"\d+(?:\.\d+)?", numeric):
            return False
        is_hours = unit.lower() in {"giờ", "tiếng", "h"}
        if (extra or half) and not is_hours:
            return False
        prefix = rationale[: match.start()].rstrip()
        suffix = rationale[match.end() :].lstrip()
        if _UF2_DURATION_QUALIFIER_RE.search(prefix) or _UF2_DURATION_QUALIFIER_RE.match(suffix):
            return False
        factor = 3600 if is_hours else (1 if unit.lower() == "giây" else 60)
        seconds = Decimal(numeric) * factor + (30 if half else int(extra or 0)) * 60
        if seconds != estimated_base_seconds:
            return False
        duration_spans.append(match.span())
    if len(duration_spans) > 1:
        return False
    for match, quantity in _uf2_quantity_matches(rationale):
        if any(start <= match.start() < end for start, end in duration_spans):
            continue
        if quantity not in quantities or not quantity[1]:
            return False
    return True


def _uf2_basis_words(text: str) -> set[str]:
    # Lọc trước khi bỏ dấu để không nhầm “hiểu” với “hiệu”, “cận” với “cần”.
    words = _ALPHA_WORD_RE.findall(unicodedata.normalize("NFC", text).lower())
    return {
        _fold_vietnamese_ascii(word)
        for word in words
        if len(word) >= 2 and word not in _VI_FUNCTION_STOPWORDS and word not in _UF2_GENERIC_WORDS
    }


def _uf2_output_excerpt(
    expected_output: str, quantities: set[tuple[str, str]], max_length: int
) -> str:
    excerpt = _UF2_SENTENCE_BREAK_RE.split(expected_output.strip(), maxsplit=1)[0]
    # Bỏ cả trích dẫn nếu xóa số sẽ để lại cụm như “tối thiểu bài tập”.
    # Bên gọi sẽ thử tiêu đề bước rồi mới dùng mô tả công việc chung.
    if any(_UF2_LIMIT_PREFIX_RE.search(excerpt, 0, m.start()) for m in _UF2_DURATION_RE.finditer(excerpt)):
        return ""
    excerpt = _UF2_DURATION_RE.sub("", excerpt)
    if _UF2_EMPTY_CHAPTER_PAIR_RE.search(excerpt):
        return ""
    for match, quantity in reversed(_uf2_quantity_matches(excerpt)):
        if not quantity[1] or quantity not in quantities:
            if quantity[1] in {"trang", _UF2_CHAPTER_LABEL} or _UF2_LIMIT_PREFIX_RE.search(
                excerpt, 0, match.start()
            ):
                return ""
            excerpt = excerpt[: match.start()] + excerpt[match.end() :]
    excerpt = " ".join(excerpt.split()).strip(" ,:;.!?-–—")
    if len(excerpt) > max_length:
        excerpt = excerpt[: max_length + 1].rsplit(" ", 1)[0].strip(" ,:;.!?-–—")
        if len(excerpt) > max_length:
            return ""
        excerpt += "…"
    return excerpt if not _UF2_BUFFER_RE.search(excerpt) else ""


def sanitize_uf2_estimation_rationale(
    rationale: str | None,
    *,
    title: str,
    expected_output: str,
    estimated_base_seconds: int,
    grounding: tuple[str, ...] = (),
) -> str:
    """Kiểm tra lý do ước lượng gốc và bổ sung cơ sở theo đầu ra khi AI thiếu dữ kiện."""
    quantities = _uf2_step_quantities(grounding, title, expected_output)
    known_facts = {fact for source in grounding for fact in _UF2_SOURCE_FACT_RE.findall(source.lower())}

    def has_unsupported_facts(text: str) -> bool:
        return any(fact not in known_facts for fact in _UF2_SOURCE_FACT_RE.findall(text.lower()))

    cleaned = " ".join((rationale or "").split())
    title_words = _uf2_basis_words(title)
    output_words = _uf2_basis_words(expected_output)
    basis_words = _uf2_basis_words(cleaned)
    if (
        0 < len(cleaned) <= _UF2_RATIONALE_LIMIT
        and _is_vietnamese_input(cleaned)
        and not _UF2_BUFFER_RE.search(cleaned)
        and not _UF2_EMPTY_CHAPTER_PAIR_RE.search(cleaned)
        and not has_unsupported_facts(cleaned)
        and not _UF2_SENTENCE_BREAK_RE.search(cleaned.rstrip(".!?"))
        and basis_words & (title_words | output_words)
        and len(basis_words - title_words) >= 2
        and _uf2_rationale_numbers_match(cleaned, estimated_base_seconds, quantities)
    ):
        return cleaned

    # Chọn thao tác theo đầu ra trước, dùng title nếu đầu ra không cho biết loại công sức.
    work = next(
        (
            factor
            for text in (expected_output, title)
            for pattern, factor in _UF2_WORK_FACTORS
            if re.search(pattern, text, re.IGNORECASE)
        ),
        "tạo kết quả và kiểm tra các chi tiết cần đạt",
    )
    prefix = f"Ước lượng theo công {work} cho đầu ra “"
    for text in (expected_output, title):
        excerpt = _uf2_output_excerpt(text, quantities, _UF2_RATIONALE_LIMIT - len(prefix) - 3)
        if excerpt and not has_unsupported_facts(excerpt):
            return f"{prefix}{excerpt}”."
    return f"Ước lượng theo công {work} ở mức đủ dùng."


_VI_DIACRITIC_RE = re.compile(
    r"[àáạảãâầấậẩẫăằắặẳẵèéẹẻẽêềếệểễìíịỉĩòóọỏõôồốộổỗơờớợởỡùúụủũưừứựửữỳýỵỷỹđ]",
    re.IGNORECASE,
)
_VI_ASCII_COMMON_WORDS: frozenset[str] = frozenset(
    {
        "lam",
        "viet",
        "hoc",
        "ranh",
        "ban",
        "toi",
        "sang",
        "chieu",
        "trua",
        "ngay",
        "mai",
        "mot",
        "tuan",
        "thu",
        "chu",
        "nhat",
        "han",
        "nop",
        "xong",
        "truoc",
        "sau",
        "tu",
        "den",
        "khong",
        "duoc",
        "giup",
        "minh",
        "can",
        "muon",
        "bao",
        "cao",
        "bai",
        "trang",
        "gio",
        "phut",
        "tieng",
        "nhung",
        "hoac",
        "nha",
        "nhe",
    }
)
_EN_CLARIFICATION_WORDS: frozenset[str] = frozenset(
    {
        "do",
        "does",
        "can",
        "you",
        "is",
        "are",
        "should",
        "would",
        "could",
        "please",
        "want",
        "keep",
        "provide",
        "specify",
        "what",
        "when",
        "which",
        "your",
        "the",
        "about",
        "this",
        "for",
        "with",
        "from",
        "to",
        "any",
        "additional",
        "time",
        "date",
        "scope",
        "task",
        "due",
        "window",
        "schedule",
        "deadline",
        "confirm",
        "clarify",
    }
)
_ASCII_WORD_RE = re.compile(r"[a-zA-Z]+")


def _is_predominantly_english(text: str) -> bool:
    """Nhận diện câu hỏi/thông báo chủ yếu bằng tiếng Anh, tránh dương tính giả với thuật ngữ ngắn."""
    if not text or not text.strip():
        return False
    normalized = unicodedata.normalize("NFC", text).strip()
    if _VI_DIACRITIC_RE.search(normalized):
        return False
    alpha_chars = [ch for ch in normalized if ch.isalpha()]
    if not alpha_chars:
        return False
    ascii_ratio = sum(ch.isascii() for ch in alpha_chars) / len(alpha_chars)
    if ascii_ratio < 0.85:
        return False
    matched_en = {
        w.lower()
        for w in _ASCII_WORD_RE.findall(normalized)
        if w.lower() in _EN_CLARIFICATION_WORDS
    }
    return len(matched_en) >= 2


def _has_vietnamese_diacritics(text: str) -> bool:
    return bool(_VI_DIACRITIC_RE.search(unicodedata.normalize("NFC", text)))


def _is_vietnamese_input(text: str) -> bool:
    """Kiểm tra đầu vào là tiếng Việt (có dấu tiếng Việt hoặc >= 2 từ tiếng Việt phổ biến)."""
    if not text or not text.strip():
        return False
    normalized = unicodedata.normalize("NFC", text).strip()
    if _VI_DIACRITIC_RE.search(normalized):
        return True
    if _is_predominantly_english(normalized):
        return False
    matched_vi = {
        w.lower()
        for w in _ASCII_WORD_RE.findall(normalized)
        if w.lower() in _VI_ASCII_COMMON_WORDS
    }
    return len(matched_vi) >= 2


def _is_degenerate_uf1_extraction(
    payload: LLMTaskExtractionPayload,
    user_input: str,
    previous_draft: LLMTaskExtractionPayload | None = None,
) -> bool:
    """Kiểm tra đầu ra UF1 suy biến (rỗng toàn bộ trên câu đủ nghĩa hoặc hỏi lại bằng tiếng Anh)."""
    _ = previous_draft
    has_core_field = bool(
        (payload.title and payload.title.strip())
        or (payload.content and payload.content.strip())
        or (payload.scope and payload.scope.strip())
        or payload.structured_free_windows
        or any(isinstance(s, str) and s.strip() for s in payload.free_time_slots)
        or payload.deadline is not None
        or payload.time_constraint is not None
    )
    if len(_content_word_tokens(user_input)) >= 4 and not has_core_field:
        return True
    if _is_vietnamese_input(user_input):
        if any(_is_predominantly_english(q) for q in payload.clarification_questions):
            return True
        for issue in payload.clarification_issues:
            if _is_predominantly_english(issue.message) or _is_predominantly_english(issue.question):
                return True
    return False


def _strip_time_clauses_from_scope(
    scope: str,
    window_pairs: set[tuple[str, str]] | None = None,
) -> str | None:
    stripped_any = False

    def _repl(match: re.Match[str]) -> str:
        nonlocal stripped_any
        s_norm = f"{int(match.group('sh')):02d}:{match.group('sm')}"
        e_norm = f"{int(match.group('eh')):02d}:{match.group('em')}"
        has_cue = bool(_I5_SCOPE_CUE_RE.search(match.group(0)))
        in_windows = bool(window_pairs and (s_norm, e_norm) in window_pairs)
        if has_cue or in_windows:
            stripped_any = True
            return " "
        return match.group(0)

    stripped = _I5_SCOPE_STRIP_SPAN_RE.sub(_repl, scope)
    if not stripped_any:
        return scope
    # Clean dangling clause separators left behind after removing time spans
    parts = [re.sub(r"\s{2,}", " ", p).strip() for p in re.split(r"[,;]+", stripped)]
    kept: list[str] = []
    for part in parts:
        cleaned = _I5_SCOPE_EDGE_JUNK_RE.sub("", part).strip()
        cleaned = re.sub(r"\s{2,}", " ", cleaned).strip()
        if cleaned:
            kept.append(cleaned)
    joined = ", ".join(kept)
    joined = _I5_SCOPE_EDGE_JUNK_RE.sub("", joined).strip()
    joined = re.sub(r"\s{2,}", " ", joined).strip()
    return joined or None

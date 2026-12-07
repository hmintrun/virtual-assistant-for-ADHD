"""Nhận diện chỉnh sửa/giữ trường, Zone-2 homophone và phân giải thời lượng UF1."""

from __future__ import annotations

import re
from datetime import date, datetime
from typing import Any

from app.schemas.common import (
    ClarificationIssue,
)
from app.schemas.draft import (
    TaskSummary,
)
from app.schemas.task import (
    ExtractedFreeWindowSchema,
)
from app.utils.temporal_parser import extract_temporal_anchors
from app.utils.vietnamese_itn import normalize_vietnamese_transcript

_UF1_QTY = (
    r"(?:\d+"
    r"|(?:hai|ba|bốn|năm|sáu|bảy|tám|chín)\s+mươi(?:\s+(?:mốt|hai|ba|tư|bốn|lăm|sáu|bảy|tám|chín))?"
    r"|mười(?:\s+(?:một|hai|ba|bốn|tư|lăm|năm|sáu|bảy|tám|chín))?"
    r"|một|hai|ba|bốn|tư|năm|sáu|bảy|tám|chín)"
)
_UF1_SCOPE_UNIT = (
    r"(?:trang|slide|chương|bài|mục|đề|endpoint|biểu\s+đồ|module|service|báo\s+cáo|video|file|phần)"
)

_FIELD_EXPLICIT_EDIT_PATTERNS: dict[str, re.Pattern[str]] = {
    "title": re.compile(
        r"(?:đổi|sửa|chỉnh|cập\s+nhật|đặt\s+lại|thay(?:\s+đổi)?)\s+(?:lại\s+)?(?:tiêu\s+đề|tên|title)"
        r"|tiêu\s+đề\s+mới",
        re.IGNORECASE,
    ),
    "description": re.compile(
        r"(?:đổi|sửa|chỉnh|cập\s+nhật|thay(?:\s+đổi)?)\s+(?:lại\s+)?(?:nội\s+dung|mô\s+tả|description|công\s+việc)",
        re.IGNORECASE,
    ),
    "goal": re.compile(
        r"(?:đổi|sửa|chỉnh|cập\s+nhật|thay(?:\s+đổi)?)\s+(?:lại\s+)?(?:mục\s+tiêu|goal)",
        re.IGNORECASE,
    ),
    "scope": re.compile(
        r"(?:đổi|sửa|chỉnh|cập\s+nhật|tăng|giảm|thêm|bớt|thay(?:\s+đổi)?)\s+"
        r"(?:lại\s+|sang\s+|thành\s+|lên\s+|xuống\s+)?"
        r"(?:phạm\s+vi|scope|đầu\s+ra|(?:số\s+)?(?:trang|slide|chương|bài|đề)"
        r"|" + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT + r"\b)"
        r"|phạm\s+vi\s+(?:mới|là|thành)"
        r"|(?:làm|viết|soạn)\s+" + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT
        + r"\b[^.!?\n]{0,30}\bthay\s+vì\b"
        r"|(?:thầy|cô|sếp|nhóm)\s+yêu\s+cầu.*\b(?:trang|slide|chương|bài|đề|module|service)\b",
        re.IGNORECASE,
    ),
    "time_constraint": re.compile(
        r"(?:đổi|sửa|chỉnh|cập\s+nhật|lùi|dời|nới|gia\s+hạn|thay(?:\s+đổi)?)\s+(?:lại\s+)?(?:hạn(?:\s+chót)?|deadline|thời\s+hạn|ngày\s+nộp|giờ\s+nộp|mốc|thời\s+gian)"
        r"|(?:lùi|dời|nới|đổi)\s+(?:lại\s+)?(?:sang|thành|tới|đến)\s+(?:\d{1,2}\s*(?:h|:|g|giờ)|ngày\s+mai|mai|mốt|thứ\s*(?:hai|ba|tư|năm|sáu|bảy|[2-7])|chủ\s*nhật|tuần\s+sau|cuối\s+tuần|(?:ngày\s+)?\d{1,2}/\d{1,2})"
        r"|(?:hạn\s+chót|deadline|thời\s+hạn)\s+(?:mới|đổi|sang|thành|lại)",
        re.IGNORECASE,
    ),
    "availability": re.compile(
        r"(?:đổi|sửa|chỉnh|cập\s+nhật|thêm|bớt|xóa|bỏ|thay(?:\s+đổi)?|mở\s+thêm)\s+(?:lại\s+)?(?:giờ\s+(?:rảnh|rãnh)|khung\s+giờ|lịch\s+(?:rảnh|rãnh)|lịch\s+học|lịch\s+làm|ngoại\s+lệ)"
        r"|\b(?:rảnh|rãnh|bận)\b.*(?:\d{1,2}\s*(?:h|:|g|giờ)|cả\s+ngày|cuối\s+tuần|hằng\s+ngày|mỗi\s+ngày|thứ\s*(?:hai|ba|tư|năm|sáu|bảy|[2-7])|chủ\s*nhật)"
        r"|(?:dùng|theo|lấy|áp\s+dụng)\s+(?:lại\s+)?(?:khung\s+)?(?:lịch|giờ(?:\s+(?:rảnh|rãnh))?)\s+mặc\s+định",
        re.IGNORECASE,
    ),
}

_DEFAULT_AVAIL_REQUEST_RE = re.compile(
    r"(?:dùng|sử\s+dụng|lấy|áp\s+dụng|theo|giống)\s+(?:lại\s+)?(?:khung\s+)?(?:lịch|giờ(?:\s+(?:rảnh|rãnh))?)\s+mặc\s+định"
    r"|(?:(?:khung\s+)?(?:lịch|giờ(?:\s+(?:rảnh|rãnh))?))\s+mặc\s+định\s+(?:của\s+(?:mình|tôi)|đã\s+lưu|nhé|nha|đi)",
    re.IGNORECASE,
)
_DEFAULT_AVAIL_EXCLUDE_RE = re.compile(
    r"giữ\s+nguyên|chỉ\s+dùng\s+cho|không\s+(?:dùng|lấy|đụng|đổi).*mặc\s+định",
    re.IGNORECASE,
)

_UF1_NEGATED_EDIT_RE = re.compile(r"\b(?:không|đừng|chưa)(?:\s+(?:cần|muốn))?\s*$", re.IGNORECASE)
_UF1_KEEP_FIELD_RE = re.compile(r"\bgiữ\s+nguyên\s*$", re.IGNORECASE)
_UF1_KEEP_CURRENT_RE = re.compile(
    r"\bgiữ\s+(?:nguyên|như\s+cũ|hiện\s+tại|(?:cái|giờ|lịch|khung)\s+cũ"
    r"|lại(?:\s+(?:cái|giá\s+trị|mức|bản))?(?:\s+(?:cũ|hiện\s+tại)|(?=\s*[.!?,;\n]|$))"
    r"|giá\s+trị\s+(?:cũ|hiện\s+tại)"
    r"|(?:lại\s+)?(?:tiêu\s+đề|nội\s+dung|mô\s+tả|mục\s+tiêu|phạm\s+vi|đầu\s+ra|thời\s+gian|hạn(?:\s+chót)?|deadline|giờ\s+rảnh|lịch\s+rảnh|khung\s+giờ)\s+(?:cũ|hiện\s+tại))\b"
    r"|\bđể\s+(?:nguyên|như\s+cũ)\b"
    r"|\b(?:không|khỏi|thôi|đừng)\s+(?:(?:cần|muốn)\s+)?(?:đổi|sửa|chỉnh|cập\s+nhật|thay(?:\s+đổi)?)(?:\s+(?:nữa|lại|thêm))?\b",
    re.IGNORECASE,
)
_UF1_ACCEPT_PROPOSAL_RE = re.compile(
    r"\b(?:(?:đồng\s+ý|áp\s+dụng|chấp\s+nhận|dùng|lấy|chốt|sửa|đổi)\s+(?:(?:lại|theo|với)\s+)?(?:(?:cái|giờ|lịch|khung)\s+)?đề\s+xuất"
    r"|(?:áp\s+dụng|dùng|lấy|chốt|chọn)\s+(?:cái|giờ|lịch|khung|bản|phương\s+án)\s+mới"
    r"|(?:đồng\s+ý|chấp\s+nhận|áp\s+dụng)\s+(?:(?:đổi|sửa|lấy|dùng)\s+)?(?:giờ(?:\s+rảnh)?|lịch(?:\s+rảnh)?|khung\s+giờ|thời\s+gian|hạn(?:\s+chót)?|deadline|tiêu\s+đề|nội\s+dung|mô\s+tả|mục\s+tiêu|phạm\s+vi|scope)"
    r"|(?:sửa|đổi)\s+(?:đi|luôn|nhé|nha))\b"
    r"|^\s*(?:ok(?:ie)?|đồng\s+ý|chấp\s+nhận)(?:\s+(?:sửa|đổi|luôn|nhé|nha|với\s+đề\s+xuất))*\s*[.!]*\s*$",
    re.IGNORECASE,
)
_UF1_ACCEPT_BARE_RE = re.compile(
    r"\b(?:ok(?:ie)?|đồng\s+ý|chấp\s+nhận)(?:\s+(?:sửa|đổi|luôn|nhé|nha))?\b",
    re.IGNORECASE,
)
_UF1_ACCEPT_UNRELATED_TOPIC_RE = re.compile(
    r"\b(?:trích\s+dẫn|ghi\s+chú|chuẩn|format|mẫu|apa|ieee)\b",
    re.IGNORECASE,
)
_UF1_NEGATED_ACCEPT_RE = re.compile(
    r"\b(?:không|chưa|đừng|thôi|khỏi|từ\s+chối)(?:\s+(?:cần|muốn|nên|thể))?\s+(?:đồng\s+ý|áp\s+dụng|chấp\s+nhận|dùng|lấy|chốt|sửa|đổi)\b",
    re.IGNORECASE,
)
_UF1_KEEP_ALL_RE = re.compile(r"\b(?:tất\s+cả|toàn\s+bộ|cả\s+hai|hết)\b", re.IGNORECASE)
_UF1_FIELD_MENTION_PATTERNS: dict[str, re.Pattern[str]] = {
    "title": re.compile(r"\b(?:tiêu\s+đề|tên|title)\b", re.IGNORECASE),
    "description": re.compile(r"\b(?:nội\s+dung|mô\s+tả|description|công\s+việc)\b", re.IGNORECASE),
    "goal": re.compile(r"\b(?:mục\s+tiêu|goal)\b", re.IGNORECASE),
    "scope": re.compile(r"\b(?:phạm\s+vi|scope|đầu\s+ra)\b", re.IGNORECASE),
    "time_constraint": re.compile(
        r"\b(?:thời\s+gian|hạn(?:\s+chót)?|deadline|thời\s+hạn|ngày\s+nộp|giờ\s+nộp)\b",
        re.IGNORECASE,
    ),
    "availability": re.compile(
        r"\b(?:giờ\s+rảnh|khung\s+giờ|lịch\s+rảnh|lịch\s+học|lịch\s+làm|ngoại\s+lệ|availability)\b",
        re.IGNORECASE,
    ),
}
_UF1_SCOPE_CHOICE_RE = re.compile(
    r"\b(?:chưa\s+(?:chốt|quyết\s+định|chọn)(?:\s+được)?\s+(?:phạm\s+vi|đầu\s+ra)"
    r"|(?:hai|ba|2|3|các)\s+phương\s+án\s+(?:đều\s+)?(?:đang\s+)?(?:để\s+ngỏ|chưa\s+chốt))\b",
    re.IGNORECASE,
)
_UF1_SCOPE_ALTERNATIVES_RE = re.compile(r"\b(?:hoặc|hay|phương\s+án)\b", re.IGNORECASE)
_UF1_SCOPE_UNDECIDED_RE = re.compile(
    r"\b(?:chưa\s+(?:chốt|quyết\s+định|chọn|biết)(?:\s+được)?|phân\s+vân"
    r"|(?:đang\s+)?cân\s+nhắc|lưỡng\s+lự|băn\s+khoăn"
    r"|(?:không\s+biết\s+)?nên\s+(?:làm|viết|soạn|chọn))\b",
    re.IGNORECASE,
)
_UF1_SCOPE_ALT_DELIVERABLE_RE = re.compile(
    r"\b" + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT
    + r"\b[^.!?\n]{0,45}\b(?:hoặc|hay|với|và)\b[^.!?\n]{0,45}\b"
    + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT + r"\b"
    + r"|\b(?:phương\s+án|đầu\s+ra|phạm\s+vi)\b[^.!?\n]{0,40}\b(?:hoặc|hay)\b",
    re.IGNORECASE,
)
_UF1_SCOPE_DISJUNCTIVE_DELIVERABLE_RE = re.compile(
    r"\b" + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT
    + r"\b[^.!?\n]{0,45}\b(?:hoặc|hay)\b[^.!?\n]{0,45}\b"
    + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT + r"\b"
    + r"|\b(?:phương\s+án|đầu\s+ra|phạm\s+vi)\b[^.!?\n]{0,40}\b(?:hoặc|hay)\b",
    re.IGNORECASE,
)
_UF1_SCOPE_UNIT_RE = re.compile(r"\b" + _UF1_SCOPE_UNIT + r"\b", re.IGNORECASE)
_UF1_SCOPE_CLASSIFIER_PAT = (
    r"(?:(?:báo\s+cáo|bài(?:\s+tập|\s+viết|\s+luận|\s+chi\s+tiết)?|"
    r"bản(?:\s+tóm\s+tắt|\s+nháp|\s+chi\s+tiết|\s+đầy\s+đủ)?|"
    r"tóm\s+tắt|tài\s+liệu|bộ|đề|phần)\s+){0,2}"
)
_UF1_SCOPE_SELECTION_RE = re.compile(
    r"(?:^|[.!?;\n,])\s*(?:(?:à|ờ|ừ|ừm|dạ|tôi|mình|em|anh|chị|nhóm|chúng\s+tôi|thôi|vậy|thế|ok|oke)\s+){0,4}"
    r"(?:chốt|chọn|quyết\s+định|lấy)\b"
    r"|(?:^|[.!?;\n,])\s*(?:(?:thôi|vậy|mình|tôi|em|anh|chị)\s+){0,2}(?:làm|viết|soạn|nộp)\s+"
    + _UF1_SCOPE_CLASSIFIER_PAT
    + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT + r"\b"
    r"|^\s*" + _UF1_SCOPE_CLASSIFIER_PAT
    + _UF1_QTY + r"\s+" + _UF1_SCOPE_UNIT
    + r"(?:\s+(?:word|pdf|powerpoint|ppt|pptx|excel|docs?|thuyết\s+trình))?"
    + r"\s*(?:(?:thôi|nhé|nha|đi|nhỉ|ạ|là\s+được|như\s+vậy)\s*){0,2}[.!]?$"
    r"|\bphương\s+án\s+(?:" + _UF1_QTY + r"|đầu(?:\s+tiên)?|thứ\s+(?:nhất|hai|ba)|sau|cuối)\b",
    re.IGNORECASE,
)
_UF1_SCOPE_QUALITATIVE_SELECTION_RE = re.compile(
    r"(?:^|[.!?;\n,])\s*(?:(?:à|ờ|ừ|ừm|dạ|thôi|vậy|thế|mình|tôi|em|anh|chị|nhóm|chúng\s+tôi|ok|oke)\s+){0,4}"
    r"(?:làm|viết|soạn|nộp|lấy|theo)\s+"
    r"(?:bản|bài|phần|phương\s+án|báo\s+cáo|slide)\s+"
    r"(?:tóm\s+tắt|chi\s+tiết|đầy\s+đủ|ngắn(?:\s+gọn)?|dài|nháp|chính\s+thức)\b",
    re.IGNORECASE,
)
_UF1_TITLE_CONFIRM_PHRASE_RE = re.compile(
    r"\b(?:đúng(?:\s+rồi)?|xác\s+nhận|chuẩn(?:\s+rồi)?|đồng\s+ý)\b.*\b(?:tên|tiêu\s+đề|title)\b"
    r"|\b(?:tên|tiêu\s+đề|title)\b.*\b(?:đúng|chuẩn|ok|oke|giữ)\b",
    re.IGNORECASE,
)
_UF1_DISJUNCTION_TOKEN_RE = re.compile(r"\b(?:hoặc|hay)\b", re.IGNORECASE)
_UF1_NEGATED_CLAUSE_PREFIX_RE = re.compile(
    r"\b(?:không|khỏi|bỏ|trừ|chứ\s+không)\b[^.!?,;\n]{0,30}$",
    re.IGNORECASE,
)
_UF1_ZONE2_HANG_DEADLINE_TARGET_PAT = (
    r"(?:chót\b|tối\b|sáng\b|trưa\b|chiều\b|đêm\b|khuya\b|"
    r"thứ\s*(?:[2-7]|hai|ba|tư|bốn|năm|lăm|sáu|bảy|bẩy)\b|"
    r"chủ\s+nhật\b|cn\b|cuối\s+tuần\b|mai\b|mốt\b|hôm\s+nay\b|"
    r"ngày\s+(?:\d{4}-\d{1,2}-\d{1,2}|"
    r"\d{1,2}(?![:\dhHgG])(?!\s*(?:giờ|tiếng|phút|p|trang|bài|slide|câu|lần)\b)|"
    r"(?:mai|mốt|hai|ba|tư|bốn|năm|lăm|sáu|bảy|bẩy|tám|chín|mười)\b"
    r"(?!\s*(?:tiếng|giờ|phút|trang|bài|slide|câu|lần)\b))|"
    r"\d{1,2}(?:[/:hHg]|\s*giờ\b))"
)
_UF1_ZONE2_HOMOPHONE_RE = re.compile(
    r"(?<!cuộc\s)(?<!lịch\s)(?<!buổi\s)(?<!đi\s)(?<!có\s)"
    r"(?:\bhẹn\b(?!\s+(?:hò|khám|ăn|chơi|nhau|đi\s+(?:chơi|ăn|uống|cà\s+phê))\b)"
    r"|\bhạng\b(?!\s+(?:mục|nhất|nhì|ba|tư|bốn|năm|sáu|bảy|bẩy|tám|chín|mười|bét|\d+(?![/\-:hHgG]))\b)"
    r"|\bhảng\b"
    r"|\bhản\b"
    r"|\bháng\b"
    r"|\bhãng\b(?!\s+(?:xe|hàng\s+không|công\s+nghệ|sản\s+xuất|phim|tàu|máy|điện\s+thoại)\b)"
    r"|\bhán\b"
    rf"|\bhàng\b(?=\s+{_UF1_ZONE2_HANG_DEADLINE_TARGET_PAT}))",
    re.IGNORECASE,
)
_UF1_ZONE2_HOMOPHONE_PREFIX_EXCLUDE_RE = re.compile(
    r"\b(?:cuộc|lịch|buổi|đi|có|đặt|lỡ|trễ|hủy|dời|xếp|thứ|đạt)\s+$",
    re.IGNORECASE,
)
_UF1_ZONE2_GIO_PREFIX_RE = re.compile(r"(?<!\w)giờ\s+$", re.IGNORECASE)
_UF1_ZONE2_CLOCK_HOUR_BEFORE_GIO_RE = re.compile(
    r"(?<!\w)(?:\d{1,2}|không|một|hai|ba|bốn|tư|năm|sáu|bảy|bẩy|tám|chín|"
    r"mười(?:\s+(?:một|hai|ba|bốn|tư|lăm|năm|sáu|bảy|bẩy|tám|chín))?|"
    r"hai\s+(?:mươi(?:\s+(?:mốt|một|hai|ba|bốn|tư))?|mốt|hai|ba|tư|bốn))\s+$",
    re.IGNORECASE,
)
_UF1_ZONE2_VARIANT_PREFIX_EXCLUDE_RES: dict[str, re.Pattern[str]] = {
    "hãng": re.compile(
        r"\b(?:của|cùng|tên|những|các|nhiều|theo|một|vài|bên|phía|từ|do)\s+$",
        re.IGNORECASE,
    ),
    "hán": re.compile(
        r"\b(?:tiếng|chữ|nhà|học|môn|từ|lớp)\s+$",
        re.IGNORECASE,
    ),
    "hàng": re.compile(
        r"\b(?:khách|cửa|nhà|đặt|giao|bán|nhập|xuất|đơn|mặt|ngân|xếp|kệ|kho|gian|"
        r"hóa|tồn|chuyến|lô|mẫu|tiền|mua|ship|nhận|trả|kiểm)\s+$",
        re.IGNORECASE,
    ),
}
_UF1_ZONE2_HOMOPHONE_CHOT_RE = re.compile(
    r"\b(?:hẹn|hạng|hảng|hãng|hàng|hản|háng|hán)\s+chót\b",
    re.IGNORECASE,
)


def _is_zone2_homophone_prefix_excluded(token: str, prefix: str) -> bool:
    """Kiểm tra tiền tố loại trừ cho biến thể đồng âm Zone 2 (base + guard riêng theo từ)."""
    if _UF1_ZONE2_HOMOPHONE_PREFIX_EXCLUDE_RE.search(prefix):
        return True
    gio_match = _UF1_ZONE2_GIO_PREFIX_RE.search(prefix)
    if gio_match is not None and not _UF1_ZONE2_CLOCK_HOUR_BEFORE_GIO_RE.search(
        prefix[: gio_match.start()]
    ):
        return True
    variant_re = _UF1_ZONE2_VARIANT_PREFIX_EXCLUDE_RES.get(token.strip().lower())
    if variant_re is not None and variant_re.search(prefix):
        return True
    return False


def _find_zone2_homophone_match(text: str) -> re.Match[str] | None:
    """Tìm khớp đầu tiên hợp lệ của biến thể đồng âm 'hạn' sau khi áp guard tiền tố/hậu tố."""
    for hit in _UF1_ZONE2_HOMOPHONE_RE.finditer(text):
        if not _is_zone2_homophone_prefix_excluded(hit.group(0), text[: hit.start()]):
            return hit
    return None


_UF1_ZONE2_MEETING_CONTEXT_RE = re.compile(
    r"\b(?:gặp|với|bác\s+sĩ|nha\s+sĩ|khách(?:\s+hàng)?|(?:gặp|với|hẹn)\s+bạn|"
    r"đi\s+(?:chơi|ăn|uống|cà\s+phê)|nhóm|phỏng\s+vấn|đối\s+tác|thầy|cô|họp)\b",
    re.IGNORECASE,
)
_UF1_ZONE2_MEETING_CLARIFY_RE = re.compile(
    r"\b(?:buổi\s+hẹn|cuộc\s+hẹn|lịch\s+hẹn|không\s+phải\s+hạn(?:\s+chót)?|chỉ\s+là\s+(?:buổi\s+)?hẹn|hẹn\s+(?:đi\s+(?:chơi|ăn|uống|cà\s+phê)|bạn|hò|khám))\b",
    re.IGNORECASE,
)


def _is_zone2_meeting_clarification_response(text: str | None) -> bool:
    """Nhận diện phản hồi Turn 2 bác bỏ đồng âm 'hẹn/hạng' là cuộc hẹn chứ không phải hạn chót."""
    if not text or not text.strip():
        return False
    return bool(
        _UF1_ZONE2_MEETING_CONTEXT_RE.search(text)
        or _UF1_ZONE2_MEETING_CLARIFY_RE.search(text)
    )


def _is_spurious_zone2_homophone_window(window: ExtractedFreeWindowSchema | dict[str, Any]) -> bool:
    """Nhận diện cửa sổ mơ hồ giả sinh từ cụm đồng âm 'hạn' không có giờ cụ thể và không nêu 'rảnh'."""
    if isinstance(window, dict):
        is_ambig = bool(window.get("is_ambiguous"))
        start_loc = window.get("start_local")
        end_loc = window.get("end_local")
        is_excl = bool(window.get("is_excluded"))
        raw_phrase = str(window.get("raw_phrase") or "")
    else:
        is_ambig = bool(window.is_ambiguous)
        start_loc = window.start_local
        end_loc = window.end_local
        is_excl = bool(window.is_excluded)
        raw_phrase = str(window.raw_phrase or "")
    if not is_ambig or start_loc is not None or end_loc is not None or is_excl:
        return False
    if not raw_phrase.strip() or re.search(r"\b(?:rảnh|rãnh)\b", raw_phrase, re.IGNORECASE):
        return False
    return _find_zone2_homophone_match(raw_phrase) is not None

def _has_unnegated_disjunction(text: str) -> bool:
    """Kiểm tra câu còn chứa liên từ phân vân ``hay`` / ``hoặc`` không đứng sau phủ định."""
    if not text or not text.strip():
        return False
    for match in _UF1_DISJUNCTION_TOKEN_RE.finditer(text):
        prefix = text[max(0, match.start() - 35) : match.start()]
        if not _UF1_NEGATED_CLAUSE_PREFIX_RE.search(prefix):
            return True
    return False


_UF1_EXPLICIT_DEADLINE_MARKER_RE = re.compile(
    r"\b(?:hạn(?:\s+chót)?|deadline|"
    r"nộp(?:\s+(?:bài|trước|vào|lúc|ngày|hôm|mai|mốt|thứ|cuối|\d))|chậm\s+nhất|"
    r"(?:hoàn\s+thành|xong)\s+(?:trước|trong|vào|đến)|"
    r"trước\s+(?:ngày|thứ|chủ\s+nhật|cn|lúc|\d{1,2}))\b",
    re.IGNORECASE,
)


def _has_explicit_deadline_marker(text: str) -> bool:
    """Trả về True nếu câu nói có từ khóa hạn chót tường minh (khác đồng âm ``hẹn``/``hạng``)."""
    return bool(text and _UF1_EXPLICIT_DEADLINE_MARKER_RE.search(text))

def _detect_zone2_deadline_confirmation_issue(
    text: str,
    *,
    timezone_name: str,
    reference_now: datetime,
) -> ClarificationIssue | None:
    """Zone 2 Medium Confidence Check: phát hiện ``hẹn``/``hạng`` nghi đồng âm ``hạn`` đi kèm mốc ngày/thứ/giờ."""
    if not text or not text.strip():
        return None
    norm_text = normalize_vietnamese_transcript(text)
    if not norm_text or not norm_text.strip():
        return None

    anchors = extract_temporal_anchors(
        norm_text,
        reference_now=reference_now,
        timezone=timezone_name,
    )
    if not anchors:
        return None

    clause_sep_re = re.compile(r"[,;.!?\n]+")
    unpunctuated_hen_split_re = re.compile(
        r"(?<!\w)(?=(?:"
        r"\b(?P<var>hẹn|hạng|hảng|hãng|hản|háng|hán)\s+"
        r"(?:chót|tối|sáng|trưa|chiều|đêm|khuya|buổi|thứ|chủ\s+nhật|cn|ngày|hôm|mai|mốt|cuối\s+tuần|tuần|\d)"
        rf"|\b(?P<hang>hàng)\s+{_UF1_ZONE2_HANG_DEADLINE_TARGET_PAT}"
        r"))",
        re.IGNORECASE,
    )
    cursor = 0
    punct_clauses: list[tuple[int, int, str]] = []
    for sep in clause_sep_re.finditer(norm_text):
        if sep.start() > cursor:
            punct_clauses.append((cursor, sep.start(), norm_text[cursor : sep.start()]))
        cursor = sep.end()
    if cursor < len(norm_text):
        punct_clauses.append((cursor, len(norm_text), norm_text[cursor:]))

    clauses: list[tuple[int, int, str, bool]] = []
    for p_start, _p_end, p_raw in punct_clauses:
        split_offsets: list[int] = [0]
        for hm in unpunctuated_hen_split_re.finditer(p_raw):
            pos = hm.start()
            token_word = hm.group("var") or hm.group("hang") or ""
            if (
                pos > 0
                and not _is_zone2_homophone_prefix_excluded(token_word, p_raw[:pos])
                and not re.search(r"\bnhắc\s+$", p_raw[:pos], re.IGNORECASE)
                and (
                    any(
                        a.span_start < p_start + pos and a.span_end > p_start
                        for a in anchors
                    )
                    or bool(re.search(r"\b(?:rảnh|rãnh)\b", p_raw[:pos], re.IGNORECASE))
                )
            ):
                split_offsets.append(pos)
        split_offsets.append(len(p_raw))
        was_split = len(split_offsets) > 2
        for idx in range(len(split_offsets) - 1):
            s_off = split_offsets[idx]
            e_off = split_offsets[idx + 1]
            if e_off > s_off:
                clauses.append((p_start + s_off, p_start + e_off, p_raw[s_off:e_off], was_split))

    for c_start, c_end, clause_raw, was_split in clauses:
        clause_clean = clause_raw.strip()
        if not clause_clean:
            continue
        if _UF1_ZONE2_MEETING_CONTEXT_RE.search(clause_clean):
            continue
        if re.search(r"\b(?:rảnh|rãnh)\b", clause_clean, re.IGNORECASE) and not (
            re.search(r"\b(?:hạn(?:\s+chót)?|deadline|nộp)\b", clause_clean, re.IGNORECASE)
            or _UF1_ZONE2_HOMOPHONE_CHOT_RE.search(clause_clean)
        ):
            continue

        homophone_hit = _find_zone2_homophone_match(clause_clean)
        if homophone_hit is None:
            continue

        clause_anchors = (
            extract_temporal_anchors(
                clause_clean,
                reference_now=reference_now,
                timezone=timezone_name,
            )
            if was_split
            else [
                a
                for a in anchors
                if a.span_start < c_end and a.span_end > c_start
            ]
        )
        matched_anchor = next(
            (
                a
                for a in clause_anchors
                if (
                    a.resolved_date is not None
                    or a.explicit_date is not None
                    or a.iso_weekday is not None
                    or a.start_local is not None
                    or a.end_local is not None
                    or a.has_explicit_clock_time
                )
            ),
            None,
        )
        if matched_anchor is None:
            continue

        hint_parts: list[str] = []
        target_date_str = matched_anchor.resolved_date or matched_anchor.explicit_date
        if target_date_str:
            try:
                parsed_d = date.fromisoformat(target_date_str)
                hint_parts.append(f"{parsed_d.day:02d}/{parsed_d.month:02d}/{parsed_d.year:04d}")
            except ValueError:
                hint_parts.append(target_date_str)
        if matched_anchor.start_local and matched_anchor.end_local:
            hint_parts.append(f"{matched_anchor.start_local}–{matched_anchor.end_local}")
        elif matched_anchor.start_local:
            hint_parts.append(f"lúc {matched_anchor.start_local}")
        elif matched_anchor.period:
            hint_parts.append(f"buổi {matched_anchor.period}")
        candidate_hint = ", ".join(hint_parts) if hint_parts else matched_anchor.raw_span.strip()
        candidate_phrase = " ".join(clause_clean.split()).strip(" ,.;:!?")[:80]

        return ClarificationIssue(
            code="AI_DEADLINE_CONFIRMATION_NEEDED",
            field_path="time_constraint",
            message="Cụm thời gian có khả năng là hạn chót bị nhận dạng đồng âm, cần xác nhận lại.",
            question=(
                f"Mình thấy bạn nhắc '{candidate_phrase}' ({candidate_hint}) — "
                "đây là hạn chót hoàn thành hay một buổi hẹn cụ thể ạ?"
            ),
            blocking=True,
        )
    return None
_UF1_REVIEW_FIELD_LABELS = {
    "title": "tiêu đề",
    "description": "nội dung",
    "goal": "mục tiêu",
    "scope": "phạm vi",
    "time_constraint": "thời gian",
    "availability": "giờ rảnh",
}


def _user_explicitly_edits_field(text: str | None, field_name: str) -> bool:
    """Kiểm tra người dùng có chủ động yêu cầu sửa trường đang bị khóa hay không (RISK-UF1-03)."""
    if not text or not text.strip():
        return False
    pattern = _FIELD_EXPLICIT_EDIT_PATTERNS.get(field_name)
    if pattern is None:
        return False
    return bool(pattern.search(text))


def _uf1_requested_edits(text: str, summary: TaskSummary) -> tuple[str, ...]:
    fields: list[str] = []
    for field, pattern in _FIELD_EXPLICIT_EDIT_PATTERNS.items():
        if getattr(summary, field) is None and not (
            field == "availability" and summary.availability_ref is not None
        ):
            continue
        if any(
            not _UF1_NEGATED_EDIT_RE.search(text[max(0, hit.start() - 30):hit.start()])
            and not _UF1_KEEP_FIELD_RE.search(text[max(0, hit.start() - 30):hit.start()])
            for hit in pattern.finditer(text)
        ):
            fields.append(field)
    return tuple(fields)

def _uf1_kept_pending_fields(
    text: str,
    pending_fields: tuple[str, ...],
    requested_edits: tuple[str, ...],
) -> set[str]:
    if not text.strip() or not pending_fields or not _UF1_KEEP_CURRENT_RE.search(text):
        return set()
    candidates = [field for field in pending_fields if field not in requested_edits]
    if not candidates:
        return set()
    mentioned = {
        field
        for field in candidates
        if (pattern := _UF1_FIELD_MENTION_PATTERNS.get(field)) is not None and pattern.search(text)
    }
    if mentioned:
        return mentioned
    if len(candidates) == 1 or _UF1_KEEP_ALL_RE.search(text):
        return set(candidates)
    return set()


def _user_accepts_review_proposal(text: str | None, *, target_field: str) -> bool:
    """Chỉ nhận câu xác nhận đồng ý đề xuất review (chặn phủ định & câu ngoài lề như 'áp dụng chuẩn APA')."""
    if not text or not text.strip():
        return False
    cleaned = text.strip()
    if _UF1_KEEP_CURRENT_RE.search(cleaned) or _UF1_NEGATED_ACCEPT_RE.search(cleaned):
        return False
    other_field_mentions = any(
        pattern.search(cleaned)
        for field, pattern in _UF1_FIELD_MENTION_PATTERNS.items()
        if field != target_field
    )
    if _UF1_ACCEPT_PROPOSAL_RE.search(cleaned):
        if other_field_mentions and "đề xuất" not in cleaned.lower():
            return False
        return True
    if _UF1_ACCEPT_BARE_RE.search(cleaned):
        if other_field_mentions or _UF1_ACCEPT_UNRELATED_TOPIC_RE.search(cleaned):
            return False
        return len(cleaned.split()) <= 8
    return False


def _user_provides_review_field_value(
    edit_text: str,
    field_name: str,
    proposed_val: str | None,
    *,
    single_pending_review: bool,
) -> bool:
    """Kiểm tra user có chủ động nhập giá trị thay thế cho trường đang mở AI_FIELD_REVIEW_REQUIRED."""
    if not edit_text or not edit_text.strip():
        return False
    if _UF1_KEEP_CURRENT_RE.search(edit_text) or _UF1_NEGATED_ACCEPT_RE.search(edit_text):
        return False
    if (
        _user_accepts_review_proposal(edit_text, target_field=field_name)
        and not re.search(r"\d+", edit_text)
        and not re.search(r"\b(?:sang|thành|là)\b", edit_text, re.IGNORECASE)
    ):
        return False
    if _user_explicitly_edits_field(edit_text, field_name):
        return True
    if not single_pending_review or proposed_val is None:
        return False
    if any(
        _user_explicitly_edits_field(edit_text, other)
        for other in _FIELD_EXPLICIT_EDIT_PATTERNS
        if other != field_name
    ):
        return False
    if _UF1_ACCEPT_UNRELATED_TOPIC_RE.search(edit_text):
        return False
    edit_tokens = set(re.findall(r"[^\W_]+", edit_text.lower()))
    prop_tokens = set(re.findall(r"[^\W_]+", proposed_val.lower()))
    return bool(edit_tokens & prop_tokens)


def _is_scope_choice_requirement(text: str) -> bool:
    return bool(
        _UF1_SCOPE_CHOICE_RE.search(text)
        or _UF1_SCOPE_ALT_DELIVERABLE_RE.search(text)
        or (_UF1_SCOPE_ALTERNATIVES_RE.search(text) and _UF1_SCOPE_UNIT_RE.search(text))
    )


def _user_requests_default_availability(text: str | None) -> bool:
    """Kiểm tra người dùng có chủ động yêu cầu dùng lịch/giờ rảnh mặc định hay không (TC-LIVE-14A / IT-2)."""
    if not text or not text.strip():
        return False
    if _DEFAULT_AVAIL_EXCLUDE_RE.search(text):
        return False
    return bool(_DEFAULT_AVAIL_REQUEST_RE.search(text))

_VN_DURATION_WORD_TO_INT: dict[str, int] = {
    "một": 1,
    "hai": 2,
    "ba": 3,
    "bốn": 4,
    "tư": 4,
    "năm": 5,
    "sáu": 6,
    "bảy": 7,
    "tám": 8,
    "chín": 9,
    "mười": 10,
    "mười một": 11,
    "mười hai": 12,
}

_VN_NUM_TOKEN_PATTERN = r"\d+|mười\s+một|mười\s+hai|một|hai|ba|bốn|tư|năm|sáu|bảy|tám|chín|mười"


def _parse_vn_duration_number(token: str) -> int | None:
    cleaned = re.sub(r"\s+", " ", token.strip().lower())
    if cleaned.isdigit():
        return int(cleaned)
    return _VN_DURATION_WORD_TO_INT.get(cleaned)


def _extract_explicit_duration_minutes(text: str | None) -> int | None:
    """Trích xuất thời lượng tường minh bằng tiếng Việt (1..960 phút) cho câu trả lời Lượt 2 (#8, T4.3)."""
    if not text or not text.strip():
        return None
    text_low = text.strip().lower()
    minutes: int | None = None

    tieng_non_dur = (
        r"rưỡi|anh|việt|nhật|pháp|trung|hàn|đức|nga|tây|hoa|bồ|ý|thái|lào|khmer|ả|"
        r"động|nổ|chuông|còi|vang|sấm|sét"
    )
    if re.search(r"\bnửa\s+(?:tiếng|giờ)\b", text_low):
        minutes = 30
    elif m_dec := re.search(
        r"(?<!\d)(\d+)[.,](\d+)\s*(?:tiếng(?:\s+đồng\s+hồ)?|giờ\s+đồng\s+hồ)"
        rf"(?!\s+(?:{tieng_non_dur})\b)\b",
        text_low,
    ):
        minutes = int(round(float(f"{m_dec.group(1)}.{m_dec.group(2)}") * 60))
    elif m_half_hr := re.search(
        rf"\b(?:(?P<num>{_VN_NUM_TOKEN_PATTERN})\s+)?tiếng\s+rưỡi\b",
        text_low,
    ):
        raw_num = m_half_hr.group("num")
        n_val = _parse_vn_duration_number(raw_num) if raw_num else 1
        if n_val is not None:
            minutes = n_val * 60 + 30
    elif m_gio_ruoi := re.search(
        r"(?:\b(?:làm\s+được|rảnh\s+được|kéo\s+dài|trong\s+vòng)\s+"
        rf"(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*giờ\s+rưỡi\b"
        rf"|\b(?P<num_dh>{_VN_NUM_TOKEN_PATTERN})\s*giờ\s+rưỡi\s+đồng\s+hồ\b)"
        r"(?!\s*(?:sáng|trưa|chiều|tối|đêm)\b)",
        text_low,
    ):
        raw_num = m_gio_ruoi.group("num") or m_gio_ruoi.group("num_dh")
        n_val = _parse_vn_duration_number(raw_num) if raw_num else None
        if n_val is not None:
            minutes = n_val * 60 + 30
    elif m_tieng := re.search(
        rf"(?<![\d.,])\b(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*tiếng(?:\s+đồng\s+hồ)?"
        rf"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b)?(?!\s*(?:{tieng_non_dur})\b)",
        text_low,
    ):
        n_val = _parse_vn_duration_number(m_tieng.group("num"))
        if n_val is not None:
            extra_m = int(m_tieng.group("mins")) if m_tieng.group("mins") else 0
            minutes = n_val * 60 + extra_m
    elif m_gio_dh := re.search(
        rf"\b(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*giờ\s+đồng\s+hồ"
        r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b)?",
        text_low,
    ):
        n_val = _parse_vn_duration_number(m_gio_dh.group("num"))
        if n_val is not None:
            extra_m = int(m_gio_dh.group("mins")) if m_gio_dh.group("mins") else 0
            minutes = n_val * 60 + extra_m
    elif m_gio_ctx := re.search(
        r"\b(?:làm\s+được|rảnh\s+được|kéo\s+dài|trong(?:\s+vòng)?)\s+"
        rf"(?P<num>{_VN_NUM_TOKEN_PATTERN})\s*giờ"
        r"(?:\s*(?P<mins>\d+)\s*(?:phút|p)\b|\b(?!\s*\d))"
        r"(?!\s*(?:[-–~:]|(?:\d|h|p|phút|rưỡi|sáng|trưa|chiều|tối|đêm|khuya|kém|hơn|đến|tới)\b))",
        text_low,
    ):
        n_val = _parse_vn_duration_number(m_gio_ctx.group("num"))
        if n_val is not None:
            extra_m = int(m_gio_ctx.group("mins")) if m_gio_ctx.group("mins") else 0
            minutes = n_val * 60 + extra_m
    else:
        clock_prefix_re = re.compile(
            rf"(?:{_VN_NUM_TOKEN_PATTERN})\s*(?:giờ|h|g|:)\s*(?:(?:kém|hơn)\s*)?$"
        )
        for m_min in re.finditer(r"(?<!\d)(\d+)\s*(?:phút|p)\b", text_low):
            if clock_prefix_re.search(text_low[: m_min.start()]):
                continue
            minutes = int(m_min.group(1))
            break

    if minutes is not None and 1 <= minutes <= 960:
        return minutes
    return None

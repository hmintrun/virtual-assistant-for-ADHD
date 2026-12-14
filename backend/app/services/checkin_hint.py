"""Gợi ý đọc tiến độ UF5. Người dùng vẫn xác nhận trước khi lưu check-in."""

import re
import unicodedata

from app.schemas.voice import CheckInHint

_HALF = re.compile(
    r"(?:(?:mình|tôi|em|con|anh|chị)\s+)?(?:(?:đã|mới|chỉ|vừa|còn)\s+)*"
    r"(?:(?:làm|làm xong|hoàn thành|xong|còn lại)(?: được)?\s+)?"
    r"(?:một nửa|1 nửa|một phần hai|1/2|(?:50|năm mươi)\s*(?:%|phần trăm))"
    r"(?:\s+(?:công việc|bài tập|bước này|phần việc|rồi|ạ|nhé|thôi))*[.!]?",
    re.I,
)


def checkin_hint(text: str) -> CheckInHint | None:
    # Khớp cả câu để không biến phủ định, câu hỏi hoặc số giờ thành tiến độ.
    normalized = " ".join(unicodedata.normalize("NFC", text).split())
    if not _HALF.fullmatch(normalized):
        return None
    return CheckInHint(
        session_outcome="partial",
        completed_percent=50,
        remaining_percent=50,
        remaining_note="Còn 50% công việc.",
    )

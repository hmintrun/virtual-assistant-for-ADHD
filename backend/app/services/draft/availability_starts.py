"""Giữ mốc giờ rảnh do người dùng nêu trước khi hợp nhất kết quả UF1."""

from __future__ import annotations

import re
from datetime import datetime

from app.schemas.task import ExtractedFreeWindowSchema
from app.services.draft.sanitization import _extract_explicit_duration_minutes
from app.utils.temporal_parser import extract_temporal_anchors

_FREE_START = re.compile(
    r"\brảnh\s+(?:bắt\s+đầu\s+)?từ\s+(?:lúc\s+)?(?=\d{1,2}\s*(?::|h|giờ))",
    re.IGNORECASE,
)
_NEGATED = re.compile(r"\b(?:không|chưa|chẳng|hết|không còn|không có thời gian)\s*$", re.I)
_CLOCK = re.compile(r"\b\d{1,2}\s*(?::\d{2}|h\d{0,2}|giờ)\b", re.I)


def ground_availability_starts(
    text: str,
    windows: list[ExtractedFreeWindowSchema],
    *,
    now: datetime,
    timezone: str,
) -> list[ExtractedFreeWindowSchema]:
    """Chỉ dùng lời nói của lượt hiện tại. Không lấy deadline làm giờ hết rảnh."""
    if not _FREE_START.search(text):
        return windows
    result = list(windows)
    anchors = extract_temporal_anchors(text, reference_now=now, timezone=timezone)
    for anchor in anchors:
        phrase = anchor.raw_span
        cue = _FREE_START.search(phrase)
        if not cue or _NEGATED.search(phrase[: cue.start()]) or anchor.weekday_date_conflict:
            continue
        tail = text[anchor.span_end :]
        after_start = phrase[cue.end() :]
        # Câu nói liền "hạn 23h59 mình rảnh từ 22h30" có thể cùng một
        # span. Không dùng giờ/ngày của phần đứng trước làm mốc rảnh.
        if _CLOCK.search(phrase[: cue.start()]):
            phrase = phrase[cue.start() :]
            local = extract_temporal_anchors(phrase, reference_now=now, timezone=timezone)
            if not local:
                continue
            anchor = local[0]
        start = anchor.start_local
        if not start or anchor.end_local:
            continue
        if re.match(r"^\s*,?\s*(?:đến|tới|cho đến|[-–])\s*(?:lúc\s*)?\d", tail, re.I):
            continue
        if re.match(r"^\s*[,.;]?\s*(?:à\s+)?(?:nhầm|nói lại|sửa lại)\b", tail, re.I):
            continue

        # Chỉ suy giờ kết thúc từ thời lượng gắn với chính mốc rảnh này.
        # Không dùng duration_minutes hay raw_phrase do mô hình tự thêm.
        clock = _CLOCK.match(after_start)
        if not clock:
            continue
        suffix = after_start[clock.end() :].strip()
        if not suffix and re.match(r"^\s*,\s*(?:được|trong|khoảng|rảnh)\s+", tail, re.I):
            suffix = tail.lstrip(" ,").split(",")[0]
        duration = None
        if re.match(r"^(?:trong|khoảng|được|tầm|với thời lượng|\d+\s*phút)\b", suffix, re.I):
            duration = _extract_explicit_duration_minutes(suffix)
        date = anchor.resolved_date
        matches = [
            index
            for index, w in enumerate(result)
            if not w.is_excluded
            and w.op in ("add", "replace_day")
            and w.start_local == start
            and not (date and w.date and w.date != date)
        ]
        if duration:
            if any(result[i].end_local for i in matches) or not date:
                continue
            result = [w for i, w in enumerate(result) if i not in matches]
            result.append(
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date=date,
                    start_local=start,
                    duration_minutes=duration,
                    raw_phrase=phrase[:200],
                )
            )
            continue
        # Giữ ngày/thứ đã trích xuất và các khung khác, loại bỏ cả
        # end_local lẫn duration_minutes để validator không tái tạo giờ bịa.
        question = f"Bạn rảnh từ {start} đến mấy giờ?"
        if matches:
            for index in matches:
                result[index] = result[index].model_copy(
                    update={
                        "raw_phrase": phrase[:200],
                        "end_local": None,
                        "duration_minutes": None,
                        "is_ambiguous": True,
                        "clarification_hint": question,
                    }
                )
        else:
            result.append(
                ExtractedFreeWindowSchema(
                    kind="specific_date" if date else "weekly_rule",
                    date=date,
                    start_local=start,
                    raw_phrase=phrase[:200],
                    clarification_hint=question,
                )
            )
    return result


def complete_fallback_window(
    text: str,
    windows: list[ExtractedFreeWindowSchema],
    *,
    now: datetime,
    timezone: str,
) -> list[ExtractedFreeWindowSchema]:
    """Khi AI gián đoạn, ghép câu trả lời ngắn với đúng một khung đang hỏi."""
    answer = text.strip()
    day_only = re.fullmatch(r"(?:hôm nay|tối nay|ngày mai|mai)[.!]?", answer, re.I)
    duration_only = re.fullmatch(r"(?:trong\s+)?\d+\s+phút[.!]?", answer, re.I)
    if not day_only and not duration_only and not re.fullmatch(
        r"(?:đến|tới|cho đến)\s+(?:lúc\s+)?\d{1,2}(?::\d{2}|h| giờ)"
        r"(?:\s+(?:hôm nay|tối nay|ngày mai|mai))?[.!]?",
        answer,
        re.I,
    ):
        return windows
    pending = [
        w
        for w in windows
        if w.start_local
        and w.is_ambiguous
        and not w.is_excluded
        and w.op in ("add", "replace_day")
    ]
    if len(pending) != 1:
        return windows
    previous = pending[0]
    missing_day = (
        previous.kind == "weekly_rule"
        and not (previous.weekday or previous.weekdays or previous.date or previous.date_from)
    )
    if previous.end_local and not (day_only and missing_day):
        return windows

    fields = previous.model_dump()
    fields["clarification_hint"] = None
    if duration_only:
        duration = _extract_explicit_duration_minutes(answer)
        if not duration:
            return windows
        fields["duration_minutes"] = duration
    else:
        anchors = extract_temporal_anchors(answer, reference_now=now, timezone=timezone)
        if len(anchors) != 1:
            return windows
        day = anchors[0].resolved_date
        if day and day != previous.date:
            if not missing_day:
                return windows
            fields.update(kind="specific_date", date=day)
        if not day_only:
            fields["end_local"] = anchors[0].start_local

    completed = ExtractedFreeWindowSchema.model_validate(fields)
    if completed.is_ambiguous:
        # Có đủ hai giờ nhưng chưa có ngày. Giữ cả hai để lượt kế chỉ cần trả lời ngày.
        if not (missing_day and not completed.date and completed.start_local
                and completed.end_local and completed.start_local < completed.end_local):
            return windows
        completed.clarification_hint = (
            f"Bạn rảnh từ {completed.start_local} đến {completed.end_local} vào ngày nào?"
        )
    return [completed if item is previous else item for item in windows]

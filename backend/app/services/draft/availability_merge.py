"""Hợp nhất khung giờ rảnh, kế thừa mốc thời gian và đề xuất availability UF1."""

from __future__ import annotations

import re
from datetime import UTC, date, datetime, time, timedelta
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from pydantic import ValidationError
from sqlalchemy.ext.asyncio import AsyncSession

from app.schemas.availability import (
    Availability,
    DateOverride,
    DraftAvailability,
    LocalInterval,
    WeeklyRule,
)
from app.schemas.common import (
    TimeConstraint,
)
from app.schemas.draft import (
    TaskSummary,
)
from app.schemas.task import (
    ExtractedFreeWindowSchema,
)
from app.services.draft.persistence import get_user_availability
from app.services.draft.sanitization import _extract_explicit_duration_minutes

_WEEKDAY_SHORT_LABELS: dict[int, str] = {
    1: "T2",
    2: "T3",
    3: "T4",
    4: "T5",
    5: "T6",
    6: "T7",
    7: "CN",
}


def _format_availability_for_review(
    availability: DraftAvailability,
    *,
    reference_tz: str,
) -> str:
    """Định dạng ngắn gọn lịch rảnh (T2..CN / DD/MM) cho câu hỏi review; chỉ gắn TZ khi khác múi giờ tham chiếu."""
    parts: list[str] = []
    for rule in availability.weekly_rules:
        day_label = _WEEKDAY_SHORT_LABELS.get(rule.weekday, f"T{rule.weekday + 1}")
        parts.append(f"{day_label} {rule.start_local:%H:%M}–{rule.end_local:%H:%M}")
    for override in availability.date_overrides:
        if not override.intervals:
            continue
        iv_text = ", ".join(
            f"{iv.start_local:%H:%M}–{iv.end_local:%H:%M}" for iv in override.intervals
        )
        parts.append(f"{override.date:%d/%m}: {iv_text}")
    if not parts:
        return "không còn khung giờ rảnh"
    summary = "; ".join(parts)
    if availability.timezone != reference_tz:
        return f"{summary} ({availability.timezone})"
    return summary


def _free_windows(availability: Availability | DraftAvailability) -> list[dict[str, Any]]:
    windows = []
    for rule in availability.weekly_rules:
        windows.append(
            {
                "kind": "weekly_rule",
                "weekday": rule.weekday,
                "start_local": rule.start_local.strftime("%H:%M"),
                "end_local": rule.end_local.strftime("%H:%M"),
                "raw_phrase": f"{_WEEKDAY_SHORT_LABELS[rule.weekday]}: {rule.start_local:%H:%M}–{rule.end_local:%H:%M}",
            }
        )
    for override in availability.date_overrides:
        for interval in override.intervals:
            windows.append(
                {
                    "kind": "specific_date",
                    "date": override.date.isoformat(),
                    "start_local": interval.start_local.strftime("%H:%M"),
                    "end_local": interval.end_local.strftime("%H:%M"),
                    "raw_phrase": f"{override.date}: {interval.start_local:%H:%M}–{interval.end_local:%H:%M}",
                }
            )
    return windows


_SAME_TIME_PHRASES: tuple[str, ...] = (
    "cũng giờ đó",
    "giờ đó",
    "như trên",
    "khung giờ đó",
    "cùng giờ đó",
    "y như vậy",
)
_UNANCHORED_REPEAT_PHRASES: tuple[str, ...] = (
    "hằng ngày",
    "hàng ngày",
    "mỗi ngày",
    "ngày nào cũng",
    "cả tuần",
    "tất cả các ngày",
    "mọi ngày",
    "tối nào cũng",
    "sáng nào cũng",
    "chiều nào cũng",
    "sau cuộc họp",
    "sau buổi họp",
    "sau sự kiện",
    "sau giờ họp",
)


def _merge_intervals_1d(intervals: list[LocalInterval]) -> list[LocalInterval]:
    """Hợp (Union) các khoảng LocalInterval 1D trong cùng một ngày; giữ tách biệt các khung rời nhau (#1, #5)."""
    if not intervals:
        return []
    ordered = sorted(intervals, key=lambda iv: (iv.start_local, iv.end_local))
    merged: list[LocalInterval] = [ordered[0]]
    for current in ordered[1:]:
        last = merged[-1]
        if current.start_local <= last.end_local:
            if current.end_local > last.end_local:
                merged[-1] = LocalInterval(
                    start_local=last.start_local,
                    end_local=current.end_local,
                )
        else:
            merged.append(current)
    return merged


def _subtract_intervals_1d(
    base_intervals: list[LocalInterval],
    busy_intervals: list[LocalInterval],
) -> list[LocalInterval]:
    """Hiệu (Difference) cắt các đoạn giờ bận khỏi danh sách khung giờ rảnh 1D trong ngày (#2)."""
    result = _merge_intervals_1d(base_intervals)
    for busy in _merge_intervals_1d(busy_intervals):
        next_result: list[LocalInterval] = []
        for iv in result:
            if busy.end_local <= iv.start_local or busy.start_local >= iv.end_local:
                next_result.append(iv)
            else:
                if iv.start_local < busy.start_local:
                    next_result.append(
                        LocalInterval(start_local=iv.start_local, end_local=busy.start_local)
                    )
                if busy.end_local < iv.end_local:
                    next_result.append(
                        LocalInterval(start_local=busy.end_local, end_local=iv.end_local)
                    )
        result = next_result
    return result


def _item_weekdays(item: ExtractedFreeWindowSchema) -> list[int]:
    result: list[int] = []
    if item.weekdays:
        for w in item.weekdays:
            if 1 <= w <= 7 and w not in result:
                result.append(w)
    if item.weekday is not None and 1 <= item.weekday <= 7 and item.weekday not in result:
        result.append(item.weekday)
    return sorted(result)


def _item_dates(item: ExtractedFreeWindowSchema) -> list[date]:
    if item.date is not None:
        return [date.fromisoformat(item.date)]
    if item.date_from is not None and item.date_to is not None:
        d_start = date.fromisoformat(item.date_from)
        d_end = date.fromisoformat(item.date_to)
        if d_start <= d_end:
            num_days = min(180, (d_end - d_start).days + 1)
            return [d_start + timedelta(days=i) for i in range(num_days)]
    return []

_PART_OF_DAY_WHOLE_DAY_RE = re.compile(
    r"\b(?:cả\s+ngày|nguyên\s+ngày|suốt\s+ngày|toàn\s+bộ\s+ngày|trọn\s+ngày)\b",
    re.IGNORECASE,
)
_PART_OF_DAY_INTERVAL_RULES: tuple[tuple[re.Pattern[str], time, time], ...] = (
    (
        re.compile(r"\b(?:buổi\s+)?sáng(?!(?:\s+(?:tạo|kiến|suốt|lập|chế))\b)", re.IGNORECASE),
        time(5, 0),
        time(12, 0),
    ),
    (re.compile(r"\b(?:buổi\s+)?trưa\b", re.IGNORECASE), time(11, 30), time(14, 0)),
    (
        re.compile(r"\b(?:buổi\s+)?chiều(?!(?:\s+(?:dài|rộng|cao|sâu|hướng))\b)", re.IGNORECASE),
        time(12, 0),
        time(18, 0),
    ),
    (
        re.compile(r"\b(?:buổi\s+)?tối(?!(?:\s+(?:đa|thiểu|ưu|hậu))\b)", re.IGNORECASE),
        time(18, 0),
        time(23, 59),
    ),
    (re.compile(r"\b(?:ban\s+)?(?:đêm|khuya)\b", re.IGNORECASE), time(21, 0), time(23, 59)),
)

def _infer_part_of_day_exclude_intervals(raw_phrase: str | None) -> list[LocalInterval]:
    """Suy ra khoảng thời gian theo buổi (sáng/trưa/chiều/tối/đêm) cho ngoại lệ ``exclude`` không kèm giờ cụ thể.

    Trả về danh sách rỗng nếu mệnh đề nói bận cả ngày hoặc không nêu buổi cụ thể
    (khi đó giữ hành vi loại trừ cả ngày như hiện hành).
    """
    if not raw_phrase or not raw_phrase.strip():
        return []
    if _PART_OF_DAY_WHOLE_DAY_RE.search(raw_phrase):
        return []
    matched: list[LocalInterval] = []
    for pattern, start_t, end_t in _PART_OF_DAY_INTERVAL_RULES:
        if pattern.search(raw_phrase):
            matched.append(LocalInterval(start_local=start_t, end_local=end_t))
    return _merge_intervals_1d(matched) if matched else []

def _effective_time_dates(
    effective_time: TimeConstraint | None,
    timezone_name: str,
) -> list[date]:
    if effective_time is None:
        return []
    end_dt = (
        effective_time.deadline_at
        if effective_time.kind == "deadline"
        else effective_time.finish_by_at
    ) or effective_time.deadline_at or effective_time.finish_by_at
    start_dt = effective_time.start_at
    if start_dt is None or end_dt is None:
        return []
    try:
        tz = ZoneInfo(timezone_name)
    except (ZoneInfoNotFoundError, ValueError):
        tz = UTC
    s_local = (start_dt if start_dt.tzinfo else start_dt.replace(tzinfo=tz)).astimezone(tz).date()
    e_local = (end_dt if end_dt.tzinfo else end_dt.replace(tzinfo=tz)).astimezone(tz).date()
    if s_local > e_local:
        return []
    num_days = min(60, (e_local - s_local).days + 1)
    return [s_local + timedelta(days=i) for i in range(num_days)]


def _convert_dated_interval_timezone(
    d: date,
    start_str: str,
    end_str: str,
    src_tz_name: str,
    dst_tz_name: str,
) -> list[tuple[date, LocalInterval]]:
    """Quy đổi khoảng giờ địa phương của ngày d từ src_tz sang dst_tz, tự tách nếu vắt qua 00:00 (#13)."""
    src_tz = ZoneInfo(src_tz_name)
    dst_tz = ZoneInfo(dst_tz_name)
    s_time = time.fromisoformat(start_str)
    e_time = time.fromisoformat(end_str)
    start_src = datetime.combine(d, s_time, tzinfo=src_tz)
    end_date = d if s_time < e_time else (d + timedelta(days=1))
    end_src = datetime.combine(end_date, e_time, tzinfo=src_tz)
    start_dst = start_src.astimezone(dst_tz)
    end_dst = end_src.astimezone(dst_tz)
    if end_dst <= start_dst:
        return []
    if start_dst.date() == end_dst.date():
        s_t = start_dst.time().replace(second=0, microsecond=0)
        e_t = end_dst.time().replace(second=0, microsecond=0)
        if s_t < e_t:
            return [(start_dst.date(), LocalInterval(start_local=s_t, end_local=e_t))]
        return []
    out: list[tuple[date, LocalInterval]] = []
    s_t = start_dst.time().replace(second=0, microsecond=0)
    if s_t < time(23, 59):
        out.append((start_dst.date(), LocalInterval(start_local=s_t, end_local=time(23, 59))))
    cur_day = start_dst.date() + timedelta(days=1)
    while cur_day < end_dst.date():
        out.append((cur_day, LocalInterval(start_local=time(0, 0), end_local=time(23, 59))))
        cur_day += timedelta(days=1)
    e_t = end_dst.time().replace(second=0, microsecond=0)
    if e_t > time(0, 0):
        out.append((end_dst.date(), LocalInterval(start_local=time(0, 0), end_local=e_t)))
    return out


def _resolve_same_time_inheritance(
    windows: list[ExtractedFreeWindowSchema],
    *,
    seed_start: str | None = None,
    seed_end: str | None = None,
) -> list[ExtractedFreeWindowSchema]:
    """Kế thừa (start_local, end_local) từ khung giờ dương đứng trước khi dùng 'cũng giờ đó' (#6)."""
    resolved: list[ExtractedFreeWindowSchema] = []
    last_start = seed_start
    last_end = seed_end
    for item in windows:
        phrase_low = item.raw_phrase.lower()
        if (
            item.start_local is None
            and item.end_local is None
            and not item.is_excluded
            and item.op in ("add", "replace_day")
            and last_start is not None
            and last_end is not None
            and any(tok in phrase_low for tok in _SAME_TIME_PHRASES)
        ):
            payload = item.model_dump()
            payload["start_local"] = last_start
            payload["end_local"] = last_end
            payload["is_ambiguous"] = False
            payload["clarification_hint"] = None
            item = ExtractedFreeWindowSchema.model_validate(payload)
        if (
            item.start_local is not None
            and item.end_local is not None
            and not item.is_excluded
            and item.op in ("add", "replace_day")
        ):
            last_start = item.start_local
            last_end = item.end_local
        resolved.append(item)
    return resolved

def _merge_free_windows(previous, incoming):
    """Hợp nhất danh sách khung giờ rảnh qua các lượt trả lời UF1; hỗ trợ #1..#9."""
    result: list[ExtractedFreeWindowSchema] = list(previous)
    seed_start: str | None = None
    seed_end: str | None = None
    for old in result:
        if (
            old.start_local is not None
            and old.end_local is not None
            and not old.is_excluded
            and old.op in ("add", "replace_day")
        ):
            seed_start = old.start_local
            seed_end = old.end_local

    processed_incoming = _resolve_same_time_inheritance(
        list(incoming),
        seed_start=seed_start,
        seed_end=seed_end,
    )

    # Ghép câu trả lời Lượt 2 bổ sung giờ kết thúc hoặc thời lượng cho câu hở đầu ra (#8 "sau 19h30")
    completed_incoming: list[ExtractedFreeWindowSchema] = []
    for item in processed_incoming:
        inferred_duration = (
            item.duration_minutes
            if item.duration_minutes is not None
            else _extract_explicit_duration_minutes(item.raw_phrase)
        )
        if (
            item.start_local is None
            and not item.is_excluded
            and item.op in ("add", "replace_day")
            and (item.end_local is not None or inferred_duration is not None)
        ):
            matched_old = next(
                (
                    old
                    for old in result
                    if old.is_ambiguous
                    and old.start_local is not None
                    and old.end_local is None
                    and (
                        (item.date is not None and item.date == old.date)
                        or (item.weekday is not None and item.weekday == old.weekday)
                        or (item.weekdays and item.weekdays == old.weekdays)
                        or (
                            item.date_from is not None
                            and item.date_from == old.date_from
                            and item.date_to == old.date_to
                        )
                        or (
                            item.date is None
                            and item.weekday is None
                            and not item.weekdays
                            and item.date_from is None
                        )
                    )
                ),
                None,
            )
            if matched_old is not None:
                item_is_unanchored = (
                    item.date is None
                    and item.weekday is None
                    and not item.weekdays
                    and item.date_from is None
                )
                payload = item.model_dump()
                payload["kind"] = (
                    matched_old.kind
                    if item_is_unanchored or item.kind == "weekly_rule"
                    else (item.kind or matched_old.kind)
                )
                payload["date"] = item.date or matched_old.date
                payload["weekday"] = item.weekday or matched_old.weekday
                payload["weekdays"] = item.weekdays or matched_old.weekdays
                payload["date_from"] = item.date_from or matched_old.date_from
                payload["date_to"] = item.date_to or matched_old.date_to
                payload["start_local"] = matched_old.start_local
                if item.end_local is None:
                    payload["duration_minutes"] = inferred_duration
                payload["is_ambiguous"] = False
                payload["clarification_hint"] = None
                item = ExtractedFreeWindowSchema.model_validate(payload)
                result = [old for old in result if old is not matched_old]
        completed_incoming.append(item)

    resolved_incoming = [
        item
        for item in completed_incoming
        if not item.is_ambiguous and not item.is_excluded and item.op != "reset_override"
    ]
    if resolved_incoming:
        covered_incoming_dates = {
            d.isoformat() for ri in resolved_incoming for d in _item_dates(ri)
        }
        has_concrete_anchor = any(
            ri.kind in ("specific_date", "date_range", "daily", "weekly_rule")
            for ri in resolved_incoming
        )
        cleaned_result: list[ExtractedFreeWindowSchema] = []
        for old in result:
            # Nếu date_range mơ hồ cũ đã được phủ đủ mọi ngày bằng các cửa sổ rõ giờ mới, loại bỏ để không kẹt unresolved.
            if (
                old.is_ambiguous
                and old.kind == "date_range"
                and old.start_local is None
                and old.end_local is None
            ):
                old_range_dates = {d.isoformat() for d in _item_dates(old)}
                if old_range_dates and old_range_dates <= covered_incoming_dates:
                    continue
            is_unanchored_ambiguous = (
                old.is_ambiguous
                and old.weekday is None
                and not old.weekdays
                and old.date is None
                and old.date_from is None
            )
            if is_unanchored_ambiguous and has_concrete_anchor:
                same_hours = (
                    old.start_local is not None
                    and old.end_local is not None
                    and any(
                        (ri.start_local, ri.end_local) == (old.start_local, old.end_local)
                        for ri in resolved_incoming
                    )
                )
                is_vague_repeat = old.kind in ("weekly_rule", "daily") or any(
                    tok in old.raw_phrase.lower() for tok in _UNANCHORED_REPEAT_PHRASES
                )
                if same_hours or is_vague_repeat:
                    continue
            cleaned_result.append(old)
        result = cleaned_result

    for item in completed_incoming:
        identity = (
            item.kind,
            item.weekday,
            tuple(item.weekdays) if item.weekdays else None,
            item.date,
            item.date_from,
            item.date_to,
            item.start_local,
            item.end_local,
            item.op,
            item.is_excluded,
            item.window_timezone,
        )
        if any(
            (
                old.kind,
                old.weekday,
                tuple(old.weekdays) if old.weekdays else None,
                old.date,
                old.date_from,
                old.date_to,
                old.start_local,
                old.end_local,
                old.op,
                old.is_excluded,
                old.window_timezone,
            )
            == identity
            and old.is_ambiguous == item.is_ambiguous
            for old in result
        ):
            continue

        if item.op == "reset_override":
            reset_dates = {d.isoformat() for d in _item_dates(item)}
            if reset_dates:
                result = [
                    old
                    for old in result
                    if not (old.kind == "specific_date" and old.date in reset_dates)
                ]
            result.append(item)
            continue

        if not item.is_ambiguous:
            next_filtered: list[ExtractedFreeWindowSchema] = []
            for old in result:
                if old.is_ambiguous:
                    # 1. Cùng ngày/thứ hoàn thiện giờ (bao gồm câu hở đầu ra #8)
                    same_target = (old.kind, old.weekday, old.date) == (
                        item.kind,
                        item.weekday,
                        item.date,
                    ) or (
                        old.date is not None and old.date == item.date
                    ) or (
                        old.weekday is not None and old.weekday == item.weekday
                    )
                    if (
                        same_target
                        and (old.start_local is None or old.start_local == item.start_local)
                        and (old.end_local is None or old.end_local == item.end_local)
                    ):
                        continue
                    # 2. Xác nhận lại mâu thuẫn Thứ và Ngày (#7)
                    if old.date is not None and (
                        (
                            item.date is not None
                            and (
                                item.date == old.date
                                or (
                                    old.clarification_hint is not None
                                    and item.date in old.clarification_hint
                                )
                                or (
                                    old.weekday is not None
                                    and date.fromisoformat(item.date).isoweekday() == old.weekday
                                )
                            )
                        )
                        or (item.weekday is not None and item.weekday == old.weekday)
                    ):
                        continue
                elif (
                    item.op == "replace_day"
                    and not old.is_excluded
                    and old.op in ("add", "replace_day")
                ):
                    if (item.date is not None and old.date == item.date) or (
                        item.weekday is not None
                        and old.weekday == item.weekday
                        and old.kind == item.kind
                    ):
                        continue
                next_filtered.append(old)
            result = next_filtered

        result.append(item)
    return result


def _window_needs_clarification(window: ExtractedFreeWindowSchema) -> bool:
    """Trả True nếu khung giờ rảnh bị đánh dấu mơ hồ hoặc còn clarification_hint cần user xác nhận."""
    return bool(
        window.is_ambiguous
        or (isinstance(window.clarification_hint, str) and window.clarification_hint.strip())
    )


def _availability_proposal(
    extracted,
    draft,
    legacy,
    timezone_name,
    effective_time: TimeConstraint | None = None,
):
    """Trả bản giờ rảnh hợp lệ (thực thi 4 lớp bất biến) + các khung mơ hồ còn cần user làm rõ."""
    context = draft.ai_context
    base = draft.summary.availability or legacy
    previous = [
        ExtractedFreeWindowSchema.model_validate(item)
        for item in context.get("availability_windows", _free_windows(base) if base else [])
    ]
    incoming = extracted.structured_free_windows
    if not incoming and extracted.availability_update_mode != "replace":
        return None, None
    windows = (
        _resolve_same_time_inheritance(list(incoming))
        if extracted.availability_update_mode == "replace"
        else _merge_free_windows(previous, incoming)
    )

    unresolved: list[dict[str, Any]] = []
    valid_windows: list[ExtractedFreeWindowSchema] = []
    for item in windows:
        if _window_needs_clarification(item):
            if not item.is_ambiguous:
                item = item.model_copy(update={"is_ambiguous": True})
            unresolved.append(item.model_dump(mode="json"))
        else:
            valid_windows.append(item)

    weekly_map: dict[int, list[LocalInterval]] = {}
    dates: dict[str, list[LocalInterval]] = {}
    daily_generated_dates: set[str] = set()
    closed_base_dates: set[str] = set()

    # Bảo toàn các ngày ngoại lệ đóng (intervals=[]) từ base trước khi chạy Lớp 3 & Lớp 4
    if base is not None and extracted.availability_update_mode != "replace":
        for override in base.date_overrides:
            if not override.intervals:
                d_key = override.date.isoformat()
                dates[d_key] = []
                closed_base_dates.add(d_key)

    eff_dates = _effective_time_dates(
        effective_time or draft.summary.time_constraint,
        timezone_name,
    )

    def _sync_weekly_to_daily_dates(
        target_w: int, ivs: list[LocalInterval], *, replace_day: bool
    ) -> None:
        for d_key in daily_generated_dates:
            if d_key in closed_base_dates:
                continue
            if date.fromisoformat(d_key).isoweekday() != target_w:
                continue
            if replace_day:
                dates[d_key] = list(ivs)
            else:
                dates[d_key] = _merge_intervals_1d(dates.get(d_key, []) + ivs)

    # ── LỚP 1: Khung nền dương (daily & weekly_rule với op in ("add", "replace_day")) ──
    for item in valid_windows:
        if item.is_excluded or item.op not in ("add", "replace_day"):
            continue
        if item.kind not in ("daily", "weekly_rule"):
            continue
        if item.start_local is None or item.end_local is None:
            continue
        try:
            s_time = time.fromisoformat(item.start_local)
            e_time = time.fromisoformat(item.end_local)
            if item.kind == "daily":
                if s_time < e_time:
                    day_ivs = [LocalInterval(start_local=s_time, end_local=e_time)]
                else:
                    parts: list[LocalInterval] = []
                    if s_time < time(23, 59):
                        parts.append(LocalInterval(start_local=s_time, end_local=time(23, 59)))
                    if e_time > time(0, 0):
                        parts.append(LocalInterval(start_local=time(0, 0), end_local=e_time))
                    day_ivs = _merge_intervals_1d(parts)
                for w in range(1, 8):
                    if item.op == "replace_day":
                        weekly_map[w] = list(day_ivs)
                    else:
                        weekly_map[w] = _merge_intervals_1d(weekly_map.get(w, []) + day_ivs)
                for d in eff_dates:
                    d_key = d.isoformat()
                    if item.op == "replace_day":
                        closed_base_dates.discard(d_key)
                        daily_generated_dates.add(d_key)
                        dates[d_key] = list(day_ivs)
                    else:
                        if d_key in closed_base_dates:
                            continue
                        daily_generated_dates.add(d_key)
                        base_ivs = (
                            dates[d_key]
                            if d_key in dates
                            else list(weekly_map.get(d.isoweekday(), []))
                        )
                        dates[d_key] = _merge_intervals_1d(base_ivs + day_ivs)
            elif item.kind == "weekly_rule":
                target_wds = _item_weekdays(item)
                is_replace_day = item.op == "replace_day"
                if s_time < e_time:
                    iv = LocalInterval(start_local=s_time, end_local=e_time)
                    for w in target_wds:
                        if is_replace_day:
                            weekly_map[w] = [iv]
                        else:
                            weekly_map[w] = _merge_intervals_1d(weekly_map.get(w, []) + [iv])
                        _sync_weekly_to_daily_dates(w, [iv], replace_day=is_replace_day)
                else:
                    for w in target_wds:
                        if s_time < time(23, 59):
                            iv1 = LocalInterval(start_local=s_time, end_local=time(23, 59))
                            if is_replace_day:
                                weekly_map[w] = [iv1]
                            else:
                                weekly_map[w] = _merge_intervals_1d(weekly_map.get(w, []) + [iv1])
                            _sync_weekly_to_daily_dates(w, [iv1], replace_day=is_replace_day)
                        next_w = (w % 7) + 1
                        if e_time > time(0, 0):
                            iv2 = LocalInterval(start_local=time(0, 0), end_local=e_time)
                            weekly_map[next_w] = _merge_intervals_1d(
                                weekly_map.get(next_w, []) + [iv2]
                            )
                            _sync_weekly_to_daily_dates(next_w, [iv2], replace_day=False)
        except (ValidationError, ValueError):
            item.is_ambiguous = True
            unresolved.append(item.model_dump(mode="json"))

    # ── LỚP 2: Loại trừ theo thứ (weekly_rule với is_excluded=True / op="exclude") ──
    for item in valid_windows:
        if item.kind != "weekly_rule" or not (item.is_excluded or item.op == "exclude"):
            continue
        target_wds = _item_weekdays(item)
        if item.start_local is None or item.end_local is None:
            part_ivs = _infer_part_of_day_exclude_intervals(item.raw_phrase)
            for w in target_wds:
                if part_ivs:
                    if w in weekly_map:
                        rem = _subtract_intervals_1d(weekly_map[w], part_ivs)
                        if rem:
                            weekly_map[w] = rem
                        else:
                            weekly_map.pop(w, None)
                    for d_key in list(daily_generated_dates):
                        if date.fromisoformat(d_key).isoweekday() == w and d_key in dates:
                            dates[d_key] = _subtract_intervals_1d(dates[d_key], part_ivs)
                else:
                    weekly_map.pop(w, None)
                    for d_key in list(daily_generated_dates):
                        if date.fromisoformat(d_key).isoweekday() == w:
                            dates[d_key] = []
        else:
            try:
                busy_iv = LocalInterval(
                    start_local=time.fromisoformat(item.start_local),
                    end_local=time.fromisoformat(item.end_local),
                )
                for w in target_wds:
                    if w in weekly_map:
                        rem = _subtract_intervals_1d(weekly_map[w], [busy_iv])
                        if rem:
                            weekly_map[w] = rem
                        else:
                            weekly_map.pop(w, None)
                    for d_key in list(daily_generated_dates):
                        if date.fromisoformat(d_key).isoweekday() == w and d_key in dates:
                            dates[d_key] = _subtract_intervals_1d(dates[d_key], [busy_iv])
            except (ValidationError, ValueError):
                item.is_ambiguous = True
                unresolved.append(item.model_dump(mode="json"))

    # ── LỚP 3: Đích danh ngày dương (specific_date / date_range với op in ("add", "replace_day")) ──
    for item in valid_windows:
        if item.is_excluded or item.op not in ("add", "replace_day"):
            continue
        if item.kind not in ("specific_date", "date_range"):
            continue
        if item.start_local is None or item.end_local is None:
            continue
        target_dates = _item_dates(item)
        try:
            if item.window_timezone and item.window_timezone != timezone_name:
                replaced_days: set[str] = set()
                for d in target_dates:
                    converted = _convert_dated_interval_timezone(
                        d,
                        item.start_local,
                        item.end_local,
                        item.window_timezone,
                        timezone_name,
                    )
                    for dst_d, iv in converted:
                        d_key = dst_d.isoformat()
                        if item.op == "replace_day" and d_key not in replaced_days:
                            dates[d_key] = [iv]
                            replaced_days.add(d_key)
                        else:
                            base_ivs = (
                                dates[d_key]
                                if d_key in dates
                                else list(weekly_map.get(dst_d.isoweekday(), []))
                            )
                            dates[d_key] = _merge_intervals_1d(base_ivs + [iv])
            else:
                s_time = time.fromisoformat(item.start_local)
                e_time = time.fromisoformat(item.end_local)

                def _apply_day_iv(
                    day_val: date,
                    iv: LocalInterval,
                    *,
                    replace_day: bool,
                    replaced: set[str],
                ) -> None:
                    day_key = day_val.isoformat()
                    if replace_day and day_key not in replaced:
                        dates[day_key] = [iv]
                        replaced.add(day_key)
                    else:
                        base_ivs = (
                            dates[day_key]
                            if day_key in dates
                            else list(weekly_map.get(day_val.isoweekday(), []))
                        )
                        dates[day_key] = _merge_intervals_1d(base_ivs + [iv])

                replaced_days_l3: set[str] = set()
                if item.kind == "date_range" and s_time >= e_time and len(target_dates) >= 2:
                    range_end = target_dates[-1]
                    is_replace = item.op == "replace_day"
                    # Một date_range đúng 2 ngày liên tiếp có start >= end là 1 khoảng xuyên đêm duy nhất,
                    # không tách đêm thứ 2 trên d1 làm tràn sang d1 + 1.
                    if (
                        len(target_dates) == 2
                        and target_dates[1] == target_dates[0] + timedelta(days=1)
                    ):
                        if s_time < time(23, 59):
                            _apply_day_iv(
                                target_dates[0],
                                LocalInterval(start_local=s_time, end_local=time(23, 59)),
                                replace_day=is_replace,
                                replaced=replaced_days_l3,
                            )
                        if e_time > time(0, 0):
                            _apply_day_iv(
                                target_dates[1],
                                LocalInterval(start_local=time(0, 0), end_local=e_time),
                                replace_day=is_replace,
                                replaced=replaced_days_l3,
                            )
                    else:
                        for d in target_dates:
                            if s_time < time(23, 59):
                                _apply_day_iv(
                                    d,
                                    LocalInterval(start_local=s_time, end_local=time(23, 59)),
                                    replace_day=is_replace,
                                    replaced=replaced_days_l3,
                                )
                            d_next = d + timedelta(days=1)
                            if d_next <= range_end and e_time > time(0, 0):
                                _apply_day_iv(
                                    d_next,
                                    LocalInterval(start_local=time(0, 0), end_local=e_time),
                                    replace_day=is_replace,
                                    replaced=replaced_days_l3,
                                )
                else:
                    for d in target_dates:
                        d_key = d.isoformat()
                        if s_time < e_time:
                            _apply_day_iv(
                                d,
                                LocalInterval(start_local=s_time, end_local=e_time),
                                replace_day=(item.op == "replace_day"),
                                replaced=replaced_days_l3,
                            )
                        else:
                            if s_time < time(23, 59):
                                iv1 = LocalInterval(start_local=s_time, end_local=time(23, 59))
                                if item.op == "replace_day":
                                    dates[d_key] = [iv1]
                                else:
                                    base_ivs = (
                                        dates[d_key]
                                        if d_key in dates
                                        else list(weekly_map.get(d.isoweekday(), []))
                                    )
                                    dates[d_key] = _merge_intervals_1d(base_ivs + [iv1])
                            d_next = d + timedelta(days=1)
                            if e_time > time(0, 0):
                                _apply_day_iv(
                                    d_next,
                                    LocalInterval(start_local=time(0, 0), end_local=e_time),
                                    replace_day=False,
                                    replaced=replaced_days_l3,
                                )
        except (ValidationError, ValueError):
            item.is_ambiguous = True
            unresolved.append(item.model_dump(mode="json"))

    # ── LỚP 4: Ngoại lệ ngày cụ thể & Hoàn tác (specific_date / date_range với exclude / reset_override) ──
    for item in valid_windows:
        if item.kind not in ("specific_date", "date_range"):
            continue
        if item.op == "reset_override":
            for d in _item_dates(item):
                dates.pop(d.isoformat(), None)
        elif item.op == "exclude" or item.is_excluded:
            part_ivs = (
                _infer_part_of_day_exclude_intervals(item.raw_phrase)
                if (item.start_local is None or item.end_local is None)
                else []
            )
            for d in _item_dates(item):
                d_key = d.isoformat()
                if item.start_local is None or item.end_local is None:
                    if part_ivs:
                        current_ivs = (
                            dates[d_key]
                            if d_key in dates
                            else list(weekly_map.get(d.isoweekday(), []))
                        )
                        if current_ivs:
                            dates[d_key] = _subtract_intervals_1d(current_ivs, part_ivs)
                    else:
                        dates[d_key] = []
                else:
                    try:
                        busy_iv = LocalInterval(
                            start_local=time.fromisoformat(item.start_local),
                            end_local=time.fromisoformat(item.end_local),
                        )
                        current_ivs = (
                            dates[d_key]
                            if d_key in dates
                            else list(weekly_map.get(d.isoweekday(), []))
                        )
                        if current_ivs:
                            dates[d_key] = _subtract_intervals_1d(current_ivs, [busy_iv])
                    except (ValidationError, ValueError):
                        item.is_ambiguous = True
                        unresolved.append(item.model_dump(mode="json"))

    weekly: list[WeeklyRule] = []
    for w in sorted(weekly_map):
        for iv in _merge_intervals_1d(weekly_map[w]):
            weekly.append(
                WeeklyRule(
                    weekday=w,
                    start_local=iv.start_local,
                    end_local=iv.end_local,
                )
            )

    has_any_positive = bool(weekly or any(vals for vals in dates.values()))
    if not has_any_positive and not unresolved and windows:
        # Người dùng chỉ mới báo giờ bận/loại trừ mà chưa có khung giờ rảnh nền (#2)
        for item in windows:
            if item.is_excluded or item.op == "exclude":
                busy_hint = item.clarification_hint or (
                    f"Bạn đã báo khung bận '{item.raw_phrase}', nhưng chưa có khung giờ rảnh nền. "
                    "Bạn thường rảnh vào những khung giờ nào để mình xếp lịch và trừ giờ bận này ra?"
                )
                unresolved_item = item.model_copy(
                    update={"is_ambiguous": True, "clarification_hint": busy_hint}
                )
                unresolved.append(unresolved_item.model_dump(mode="json"))

    proposal = DraftAvailability(
        timezone=timezone_name,
        weekly_rules=weekly,
        date_overrides=[
            DateOverride(date=date.fromisoformat(day), intervals=_merge_intervals_1d(values))
            for day, values in sorted(dates.items())
        ],
    )
    # Giữ tương thích nháp cũ: AI chỉ nhắc lại giờ đã chọn không tự nâng sang nguồn mới.
    if draft.summary.availability is None and legacy is not None and not unresolved:
        old = DraftAvailability(
            timezone=legacy.timezone,
            weekly_rules=legacy.weekly_rules,
            date_overrides=legacy.date_overrides,
        )
        if proposal == old:
            return None, None
    return proposal, (windows, unresolved)


async def _summary_availability(
    summary: TaskSummary,
    user_id: str,
    db: AsyncSession | None,
) -> Availability | None:
    """Không tự nhận giờ rảnh do AI suy ra là nguồn đã được user xác nhận."""
    if summary.availability is not None:
        return None
    ref = summary.availability_ref
    if db is None or ref is None:
        return None
    availability = await get_user_availability(user_id, db)
    if availability is None or availability.availability_id != ref.availability_id:
        return None
    return availability

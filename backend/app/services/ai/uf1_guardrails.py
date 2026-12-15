"""Hậu kiểm rào chắn thời gian, phạm vi và tự đính chính UF1 sau bước LLM."""

from __future__ import annotations

import logging
import re
from collections.abc import Sequence
from datetime import UTC, date, datetime, timedelta
from typing import Any, Literal
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from app.schemas.common import ClarificationIssue
from app.schemas.task import (
    ExtractedFreeWindowSchema,
    ExtractedTimeConstraint,
    LLMTaskExtractionPayload,
    TaskExtractionResult,
)
from app.services.ai._facade import datetime_cls
from app.services.ai.prompts import UF1_FALLBACK_QUESTIONS
from app.services.ai.sanitization import (
    _I3_EVENING_PERIOD_RE,
    _I3_MORNING_PERIOD_RE,
    _I3_SINGLE_DAY_DEICTIC_RE,
    _I5_SCOPE_TIME_SPAN_RE,
    _SAME_TIME_INHERIT_RE,
    _T02_SINGLE_WINDOW_COMPLETION_RE,
    _T19_DEADLINE_KEYWORD_RE,
    _TIER3_BUSY_HINT_RE,
    _TIER3_DAILY_RE,
    _UF1_CONFLICT_POINTS,
    _UF1_FOLLOWUP_FIELDS,
    _UF1_MISSING_POINTS,
    _content_word_tokens,
    _extract_explicit_duration_minutes,
    _extract_grounded_quantitative_scope,
    _has_vietnamese_diacritics,
    _is_predominantly_english,
    _is_vietnamese_input,
    _requests_default_availability,
    _shift_hhmm_plus_12h,
    _strip_time_clauses_from_scope,
    _uf1_abandoned_question_terms,
    _uf1_issue_point,
    _uf1_question_key,
    _uf1_question_mentions_abandoned,
    _uf1_question_point,
)
from app.services.ai.temporal_anchoring import (
    _I4_PURE_TEMPORAL_FOLDED_TOKENS,
    _anchor_grounds_window,
    _anchor_matches_window,
    _extract_phrase_deictic_days,
    _filter_abandoned_temporal_anchors,
    _is_deadline_or_busy_only_anchor,
    _match_window_to_anchor,
    _pick_deadline_anchor,
    _prune_self_repaired_windows,
    _same_clause_prefix,
    _window_matches_previous_concrete,
)
from app.utils.temporal_parser import TemporalAnchor, extract_temporal_anchors
from app.utils.vietnamese_itn import normalize_vietnamese_transcript

logger = logging.getLogger(__name__)

_UF1_MISSING_MESSAGES = {
    "description": "Cần có mô tả hoặc mục tiêu công việc.",
    "title": "Chưa có tên công việc.",
    "scope": "Chưa rõ kết quả cần đạt.",
    "availability": "Chưa có khung giờ rảnh.",
    "deadline": "Chưa có hạn chót hoặc khung thực hiện.",
    "start": "Chưa có thời điểm bắt đầu.",
}
_UF1_MISSING_QUESTIONS = {
    **UF1_FALLBACK_QUESTIONS,
    "deadline": UF1_FALLBACK_QUESTIONS["time_constraint"],
    "title": "Bạn muốn đặt tên cho công việc này là gì?",
    "start": "Bạn bắt đầu được từ khi nào?",
}


_LEGACY_WINDOW_LABEL = re.compile(r"\bthứ\s+iso\s+[1-7]\s*:", re.IGNORECASE)
_COMPACT_WEEKLY_LABEL = re.compile(
    r"(?:T[2-7]|CN):\s*\d{2}:\d{2}\s*[–-]\s*\d{2}:\d{2}", re.IGNORECASE
)


def has_legacy_window_label(text: str) -> bool:
    """Nhãn tuần kỹ thuật từng được gửi trong ngữ cảnh UF1."""
    return bool(_LEGACY_WINDOW_LABEL.search(text))


def _accent_missing_issue(issue: ClarificationIssue) -> ClarificationIssue:
    point = _uf1_issue_point(issue)
    code = issue.code.strip().upper().removeprefix("AI_")
    if point is None or code not in _UF1_MISSING_POINTS.get(point, ()):
        return issue

    updates: dict[str, str] = {}
    if not _has_vietnamese_diacritics(issue.question):
        updates["question"] = _UF1_MISSING_QUESTIONS[point]
    if not _has_vietnamese_diacritics(issue.message):
        updates["message"] = _UF1_MISSING_MESSAGES[point]
    return issue.model_copy(update=updates) if updates else issue


def resolve_current_dt(timezone_name: str, reference_now: datetime | None = None) -> datetime:
    """Lấy đối tượng datetime hiện tại có múi giờ người dùng để Python kiểm chứng mốc thời gian."""
    base_now = reference_now or datetime_cls().now(UTC)
    try:
        tz = ZoneInfo(timezone_name)
    except ZoneInfoNotFoundError:
        tz = UTC
    if base_now.tzinfo is None:
        base_now = base_now.replace(tzinfo=UTC)
    return base_now.astimezone(tz)


def normalize_dt_for_compare(target_dt: datetime, reference_dt: datetime) -> datetime:
    """Chuẩn hóa múi giờ cho datetime trả về từ LLM để so sánh an toàn bằng Python."""
    if target_dt.tzinfo is None:
        return target_dt.replace(tzinfo=reference_dt.tzinfo)
    return target_dt.astimezone(reference_dt.tzinfo)


def enforce_uf1_temporal_guardrails(
    result: TaskExtractionResult,
    *,
    current_dt: datetime,
    timezone: str = "Asia/Ho_Chi_Minh",
    previous_time_constraint: ExtractedTimeConstraint | None = None,
    user_input: str = "",
    temporal_anchors: Sequence[TemporalAnchor] | None = None,
    previous_draft: LLMTaskExtractionPayload | None = None,
    followup_message: str | None = None,
    followup_anchors: Sequence[TemporalAnchor] | None = None,
    is_initial_turn: bool | None = None,
) -> TaskExtractionResult:
    """
    Kiểm chứng thời gian & cấu trúc bằng Python thuần túy (Hybrid Architecture Guardrail):
    - Tự chỉnh năm quá khứ khi LLM điền nhầm năm cũ cho ngày không ghi năm (TC-LIVE-05 T2).
    - I1–I5 Bất biến cấu trúc & toán lịch học (Calendar Math, Evidence Grounding,
      AM/PM & Single-Day Consistency, Turn-1 Lexical Grounding, Slot Isolation).
    - Không tin mù quáng phép so sánh ngày giờ của LLM — nếu deadline rơi vào quá khứ,
      bắt buộc bật cờ has_conflict=True và is_complete=False.
    """
    tc_for_tz = result.time_constraint
    anchor_tz = timezone
    if tc_for_tz is not None and tc_for_tz.input_timezone and tc_for_tz.input_timezone.strip():
        try:
            ZoneInfo(tc_for_tz.input_timezone.strip())
            anchor_tz = tc_for_tz.input_timezone.strip()
        except ZoneInfoNotFoundError:
            pass
    elif (
        previous_time_constraint is not None
        and previous_time_constraint.input_timezone
        and previous_time_constraint.input_timezone.strip()
    ):
        try:
            ZoneInfo(previous_time_constraint.input_timezone.strip())
            anchor_tz = previous_time_constraint.input_timezone.strip()
        except ZoneInfoNotFoundError:
            pass

    anchor_ref_for_filter = resolve_current_dt(anchor_tz, current_dt)
    if temporal_anchors is not None and anchor_tz == timezone:
        anchors = list(temporal_anchors)
    elif user_input and user_input.strip():
        anchors = extract_temporal_anchors(
            user_input, reference_now=anchor_ref_for_filter, timezone=anchor_tz
        )
    else:
        anchors = list(temporal_anchors) if temporal_anchors is not None else []

    resolved_followup_anchors: list[TemporalAnchor] = []
    if followup_message is not None and followup_message.strip():
        if followup_anchors is not None and anchor_tz == timezone:
            resolved_followup_anchors = list(followup_anchors)
        else:
            resolved_followup_anchors = extract_temporal_anchors(
                followup_message.strip(),
                reference_now=anchor_ref_for_filter,
                timezone=anchor_tz,
            )
    elif followup_anchors is not None:
        resolved_followup_anchors = list(followup_anchors)

    # Trụ cột 3 (ReALM Self-Repair): lọc bỏ TemporalAnchor nằm gọn trong mảnh bị user tự hủy
    if result.abandoned_phrases:
        if anchors and user_input and user_input.strip():
            anchors = _filter_abandoned_temporal_anchors(
                anchors,
                user_input,
                result.abandoned_phrases,
                reference_now=anchor_ref_for_filter,
                timezone=anchor_tz,
            )
        if resolved_followup_anchors and followup_message and followup_message.strip():
            resolved_followup_anchors = _filter_abandoned_temporal_anchors(
                resolved_followup_anchors,
                followup_message.strip(),
                result.abandoned_phrases,
                reference_now=anchor_ref_for_filter,
                timezone=anchor_tz,
            )

    abandoned_terms = _uf1_abandoned_question_terms(
        followup_message or user_input or "", result.abandoned_phrases
    )
    issues = [
        issue for issue in result.clarification_issues
        if not _uf1_question_mentions_abandoned(issue.question, abandoned_terms)
        and not has_legacy_window_label(issue.question)
    ]
    stale_conflict = any(
        _uf1_question_mentions_abandoned(issue.question, abandoned_terms)
        and (_uf1_issue_point(issue) in _UF1_CONFLICT_POINTS or "CONFLICT" in issue.code.upper())
        for issue in result.clarification_issues
    ) or any(
        _uf1_question_mentions_abandoned(question, abandoned_terms)
        and _uf1_question_point(question) in _UF1_CONFLICT_POINTS
        for question in result.clarification_questions
    )
    seen_questions = {_uf1_question_key(issue.question) for issue in issues}
    if _has_vietnamese_diacritics(user_input or ""):
        issues = [_accent_missing_issue(issue) for issue in issues]
        seen_questions.update(_uf1_question_key(issue.question) for issue in issues)
    structured_points = {_uf1_issue_point(issue) for issue in issues if issue.blocking}
    questions: list[str] = []
    for question in result.clarification_questions:
        key = _uf1_question_key(question)
        point = _uf1_question_point(question)
        if (
            not key or key in seen_questions
            or has_legacy_window_label(question)
            or _uf1_question_mentions_abandoned(question, abandoned_terms)
        ):
            continue
        if point is not None and point in structured_points and not (
            point == "availability" and extract_temporal_anchors(
                question, reference_now=anchor_ref_for_filter, timezone=anchor_tz,
            )
        ):
            # Câu hỏi giờ rảnh có ngày hoặc buổi riêng chỉ trùng khi khớp chính câu hỏi.
            continue
        seen_questions.add(key)
        questions.append(question)
    keep_conflict = not stale_conflict or any(
        "CONFLICT" in issue.code.upper() or _uf1_issue_point(issue) in _UF1_CONFLICT_POINTS
        for issue in issues
    ) or any(_uf1_question_point(question) in _UF1_CONFLICT_POINTS for question in questions)
    result = result.model_copy(
        update={
            "clarification_issues": issues,
            "clarification_questions": list(questions),
            "has_conflict": result.has_conflict and keep_conflict,
        }
    )
    force_incomplete = False
    result_updates: dict[str, Any] = {}
    english_questions_filtered = False
    if _is_vietnamese_input(user_input):
        vi_questions = [q for q in questions if not _is_predominantly_english(q)]
        if len(vi_questions) != len(questions):
            questions = vi_questions
            english_questions_filtered = True
            result_updates["clarification_questions"] = list(dict.fromkeys(questions))

    avail_clock_anchors = [
        a
        for a in anchors
        if a.has_explicit_clock_time and not _is_deadline_or_busy_only_anchor(a, user_input)
    ]
    followup_avail_clock_anchors = (
        [
            a
            for a in resolved_followup_anchors
            if a.has_explicit_clock_time
            and not _is_deadline_or_busy_only_anchor(a, followup_message or "")
        ]
        if (followup_message and followup_message.strip())
        else []
    )
    single_day_anchors = [
        a
        for a in anchors
        if a.is_single_day_deictic
        and a.resolved_date is not None
        and not a.weekday_date_conflict
        and not _is_deadline_or_busy_only_anchor(a, user_input)
    ]
    default_avail_ok = _requests_default_availability(user_input) or (
        bool(followup_message) and _requests_default_availability(followup_message)
    )
    turn_duration_minutes = (
        _extract_explicit_duration_minutes(followup_message)
        if (followup_message and followup_message.strip())
        else None
    )
    if turn_duration_minutes is None:
        turn_duration_minutes = _extract_explicit_duration_minutes(user_input)

    prev_concrete_pairs: set[tuple[str, str]] = set()
    prev_concrete_windows: list[ExtractedFreeWindowSchema] = []
    prev_open_windows: list[ExtractedFreeWindowSchema] = []
    if previous_draft is not None:
        for pw in previous_draft.structured_free_windows:
            if pw.is_excluded:
                continue
            if pw.start_local is not None and pw.end_local is not None:
                prev_concrete_pairs.add((pw.start_local, pw.end_local))
                prev_concrete_windows.append(pw)
            if pw.start_local is not None or pw.end_local is not None:
                prev_open_windows.append(pw)

    active_conflict_source = (
        resolved_followup_anchors
        if (followup_message is not None and followup_message.strip())
        else anchors
    )
    conflicting_anchors = [a for a in active_conflict_source if a.weekday_date_conflict]

    source_windows = list(result.structured_free_windows)
    # Lọc trước I1/I2. Một khoảng "ngày mai 8–12 giờ" không thể xác nhận
    # cả bảy quy tắc tuần có cùng hai mốc giờ trong lịch mặc định.
    if source_windows and not default_avail_ok:
        turn_text = (followup_message or "").strip() or user_input
        spoken_slots = {
            (a.iso_weekday, a.start_local, a.end_local)
            for a in active_conflict_source
            if a.iso_weekday and not _is_deadline_or_busy_only_anchor(a, turn_text)
        }
        copied_labels: set[str] = set()
        kept_windows = []
        for w in source_windows:
            label = w.raw_phrase.strip()
            if (
                w.kind == "weekly_rule"
                and not w.is_excluded
                and w.op in ("add", "replace_day")
                and (has_legacy_window_label(label) or _COMPACT_WEEKLY_LABEL.fullmatch(label))
                and (w.weekday, w.start_local, w.end_local) not in spoken_slots
                and label.casefold() not in turn_text.casefold()
                and not _window_matches_previous_concrete(w.model_dump(), prev_concrete_windows)
            ):
                copied_labels.add(label.casefold())
            else:
                kept_windows.append(w)
        if copied_labels:
            source_windows = kept_windows
            result_updates["structured_free_windows"] = source_windows
            result_updates["free_time_slots"] = [
                slot for slot in result.free_time_slots if slot.strip().casefold() not in copied_labels
            ]
            if not source_windows:
                result_updates["availability_update_mode"] = "merge"
                force_incomplete = not prev_concrete_windows
    h03_pruned_pre = False
    # UF1-H03 (pre-I1): loại sớm cửa sổ bị tự đính chính trước khi I1 đồng bộ ngày trên anchor gộp không dấu phẩy
    if len(source_windows) >= 2 and user_input and user_input.strip():
        pre_pruned_windows, pre_pruned_indices = _prune_self_repaired_windows(
            source_windows,
            user_input,
            reference_now=anchor_ref_for_filter,
            timezone=anchor_tz,
        )
        if pre_pruned_indices:
            h03_pruned_pre = True
            pre_pruned_phrases = {
                (source_windows[idx].raw_phrase or "").strip().casefold()
                for idx in pre_pruned_indices
                if (source_windows[idx].raw_phrase or "").strip()
            }
            source_windows = pre_pruned_windows
            result_updates["structured_free_windows"] = source_windows
            if pre_pruned_phrases and result.free_time_slots:
                filtered_slots = [
                    s
                    for s in result_updates.get("free_time_slots", result.free_time_slots)
                    if s.strip().casefold() not in pre_pruned_phrases
                ]
                if len(filtered_slots) != len(result.free_time_slots):
                    result_updates["free_time_slots"] = filtered_slots

    if source_windows:
        fixed_windows: list[ExtractedFreeWindowSchema] = []
        windows_changed = "structured_free_windows" in result_updates
        for w in source_windows:
            w_payload = w.model_dump()
            w_changed = False
            guardrail_forced_ambiguous = False

            # 0. Tự sửa năm quá khứ khi người dùng không ghi năm
            for attr in ("date", "date_from", "date_to"):
                raw_d = w_payload.get(attr)
                if isinstance(raw_d, str) and len(raw_d) == 10:
                    try:
                        parsed_d = date.fromisoformat(raw_d)
                    except ValueError:
                        continue
                    year_str = f"{parsed_d.year:04d}"
                    if (
                        parsed_d.year < current_dt.year
                        and year_str not in w.raw_phrase
                        and year_str not in user_input
                    ):
                        try:
                            w_payload[attr] = parsed_d.replace(year=current_dt.year).isoformat()
                            w_changed = True
                        except ValueError:
                            pass
            if (
                w_changed
                and w.is_ambiguous
                and w.clarification_hint
                and "mâu thuẫn giữa thứ và ngày" in w.clarification_hint
            ):
                w_payload["clarification_hint"] = None

            # I3a: Nhất quán sáng/chiều/tối trên giờ 1..11 (chỉ khi khoảng hợp lệ, không đảo/chập giờ)
            raw_phrase = str(w_payload.get("raw_phrase") or "")
            if (
                not w_payload.get("is_excluded")
                and raw_phrase
                and _I3_EVENING_PERIOD_RE.search(raw_phrase)
                and not _I3_MORNING_PERIOD_RE.search(raw_phrase)
            ):
                s_loc = w_payload.get("start_local")
                e_loc = w_payload.get("end_local")
                shifted_s = _shift_hhmm_plus_12h(s_loc)
                shifted_e = _shift_hhmm_plus_12h(e_loc)
                end_only_period = bool(
                    e_loc is not None
                    and shifted_e == e_loc
                    and not _I3_EVENING_PERIOD_RE.search(
                        re.split(r"\b(?:đến|tới)\b|[-–~]", raw_phrase, maxsplit=1)[0]
                    )
                    and re.search(
                        r"(?:đến|tới|-|–|~)\s*(?:buổi\s+)?(?:chiều|tối)\s+\d",
                        raw_phrase,
                        re.IGNORECASE,
                    )
                )
                if shifted_s != s_loc and not end_only_period:
                    if e_loc is None or shifted_e != e_loc or (
                        shifted_s is not None and shifted_s < e_loc
                    ):
                        w_payload["start_local"] = shifted_s
                        w_changed = True
                        if shifted_e != e_loc and (
                            shifted_s is None or shifted_e is None or shifted_s < shifted_e
                        ):
                            w_payload["end_local"] = shifted_e
                elif (
                    shifted_e != e_loc
                    and s_loc is not None
                    and shifted_e is not None
                    and s_loc < shifted_e
                ):
                    w_payload["end_local"] = shifted_e
                    w_changed = True

            # I3b: Chỉ từ chỉ định 1 ngày ("hôm nay/tối nay/ngày mai") không đi kèm "hằng/mỗi ngày"
            phrase_deictic_days = _extract_phrase_deictic_days(raw_phrase)

            if (
                w_payload.get("kind") == "daily"
                and raw_phrase
                and _I3_SINGLE_DAY_DEICTIC_RE.search(raw_phrase)
                and not _TIER3_DAILY_RE.search(raw_phrase)
                and len(single_day_anchors) <= 1
                and len(phrase_deictic_days) <= 1
            ):
                matched_deictic = (
                    single_day_anchors[0] if len(single_day_anchors) == 1 else None
                )
                resolved_single_date: str | None = (
                    matched_deictic.resolved_date if matched_deictic is not None else None
                )
                if resolved_single_date is None:
                    if "tomorrow" in phrase_deictic_days:
                        resolved_single_date = (current_dt.date() + timedelta(days=1)).isoformat()
                    elif "mot" in phrase_deictic_days:
                        resolved_single_date = (current_dt.date() + timedelta(days=2)).isoformat()
                    else:
                        resolved_single_date = current_dt.date().isoformat()
                w_payload["kind"] = "specific_date"
                w_payload["date"] = resolved_single_date
                w_payload["weekday"] = None
                w_payload["weekdays"] = None
                w_changed = True

            # I1: Kiểm chứng toán lịch học (Thứ ↔ Ngày) cho cửa sổ rảnh
            current_win_view = ExtractedFreeWindowSchema.model_validate(w_payload)
            is_prev_concrete_carryover = _window_matches_previous_concrete(
                w_payload, prev_concrete_windows
            )
            matched_anchor = _match_window_to_anchor(current_win_view, anchors, user_input)
            conflict_anchor = (
                matched_anchor
                if (matched_anchor is not None and matched_anchor.weekday_date_conflict)
                else next(
                    (
                        ca
                        for ca in conflicting_anchors
                        if (
                            (w_payload.get("date") and w_payload.get("date") == ca.explicit_date)
                            or (
                                w_payload.get("weekday") is not None
                                and w_payload.get("weekday") == ca.iso_weekday
                            )
                        )
                    ),
                    None,
                )
            )
            if conflict_anchor is not None:
                hint = (
                    f"Thứ và ngày trong '{conflict_anchor.raw_span}' không khớp trên lịch thực tế, "
                    "bạn xác nhận lại ngày chính xác giúp mình nhé?"
                )
                w_payload["is_ambiguous"] = True
                guardrail_forced_ambiguous = True
                if not w_payload.get("clarification_hint"):
                    w_payload["clarification_hint"] = hint
                w_changed = True
                force_incomplete = True
                if hint not in questions and not any(
                    "không khớp" in q.lower() or "mâu thuẫn" in q.lower() for q in questions
                ):
                    questions.append(hint)
            else:
                skip_anchor_date_override = bool(
                    is_prev_concrete_carryover
                    and followup_message
                    and followup_message.strip()
                    and matched_anchor is not None
                    and _anchor_matches_window(current_win_view, matched_anchor, user_input) < 2
                )
                if (
                    not skip_anchor_date_override
                    and w_payload.get("kind") == "specific_date"
                    and matched_anchor is not None
                    and matched_anchor.resolved_date is not None
                    and w_payload.get("date") != matched_anchor.resolved_date
                ):
                    w_payload["date"] = matched_anchor.resolved_date
                    w_changed = True
                elif (
                    not is_prev_concrete_carryover
                    and w_payload.get("kind") == "specific_date"
                    and len(phrase_deictic_days) == 1
                    and not re.search(r"\b\d{1,2}/\d{1,2}\b|\b\d{4}-\d{2}-\d{2}\b", raw_phrase)
                ):
                    deictic_offset = (
                        1
                        if "tomorrow" in phrase_deictic_days
                        else (2 if "mot" in phrase_deictic_days else 0)
                    )
                    expected_deictic_date = (
                        anchor_ref_for_filter.date() + timedelta(days=deictic_offset)
                    ).isoformat()
                    if w_payload.get("date") != expected_deictic_date:
                        w_payload["date"] = expected_deictic_date
                        w_changed = True
                if w_payload.get("kind") == "specific_date" and w_payload.get("date"):
                    try:
                        iso_of_date = date.fromisoformat(str(w_payload["date"])).isoweekday()
                        if (
                            w_payload.get("weekday") is not None
                            and w_payload.get("weekday") != iso_of_date
                        ):
                            w_payload["weekday"] = iso_of_date
                            w_changed = True
                    except ValueError:
                        pass
                elif (
                    w_payload.get("kind") == "weekly_rule"
                    and w_payload.get("weekday") is not None
                    and not w_payload.get("weekdays")
                    and matched_anchor is not None
                    and matched_anchor.iso_weekday is not None
                    and w_payload.get("weekday") != matched_anchor.iso_weekday
                ):
                    w_payload["weekday"] = matched_anchor.iso_weekday
                    w_changed = True

            # I2: Bất biến căn cứ bằng chứng ở cấp từng cửa sổ rảnh
            s_loc_final = w_payload.get("start_local")
            e_loc_final = w_payload.get("end_local")
            if (
                not w_payload.get("is_excluded")
                and s_loc_final is not None
                and e_loc_final is not None
            ):
                has_duration_signal = (
                    w_payload.get("duration_minutes") is not None
                    or turn_duration_minutes is not None
                    or _extract_explicit_duration_minutes(raw_phrase) is not None
                )
                w_date = w_payload.get("date")
                w_wd = w_payload.get("weekday")
                w_wds = w_payload.get("weekdays") or []
                w_kind = w_payload.get("kind")

                grounded_by_prev_open = False
                if has_duration_signal and prev_open_windows:
                    for pw in prev_open_windows:
                        endpoint_ok = (
                            pw.start_local is not None and s_loc_final == pw.start_local
                        ) or (
                            pw.end_local is not None and e_loc_final == pw.end_local
                        )
                        if not endpoint_ok:
                            continue
                        day_ok = (
                            (w_date and pw.date and w_date == pw.date)
                            or (w_wd is not None and pw.weekday is not None and w_wd == pw.weekday)
                            or (w_wds and pw.weekdays and bool(set(w_wds) & set(pw.weekdays)))
                            or (w_kind == "daily" and pw.kind == "daily")
                            or (pw.date is None and pw.weekday is None and not pw.weekdays)
                            or (w_date is None and w_wd is None and not w_wds)
                        )
                        if day_ok:
                            grounded_by_prev_open = True
                            break

                grounded_by_anchor = _anchor_grounds_window(
                    matched_anchor,
                    avail_clock_anchors,
                    user_input,
                    s_loc_final,
                    e_loc_final,
                    has_duration_signal,
                )
                if (
                    not grounded_by_anchor
                    and matched_anchor is not None
                    and not _is_deadline_or_busy_only_anchor(matched_anchor, user_input)
                    and (avail_clock_anchors or prev_concrete_pairs)
                    and (_SAME_TIME_INHERIT_RE.search(raw_phrase) or _SAME_TIME_INHERIT_RE.search(user_input))
                ):
                    grounded_by_anchor = True

                matched_prev_concrete = _window_matches_previous_concrete(
                    w_payload, prev_concrete_windows
                )
                is_window_grounded = (
                    default_avail_ok
                    or matched_prev_concrete
                    or grounded_by_prev_open
                    or grounded_by_anchor
                )
                if (
                    is_window_grounded
                    and followup_message
                    and followup_message.strip()
                    and not matched_prev_concrete
                ):
                    # Cô lập bằng chứng lượt followup để giờ cũ trong raw_input không hợp thức hóa giờ mới bịa.
                    followup_text = followup_message.strip()
                    followup_default_avail_ok = bool(
                        _requests_default_availability(followup_text)
                    ) or (
                        default_avail_ok
                        and not resolved_followup_anchors
                        and not _UF1_FOLLOWUP_FIELDS[1].search(followup_text)
                    )
                    followup_same_time = bool(
                        (followup_avail_clock_anchors or prev_concrete_pairs)
                        and (
                            _SAME_TIME_INHERIT_RE.search(raw_phrase)
                            or _SAME_TIME_INHERIT_RE.search(followup_text)
                        )
                    )
                    matched_followup_anchor = _match_window_to_anchor(
                        current_win_view, resolved_followup_anchors, followup_text
                    )
                    followup_anchor_ok = _anchor_grounds_window(
                        matched_followup_anchor,
                        followup_avail_clock_anchors,
                        followup_text,
                        s_loc_final,
                        e_loc_final,
                        has_duration_signal,
                    )
                    followup_grounded = bool(
                        followup_default_avail_ok
                        or grounded_by_prev_open
                        or followup_same_time
                        or followup_anchor_ok
                    )
                    if not followup_grounded:
                        is_window_grounded = False
                if not is_window_grounded:
                    phrase_label = raw_phrase or "này"
                    hint = (
                        f"Khung giờ '{phrase_label}' bạn có thể làm cụ thể từ mấy giờ đến mấy giờ "
                        "để mình xếp lịch chuẩn xác?"
                    )
                    w_payload["is_ambiguous"] = True
                    w_payload["start_local"] = None
                    w_payload["end_local"] = None
                    guardrail_forced_ambiguous = True
                    if not w_payload.get("clarification_hint"):
                        w_payload["clarification_hint"] = hint
                    w_changed = True
                    force_incomplete = True
                    if hint not in questions and not any(
                        "từ mấy giờ đến mấy giờ" in q.lower() for q in questions
                    ):
                        questions.append(hint)

            # Câu hỏi vừa tạo ở I2 đã qua kiểm tra trùng. Chỉ bổ sung gợi ý có sẵn.
            existing_hint = str(w_payload.get("clarification_hint") or "").strip()
            if w.clarification_hint and existing_hint:
                if not w_payload.get("is_ambiguous"):
                    w_payload["is_ambiguous"] = True
                    w_changed = True
                guardrail_forced_ambiguous = True
                force_incomplete = True
                if existing_hint not in questions:
                    questions.append(existing_hint)

            if w_changed:
                validated_w = ExtractedFreeWindowSchema.model_validate(w_payload)
                if guardrail_forced_ambiguous and not validated_w.is_ambiguous:
                    validated_w = validated_w.model_copy(
                        update={
                            "is_ambiguous": True,
                            "clarification_hint": w_payload.get("clarification_hint"),
                        }
                    )
                fixed_windows.append(validated_w)
                windows_changed = True
            else:
                fixed_windows.append(w)

        if windows_changed:
            result_updates["structured_free_windows"] = fixed_windows
            current_windows = fixed_windows
        else:
            current_windows = list(source_windows)
    else:
        current_windows = []

    # UF1-H03 (post-I3): chỉ chạy nếu pre-I1 chưa cắt (VD: cửa sổ ban đầu ở dạng daily được I3b đổi sang specific_date)
    if not h03_pruned_pre and len(current_windows) >= 2 and user_input and user_input.strip():
        pruned_windows, pruned_indices = _prune_self_repaired_windows(
            current_windows,
            user_input,
            reference_now=anchor_ref_for_filter,
            timezone=anchor_tz,
        )
        if pruned_indices:
            pruned_phrases = {
                (current_windows[idx].raw_phrase or "").strip().casefold()
                for idx in pruned_indices
                if (current_windows[idx].raw_phrase or "").strip()
            }
            current_windows = pruned_windows
            result_updates["structured_free_windows"] = current_windows
            if pruned_phrases and result.free_time_slots:
                filtered_slots = [
                    s
                    for s in result_updates.get("free_time_slots", result.free_time_slots)
                    if s.strip().casefold() not in pruned_phrases
                ]
                if len(filtered_slots) != len(result.free_time_slots):
                    result_updates["free_time_slots"] = filtered_slots

    # I5: Cô lập trường scope nếu rò rỉ khung giờ rảnh (không cắt nhầm timestamp video/audio như 01:30-03:45)
    if result.scope and _I5_SCOPE_TIME_SPAN_RE.search(result.scope):
        window_pairs: set[tuple[str, str]] = set()
        for w_item in (*result.structured_free_windows, *current_windows):
            if w_item.start_local and w_item.end_local:
                window_pairs.add((w_item.start_local, w_item.end_local))
        cleaned_scope = _strip_time_clauses_from_scope(result.scope, window_pairs)
        if cleaned_scope != result.scope:
            result_updates["scope"] = cleaned_scope
            if cleaned_scope is None:
                force_incomplete = True
                scope_q = UF1_FALLBACK_QUESTIONS["scope"]
                if not any("phạm vi" in q.lower() or "kết quả" in q.lower() for q in questions):
                    questions.append(scope_q)

    # I1 bổ sung: nếu input có mâu thuẫn Thứ ↔ Ngày (ví dụ ngay ở deadline) nhưng không rơi vào window
    if conflicting_anchors:
        force_incomplete = True
        conflict_q = (
            f"Thứ và ngày trong '{conflicting_anchors[0].raw_span}' không khớp trên lịch thực tế, "
            "bạn xác nhận lại ngày chính xác giúp mình nhé?"
        )
        if not any("không khớp" in q.lower() or "mâu thuẫn" in q.lower() for q in questions):
            questions.append(conflict_q)

    # I4: Bất biến bám từ vựng Turn-1 — chặn tiêu đề tự bịa không liên quan đầu vào
    if is_initial_turn is not None:
        turn1_active = is_initial_turn
    elif previous_draft is None:
        turn1_active = True
    else:
        prev_title_clean = (previous_draft.title or "").strip()
        prev_content_clean = (previous_draft.content or "").strip()
        prev_has_prior_fields = bool(
            (previous_draft.scope or "").strip()
            or previous_draft.structured_free_windows
            or previous_draft.free_time_slots
            or previous_draft.deadline is not None
            or (
                previous_draft.time_constraint is not None
                and (
                    previous_draft.time_constraint.deadline_at is not None
                    or previous_draft.time_constraint.finish_by_at is not None
                )
            )
        )
        if not prev_title_clean and not prev_content_clean and not prev_has_prior_fields:
            turn1_active = True
        elif followup_message is not None and followup_message.strip():
            turn1_active = False
        elif (
            not prev_title_clean
            and not prev_has_prior_fields
            and normalize_vietnamese_transcript(prev_content_clean) == user_input.strip()
        ):
            turn1_active = True
        else:
            turn1_active = False

    if (
        turn1_active
        and result.title
        and result.title.strip()
        and user_input
        and user_input.strip()
    ):
        title_tokens = _content_word_tokens(result.title)
        user_tokens = set(_content_word_tokens(user_input))
        if previous_draft is not None:
            if previous_draft.title and previous_draft.title.strip():
                user_tokens |= _content_word_tokens(previous_draft.title)
            if previous_draft.content and previous_draft.content.strip():
                user_tokens |= _content_word_tokens(previous_draft.content)
        content_tokens = (
            _content_word_tokens(result.content)
            if result.content and result.content.strip()
            else set()
        )
        has_lexical_grounding = bool(
            (title_tokens & user_tokens)
            or (
                content_tokens
                and (content_tokens & user_tokens)
                and (title_tokens & content_tokens)
            )
        )
        non_temporal_user_tokens = user_tokens - _I4_PURE_TEMPORAL_FOLDED_TOKENS
        if title_tokens and non_temporal_user_tokens and not has_lexical_grounding:
            force_incomplete = True
            title_q = (
                f"Mình ghi nhận tên công việc dự kiến là '{result.title.strip()}', "
                "bạn xác nhận lại nội dung chính xác giúp mình nhé?"
            )
            if title_q not in questions:
                questions.append(title_q)
            existing_issues = list(
                result_updates.get("clarification_issues", result.clarification_issues)
            )
            if not any(
                iss.code == "AI_TITLE_CONFIRMATION_REQUIRED" or iss.field_path == "title"
                for iss in existing_issues
            ):
                existing_issues.append(
                    ClarificationIssue(
                        code="AI_TITLE_CONFIRMATION_REQUIRED",
                        field_path="title",
                        message="Tên công việc dự kiến chưa khớp từ khóa trong nội dung bạn nêu.",
                        question=title_q,
                        blocking=True,
                    )
                )
                result_updates["clarification_issues"] = existing_issues

    # Khôi phục scope định lượng chuẩn ngữ pháp khi LLM bỏ quên scope=None dù title/content + user_input có định lượng rõ
    scope_recovered = False
    effective_scope_now = result_updates.get("scope", result.scope)
    has_scope_choice_issue = any(
        iss.code in {"AI_SCOPE_CHOICE_REQUIRED", "SCOPE_CHOICE_REQUIRED"}
        for iss in result_updates.get("clarification_issues", result.clarification_issues)
    )
    if (
        (effective_scope_now is None or not str(effective_scope_now).strip())
        and not has_scope_choice_issue
        and user_input
        and user_input.strip()
    ):
        recovered_scope = _extract_grounded_quantitative_scope(
            title=result.title,
            content=result.content,
            user_input=user_input,
        )
        if recovered_scope:
            scope_recovered = True
            result_updates["scope"] = recovered_scope
            _missing_scope_codes = {
                "MISSING_SCOPE",
                "AI_MISSING_SCOPE",
                "SCOPE_REQUIRED",
                "AI_SCOPE_REQUIRED",
            }
            _scope_q_kws = (
                "phạm vi",
                "đầu ra",
                "kết quả mong muốn",
                "số lượng",
                "bao nhiêu trang",
                "mấy trang",
                "bao nhiêu chương",
                "số trang",
                "số chương",
                "số bài",
                "số câu",
            )
            questions = [
                q for q in questions
                if _uf1_question_point(q) != "scope"
                and not any(kw in q.lower() for kw in _scope_q_kws)
            ]
            cur_issues = list(
                result_updates.get("clarification_issues", result.clarification_issues)
            )
            filtered_scope_issues = [
                iss
                for iss in cur_issues
                if not (
                    iss.code in _missing_scope_codes
                    or (
                        iss.field_path == "scope"
                        and "choice" not in iss.code.lower()
                        and "review" not in iss.code.lower()
                        and "conflict" not in iss.code.lower()
                    )
                )
            ]
            result_updates["clarification_issues"] = filtered_scope_issues
            result_updates["clarification_questions"] = list(dict.fromkeys(questions))

    if result_updates:
        result = result.model_copy(update=result_updates)

    # UF1-T02: Suy diễn time_constraint(kind="window") cho câu làm gọn trong 1 phiên cụ thể duy nhất
    t02_synthesized_future = False
    if (
        result.time_constraint is None
        and result.deadline is None
        and not result.has_conflict
        and user_input
        and _T02_SINGLE_WINDOW_COMPLETION_RE.search(user_input)
    ):
        t02_positive_windows = [
            w
            for w in current_windows
            if not w.is_excluded and w.op in ("add", "replace_day")
        ]
        if len(t02_positive_windows) == 1:
            only_w = t02_positive_windows[0]
            if (
                only_w.kind == "specific_date"
                and only_w.date
                and only_w.start_local
                and only_w.end_local
                and not only_w.is_ambiguous
                and only_w.start_local < only_w.end_local
            ):
                t02_tz_name = (
                    only_w.window_timezone.strip()
                    if only_w.window_timezone and only_w.window_timezone.strip()
                    else anchor_tz
                )
                try:
                    t02_tz = ZoneInfo(t02_tz_name)
                    resolved_t02_tz = t02_tz_name
                except ZoneInfoNotFoundError:
                    try:
                        t02_tz = ZoneInfo(timezone)
                        resolved_t02_tz = timezone
                    except ZoneInfoNotFoundError:
                        t02_tz = UTC
                        resolved_t02_tz = "UTC"
                try:
                    w_d = date.fromisoformat(only_w.date)
                    s_h, s_m = (int(p) for p in only_w.start_local.split(":", 1))
                    e_h, e_m = (int(p) for p in only_w.end_local.split(":", 1))
                    win_start_dt: datetime | None = datetime(
                        w_d.year, w_d.month, w_d.day, s_h, s_m, tzinfo=t02_tz
                    )
                    win_end_dt: datetime | None = datetime(
                        w_d.year, w_d.month, w_d.day, e_h, e_m, tzinfo=t02_tz
                    )
                except (ValueError, TypeError):
                    win_start_dt = None
                    win_end_dt = None
                if (
                    win_start_dt is not None
                    and win_end_dt is not None
                    and win_start_dt < win_end_dt
                ):
                    synthesized_tc = ExtractedTimeConstraint(
                        kind="window",
                        start_at=win_start_dt,
                        finish_by_at=win_end_dt,
                        input_timezone=resolved_t02_tz,
                    )
                    t02_ref_dt = resolve_current_dt(resolved_t02_tz, current_dt)
                    t02_updates: dict[str, Any] = {
                        "time_constraint": synthesized_tc,
                        "deadline": win_end_dt,
                    }
                    if win_end_dt > t02_ref_dt:
                        t02_synthesized_future = True
                        _t02_missing_dl_codes = {
                            "MISSING_TIME_CONSTRAINT",
                            "AI_MISSING_TIME_CONSTRAINT",
                            "MISSING_DEADLINE",
                            "AI_MISSING_DEADLINE",
                            "AI_TIME_INCOMPLETE",
                        }
                        questions = [
                            q
                            for q in questions
                            if not (
                                any(
                                    kw in q.lower()
                                    for kw in (
                                        "hạn chót",
                                        "deadline",
                                        "khi nào bạn cần hoàn thành",
                                    )
                                )
                                and not any(
                                    keep_kw in q.lower()
                                    for keep_kw in (
                                        "đã qua",
                                        "quá khứ",
                                        "sau hạn chót",
                                        "mâu thuẫn",
                                        "không khớp",
                                    )
                                )
                            )
                        ]
                        filtered_issues = [
                            iss
                            for iss in result.clarification_issues
                            if not (
                                iss.code in _t02_missing_dl_codes
                                or (
                                    iss.field_path == "time_constraint"
                                    and "conflict" not in iss.code.lower()
                                    and "confirm" not in iss.code.lower()
                                    and "review" not in iss.code.lower()
                                )
                            )
                        ]
                        t02_updates["clarification_questions"] = list(
                            dict.fromkeys(questions)
                        )
                        t02_updates["clarification_issues"] = filtered_issues
                    result = result.model_copy(update=t02_updates)

    tc = result.time_constraint
    tc_deadline = tc.deadline_at if tc is not None else None
    tc_finish_by = tc.finish_by_at if tc is not None else None
    end = tc_deadline or tc_finish_by or result.deadline
    if end is not None:
        candidate_tz = (
            tc.input_timezone.strip()
            if tc is not None and tc.input_timezone and tc.input_timezone.strip()
            else (
                previous_time_constraint.input_timezone.strip()
                if previous_time_constraint is not None
                and previous_time_constraint.input_timezone
                and previous_time_constraint.input_timezone.strip()
                else timezone
            )
        )
        try:
            ZoneInfo(candidate_tz)
            resolved_tz = candidate_tz
        except ZoneInfoNotFoundError:
            resolved_tz = timezone
        tz_ref_dt = resolve_current_dt(resolved_tz, current_dt)
        norm_end = normalize_dt_for_compare(end, tz_ref_dt)

        # I1: Kiểm chứng & tự sửa ngày deadline theo anchor không mâu thuẫn (ưu tiên followup_anchors ở Turn 2)
        prev_end_exists = bool(
            previous_time_constraint is not None
            and (
                previous_time_constraint.deadline_at is not None
                or previous_time_constraint.finish_by_at is not None
            )
        ) or bool(previous_draft is not None and previous_draft.deadline is not None)

        if resolved_followup_anchors:
            dl_anchor = _pick_deadline_anchor(
                resolved_followup_anchors,
                current_windows,
                followup_message or "",
            )
            if dl_anchor is None and not prev_end_exists:
                dl_anchor = _pick_deadline_anchor(anchors, current_windows, user_input)
        elif followup_message is not None and followup_message.strip() and prev_end_exists:
            dl_anchor = None
        else:
            dl_anchor = _pick_deadline_anchor(anchors, current_windows, user_input)
        if (
            dl_anchor is not None
            and not dl_anchor.weekday_date_conflict
            and dl_anchor.resolved_date is not None
        ):
            try:
                expected_dl_date = date.fromisoformat(dl_anchor.resolved_date)
            except ValueError:
                expected_dl_date = None
            if (
                expected_dl_date is not None
                and norm_end.date() != expected_dl_date
                and end.date() != expected_dl_date
            ):
                norm_end = norm_end.replace(
                    year=expected_dl_date.year,
                    month=expected_dl_date.month,
                    day=expected_dl_date.day,
                )
                end = norm_end

        if tc is not None and tc.kind in {"deadline", "window"}:
            if tc.kind == "window" and tc_finish_by is None and tc_deadline is not None:
                kind: Literal["deadline", "window"] = "deadline"
            elif tc.kind == "deadline" and tc_deadline is None and tc_finish_by is not None:
                kind = "window"
            else:
                kind = tc.kind
        elif tc_finish_by is not None and tc_deadline is None:
            kind = "window"
        else:
            kind = "deadline"

        # UF1-T19: Bác bỏ deadline bị LLM đoán nhầm từ ngày chỉ mang ngữ nghĩa bận/kẹt
        prev_tc_end = (
            (previous_time_constraint.deadline_at or previous_time_constraint.finish_by_at)
            if previous_time_constraint is not None
            else None
        )
        prev_tc_date = (
            normalize_dt_for_compare(prev_tc_end, tz_ref_dt).date()
            if prev_tc_end is not None
            else None
        )
        rejected_busy_deadline = False
        if kind == "deadline" and norm_end.date() != prev_tc_date:
            dl_day_iso = norm_end.date().isoformat()
            dl_day_anchors = [
                a
                for a in anchors
                if a.resolved_date == dl_day_iso or a.explicit_date == dl_day_iso
            ]
            if dl_day_anchors:
                def _is_busy_only_day_anchor(a: TemporalAnchor) -> bool:
                    prefix_25 = _same_clause_prefix(user_input, a.span_start, lookback=25)
                    has_busy = bool(
                        _TIER3_BUSY_HINT_RE.search(a.raw_span)
                        or _TIER3_BUSY_HINT_RE.search(prefix_25)
                    )
                    has_dl_kw = bool(
                        _T19_DEADLINE_KEYWORD_RE.search(a.raw_span)
                        or _T19_DEADLINE_KEYWORD_RE.search(prefix_25)
                    )
                    return has_busy and not has_dl_kw

                if all(_is_busy_only_day_anchor(a) for a in dl_day_anchors):
                    rejected_busy_deadline = True
                    result = result.model_copy(
                        update={"deadline": None, "time_constraint": None}
                    )
                    force_incomplete = True
                    t19_dl_q = UF1_FALLBACK_QUESTIONS["time_constraint"]
                    if not any(
                        kw in q.lower()
                        for q in questions
                        for kw in ("hạn chót", "deadline", "khi nào bạn cần hoàn thành")
                    ):
                        questions.append(t19_dl_q)

        if not rejected_busy_deadline:
            normalized_deadline = normalize_dt_for_compare(end, current_dt)
            if normalized_deadline <= current_dt:
                past_question = "Hạn chót đã qua. Bạn muốn đổi sang lúc nào?"
                if "past" not in structured_points and not any(
                    _uf1_question_point(q) == "past" for q in questions
                ):
                    questions.append(past_question)
                return result.model_copy(
                    update={
                        "has_conflict": True,
                        "is_complete": False,
                        "clarification_questions": list(dict.fromkeys(questions)),
                    }
                )

            if tc is not None and tc.start_at is not None:
                norm_start = normalize_dt_for_compare(tc.start_at, tz_ref_dt)
            elif (
                previous_time_constraint is not None
                and previous_time_constraint.start_at is not None
                and normalize_dt_for_compare(
                    previous_time_constraint.start_at, tz_ref_dt
                )
                < norm_end
            ):
                norm_start = normalize_dt_for_compare(
                    previous_time_constraint.start_at, tz_ref_dt
                )
            else:
                norm_start = tz_ref_dt

            # Giữ mốc bắt đầu tường minh khi nó mâu thuẫn với hạn, kể cả khi LLM
            # thay mốc này bằng ngày hiện tại. UF1 sẽ yêu cầu sửa cả ràng buộc.
            explicit_starts = [
                datetime.fromisoformat(f"{anchor.resolved_date}T{anchor.start_local}")
                .replace(tzinfo=tz_ref_dt.tzinfo)
                for anchor in (resolved_followup_anchors if followup_message else anchors)
                if anchor.has_explicit_clock_time
                and anchor.resolved_date
                and anchor.start_local
                and not anchor.weekday_date_conflict
                and re.match(r"^bắt đầu\s+(?:(?:lúc|từ)\s+)?\d", anchor.raw_span, re.IGNORECASE)
            ]
            if (
                kind == "deadline"
                and resolved_tz == anchor_tz
                and len(explicit_starts) == 1
                and explicit_starts[0] >= norm_end
            ):
                norm_start = explicit_starts[0]
            if norm_start >= norm_end:
                force_incomplete = True
                if "order" not in structured_points and not any(
                    _uf1_question_point(q) == "order" for q in questions
                ):
                    questions.append("Bạn muốn đổi giờ bắt đầu hay hạn chót?")
            updated_tc = ExtractedTimeConstraint(
                kind=kind,
                start_at=norm_start,
                deadline_at=norm_end if kind == "deadline" else None,
                finish_by_at=norm_end if kind == "window" else None,
                input_timezone=resolved_tz,
            )
            final_updates: dict[str, Any] = {
                "deadline": norm_end,
                "time_constraint": updated_tc,
            }
            if norm_start >= norm_end:
                final_updates["has_conflict"] = True
            positive_windows = [
                w
                for w in current_windows
                if not w.is_excluded and w.op in ("add", "replace_day")
            ]
            if positive_windows and all(
                (w.kind == "specific_date" and bool(w.date))
                or (w.kind == "date_range" and bool(w.date_from))
                for w in positive_windows
            ) and all(
                not w.window_timezone or w.window_timezone == resolved_tz
                for w in positive_windows
            ):
                earliest_win_dates: list[date] = []
                for w in positive_windows:
                    raw_earliest = w.date if w.kind == "specific_date" else w.date_from
                    if raw_earliest:
                        try:
                            earliest_win_dates.append(date.fromisoformat(raw_earliest))
                        except ValueError:
                            pass
                if (
                    len(earliest_win_dates) == len(positive_windows)
                    and all(d > norm_end.date() for d in earliest_win_dates)
                ):
                    after_dl_q = "Bạn muốn đổi giờ rảnh sau hạn chót hay dời hạn?"
                    if "outside" not in structured_points and not any(
                        _uf1_question_point(q) == "outside" for q in questions
                    ):
                        questions.append(after_dl_q)
                    final_updates["has_conflict"] = True
                    force_incomplete = True

            if (
                english_questions_filtered
                and not questions
                and (
                    force_incomplete
                    or not result.is_complete
                    or any(w.is_ambiguous for w in current_windows)
                )
            ):
                questions.append(
                    "Bạn bổ sung hoặc xác nhận lại các thông tin còn thiếu giúp mình nhé?"
                )
            if force_incomplete or any(w.is_ambiguous for w in current_windows):
                final_updates["is_complete"] = False
                final_updates["clarification_questions"] = list(dict.fromkeys(questions))
            elif (
                (t02_synthesized_future or scope_recovered)
                and not result.has_conflict
                and not final_updates.get("has_conflict")
                and bool(result.title and result.title.strip())
                and bool(result.scope and result.scope.strip())
                and bool(positive_windows)
                and not questions
                and not any(iss.blocking for iss in result.clarification_issues)
            ):
                final_updates["is_complete"] = True
                final_updates["clarification_questions"] = []
            elif english_questions_filtered:
                final_updates["clarification_questions"] = list(dict.fromkeys(questions))
            return result.model_copy(update=final_updates)

    if (
        english_questions_filtered
        and not questions
        and (
            force_incomplete
            or not result.is_complete
            or any(w.is_ambiguous for w in current_windows)
        )
    ):
        questions.append(
            "Bạn bổ sung hoặc xác nhận lại các thông tin còn thiếu giúp mình nhé?"
        )
    if force_incomplete or any(w.is_ambiguous for w in current_windows):
        return result.model_copy(
            update={
                "is_complete": False,
                "clarification_questions": list(dict.fromkeys(questions)),
            }
        )
    if english_questions_filtered:
        return result.model_copy(
            update={"clarification_questions": list(dict.fromkeys(questions))}
        )
    return result

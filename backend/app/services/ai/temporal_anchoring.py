"""Đối chiếu neo thời gian (temporal anchors), cắt tự đính chính và chọn deadline UF1."""

from __future__ import annotations

import logging
import re
import unicodedata
from collections.abc import Sequence
from datetime import date, datetime, timedelta
from typing import Any

from app.schemas.task import (
    ExtractedFreeWindowSchema,
    _extract_single_spoken_weekday,
)
from app.services.ai.sanitization import (
    _COORD_CONNECTOR_RE,
    _EXPLICIT_DEADLINE_WORD_RE,
    _I1_DEADLINE_CUE_RE,
    _I3_SINGLE_DAY_DEICTIC_RE,
    _TIER3_BUSY_HINT_RE,
    _TIER3_NON_WEEKDAY_ORDINAL_RE,
    _shift_hhmm_plus_12h,
)
from app.utils.temporal_parser import TemporalAnchor, extract_temporal_anchors

logger = logging.getLogger(__name__)

def _same_clause_prefix(user_input: str, span_start: int, lookback: int = 25) -> str:
    if not user_input or span_start <= 0:
        return ""
    raw = user_input[max(0, span_start - lookback) : span_start]
    for sep in (",", ";", "\n", ".", "!", "?"):
        idx = raw.rfind(sep)
        if idx != -1:
            raw = raw[idx + 1 :]
    return raw


def _extract_phrase_deictic_days(text: str) -> set[str]:
    """Nhận diện các mốc ngày tương đối đơn lẻ trong một cụm mô tả ngắn."""
    out: set[str] = set()
    if not text:
        return out
    if re.search(
        r"(?<!\w)(?:hôm\s+nay|(?:sáng|trưa|chiều|tối|đêm|khuya)\s+nay)(?!\w)",
        text,
        re.IGNORECASE,
    ):
        out.add("today")
    if re.search(
        r"(?<!\w)(?:ngày\s+mai|(?:sáng|trưa|chiều|tối|đêm|khuya)\s+mai|\bmai\b)(?!\w)",
        text,
        re.IGNORECASE,
    ):
        out.add("tomorrow")
    if re.search(r"(?<!\w)(?:ngày\s+)?mốt(?!\w)", text, re.IGNORECASE):
        out.add("mot")
    return out


def _windows_clock_disjoint(
    window: ExtractedFreeWindowSchema,
    anchor: TemporalAnchor,
) -> bool:
    """Trả về True khi cả 4 mốc giờ đều rõ ràng nhưng không trùng bất kỳ đầu mút nào."""
    if not (
        window.start_local
        and window.end_local
        and anchor.start_local
        and anchor.end_local
    ):
        return False
    a_start_candidates = {anchor.start_local}
    shifted_start = _shift_hhmm_plus_12h(anchor.start_local)
    if shifted_start:
        a_start_candidates.add(shifted_start)
    a_end_candidates = {anchor.end_local}
    shifted_end = _shift_hhmm_plus_12h(anchor.end_local)
    if shifted_end:
        a_end_candidates.add(shifted_end)
    return (
        window.start_local not in a_start_candidates
        and window.end_local not in a_end_candidates
    )


def _anchor_matches_window(
    window: ExtractedFreeWindowSchema,
    anchor: TemporalAnchor,
    user_input: str = "",
) -> int:
    """Chấm điểm tương ứng cấu trúc giữa 1 cửa sổ rảnh và 1 ``TemporalAnchor``."""
    score = 0
    phrase = (window.raw_phrase or "").strip()
    phrase_low = phrase.lower()
    span_low = anchor.raw_span.lower()

    phrase_days = _extract_phrase_deictic_days(phrase)
    span_days = _extract_phrase_deictic_days(anchor.raw_span)
    if len(phrase_days) == 1 and len(span_days) == 1 and phrase_days != span_days:
        return 0
    if _windows_clock_disjoint(window, anchor):
        return 0

    if (
        window.start_local
        and anchor.start_local
        and window.start_local == anchor.start_local
        and (not window.end_local or not anchor.end_local or window.end_local == anchor.end_local)
    ):
        score += 4
    if phrase_low and (span_low in phrase_low or phrase_low in span_low):
        score += 3
    if window.date and anchor.explicit_date and window.date == anchor.explicit_date:
        score += 3
    if window.date and anchor.resolved_date and window.date == anchor.resolved_date:
        score += 2
    if window.weekday is not None and anchor.iso_weekday is not None and window.weekday == anchor.iso_weekday:
        score += 2
    if phrase:
        phrase_wd = _extract_single_spoken_weekday(_TIER3_NON_WEEKDAY_ORDINAL_RE.sub(" ", phrase))
        if phrase_wd is not None and anchor.iso_weekday == phrase_wd:
            score += 3

    prefix_ctx = _same_clause_prefix(user_input, anchor.span_start)
    is_dl_anchor = bool(_I1_DEADLINE_CUE_RE.search(anchor.raw_span) or _I1_DEADLINE_CUE_RE.search(prefix_ctx))
    is_dl_window = bool(phrase and _I1_DEADLINE_CUE_RE.search(phrase))
    if is_dl_anchor and not is_dl_window:
        score -= 3
    return score


def _match_window_to_anchor(
    window: ExtractedFreeWindowSchema,
    anchors: Sequence[TemporalAnchor],
    user_input: str = "",
) -> TemporalAnchor | None:
    if not anchors:
        return None
    best_anchor: TemporalAnchor | None = None
    best_score = 0
    for anchor in anchors:
        score = _anchor_matches_window(window, anchor, user_input)
        if score > best_score:
            best_score = score
            best_anchor = anchor
    if best_score >= 2 and best_anchor is not None:
        return best_anchor
    if len(anchors) == 1:
        only = anchors[0]
        phrase_days = _extract_phrase_deictic_days(window.raw_phrase or "")
        span_days = _extract_phrase_deictic_days(only.raw_span)
        if len(phrase_days) == 1 and len(span_days) == 1 and phrase_days != span_days:
            return None
        if _windows_clock_disjoint(window, only):
            return None
        prefix_ctx = _same_clause_prefix(user_input, only.span_start)
        is_dl = bool(_I1_DEADLINE_CUE_RE.search(only.raw_span) or _I1_DEADLINE_CUE_RE.search(prefix_ctx))
        if not is_dl and (
            window.kind != "daily"
            or only.is_single_day_deictic
            or _I3_SINGLE_DAY_DEICTIC_RE.search(window.raw_phrase or "")
        ):
            return only
    return None


def _is_busy_or_excluded_anchor(anchor: TemporalAnchor, user_input: str = "") -> bool:
    """Kiểm tra anchor mang ngữ nghĩa bận/loại trừ (trừ khi có từ khóa hạn chót tường minh)."""
    if _EXPLICIT_DEADLINE_WORD_RE.search(anchor.raw_span):
        return False
    prefix_ctx = _same_clause_prefix(user_input, anchor.span_start)
    return bool(
        _TIER3_BUSY_HINT_RE.search(anchor.raw_span)
        or _TIER3_BUSY_HINT_RE.search(prefix_ctx)
    )


def _is_deadline_or_busy_only_anchor(anchor: TemporalAnchor, user_input: str = "") -> bool:
    """Lọc bỏ các anchor chỉ dùng cho deadline hoặc khung bận khi xét căn cứ giờ rảnh."""
    if re.search(r"\b(?:rảnh|hằng\s+ngày|hàng\s+ngày|mỗi\s+ngày)\b", anchor.raw_span, re.IGNORECASE):
        return False
    prefix_ctx = _same_clause_prefix(user_input, anchor.span_start)
    if _I1_DEADLINE_CUE_RE.search(anchor.raw_span) or _I1_DEADLINE_CUE_RE.search(prefix_ctx):
        return True
    if _TIER3_BUSY_HINT_RE.search(anchor.raw_span) or _TIER3_BUSY_HINT_RE.search(prefix_ctx):
        return True
    return False


def _anchor_grounds_window(
    matched_a: TemporalAnchor | None,
    clock_anchors: Sequence[TemporalAnchor],
    text: str,
    s_loc: str,
    e_loc: str,
    has_duration_signal: bool,
) -> bool:
    """Kiểm tra neo thời gian có căn cứ hợp lệ cho (s_loc, e_loc); cấm ghép chéo giờ từ 2 anchor."""
    if matched_a is not None and not _is_deadline_or_busy_only_anchor(matched_a, text):
        if matched_a.has_explicit_clock_time:
            return True
        for ca in clock_anchors:
            if not (
                ca.start_local == s_loc
                and (
                    ca.end_local == e_loc
                    or (ca.end_local is None and has_duration_signal)
                )
            ):
                continue
            lo = min(matched_a.span_end, ca.span_end)
            hi = max(matched_a.span_start, ca.span_start)
            between = text[lo:hi] if hi >= lo else ""
            if _COORD_CONNECTOR_RE.match(between):
                return True
            # Chấp nhận cụm giờ thuần ("từ 19h đến 21h") đứng ngay sau neo ngày qua dấu phẩy/chấm phẩy.
            ca_is_pure_clock = (
                ca.resolved_date is None
                and ca.iso_weekday is None
                and not ca.is_single_day_deictic
            )
            between_after = (
                text[matched_a.span_end:ca.span_start]
                if ca.span_start >= matched_a.span_end
                else ""
            )
            if (
                ca_is_pure_clock
                and ca.span_start >= matched_a.span_end
                and re.match(r"^[\s,;]+$", between_after)
            ):
                return True
        return False
    if matched_a is None and clock_anchors:
        return any(
            ca.start_local == s_loc
            and (ca.end_local == e_loc or (ca.end_local is None and has_duration_signal))
            for ca in clock_anchors
        )
    return False


def _pw_weekdays_set(pw: ExtractedFreeWindowSchema) -> set[int]:
    out = {w for w in (pw.weekdays or []) if 1 <= w <= 7}
    if pw.weekday is not None and 1 <= pw.weekday <= 7:
        out.add(pw.weekday)
    return out


def _pw_covers_date(pw: ExtractedFreeWindowSchema, d_iso: str) -> bool:
    if pw.kind == "daily":
        return True
    if pw.kind == "specific_date":
        if pw.date == d_iso:
            return True
        if (
            pw.is_ambiguous
            and pw.clarification_hint
            and "mâu thuẫn giữa thứ và ngày" in pw.clarification_hint
            and d_iso in pw.clarification_hint
        ):
            return True
        return False
    if pw.kind == "date_range":
        return bool(pw.date_from and pw.date_to and pw.date_from <= d_iso <= pw.date_to)
    if pw.kind == "weekly_rule":
        try:
            wd = date.fromisoformat(d_iso).isoweekday()
        except ValueError:
            return False
        return wd in _pw_weekdays_set(pw)
    return False


def _window_matches_previous_concrete(
    w_payload: dict[str, Any],
    prev_concrete_windows: Sequence[ExtractedFreeWindowSchema],
) -> bool:
    """Chỉ hợp thức hóa cửa sổ từ previous_draft khi khớp cả cặp giờ LẪN mục tiêu ngày/thứ/kind."""
    s_loc = w_payload.get("start_local")
    e_loc = w_payload.get("end_local")
    if s_loc is None or e_loc is None or not prev_concrete_windows:
        return False
    matching_pw = [
        pw
        for pw in prev_concrete_windows
        if pw.start_local == s_loc and pw.end_local == e_loc
    ]
    if not matching_pw:
        return False

    w_kind = w_payload.get("kind")
    if w_kind == "specific_date":
        w_date = w_payload.get("date")
        return bool(
            isinstance(w_date, str)
            and any(_pw_covers_date(pw, w_date) for pw in matching_pw)
        )
    if w_kind == "date_range":
        d_from = w_payload.get("date_from")
        d_to = w_payload.get("date_to")
        if not (isinstance(d_from, str) and isinstance(d_to, str) and d_from <= d_to):
            return False
        try:
            d_start = date.fromisoformat(d_from)
            d_end = date.fromisoformat(d_to)
        except ValueError:
            return False
        num_days = (d_end - d_start).days + 1
        if num_days <= 0 or num_days > 180:
            return False
        for offset in range(num_days):
            d_iso = (d_start + timedelta(days=offset)).isoformat()
            if not any(_pw_covers_date(pw, d_iso) for pw in matching_pw):
                return False
        return True
    if w_kind == "daily":
        return any(pw.kind == "daily" for pw in matching_pw)
    if w_kind == "weekly_rule":
        target_wds = {
            w for w in (w_payload.get("weekdays") or []) if isinstance(w, int) and 1 <= w <= 7
        }
        wd_single = w_payload.get("weekday")
        if isinstance(wd_single, int) and not isinstance(wd_single, bool) and 1 <= wd_single <= 7:
            target_wds.add(wd_single)
        if not target_wds:
            return False
        covered_wds: set[int] = set()
        for pw in matching_pw:
            if pw.kind == "daily":
                covered_wds.update(range(1, 8))
            elif pw.kind == "weekly_rule":
                covered_wds.update(_pw_weekdays_set(pw))
        return target_wds <= covered_wds
    return False


_ABANDONED_REPAIR_PIVOT_RE = re.compile(
    r"\b(?:à\s+nhầm|à\s+quên|à\s+không|sửa\s+lại|đính\s+chính|thay\s+vì|thôi\s+đổi|đổi\s+sang|đổi\s+thành|chuyển\s+sang|bỏ\s+.{1,40}?\s+ra|hủy(?:\s+bỏ)?|ý\s+(?:mình|tôi|em)\s+là|không\s+phải)\b",
    re.IGNORECASE,
)
_ABANDONED_DEADLINE_CLAUSE_RE = re.compile(
    r"\b(?:hạn(?:\s+chót)?|deadline|nộp)\b",
    re.IGNORECASE,
)
_H03_SELF_REPAIR_PIVOT_RE = re.compile(
    r"\b(?:à\s+nhầm|à\s+quên|thôi\s+đổi(?:\s+(?:sang|thành))?|đổi\s+sang|đổi\s+thành|sửa\s+lại\s+là)\b",
    re.IGNORECASE,
)
_H03_THAY_VI_RE = re.compile(r"\bthay\s+vì\b", re.IGNORECASE)
_H03_AFTER_BOUNDARY_RE = re.compile(r"[,;.\n!?]")
_H03_BEFORE_SENTENCE_BOUNDARY_RE = re.compile(r"[.\n!?]")
_I4_PURE_TEMPORAL_FOLDED_TOKENS: frozenset[str] = frozenset(
    {
        "sang",
        "trua",
        "chieu",
        "toi",
        "dem",
        "khuya",
        "hom",
        "nay",
        "mai",
        "mot",
        "ngay",
        "thu",
        "chu",
        "nhat",
        "cn",
        "tuan",
        "thang",
        "nam",
        "gio",
        "phut",
        "tieng",
        "hang",
        "moi",
        "luc",
        "ruoi",
        "kem",
    }
)


def _filter_abandoned_temporal_anchors(
    anchors: Sequence[TemporalAnchor],
    source_text: str,
    abandoned_phrases: Sequence[str],
    *,
    reference_now: datetime,
    timezone: str,
) -> list[TemporalAnchor]:
    """Lọc bỏ các ``TemporalAnchor`` nằm gọn bên trong mệnh đề bị người dùng tự hủy (ReALM Self-Repair)."""
    if not anchors or not abandoned_phrases or not source_text or not source_text.strip():
        return list(anchors)

    norm_source = unicodedata.normalize("NFC", source_text)
    full_clean = " ".join(norm_source.casefold().split()).strip(" ,.;:!?-–—")
    if not full_clean:
        return list(anchors)

    repair_pivots = [m.start() for m in _ABANDONED_REPAIR_PIVOT_RE.finditer(norm_source)]

    abandoned_spans: list[tuple[int, int]] = []
    for raw_ab in abandoned_phrases:
        if not isinstance(raw_ab, str) or not raw_ab.strip():
            continue
        ab_norm = unicodedata.normalize("NFC", raw_ab).strip(" \t\r\n,.;:!?-–—")
        ab_clean = " ".join(ab_norm.casefold().split()).strip(" ,.;:!?-–—")
        if not ab_clean or ab_clean == full_clean:
            continue
        tokens = ab_norm.split()
        if not tokens:
            continue
        left_guard = r"(?<![\w/])" if (tokens[0][0].isalnum() or tokens[0][0] == "_") else ""
        right_guard = r"(?![\w/])" if (tokens[-1][-1].isalnum() or tokens[-1][-1] == "_") else ""
        pat = re.compile(
            left_guard + r"\s+".join(re.escape(tok) for tok in tokens) + right_guard,
            re.IGNORECASE,
        )
        candidate_hits: list[tuple[int, int]] = []
        for match in pat.finditer(norm_source):
            matched_clean = " ".join(
                norm_source[match.start() : match.end()].casefold().split()
            ).strip(" ,.;:!?-–—")
            if matched_clean and matched_clean != full_clean:
                candidate_hits.append((match.start(), match.end()))
        if not candidate_hits:
            continue
        if repair_pivots:
            pre_repair_hits = [
                (ms, me)
                for ms, me in candidate_hits
                if any(me <= pivot_pos for pivot_pos in repair_pivots)
            ]
            if pre_repair_hits:
                candidate_hits = pre_repair_hits
        if len(tokens) <= 2 and len(candidate_hits) > 1:
            non_deadline_hits = [
                (ms, me)
                for ms, me in candidate_hits
                if not (
                    _ABANDONED_DEADLINE_CLAUSE_RE.search(
                        _same_clause_prefix(norm_source, ms, lookback=45)
                    )
                    or _ABANDONED_DEADLINE_CLAUSE_RE.search(norm_source[ms:me])
                )
            ]
            if non_deadline_hits:
                candidate_hits = non_deadline_hits
        abandoned_spans.extend(candidate_hits)

    if not abandoned_spans:
        return list(anchors)

    kept: list[TemporalAnchor] = []
    trim_chars = " \t\r\n,.;:!?-–—"
    for anchor in anchors:
        a_s = anchor.span_start
        a_e = anchor.span_end
        while a_s < a_e and norm_source[a_s] in trim_chars:
            a_s += 1
        while a_e > a_s and norm_source[a_e - 1] in trim_chars:
            a_e -= 1
        if a_s >= a_e:
            continue
        if any(ab_s <= a_s and a_e <= ab_e for ab_s, ab_e in abandoned_spans):
            continue
        overlapping = [
            (max(anchor.span_start, ab_s), min(anchor.span_end, ab_e))
            for ab_s, ab_e in abandoned_spans
            if ab_s < anchor.span_end and ab_e > anchor.span_start
        ]
        if overlapping:
            anchor_starts_with_repair = bool(_ABANDONED_REPAIR_PIVOT_RE.match(anchor.raw_span.lstrip()))
            chars = list(anchor.raw_span)
            for ov_s, ov_e in overlapping:
                rel_s = ov_s - anchor.span_start
                rel_e = ov_e - anchor.span_start
                for i in range(rel_s, rel_e):
                    chars[i] = " "
            masked_span = "".join(chars)
            sub_anchors = extract_temporal_anchors(
                masked_span,
                reference_now=reference_now,
                timezone=timezone,
            )
            if not sub_anchors:
                continue
            if anchor_starts_with_repair:
                # Không cắt hỏng một sub-token ngắn bên trong mệnh đề mới ngay sau từ khóa đính chính
                kept.append(anchor)
                continue
            for sub_a in sub_anchors:
                kept.append(
                    sub_a.model_copy(
                        update={
                            "span_start": anchor.span_start + sub_a.span_start,
                            "span_end": anchor.span_start + sub_a.span_end,
                        }
                    )
                )
            continue
        kept.append(anchor)
    return kept


def _window_day_time_key(window: ExtractedFreeWindowSchema) -> tuple[Any, ...]:
    return (
        window.date,
        window.weekday,
        tuple(sorted(window.weekdays)) if window.weekdays else None,
        window.start_local,
        window.end_local,
    )


def _is_window_day_compatible_with_anchor(
    window: ExtractedFreeWindowSchema,
    anchor: TemporalAnchor,
) -> bool:
    if window.date and anchor.resolved_date and window.date != anchor.resolved_date:
        return False
    if window.weekday is not None and anchor.iso_weekday is not None:
        if window.weekday != anchor.iso_weekday:
            return False
    if window.date and anchor.iso_weekday is not None:
        try:
            if date.fromisoformat(window.date).isoweekday() != anchor.iso_weekday:
                return False
        except ValueError:
            pass
    return True


def _anchors_same_day_and_time(a_first: TemporalAnchor, a_second: TemporalAnchor) -> bool:
    same_day = False
    if a_first.resolved_date and a_second.resolved_date:
        same_day = a_first.resolved_date == a_second.resolved_date
    elif a_first.iso_weekday is not None and a_second.iso_weekday is not None:
        same_day = a_first.iso_weekday == a_second.iso_weekday
    if not same_day:
        return False
    if a_first.start_local and a_second.start_local:
        if a_first.start_local != a_second.start_local:
            return False
        if a_first.end_local and a_second.end_local and a_first.end_local != a_second.end_local:
            return False
    return True


def _prune_self_repaired_windows(
    windows: Sequence[ExtractedFreeWindowSchema],
    user_input: str,
    *,
    reference_now: datetime,
    timezone: str,
) -> tuple[list[ExtractedFreeWindowSchema], set[int]]:
    """UF1-H03: Loại xác định cửa sổ rảnh bị tự đính chính qua repair pivot hoặc 'thay vì'."""
    if not windows or not user_input or not user_input.strip():
        return list(windows), set()

    raw_pivots = list(_H03_SELF_REPAIR_PIVOT_RE.finditer(user_input))
    thay_vi_matches = list(_H03_THAY_VI_RE.finditer(user_input))
    if not raw_pivots and not thay_vi_matches:
        return list(windows), set()

    pos_indices = [
        idx
        for idx, w in enumerate(windows)
        if not w.is_excluded
        and w.op in ("add", "replace_day")
        and w.kind in ("specific_date", "weekly_rule")
    ]
    if len(pos_indices) < 2:
        return list(windows), set()

    split_spans = sorted(
        [(m.start(), m.end()) for m in (*raw_pivots, *thay_vi_matches)],
        key=lambda sp: sp[0],
    )
    seg_anchors: list[TemporalAnchor] = []
    cursor = 0
    for sp_start, sp_end in split_spans:
        if sp_start > cursor:
            seg_text = user_input[cursor:sp_start]
            for a in extract_temporal_anchors(
                seg_text, reference_now=reference_now, timezone=timezone
            ):
                seg_anchors.append(
                    a.model_copy(
                        update={
                            "span_start": a.span_start + cursor,
                            "span_end": a.span_end + cursor,
                        }
                    )
                )
        cursor = max(cursor, sp_end)
    if cursor < len(user_input):
        seg_text = user_input[cursor:]
        for a in extract_temporal_anchors(
            seg_text, reference_now=reference_now, timezone=timezone
        ):
            seg_anchors.append(
                a.model_copy(
                    update={
                        "span_start": a.span_start + cursor,
                        "span_end": a.span_end + cursor,
                    }
                )
            )

    avail_anchors = [
        a for a in seg_anchors if not _is_deadline_or_busy_only_anchor(a, user_input)
    ]
    if len(avail_anchors) < 2:
        return list(windows), set()

    # Gộp các repair pivot liên tiếp không có TemporalAnchor ở giữa thành 1 cụm duy nhất
    pivot_clusters: list[tuple[int, int]] = []
    for match in raw_pivots:
        p_s, p_e = match.start(), match.end()
        if not pivot_clusters:
            pivot_clusters.append((p_s, p_e))
            continue
        prev_s, prev_e = pivot_clusters[-1]
        has_anchor_between = any(
            a.span_start >= prev_e and a.span_end <= p_s for a in seg_anchors
        )
        if not has_anchor_between:
            pivot_clusters[-1] = (prev_s, max(prev_e, p_e))
        else:
            pivot_clusters.append((p_s, p_e))

    def _best_anchor_in(
        win: ExtractedFreeWindowSchema,
        candidates: Sequence[TemporalAnchor],
    ) -> TemporalAnchor | None:
        best_a: TemporalAnchor | None = None
        best_score = 0
        for cand in candidates:
            if not _is_window_day_compatible_with_anchor(win, cand):
                continue
            sc = _anchor_matches_window(win, cand, user_input)
            if sc > best_score:
                best_score = sc
                best_a = cand
        return best_a if best_score >= 2 else None

    # Đánh dấu các anchor nằm ngay sau 'thay vì' (trong cùng mệnh đề <= 30 ký tự) để không nhầm là lặp dương
    thay_vi_governed_starts: set[int] = set()
    for tv_m in thay_vi_matches:
        tv_end = tv_m.end()
        after_tv = [a for a in avail_anchors if a.span_start >= tv_end]
        if not after_tv:
            continue
        closest_tv = min(after_tv, key=lambda a: a.span_start)
        gap_tv = user_input[tv_end : closest_tv.span_start]
        if len(gap_tv) <= 30 and not _H03_AFTER_BOUNDARY_RE.search(gap_tv):
            thay_vi_governed_starts.add(closest_tv.span_start)

    pruned_indices: set[int] = set()
    for pivot_start, pivot_end in pivot_clusters:
        before_anchors = [a for a in avail_anchors if a.span_end <= pivot_start]
        after_anchors = [a for a in avail_anchors if a.span_start >= pivot_end]
        if not before_anchors or not after_anchors:
            continue

        best_before: tuple[int, TemporalAnchor] | None = None
        best_after: tuple[int, TemporalAnchor] | None = None
        for idx in pos_indices:
            if idx in pruned_indices:
                continue
            w = windows[idx]
            a_before = _best_anchor_in(w, before_anchors)
            if a_before is not None and (
                best_before is None or a_before.span_end > best_before[1].span_end
            ):
                best_before = (idx, a_before)
            a_after = _best_anchor_in(w, after_anchors)
            if a_after is not None and (
                best_after is None or a_after.span_start < best_after[1].span_start
            ):
                best_after = (idx, a_after)

        if best_before is None or best_after is None:
            continue
        idx_a, anchor_a = best_before
        idx_b, anchor_b = best_after
        if idx_a == idx_b:
            continue
        if _window_day_time_key(windows[idx_a]) == _window_day_time_key(windows[idx_b]):
            continue

        # Ràng buộc gần kề & ranh giới dấu câu cho cụm repair pivot
        between_after = user_input[pivot_end : anchor_b.span_start]
        if len(between_after) > 30 or _H03_AFTER_BOUNDARY_RE.search(between_after):
            continue
        between_before = user_input[anchor_a.span_end : pivot_start]
        if len(between_before) > 35 or _H03_BEFORE_SENTENCE_BOUNDARY_RE.search(between_before):
            continue
        if any(
            a_mid.span_start >= anchor_a.span_end and a_mid.span_end <= pivot_start
            for a_mid in seg_anchors
        ):
            continue

        repeats_after = any(
            a_after.span_start >= pivot_end
            and a_after.span_start not in thay_vi_governed_starts
            and _anchors_same_day_and_time(anchor_a, a_after)
            for a_after in avail_anchors
        )
        if repeats_after:
            continue
        pruned_indices.add(idx_a)

    # Xử lý riêng 'X thay vì Y' / 'thay vì Y ... X': loại cửa sổ khớp anchor nằm ngay SAU 'thay vì'
    for tv_m in thay_vi_matches:
        tv_end = tv_m.end()
        after_tv = [a for a in avail_anchors if a.span_start >= tv_end]
        if not after_tv:
            continue
        best_y: tuple[int, TemporalAnchor] | None = None
        for idx in pos_indices:
            if idx in pruned_indices:
                continue
            a_y = _best_anchor_in(windows[idx], after_tv)
            if a_y is not None and (best_y is None or a_y.span_start < best_y[1].span_start):
                best_y = (idx, a_y)
        if best_y is None:
            continue
        idx_y, anchor_y = best_y
        gap_tv = user_input[tv_end : anchor_y.span_start]
        if len(gap_tv) > 30 or _H03_AFTER_BOUNDARY_RE.search(gap_tv):
            continue
        has_other_positive = any(
            other_idx != idx_y
            and other_idx not in pruned_indices
            and _window_day_time_key(windows[other_idx]) != _window_day_time_key(windows[idx_y])
            for other_idx in pos_indices
        )
        if not has_other_positive:
            continue
        repeats_after_y = any(
            a_later.span_start >= anchor_y.span_end
            and a_later.span_start not in thay_vi_governed_starts
            and _anchors_same_day_and_time(anchor_y, a_later)
            for a_later in avail_anchors
        )
        if repeats_after_y:
            continue
        pruned_indices.add(idx_y)

    if not pruned_indices:
        return list(windows), set()
    kept_windows = [w for idx, w in enumerate(windows) if idx not in pruned_indices]
    return kept_windows, pruned_indices


def _pick_deadline_anchor(
    anchors: Sequence[TemporalAnchor],
    windows: Sequence[ExtractedFreeWindowSchema],
    user_input: str = "",
) -> TemporalAnchor | None:
    dl_cued: list[TemporalAnchor] = []
    for anchor in anchors:
        if _is_busy_or_excluded_anchor(anchor, user_input):
            continue
        prefix_ctx = _same_clause_prefix(user_input, anchor.span_start)
        has_cue = bool(
            _I1_DEADLINE_CUE_RE.search(anchor.raw_span) or _I1_DEADLINE_CUE_RE.search(prefix_ctx)
        )
        if (
            not has_cue
            and user_input
            and anchor.span_start > 0
            and _ABANDONED_REPAIR_PIVOT_RE.match(anchor.raw_span.lstrip())
        ):
            prior_slice = user_input[max(0, anchor.span_start - 45) : anchor.span_start]
            last_clause_before_repair = re.split(r"[;.\n!?]+", prior_slice)[-1]
            if _I1_DEADLINE_CUE_RE.search(last_clause_before_repair) and not (
                re.search(r"\brảnh\b", last_clause_before_repair, re.IGNORECASE)
                and not _EXPLICIT_DEADLINE_WORD_RE.search(last_clause_before_repair)
            ):
                has_cue = True
        has_avail_only = bool(re.search(r"\brảnh\b", anchor.raw_span, re.IGNORECASE)) and not _EXPLICIT_DEADLINE_WORD_RE.search(
            anchor.raw_span
        )
        if has_cue and not has_avail_only:
            dl_cued.append(anchor)
    if dl_cued:
        for anchor in reversed(dl_cued):
            if anchor.resolved_date is not None or anchor.weekday_date_conflict:
                return anchor
        return dl_cued[-1]
    if len(anchors) == 1:
        only = anchors[0]
        if (
            (only.resolved_date is not None or only.weekday_date_conflict)
            and not _is_busy_or_excluded_anchor(only, user_input)
            and not re.search(r"\brảnh\b", only.raw_span, re.IGNORECASE)
        ):
            matched_win = any(
                not w.is_excluded and _anchor_matches_window(w, only, user_input) >= 2
                for w in windows
            )
            if not matched_win:
                return only
    return None


"""Tầng dự phòng Python xác định (Tier-3 Rule-Based Fallbacks) cho UF1, UF2, UF5, UF6."""

from __future__ import annotations

import logging
import re
from collections.abc import Sequence
from datetime import date, datetime, timedelta
from typing import Any, Literal

from app.schemas.schedule import (
    RescheduleEmpatheticResult,
    UF5CheckInPromptData,
    UF5SkipChipSchema,
)
from app.schemas.task import (
    CandidateAdjustmentResult,
    ExtractedFreeWindowSchema,
    ExtractedTimeConstraint,
    LLMSessionEnrichmentItem,
    LLMTaskExtractionPayload,
    PlanAdjustmentResult,
    SessionEnrichmentResult,
    SplitSessionInputItem,
    StepPromptItem,
    TaskDecompositionResult,
    TaskExtractionResult,
    _extract_explicit_time_range,
    _extract_single_spoken_weekday,
)
from app.services.ai.hedging import AIHedgingBase
from app.services.ai.prompts import UF1_FALLBACK_NOTICE, UF1_FALLBACK_QUESTIONS
from app.services.ai.sanitization import (
    _I1_DEADLINE_CUE_RE,
    _TIER3_BUSY_HINT_RE,
    _TIER3_CLAUSE_SPLIT_RE,
    _TIER3_DAILY_RE,
    _TIER3_DEADLINE_PREFIX_RE,
    _TIER3_EXPLICIT_DMY_RE,
    _TIER3_EXPLICIT_TIME_RE,
    _TIER3_EXTRA_REQ_PATTERNS,
    _TIER3_NON_WEEKDAY_ORDINAL_RE,
    _TIER3_WEEKDAYS_RE,
    _TIER3_WEEKEND_RE,
    _UF1_RELATIVE_DATE_RE,
    _uf1_issue_point,
)
from app.services.ai.temporal_anchoring import _is_busy_or_excluded_anchor, _same_clause_prefix
from app.services.ai.uf1_guardrails import normalize_dt_for_compare, resolve_current_dt
from app.services.planning.complexity import (
    _anchor_expected_output_to_goal,
    classify_task_complexity,
)
from app.utils.temporal_parser import extract_temporal_anchors
from app.utils.vietnamese_itn import normalize_vietnamese_transcript

logger = logging.getLogger(__name__)

class AIFallbackBase(AIHedgingBase):
    """Cung cấp bộ fallback rule-based không phụ thuộc mạng/LLM cho mọi luồng AI."""

    @staticmethod
    def _resolve_current_dt(timezone_name: str, reference_now: datetime | None = None) -> datetime:
        return resolve_current_dt(timezone_name, reference_now)

    @classmethod
    def _resolve_current_iso(cls, timezone_name: str, reference_now: datetime | None = None) -> str:
        return cls._resolve_current_dt(timezone_name, reference_now).isoformat()

    @staticmethod
    def _normalize_dt_for_compare(target_dt: datetime, reference_dt: datetime) -> datetime:
        return normalize_dt_for_compare(target_dt, reference_dt)


    @staticmethod
    def _build_relative_calendar_anchor(current_dt: datetime) -> dict[str, Any]:
        """Sinh bảng neo ngày tương đối 14 ngày tới để AI đối chiếu chính xác 'hôm nay/mai/mốt/tuần này/tuần sau' (#6)."""
        base_date = current_dt.date()
        days_until_sunday = 7 - base_date.isoweekday()
        upcoming: list[dict[str, Any]] = []
        for offset in range(14):
            d = base_date + timedelta(days=offset)
            upcoming.append(
                {
                    "date": d.isoformat(),
                    "weekday": d.isoweekday(),
                    "week_offset": 0 if offset <= days_until_sunday else 1,
                }
            )
        return {
            "today": base_date.isoformat(),
            "today_weekday_iso": base_date.isoweekday(),
            "tomorrow_mai": (base_date + timedelta(days=1)).isoformat(),
            "day_after_tomorrow_mot": (base_date + timedelta(days=2)).isoformat(),
            "end_of_this_week_sunday": (base_date + timedelta(days=days_until_sunday)).isoformat(),
            "upcoming_14_days": upcoming,
        }


    def _fallback_extract_task(
        self,
        user_input: str,
        *,
        previous_draft: LLMTaskExtractionPayload | None = None,
        timezone: str = "Asia/Ho_Chi_Minh",
        reference_now: datetime | None = None,
    ) -> TaskExtractionResult:
        """
        Tầng 3 (Rule-based Fallback cho UF1):
        Bảo toàn nguyên vẹn nội dung người dùng vừa nhập + mọi trường hợp lệ đã có trong
        `previous_draft`, trích nhẹ các mẫu 100% tường minh khi `prev_*` đang trống,
        luôn giữ `is_complete=False` và chỉ hỏi gộp các phần còn thiếu.
        """
        cleaned = user_input.strip()

        prev_title = (
            previous_draft.title.strip()
            if previous_draft and previous_draft.title and previous_draft.title.strip()
            else None
        )
        prev_content = (
            previous_draft.content.strip()
            if previous_draft and previous_draft.content and previous_draft.content.strip()
            else None
        )
        prev_scope = (
            previous_draft.scope.strip()
            if previous_draft and previous_draft.scope and previous_draft.scope.strip()
            else None
        )
        prev_slots = list(previous_draft.free_time_slots) if previous_draft else []
        prev_windows = list(previous_draft.structured_free_windows) if previous_draft else []
        prev_deadline = previous_draft.deadline if previous_draft else None
        prev_tc = previous_draft.time_constraint if previous_draft else None
        prev_extra = list(previous_draft.extra_requirements) if previous_draft else []

        if prev_content:
            content_val = prev_content
            short_title = prev_title or prev_content[:80]
            if cleaned and cleaned not in prev_extra:
                prev_extra.append(cleaned)
        else:
            content_val = cleaned if cleaned else None
            short_title = prev_title or (cleaned[:80] if cleaned else None)

        if cleaned:
            current_dt = self._resolve_current_dt(timezone, reference_now)
            normalized_cleaned = normalize_vietnamese_transcript(cleaned)
            clauses = [
                c.strip() for c in _TIER3_CLAUSE_SPLIT_RE.split(normalized_cleaned) if c.strip()
            ]
            anchors = extract_temporal_anchors(cleaned, reference_now=current_dt, timezone=timezone)

            # 1. Trích khung giờ tường minh 100% (chỉ khi chưa có giờ rảnh)
            if not prev_windows and not prev_slots:
                extracted_windows: list[ExtractedFreeWindowSchema] = []
                seen_win_keys: set[tuple[Any, ...]] = set()

                def _append_window(win: ExtractedFreeWindowSchema | None) -> None:
                    if win is None or win.is_ambiguous:
                        return
                    key = (
                        win.kind,
                        win.date,
                        win.weekday,
                        tuple(win.weekdays or ()),
                        win.start_local,
                        win.end_local,
                    )
                    if key not in seen_win_keys:
                        seen_win_keys.add(key)
                        extracted_windows.append(win)

                for clause in clauses:
                    if _TIER3_BUSY_HINT_RE.search(clause):
                        continue
                    time_range = _extract_explicit_time_range(clause)
                    if time_range is None:
                        continue
                    s_local, e_local = time_range
                    phrase = clause[:200]
                    candidate: ExtractedFreeWindowSchema | None = None
                    if _TIER3_DAILY_RE.search(clause):
                        candidate = ExtractedFreeWindowSchema(
                            kind="daily",
                            start_local=s_local,
                            end_local=e_local,
                            raw_phrase=phrase,
                        )
                    elif _TIER3_WEEKDAYS_RE.search(clause):
                        candidate = ExtractedFreeWindowSchema(
                            kind="weekly_rule",
                            weekdays=[1, 2, 3, 4, 5],
                            start_local=s_local,
                            end_local=e_local,
                            raw_phrase=phrase,
                        )
                    elif _TIER3_WEEKEND_RE.search(clause):
                        candidate = ExtractedFreeWindowSchema(
                            kind="weekly_rule",
                            weekdays=[6, 7],
                            start_local=s_local,
                            end_local=e_local,
                            raw_phrase=phrase,
                        )
                    elif (
                        not _TIER3_DEADLINE_PREFIX_RE.search(clause)
                        and (dmy := _TIER3_EXPLICIT_DMY_RE.search(clause)) is not None
                    ):
                        try:
                            d_obj = date(int(dmy.group(3)), int(dmy.group(2)), int(dmy.group(1)))
                            candidate = ExtractedFreeWindowSchema(
                                kind="specific_date",
                                date=d_obj.isoformat(),
                                start_local=s_local,
                                end_local=e_local,
                                raw_phrase=phrase,
                            )
                        except ValueError:
                            candidate = None
                    elif (
                        not _TIER3_DEADLINE_PREFIX_RE.search(clause)
                        and not _UF1_RELATIVE_DATE_RE.search(clause)
                        and not re.search(r"\btuần\s+sau\b", clause, re.IGNORECASE)
                        and (
                            single_wd := _extract_single_spoken_weekday(
                                _TIER3_NON_WEEKDAY_ORDINAL_RE.sub(" ", clause)
                            )
                        )
                        is not None
                    ):
                        candidate = ExtractedFreeWindowSchema(
                            kind="weekly_rule",
                            weekday=single_wd,
                            start_local=s_local,
                            end_local=e_local,
                            raw_phrase=phrase,
                        )
                    _append_window(candidate)

                # Bổ sung từ Mini-Duckling AST cho ngày tương đối / DD/MM không ghi năm / ngày tháng bằng chữ
                for anchor in anchors:
                    prefix_ctx = _same_clause_prefix(cleaned, anchor.span_start)
                    if (
                        anchor.is_next_week
                        or anchor.weekday_date_conflict
                        or _TIER3_BUSY_HINT_RE.search(anchor.raw_span)
                        or _TIER3_DEADLINE_PREFIX_RE.search(anchor.raw_span)
                        or _TIER3_DEADLINE_PREFIX_RE.search(prefix_ctx)
                        or not anchor.start_local
                        or not anchor.end_local
                        or anchor.start_local >= anchor.end_local
                    ):
                        continue
                    phrase = anchor.raw_span[:200]
                    anchor_win: ExtractedFreeWindowSchema | None = None
                    if _TIER3_DAILY_RE.search(anchor.raw_span):
                        anchor_win = ExtractedFreeWindowSchema(
                            kind="daily",
                            start_local=anchor.start_local,
                            end_local=anchor.end_local,
                            raw_phrase=phrase,
                        )
                    elif _TIER3_WEEKDAYS_RE.search(anchor.raw_span):
                        anchor_win = ExtractedFreeWindowSchema(
                            kind="weekly_rule",
                            weekdays=[1, 2, 3, 4, 5],
                            start_local=anchor.start_local,
                            end_local=anchor.end_local,
                            raw_phrase=phrase,
                        )
                    elif _TIER3_WEEKEND_RE.search(anchor.raw_span):
                        anchor_win = ExtractedFreeWindowSchema(
                            kind="weekly_rule",
                            weekdays=[6, 7],
                            start_local=anchor.start_local,
                            end_local=anchor.end_local,
                            raw_phrase=phrase,
                        )
                    elif anchor.resolved_date is not None and (
                        anchor.explicit_date is not None or anchor.is_single_day_deictic
                    ):
                        anchor_win = ExtractedFreeWindowSchema(
                            kind="specific_date",
                            date=anchor.resolved_date,
                            start_local=anchor.start_local,
                            end_local=anchor.end_local,
                            raw_phrase=phrase,
                        )
                    elif anchor.iso_weekday is not None and not anchor.is_single_day_deictic:
                        anchor_win = ExtractedFreeWindowSchema(
                            kind="weekly_rule",
                            weekday=anchor.iso_weekday,
                            start_local=anchor.start_local,
                            end_local=anchor.end_local,
                            raw_phrase=phrase,
                        )
                    _append_window(anchor_win)

                if extracted_windows:
                    prev_windows = extracted_windows
                    prev_slots = [w.raw_phrase for w in extracted_windows]

            # 2. Trích hạn chót tường minh 100% (từ khóa + DD/MM/YYYY hoặc anchor có ngày + giờ rõ)
            has_prev_tc_end = prev_tc is not None and (
                prev_tc.deadline_at is not None or prev_tc.finish_by_at is not None
            )
            if prev_deadline is None and not has_prev_tc_end:
                for clause in clauses:
                    if not _TIER3_DEADLINE_PREFIX_RE.search(clause):
                        continue
                    dmy = _TIER3_EXPLICIT_DMY_RE.search(clause)
                    if dmy is None:
                        continue
                    clause_without_date = clause[: dmy.start()] + " " + clause[dmy.end() :]
                    tm = _TIER3_EXPLICIT_TIME_RE.search(clause_without_date)
                    if tm is None:
                        continue
                    hh = int(tm.group(1))
                    mm = int(tm.group(2) or tm.group(3) or 0)
                    if hh == 24 and mm == 0:
                        hh, mm = 23, 59
                    if not (0 <= hh <= 23 and 0 <= mm <= 59):
                        continue
                    try:
                        dl_dt = datetime(
                            int(dmy.group(3)),
                            int(dmy.group(2)),
                            int(dmy.group(1)),
                            hh,
                            mm,
                            tzinfo=current_dt.tzinfo,
                        )
                    except ValueError:
                        continue
                    prev_deadline = dl_dt
                    if dl_dt > current_dt:
                        prev_tc = ExtractedTimeConstraint(
                            kind="deadline",
                            start_at=current_dt,
                            deadline_at=dl_dt,
                            input_timezone=timezone,
                        )
                    break

                if prev_deadline is None:
                    for anchor in anchors:
                        prefix_ctx = _same_clause_prefix(cleaned, anchor.span_start)
                        if (
                            anchor.weekday_date_conflict
                            or anchor.resolved_date is None
                            or not anchor.has_explicit_clock_time
                            or anchor.start_local is None
                            or _is_busy_or_excluded_anchor(anchor, cleaned)
                            or not (
                                _TIER3_DEADLINE_PREFIX_RE.search(anchor.raw_span)
                                or _TIER3_DEADLINE_PREFIX_RE.search(prefix_ctx)
                                or _I1_DEADLINE_CUE_RE.search(anchor.raw_span)
                                or _I1_DEADLINE_CUE_RE.search(prefix_ctx)
                            )
                        ):
                            continue
                        try:
                            d_dl = date.fromisoformat(anchor.resolved_date)
                            hh_s, mm_s = anchor.start_local.split(":", 1)
                            dl_dt = datetime(
                                d_dl.year,
                                d_dl.month,
                                d_dl.day,
                                int(hh_s),
                                int(mm_s),
                                tzinfo=current_dt.tzinfo,
                            )
                        except (ValueError, TypeError):
                            continue
                        prev_deadline = dl_dt
                        if dl_dt > current_dt:
                            prev_tc = ExtractedTimeConstraint(
                                kind="deadline",
                                start_at=current_dt,
                                deadline_at=dl_dt,
                                input_timezone=timezone,
                            )
                        break

            # 3. Trích extra_requirements số học tường minh
            for pattern in _TIER3_EXTRA_REQ_PATTERNS:
                for match in pattern.finditer(cleaned):
                    req = match.group(0).strip()
                    if req and req not in prev_extra:
                        prev_extra.append(req)

        required = {
            "description": bool(content_val),
            "scope": bool(prev_scope),
            "availability": bool(prev_slots or prev_windows),
            "deadline": bool(prev_deadline or (prev_tc and (prev_tc.deadline_at or prev_tc.finish_by_at))),
        }
        issues = [
            issue for issue in (previous_draft.clarification_issues if previous_draft else [])
            if not required.get(_uf1_issue_point(issue) or "")
        ]
        covered = {_uf1_issue_point(issue) for issue in issues if issue.blocking}
        questions = [
            UF1_FALLBACK_QUESTIONS["time_constraint" if field == "deadline" else field]
            for field, present in required.items()
            if not present and field not in covered
        ]
        if not questions and not covered:
            questions.append(UF1_FALLBACK_NOTICE)

        summary_text = (
            f"Đã ghi nhận công việc: '{content_val}'. Mình cần bạn bổ sung/xác nhận thêm thông tin bên dưới để lên lịch chuẩn xác nhé."
            if content_val
            else "Mình chưa nhận được nội dung công việc rõ ràng, bạn bổ sung giúp mình các thông tin bên dưới nhé."
        )

        return TaskExtractionResult(
            title=short_title,
            content=content_val,
            scope=prev_scope,
            free_time_slots=prev_slots,
            structured_free_windows=prev_windows,
            goal=previous_draft.goal if previous_draft else None,
            time_constraint=prev_tc,
            clarification_issues=issues,
            deadline=prev_deadline,
            extra_requirements=prev_extra,
            is_complete=False,
            has_conflict=False,
            summary=summary_text,
            clarification_questions=questions,
            generation_tier="tier_3_rule_based",
        )


    _UF2_PROPOSAL_INLINE_SPLIT_RE = re.compile(
        r"(?:^|(?<=\s))(?=(?:bước\s*\d+\s*[:.)\-]?|\d+[.)](?=\s*[^\d\s])|[•](?=\s*\S)|-(?=\s+\S)))",
        re.IGNORECASE,
    )
    _UF2_PROPOSAL_PREFIX_RE = re.compile(
        r"^(?:bước\s*\d+\s*[:.)\-]?|\d+[.)]|[•\-])\s*",
        re.IGNORECASE,
    )
    _UF2_DURATION_RE = re.compile(
        r"(?:(\d+)\s*(?:h|giờ|tiếng)\s*(\d{1,2})\s*(?:p|phút)?|(\d+(?:[.,]\d+)?)\s*(phút|p|giờ|tiếng|h)(?![a-zà-ỹ0-9_]))",
        re.IGNORECASE,
    )
    _UF2_TRAILING_DUR_RE = re.compile(
        r"\s*(?:\(|[-–:])?\s*(?:\d+\s*(?:h|giờ|tiếng)\s*\d{1,2}\s*(?:p|phút)?|\d+(?:[.,]\d+)?\s*(?:phút|p|giờ|tiếng|h))\s*\)?\s*$",
        re.IGNORECASE,
    )
    _UF2_DRAFT_UPDATE_RE = re.compile(
        r"(?:giờ\s*rảnh|khung\s*giờ|thời\s*hạn|deadline|hạn\s*chót|lùi\s*hạn|dời\s*hạn|ngày\s*bắt\s*đầu|mốc\s*bắt\s*đầu|múi\s*giờ|timezone)",
        re.IGNORECASE,
    )

    @classmethod
    def _extract_duration_minutes(cls, text: str) -> list[int]:
        minutes: list[int] = []
        for match in cls._UF2_DURATION_RE.finditer(text):
            h_str, m_str, num_str, unit_str = match.groups()
            if h_str is not None and m_str is not None:
                val_min = int(h_str) * 60 + int(m_str)
            elif num_str is not None and unit_str is not None:
                num = float(num_str.replace(",", "."))
                unit = unit_str.lower()
                val_min = round(num * 60) if unit in {"giờ", "tiếng", "h"} else round(num)
            else:
                continue
            if val_min > 0:
                minutes.append(val_min)
        return minutes



    def _fallback_decompose_task(
        self,
        task_title: str,
        user_focus_duration: int = 25,
        scope: str | None = None,
        *,
        goal: str | None = None,
        user_step_proposal: str | None = None,
        extra_requirements: list[str] | None = None,
        planning_horizon_days: int = 14,
        total_project_days: int | None = None,
    ) -> TaskDecompositionResult:
        """
        Tầng 3 (Rule-based Fallback cho UF2):
        Ưu tiên tách theo `user_step_proposal` nếu có danh sách bước phân tách được (tối đa 20 bước),
        chia gọn 2 bước (15–45 phút) cho việc `easy`, hoặc 3 bước chuẩn theo thời lượng mặc định.
        """
        _ = extra_requirements
        eff_days = total_project_days if total_project_days is not None else planning_horizon_days
        cleaned_title = (task_title.strip() or "Công việc hiện tại")[:100]
        cleaned_goal = goal.strip() if goal and goal.strip() else None
        safe_duration = max(5, min(480, user_focus_duration))

        if user_step_proposal and user_step_proposal.strip():
            normalized = self._UF2_PROPOSAL_INLINE_SPLIT_RE.sub(
                "\n", user_step_proposal.strip()
            )
            raw_chunks = [
                part.strip(" \t\r\n.,")
                for line in normalized.splitlines()
                for part in line.split(";")
                if part.strip(" \t\r\n.,")
            ]
            parsed_items: list[tuple[str, int, str]] = []
            for idx, chunk in enumerate(raw_chunks):
                cleaned_chunk = self._UF2_PROPOSAL_PREFIX_RE.sub("", chunk).strip()
                if not cleaned_chunk:
                    continue
                if idx == 0 and len(raw_chunks) >= 3 and cleaned_chunk.endswith(":"):
                    continue
                durations = self._extract_duration_minutes(cleaned_chunk)
                est_min = max(5, min(480, durations[0])) if durations else safe_duration
                stripped_title = self._UF2_TRAILING_DUR_RE.sub("", cleaned_chunk).strip(" -–:,.")
                step_title = stripped_title if len(stripped_title) >= 3 else cleaned_chunk
                if not durations:
                    rationale = "Mốc gốc theo thời lượng tập trung mặc định để bắt đầu đầu ra bạn đề xuất."
                elif durations[0] == est_min:
                    rationale = "Thời lượng theo số phút bạn đề xuất cho đầu ra của bước."
                else:
                    rationale = "Mốc gốc theo thời lượng bạn đề xuất, đã giới hạn trong khoảng hỗ trợ."
                parsed_items.append((step_title[:255], est_min, rationale))

            if len(parsed_items) >= 2:
                proposal_steps = [
                    StepPromptItem(
                        order_index=idx + 1,
                        title=step_title,
                        expected_output=f"Hoàn thành đầu ra của bước: {step_title[:160]}",
                        estimated_minutes=est_min,
                        micro_task_prompt=f"Mở tài liệu và bắt đầu 2 phút cho: {step_title[:180]}",
                        cognitive_load="light" if idx == 0 else "medium",
                        estimation_rationale=rationale,
                        complexity_tier=classify_task_complexity(
                            task_title=cleaned_title,
                            scope=scope,
                            total_project_days=eff_days,
                        ).tier,
                    )
                    for idx, (step_title, est_min, rationale) in enumerate(parsed_items[:20])
                ]
                return TaskDecompositionResult(
                    task_title=cleaned_title,
                    steps=proposal_steps,
                    reasoning=(
                        f"Đã giữ đúng {len(proposal_steps)} bước theo gợi ý của bạn ở chế độ dự phòng ngoại tuyến."
                    ),
                    generation_tier="tier_3_rule_based",
                )

        scope_hint = f" ({scope.strip()[:80]})" if scope and scope.strip() else ""
        profile = classify_task_complexity(
            task_title=cleaned_title,
            scope=scope,
            total_project_days=eff_days,
        )
        if profile.tier == "easy":
            d1 = min(15, max(10, safe_duration // 2))
            d2 = min(30, max(10, min(safe_duration, 45 - d1)))
            step2_out = _anchor_expected_output_to_goal(
                f"Hoàn tất '{cleaned_title}' và lưu xác nhận kết quả.",
                task_title=cleaned_title,
                goal=cleaned_goal,
            )
            easy_steps = [
                StepPromptItem(
                    order_index=1,
                    title=f"Mở công cụ và chuẩn bị thông tin cho: {cleaned_title}",
                    expected_output="Đủ thông tin và đúng biểu mẫu/công cụ để xử lý ngay.",
                    estimated_minutes=d1,
                    micro_task_prompt=f"Mở màn hình hoặc tài liệu cần dùng cho '{cleaned_title}'.",
                    cognitive_load="light",
                    estimation_rationale=(
                        "Mốc gốc tính theo công gom thông tin và chọn đúng công cụ để bắt tay vào việc."
                    ),
                    complexity_tier="easy",
                ),
                StepPromptItem(
                    order_index=2,
                    title=f"Thực hiện và hoàn tất: {cleaned_title}{scope_hint}",
                    expected_output=step2_out,
                    estimated_minutes=d2,
                    micro_task_prompt=f"Gõ hoặc điền dòng đầu tiên cho '{cleaned_title}'.",
                    cognitive_load="medium",
                    estimation_rationale=(
                        "Mốc gốc tính theo công xử lý phần chính và kiểm tra kết quả đã lưu được."
                    ),
                    complexity_tier="easy",
                ),
            ]
            return TaskDecompositionResult(
                task_title=cleaned_title,
                unexpanded_scope=None,
                steps=easy_steps,
                reasoning=(
                    f"Công việc gọn nhẹ nên chế độ ngoại tuyến chia thành 2 bước ({d1 + d2} phút tổng) "
                    "để bạn hoàn thành nhanh."
                ),
                generation_tier="tier_3_rule_based",
            )

        unexpanded_scope = (
            f"Phần tiếp theo của '{cleaned_title}'{scope_hint} sau chặng {planning_horizon_days} ngày đầu."
            if eff_days > 14
            else None
        )
        final_expected_output = _anchor_expected_output_to_goal(
            "Kết quả đã được kiểm tra lại và sẵn sàng bàn giao/lưu trữ.",
            task_title=cleaned_title,
            goal=cleaned_goal,
        )
        steps = [
            StepPromptItem(
                order_index=1,
                title=f"Chuẩn bị tài liệu và lập dàn ý cho: {cleaned_title}",
                expected_output="Danh sách các ý chính hoặc dụng cụ cần thiết đã sẵn sàng.",
                estimated_minutes=safe_duration,
                micro_task_prompt=(
                    f"Đặt một tài liệu hoặc dụng cụ cần dùng cho '{cleaned_title}' trước mặt."
                ),
                cognitive_load="light",
                estimation_rationale=(
                    "Mốc gốc theo thời lượng tập trung mặc định để chọn tài liệu và chốt danh sách ý chính hoặc dụng cụ."
                ),
                complexity_tier=profile.tier,
            ),
            StepPromptItem(
                order_index=2,
                title=f"Thực hiện phần trọng tâm của: {cleaned_title}{scope_hint}",
                expected_output="Hoàn thành bản nháp hoặc phần khối lượng chính của công việc.",
                estimated_minutes=safe_duration,
                micro_task_prompt=f"Mở tài liệu hoặc công cụ làm việc của '{cleaned_title}'.",
                cognitive_load="medium",
                estimation_rationale=(
                    "Mốc gốc theo thời lượng tập trung mặc định để dựng bản nháp hoặc xử lý phần việc trọng tâm."
                ),
                complexity_tier=profile.tier,
            ),
            StepPromptItem(
                order_index=3,
                title=f"Rà soát và hoàn thiện kết quả: {cleaned_title}",
                expected_output=final_expected_output,
                estimated_minutes=safe_duration,
                micro_task_prompt=(
                    f"Ghi một chi tiết cần kiểm tra trong kết quả của '{cleaned_title}'."
                ),
                cognitive_load="light",
                estimation_rationale=(
                    "Mốc gốc theo thời lượng tập trung mặc định để đối chiếu kết quả, sửa chỗ lệch và chuẩn bị bàn giao."
                ),
                complexity_tier=profile.tier,
            ),
        ]

        return TaskDecompositionResult(
            task_title=cleaned_title,
            unexpanded_scope=unexpanded_scope,
            steps=steps,
            reasoning=(
                f"Hệ thống đang ở chế độ ngoại tuyến AI nên tự động chia công việc thành 3 bước "
                f"cố định ({safe_duration} phút/bước) để bạn bắt đầu ngay không bị gián đoạn."
            ),
            generation_tier="tier_3_rule_based",
        )

    @classmethod
    def _fallback_adjust_candidate_by_nl(
        cls,
        instruction: str,
        snapshots: list[dict[str, Any]],
    ) -> CandidateAdjustmentResult | None:
        """Fallback offline an toàn cho `adjust_candidate_by_nl` (Option 2A: chỉ giữ DRAFT_UPDATE_REQUIRED)."""
        _ = snapshots
        if cls._UF2_DRAFT_UPDATE_RE.search(instruction):
            return CandidateAdjustmentResult(
                step_edits=[],
                requires_clarification=True,
                clarification_question=(
                    "Yêu cầu có liên quan tới thay đổi giờ rảnh hoặc thời hạn, "
                    "hãy sửa trực tiếp trên bản tóm tắt và xác nhận lại UF1 giúp mình nhé."
                ),
                requires_draft_update=True,
                unsupported_changes=[],
                assistant_note="Mình chưa thay đổi phương án hiện tại.",
                generation_tier="tier_3_rule_based",
            )
        return None


    @staticmethod
    def _clamp_enrichment_text(text: str, *, fallback: str, max_len: int) -> str:
        """Cắt khoảng trắng, thay thế chuỗi < 3 ký tự bằng fallback và giới hạn độ dài an toàn."""
        cleaned = text.strip()
        if len(cleaned) < 3:
            cleaned = fallback.strip()
        clamped = cleaned[:max_len].strip()
        if len(clamped) < 3:
            clamped = fallback.strip()[:max_len].strip()
        return clamped

    @classmethod
    def build_single_session_enrichment(
        cls,
        *,
        client_session_key: str,
        step_title: str,
        step_expected_output: str,
        micro_task_text: str,
    ) -> LLMSessionEnrichmentItem:
        """Tạo gợi ý làm giàu xác định cho Step chỉ có 1 phiên (không gọi LLM)."""
        clean_key = client_session_key.strip()
        if not clean_key:
            raise ValueError("client_session_key không được rỗng.")
        clean_title = step_title.strip() or "Bước hiện tại"
        return LLMSessionEnrichmentItem(
            client_session_key=clean_key,
            title=cls._clamp_enrichment_text(
                clean_title,
                fallback=f"Thực hiện: {clean_title}",
                max_len=160,
            ),
            session_goal=cls._clamp_enrichment_text(
                f"Hoàn thành trọn vẹn bước: {clean_title}",
                fallback="Hoàn thành trọn vẹn phiên tập trung.",
                max_len=300,
            ),
            expected_output=cls._clamp_enrichment_text(
                step_expected_output,
                fallback=f"Hoàn thành đầu ra của bước: {clean_title}",
                max_len=300,
            ),
            micro_task_text=cls._clamp_enrichment_text(
                micro_task_text,
                fallback=f"Mở tài liệu và bắt đầu 2 phút cho: {clean_title}",
                max_len=300,
            ),
        )

    @classmethod
    def _validate_split_session_inputs(
        cls,
        split_sessions: Sequence[SplitSessionInputItem | dict[str, Any]],
    ) -> list[SplitSessionInputItem]:
        validated = [
            item
            if isinstance(item, SplitSessionInputItem)
            else SplitSessionInputItem.model_validate(item)
            for item in split_sessions
        ]
        keys = [item.client_session_key for item in validated]
        if len(set(keys)) != len(keys):
            raise ValueError("client_session_key bị trùng.")
        return validated

    @classmethod
    def _fallback_enrich_split_sessions(
        cls,
        split_sessions: Sequence[SplitSessionInputItem | dict[str, Any]],
    ) -> SessionEnrichmentResult:
        """Tầng 3 (Rule-based Fallback cho UF2 Nhịp 1B): sinh gợi ý riêng cho từng phiên trong Step."""
        validated = cls._validate_split_session_inputs(split_sessions)
        enriched_sessions: list[LLMSessionEnrichmentItem] = []
        for item in validated:
            i = item.session_index
            n = item.total_sessions_in_step
            suffix = f" (Phần {i}/{n})"
            base_title = item.step_title[: max(1, 160 - len(suffix))].rstrip()
            title = cls._clamp_enrichment_text(
                f"{base_title}{suffix}",
                fallback=f"Phiên {i}/{n}",
                max_len=160,
            )
            session_goal = cls._clamp_enrichment_text(
                f"Thực hiện phần {i}/{n} (~{item.work_minutes} phút) của bước: {item.step_title}",
                fallback=f"Thực hiện phần {i}/{n} (~{item.work_minutes} phút).",
                max_len=300,
            )
            if i == n:
                expected_output = cls._clamp_enrichment_text(
                    item.step_expected_output,
                    fallback=f"Hoàn thành đầu ra phần {i}/{n} của bước: {item.step_title}",
                    max_len=300,
                )
            else:
                expected_output = cls._clamp_enrichment_text(
                    f"Hoàn thành tiến độ phần {i}/{n} hướng tới: {item.step_expected_output}",
                    fallback=f"Hoàn thành tiến độ phần {i}/{n} của bước hiện tại.",
                    max_len=300,
                )
            if i == 1:
                raw_micro = (
                    item.step_micro_task_prompt
                    or f"Mở tài liệu và bắt đầu 2 phút cho: {item.step_title}"
                )
                fallback_micro = f"Mở tài liệu và bắt đầu 2 phút cho: {item.step_title}"
            else:
                prefix_txt = "Mở lại tài liệu đang làm dở của '"
                suffix_txt = f"', xem nhanh 3 dòng cuối phần trước và làm tiếp phần {i}/{n}."
                max_title = max(20, min(120, 300 - len(prefix_txt) - len(suffix_txt)))
                title_prefix = item.step_title[:max_title].rstrip()
                raw_micro = f"{prefix_txt}{title_prefix}{suffix_txt}"
                fallback_micro = f"Mở lại tài liệu để làm tiếp phần {i}/{n}."
            micro_task_text = cls._clamp_enrichment_text(
                raw_micro,
                fallback=fallback_micro,
                max_len=300,
            )
            enriched_sessions.append(
                LLMSessionEnrichmentItem(
                    client_session_key=item.client_session_key,
                    title=title,
                    session_goal=session_goal,
                    expected_output=expected_output,
                    micro_task_text=micro_task_text,
                )
            )
        return SessionEnrichmentResult(
            sessions=enriched_sessions,
            generation_tier="tier_3_rule_based",
        )



    def _fallback_adjust_plan(
        self,
        current_steps: list[StepPromptItem],
    ) -> PlanAdjustmentResult:
        """
        Tầng 3 (Rule-based Fallback cho UF2 Bước 4):
        Giữ nguyên vẹn danh sách bước hiện tại để không bao giờ làm hỏng kế hoạch của người dùng,
        hướng dẫn người dùng chỉnh trực tiếp bằng thao tác chạm trên giao diện.
        """
        copied_steps = [step.model_copy(deep=True) for step in current_steps]
        return PlanAdjustmentResult(
            updated_steps=copied_steps,
            added_free_windows=[],
            removed_free_phrases=[],
            updated_deadline=None,
            requires_clarification=True,
            clarification_question=(
                "Kết nối trợ lý AI đang tạm gián đoạn, bạn có thể chỉnh thời lượng bước hoặc khung giờ trực tiếp ngay trên màn hình giúp mình nhé?"
            ),
            assistant_note="Mình vẫn giữ nguyên phương án hiện tại để bạn yên tâm tùy chỉnh trực tiếp.",
            generation_tier="tier_3_rule_based",
        )

    # ==========================================================================
    # UF5: PROMPT CHECK-IN TÁCH PHIÊN / BƯỚC & 3 CHIP BỎ QUA + UNDO 5 GIÂY
    # ==========================================================================

    def build_uf5_checkin_prompt(
        self,
        kind: Literal["mid", "final"] = "final",
        *,
        is_final_session_of_step: bool = False,
        expected_output: str | None = None,
        session_outcome: str | None = None,
    ) -> UF5CheckInPromptData:
        """Tạo prompt Check-in UF5 tách câu hỏi Session với xác nhận Step và 3 chip Bỏ qua."""
        asks_step_completion = (
            kind == "final"
            and is_final_session_of_step is True
            and session_outcome in (None, "completed", "partial")
        )
        cleaned_output = (
            expected_output.strip()
            if expected_output and expected_output.strip()
            else None
        )

        if kind == "mid":
            if session_outcome == "busy":
                prompt_text = (
                    "Có việc đột xuất cần xử lý ngay không? "
                    "Mình có thể dừng phiên hiện tại để bạn xử lý việc gấp trước nhé."
                )
            else:
                prompt_text = (
                    "Đang ở giữa phiên tập trung, tiến độ phiên hiện tại của bạn thế nào? "
                    "Bạn cứ chọn trạng thái phản ánh đúng thực tế phiên này nhé."
                )
        elif asks_step_completion:
            if cleaned_output is not None:
                if session_outcome in ("completed", "partial"):
                    prompt_text = (
                        f"Bạn đã xong phiên cuối của bước này. Sau khi xác nhận kết quả phiên, "
                        f"bạn kiểm tra riêng giúp mình xem đầu ra của bước ('{cleaned_output}') đã hoàn thành chưa nhé?"
                    )
                else:
                    prompt_text = (
                        f"Phiên cuối của bước này đã kết thúc. Trước tiên hãy xác nhận kết quả phiên, "
                        f"sau đó tách riêng xác nhận xem đầu ra của bước ('{cleaned_output}') đã đạt chưa nhé."
                    )
            else:
                prompt_text = (
                    "Phiên cuối của bước này đã kết thúc. Hãy xác nhận kết quả phiên trước, "
                    "rồi tách riêng xác nhận xem toàn bộ bước này đã hoàn thành chưa nhé."
                )
        else:
            if session_outcome == "unknown":
                prompt_text = (
                    "Đã ghi nhận bạn nghỉ ngay. Kết quả công việc chưa được xác nhận "
                    "và thiết bị sẽ tắt chế độ Không làm phiền giúp bạn."
                )
            elif session_outcome in ("incomplete", "busy", "skipped"):
                prompt_text = (
                    "Đã ghi nhận trạng thái phiên vừa rồi; bước hiện tại vẫn được giữ lại "
                    "để bạn sắp xếp tiếp qua đề xuất lịch nhẹ nhàng khi sẵn sàng."
                )
            elif session_outcome in ("completed", "partial"):
                prompt_text = (
                    "Đã ghi nhận kết quả phiên hiện tại; bước này vẫn còn phiên tiếp theo trong lộ trình, "
                    "bạn có muốn nghỉ ngơi hay giữ nguyên lịch tiếp theo không?"
                )
            else:
                prompt_text = (
                    "Phiên tập trung đã kết thúc. Bạn có thể chọn nghỉ ngay hoặc xác nhận kết quả riêng cho phiên này "
                    "(hoàn thành phiên, làm được một phần, chưa xong, báo bận hoặc bỏ qua)."
                )

        skip_chips = [
            UF5SkipChipSchema(
                skip_scope="postpone_session",
                label="Hoãn phiên này làm sau",
                description="Giữ nguyên bước hiện tại và chuyển phiên này sang khung giờ rảnh khác qua UF6.",
            ),
            UF5SkipChipSchema(
                skip_scope="skip_session",
                label="Bỏ qua phiên này",
                description="Bỏ qua riêng phiên hiện tại mà không tự động bỏ các phiên hay bước khác.",
            ),
            UF5SkipChipSchema(
                skip_scope="skip_step",
                label="Bỏ toàn bộ bước này",
                description="Bỏ phần còn lại của bước hiện tại và chuyển qua UF6 để cập nhật lịch tương lai.",
            ),
        ]

        return UF5CheckInPromptData(
            kind=kind,
            prompt_text=prompt_text,
            asks_step_completion=asks_step_completion,
            skip_chips=skip_chips,
            undo_notice="Đã ghi nhận thao tác bỏ qua. Bạn có thể bấm Hoàn tác trong 5 giây nếu muốn đổi ý.",
            undo_timeout_seconds=5,
        )

    # ==========================================================================
    # UF6: SINH LỜI GIẢI THÍCH & ĐỘNG VIÊN KHÔNG GÂY ÁP LỰC (GUILT-FREE)
    # ==========================================================================

    @staticmethod
    def _reschedule_copy(
        trigger_reason: str,
        proposal_available: bool = False,
        *,
        deficit_minutes: int | None = None,
    ) -> tuple[list[str], str]:
        """Sinh tập câu đã kiểm chứng trạng thái thực tế và gợi ý chăm sóc bản thân cho UF6."""
        raw_reason = (trigger_reason or "").strip().lower()
        reason_aliases = {
            "partial": "incomplete",
            "checkin_incomplete": "incomplete",
            "checkin_busy": "busy",
            "checkin_skipped": "skipped",
            "settings_change": "setting_changed",
            "no_response": "missed_session",
            "no_respond": "missed_session",
            "missed_start": "missed_session",
            "early_completion_pull_forward": "step_completed_early",
            "expand_next_horizon": "expand_horizon",
            "user_requested": "manual",
            "user_reschedule": "manual",
        }
        reason = reason_aliases.get(raw_reason, raw_reason)
        if reason == "setting_changed_no_schedule_diff" and (
            not proposal_available or (deficit_minutes is not None and deficit_minutes > 0)
        ):
            reason = "setting_changed"

        if deficit_minutes is not None and deficit_minutes > 0:
            reason_prefixes = {
                "busy": "Việc đột xuất vừa làm lịch bị dồn nhẹ.",
                "incomplete": "Phiên vừa rồi tạm dừng giữa chừng.",
                "skipped": "Mình tôn trọng nhịp nghỉ bạn vừa chọn.",
                "missed_session": "Phiên vừa qua chưa kịp bắt đầu đúng nhịp.",
                "setting_changed": "Nhịp độ mới bạn vừa chỉnh cần thêm chút quỹ thời gian.",
                "deadline_risk": "Quỹ giờ rảnh hiện tại đang khá sát hạn chót.",
                "step_completed_early": "Dù bước vừa rồi hoàn thành sớm, phần còn lại vẫn khá sát hạn.",
                "expand_horizon": "Khi mở rộng lộ trình sang các tuần kế tiếp,",
                "manual": "Theo điều chỉnh bạn vừa chọn,",
            }
            prefix = reason_prefixes.get(reason, "Lộ trình hiện tại vừa được rà soát lại.")
            if proposal_available:
                notes = [
                    (
                        f"{prefix} Quỹ giờ rảnh hiện tại đang thiếu khoảng {deficit_minutes} phút so với hạn chót, "
                        "nên mình đã chuẩn bị sẵn phương án điều chỉnh nhẹ bên dưới để bạn xem và chọn cách phù hợp nhé."
                    ),
                    (
                        f"Hiện lộ trình đang thiếu {deficit_minutes} phút trong quỹ giờ rảnh trước hạn chót; "
                        "bạn có thể xem phương án đề xuất bên dưới hoặc nới thêm giờ rảnh nhé."
                    ),
                ]
            else:
                notes = [
                    (
                        f"{prefix} Quỹ giờ rảnh hiện tại đang thiếu khoảng {deficit_minutes} phút so với hạn chót; "
                        "bạn có thể mở thêm khung giờ rảnh hoặc điều chỉnh hạn chót cho thoải mái hơn nhé."
                    ),
                    (
                        f"Lộ trình hiện đang hụt {deficit_minutes} phút so với quỹ giờ rảnh hiện có; "
                        "không cần căng thẳng, bạn chỉ cần nới thêm giờ rảnh hoặc dời hạn nhẹ là ổn nhé."
                    ),
                ]
            return notes, "Uống một ngụm nước rồi chọn phương án phù hợp với quỹ thời gian của bạn nhé."

        if proposal_available:
            proposal_templates: dict[str, tuple[list[str], str]] = {
                "busy": (
                    [
                        "Có việc đột xuất xen ngang là điều bình thường trong cuộc sống; mình đã chuẩn bị phương án sắp xếp lại phần việc còn lại bên dưới để bạn xem và duyệt khi sẵn sàng.",
                        "Nhịp sống luôn có những việc bất ngờ; bên dưới là phương án lịch mới nhẹ nhàng hơn để bạn cân nhắc xác nhận.",
                    ],
                    "Hãy giải quyết việc gấp thật thoải mái và uống một ngụm nước trước khi quay lại nhé.",
                ),
                "incomplete": (
                    [
                        "Bạn đã dành thời gian tập trung rất đáng ghi nhận; phần còn dở đã có phương án sắp xếp tiếp ở bên dưới để bạn xem lại mà không bị áp lực.",
                        "Chưa xong hết trong một phiên không sao cả; mình đã chuẩn bị phương án điều chỉnh nhẹ nhàng để bạn tiếp tục thuận tiện hơn.",
                    ],
                    "Đứng dậy vươn vai và cho mắt nghỉ ngơi vài phút bạn nhé.",
                ),
                "skipped": (
                    [
                        "Lắng nghe mức năng lượng của bản thân là điều rất quan trọng; mình đã chuẩn bị phương án điều chỉnh lịch bên dưới để bạn xem và xác nhận.",
                        "Tạm dừng một nhịp khi năng lượng giảm là lựa chọn hợp lý; bạn có thể xem qua phương án sắp xếp lại bên dưới nhé.",
                    ],
                    "Hít thở sâu 3 nhịp và đừng tự tạo áp lực cho mình nhé.",
                ),
                "missed_session": (
                    [
                        "Lỡ nhịp một phiên không sao cả; mình đã chuẩn bị phương án chuyển phần việc còn lại sang khung giờ phù hợp hơn bên dưới để bạn xem và duyệt.",
                        "Nhịp độ hàng ngày luôn có thể thay đổi; bạn xem qua phương án sắp xếp nhẹ nhàng bên dưới khi sẵn sàng nhé.",
                    ],
                    "Bắt đầu lại với một bước nhỏ 2 phút sẽ giúp bạn lấy đà rất nhẹ nhàng.",
                ),
                "setting_changed": (
                    [
                        "Mình đã tính lại phương án cho các phiên sắp tới theo đúng nhịp độ làm việc mới mà bạn vừa tùy chỉnh để bạn duyệt.",
                        "Một nhịp làm việc vừa vặn sẽ giúp duy trì sự tập trung tốt hơn; bạn xem qua phương án cập nhật bên dưới nhé.",
                    ],
                    "Một nhịp làm việc vừa vặn sẽ giúp não bộ duy trì sự tập trung bền bỉ hơn.",
                ),
                "setting_changed_no_schedule_diff": (
                    [
                        "Các phiên đã xếp hiện tại đều phù hợp với cài đặt mới nên không cần thay đổi giờ; bạn có thể áp dụng để lưu nhịp làm việc mới cho các phiên tiếp theo.",
                        "Lịch hiện tại vẫn khớp gọn với nhịp độ bạn vừa chỉnh nên không cần dời phiên nào; bấm áp dụng để lưu cấu hình mới nhé.",
                    ],
                    "Nhịp độ vừa vặn giúp bạn giữ tập trung bền bỉ hơn mà không cần xáo trộn lịch đang ổn định.",
                ),
                "deadline_risk": (
                    [
                        "Quỹ giờ rảnh hiện tại hơi sát so với hạn chót nên mình đã chuẩn bị phương án điều chỉnh nhẹ bên dưới để bạn xem xét.",
                        "Chúng ta chỉ cần đi từng bước nhỏ một; bạn xem qua phương án sắp xếp lại bên dưới khi sẵn sàng nhé.",
                    ],
                    "Chúng ta chỉ cần đi từng bước nhỏ một để giữ nhịp độ thoải mái.",
                ),
                "step_completed_early": (
                    [
                        "Tuyệt vời khi bạn hoàn thành bước sớm hơn dự kiến; mình đã chuẩn bị phương án đôn gọn các phiên còn lại bên dưới để bạn duyệt.",
                        "Bạn đang giữ đà rất tốt; hãy xem qua phương án cập nhật nhẹ nhàng bên dưới cho phần việc kế tiếp nhé.",
                    ],
                    "Tận hưởng cảm giác hoàn thành sớm và giữ cho mình một khoảng nghỉ ngắn nhé.",
                ),
                "manual": (
                    [
                        "Mình đã chuẩn bị phương án sắp xếp lại lịch theo điều chỉnh bạn vừa chọn bên dưới để bạn xem và duyệt.",
                        "Lịch trình luôn linh hoạt theo nhu cầu thực tế của bạn; hãy xem qua phương án đề xuất bên dưới nhé.",
                    ],
                    "Chọn phương án khiến bạn thấy nhẹ đầu và dễ bắt đầu nhất nhé.",
                ),
                "expand_horizon": (
                    [
                        "Mình đã mở rộng và sắp xếp sẵn các phiên cho chặng 2 tuần tiếp theo bên dưới để bạn xem qua và duyệt khi sẵn sàng.",
                        "Lộ trình giai đoạn tiếp theo đã được chuẩn bị nhẹ nhàng theo quỹ giờ rảnh của bạn; bạn xem qua phương án bên dưới nhé.",
                    ],
                    "Đi từng chặng 2 tuần một sẽ giúp mọi thứ nhẹ nhàng và dễ kiểm soát hơn.",
                ),
            }
            return proposal_templates.get(
                reason,
                (
                    [
                        "Kế hoạch luôn có thể linh hoạt thích ứng với nhịp sống của bạn; mình đã chuẩn bị sẵn phương án lịch mới nhẹ nhàng hơn bên dưới để bạn duyệt.",
                        "Không cần ép bản thân theo lịch cứng nhắc; bạn xem thử phương án điều chỉnh mới bên dưới nhé.",
                    ],
                    "Nghỉ ngơi đôi chút rồi xem qua lịch mới khi bạn sẵn sàng nhé.",
                ),
            )

        no_proposal_templates: dict[str, tuple[list[str], str]] = {
            "busy": (
                [
                    "Có việc đột xuất xen ngang là điều hoàn toàn bình thường; bạn cứ ưu tiên xử lý việc gấp rồi mình cùng sắp xếp lại lịch sau nhé.",
                    "Gặp việc bất ngờ không phải trở ngại lớn; lịch cũ của bạn vẫn được giữ nguyên cho tới khi bạn sẵn sàng điều chỉnh.",
                ],
                "Hãy giải quyết việc gấp thật thoải mái và uống một ngụm nước trước khi quay lại nhé.",
            ),
            "incomplete": (
                [
                    "Bạn đã dành thời gian tập trung rất đáng ghi nhận; phần việc còn lại có thể sắp xếp tiếp vào lúc phù hợp mà không cần vội.",
                    "Làm được một phần đã là tiến bộ rồi; khi nào sẵn sàng, bạn có thể chọn giờ rảnh phù hợp để làm tiếp nhé.",
                ],
                "Đứng dậy vươn vai và cho mắt nghỉ ngơi vài phút bạn nhé.",
            ),
            "skipped": (
                [
                    "Lắng nghe mức năng lượng của bản thân là điều rất quan trọng; bạn có thể chọn thời điểm nhẹ nhàng hơn để quay lại sau.",
                    "Tạm gác lại lúc chưa đủ năng lượng là lựa chọn lành mạnh; kế hoạch vẫn luôn linh hoạt theo nhịp của bạn.",
                ],
                "Hít thở sâu 3 nhịp và đừng tự tạo áp lực cho mình nhé.",
            ),
            "missed_session": (
                [
                    "Lỡ nhịp một phiên không ảnh hưởng gì tới chuỗi nỗ lực của bạn; lịch cũ vẫn giữ nguyên cho tới khi bạn chủ động xếp lại.",
                    "Bạn có thể bắt đầu lại nhẹ nhàng vào khung giờ rảnh phù hợp tiếp theo mà không cần tự trách mình.",
                ],
                "Bắt đầu lại với một bước nhỏ 2 phút sẽ giúp bạn lấy đà rất nhẹ nhàng.",
            ),
            "setting_changed": (
                [
                    "Cài đặt nhịp làm việc mới đã được ghi nhận và sẽ áp dụng cho các phiên phù hợp tiếp theo.",
                    "Bạn vừa điều chỉnh nhịp làm việc cho vừa sức hơn; hệ thống giữ nguyên phiên hiện tại để không làm gián đoạn bạn.",
                ],
                "Một nhịp làm việc vừa vặn sẽ giúp não bộ duy trì sự tập trung bền bỉ hơn.",
            ),
            "deadline_risk": (
                [
                    "Quỹ giờ rảnh hiện tại hơi sát so với hạn chót; bạn có thể mở thêm khung giờ rảnh hoặc điều chỉnh hạn chót cho thoải mái hơn nhé.",
                    "Nhịp giờ hiện có đang khá sát; bạn cứ xem xét nới nhẹ khung giờ hoặc hạn chót để lộ trình dễ thở hơn nhé.",
                ],
                "Chúng ta chỉ cần đi từng bước nhỏ một để giữ nhịp độ thoải mái.",
            ),
            "step_completed_early": (
                [
                    "Hoàn thành bước sớm là một tín hiệu rất tích cực; các phiên còn lại vẫn giữ nguyên cho tới khi bạn muốn sắp xếp lại.",
                    "Bạn đang tiến triển rất tốt; có thể nghỉ nhẹ một chút trước khi mở phần việc tiếp theo theo nhịp của riêng bạn.",
                ],
                "Tận hưởng cảm giác hoàn thành sớm và giữ cho mình một khoảng nghỉ ngắn nhé.",
            ),
            "manual": (
                [
                    "Lịch hiện tại vẫn được giữ nguyên; bạn có thể điều chỉnh lại vào bất cứ lúc nào thấy thoải mái.",
                    "Mọi thay đổi lịch chỉ áp dụng khi bạn chủ động xem và xác nhận, nên bạn cứ yên tâm nhé.",
                ],
                "Chọn phương án khiến bạn thấy nhẹ đầu và dễ bắt đầu nhất nhé.",
            ),
            "expand_horizon": (
                [
                    "Các phiên cho chặng tiếp theo vẫn giữ nguyên trạng thái chờ; bạn có thể xem và sắp xếp lại bất cứ lúc nào thấy thoải mái.",
                    "Lịch trình hiện tại chưa bị thay đổi; bạn cứ mở thêm khung giờ rảnh phù hợp rồi thử xếp chặng kế tiếp nhé.",
                ],
                "Chọn phương án khiến bạn thấy nhẹ đầu và dễ bắt đầu nhất nhé.",
            ),
        }
        return no_proposal_templates.get(
            reason,
            (
                [
                    "Kế hoạch luôn có thể linh hoạt thích ứng với nhịp sống của bạn; bạn cứ điều chỉnh lại theo nhịp độ thoải mái nhất nhé.",
                    "Lịch trình sinh ra để hỗ trợ bạn chứ không phải để tạo áp lực; bạn có thể sắp xếp lại khi sẵn sàng nhé.",
                ],
                "Nghỉ ngơi đôi chút rồi điều chỉnh lịch khi bạn sẵn sàng nhé.",
            ),
        )



    def _fallback_reschedule_empathy(
        self,
        trigger_reason: str,
        *,
        proposal_available: bool = False,
        deficit_minutes: int | None = None,
    ) -> RescheduleEmpatheticResult:
        """Tầng 3 (Rule-based Fallback cho UF6): Bộ thông điệp khích lệ Guilt-free chuẩn hóa."""
        notes, tip = self._reschedule_copy(
            trigger_reason,
            proposal_available,
            deficit_minutes=deficit_minutes,
        )
        return RescheduleEmpatheticResult(
            empathetic_note=notes[0],
            encouragement_tip=tip,
            generation_tier="tier_3_rule_based",
        )

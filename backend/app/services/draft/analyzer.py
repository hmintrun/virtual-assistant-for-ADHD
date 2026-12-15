"""Luồng phân tích bản nháp UF1 một vòng (`analyze_draft`) kèm khóa chống trùng in-flight."""

from __future__ import annotations

import asyncio
import re
from datetime import UTC, datetime
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from pydantic import ValidationError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.schemas.availability import (
    DraftAvailability,
)
from app.schemas.common import (
    ClarificationIssue,
    FieldSource,
    TimeConstraint,
)
from app.schemas.draft import (
    DraftAnalyzeRequest,
    PlanningDraft,
    TaskSummary,
)
from app.schemas.task import (
    ExtractedFreeWindowSchema,
    ExtractedTimeConstraint,
    LLMTaskExtractionPayload,
    TaskExtractionResult,
)
from app.services.ai.sanitization import (
    _UF1_CONFLICT_POINTS,
    _UF1_MISSING_POINTS,
    _uf1_abandoned_question_terms,
    _uf1_asks_about_availability_slot,
    _uf1_issue_point,
    _uf1_question_key,
    _uf1_question_mentions_abandoned,
    _uf1_question_point,
)
from app.services.ai.uf1_guardrails import has_legacy_window_label
from app.services.ai_service import (
    UF1_FALLBACK_NOTICE,
    UF1_FALLBACK_QUESTIONS,
    _is_deadline_or_busy_only_anchor,
)
from app.services.command_service import durable_command
from app.services.draft._facade import datetime_cls, get_ai_service
from app.services.draft.availability_merge import (
    _availability_proposal,
    _format_availability_for_review,
    _free_windows,
    _summary_availability,
    _window_needs_clarification,
)
from app.services.draft.availability_starts import (
    complete_fallback_window,
    ground_availability_starts,
    relative_availability,
)
from app.services.draft.crud import get_draft_by_id
from app.services.draft.evaluation import _assert_draft_not_confirmed, _evaluate_summary_for_user
from app.services.draft.issue_dedup import (
    _UF1_FORCE_BLOCKING_AI_CODES,
    _canonical_uf1_issue_field_path,
    _is_availability_clarification_issue,
)
from app.services.draft.persistence import (
    _fallback_notice,
    _persist_draft_to_db,
    _validate_source_thought,
    get_user_availability,
)
from app.services.draft.sanitization import (
    _UF1_FIELD_MENTION_PATTERNS,
    _UF1_KEEP_CURRENT_RE,
    _UF1_REVIEW_FIELD_LABELS,
    _UF1_SCOPE_ALT_DELIVERABLE_RE,
    _UF1_SCOPE_ALTERNATIVES_RE,
    _UF1_SCOPE_CHOICE_RE,
    _UF1_SCOPE_DISJUNCTIVE_DELIVERABLE_RE,
    _UF1_SCOPE_QUALITATIVE_SELECTION_RE,
    _UF1_SCOPE_SELECTION_RE,
    _UF1_SCOPE_UNDECIDED_RE,
    _UF1_TITLE_CONFIRM_PHRASE_RE,
    _detect_zone2_deadline_confirmation_issue,
    _extract_explicit_duration_minutes,
    _has_explicit_deadline_marker,
    _has_unnegated_disjunction,
    _is_scope_choice_requirement,
    _is_spurious_zone2_homophone_window,
    _is_zone2_meeting_clarification_response,
    _uf1_kept_pending_fields,
    _uf1_requested_edits,
    _user_accepts_review_proposal,
    _user_explicitly_edits_field,
    _user_provides_review_field_value,
    _user_requests_default_availability,
)
from app.utils.temporal_parser import extract_temporal_anchors
from app.utils.vietnamese_itn import normalize_vietnamese_transcript


def _without_legacy_window_questions(draft: PlanningDraft) -> PlanningDraft:
    """Dọn câu hỏi nhiễu ở lần phân tích tiếp theo, giữ lịch thật và các sửa đổi khác."""
    issues = draft.summary.clarification_issues
    kept = [
        issue for issue in issues
        if not (
            issue.code in {"AI_AVAILABILITY_INCOMPLETE", "AI_CLARIFICATION"}
            and has_legacy_window_label(issue.question)
        )
    ]
    context = dict(draft.ai_context)
    windows = context.get("availability_windows") or []
    remaining = [
        w for w in windows
        if not (
            w.get("is_ambiguous") and not w.get("start_local") and not w.get("end_local")
            and has_legacy_window_label(w.get("raw_phrase") or "")
        )
    ]
    if len(remaining) == len(windows) and len(kept) == len(issues):
        return draft
    if remaining:
        context["availability_windows"] = remaining
    else:
        context.pop("availability_windows", None)
    summary = draft.summary.model_copy(update={"clarification_issues": kept})
    return draft.model_copy(update={"summary": summary, "ai_context": context})


def _availability_clarification_questions(unresolved: list[dict]) -> list[str]:
    """Gộp các buổi cùng thiếu giờ nếu tên các buổi đều vừa trong một câu."""
    questions: list[str] = []
    labels: list[str] = []
    for item in unresolved:
        hint = str(item.get("clarification_hint") or "").strip()
        phrase = str(item["raw_phrase"])
        label = phrase if len(phrase) <= 66 else phrase[:65].rstrip() + "…"
        dates = list(dict.fromkeys(re.findall(r"\b\d{4}-\d{2}-\d{2}\b", hint)))
        if (item.get("is_excluded") or item.get("op") == "exclude") and "giờ rảnh" in hint:
            questions.append("Ngoài giờ bận đã nêu, bạn rảnh từ mấy giờ đến mấy giờ?")
        elif len(dates) == 2 and "mâu thuẫn giữa thứ và ngày" in hint.casefold():
            questions.append(f"Bạn chọn ngày {dates[0]} hay {dates[1]}?")
        elif "cuộc họp/sự kiện" in hint and "kết thúc" in hint:
            questions.append(f"'{label}': sự kiện diễn ra ngày nào, kết thúc lúc mấy giờ?")
        elif hint.endswith("?") and len(hint) <= 120:
            questions.append(hint)
        elif item.get("start_local") and not item.get("end_local"):
            questions.append(f"Khung bắt đầu lúc {item['start_local']} kết thúc lúc mấy giờ?")
        elif item.get("end_local") and not item.get("start_local"):
            questions.append(f"Khung kết thúc lúc {item['end_local']} bắt đầu lúc mấy giờ?")
        elif not item.get("start_local") and not item.get("end_local"):
            labels.append(f"'{label}'")
        else:
            questions.append(f"Bạn muốn sửa ngày hoặc giờ cho '{label}' thế nào?")
    if labels:
        joined = ", ".join(labels)
        combined = f"Bạn rảnh từ mấy giờ đến mấy giờ vào {joined}?"
        if len(combined) <= 120:
            questions.append(combined)
        else:
            questions.extend(f"{label}: bạn rảnh từ mấy giờ đến mấy giờ?" for label in labels)
    return questions


class _AnalyzeFlightLock:
    """Khóa single-flight theo (user_id, draft_id, idempotency_key) chống gọi trùng lặp đồng thời (T4.2)."""

    def __init__(self) -> None:
        self.lock = asyncio.Lock()
        self.ref_count = 0


_INFLIGHT_ANALYZE_LOCKS: dict[tuple[str, str, str], _AnalyzeFlightLock] = {}


@durable_command("analyze_draft", PlanningDraft)
async def _analyze_draft_impl(
    *,
    user_id: str,
    draft_id: str,
    idempotency_key: str,
    payload: DraftAnalyzeRequest,
    db: AsyncSession | None = None,
) -> PlanningDraft:
    """Thực thi nội bộ cho POST /api/v1/drafts/{draft_id}/analyze có gắn durable_command (I01, A01/A02.1, T03, T18)."""
    # Pha 1: Đọc snapshot hiện tại và kiểm tra cả 2 revision trước khi gọi AI
    snapshot_draft = await get_draft_by_id(user_id=user_id, draft_id=draft_id, db=db)
    _assert_draft_not_confirmed(snapshot_draft)
    snapshot_draft = _without_legacy_window_questions(snapshot_draft)
    if (
        payload.expected_summary_revision != snapshot_draft.summary_revision
        or payload.expected_planning_input_revision != snapshot_draft.planning_input_revision
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message=(
                "Dữ liệu đã thay đổi so với phiên bản gửi lên. "
                "Tải bản hiện tại và xem lại trước khi gửi yêu cầu mới."
            ),
            current_revisions={
                "summary_revision": snapshot_draft.summary_revision,
                "planning_input_revision": snapshot_draft.planning_input_revision,
            },
            next_action="reload_and_review",
        )

    # Kiểm nguồn trước provider và kiểm lại lúc lưu để chặn chuyển suy nghĩ trong phiên.
    if db is not None:
        await _validate_source_thought(
            db, user_id, draft_id, payload.source_thought_id or snapshot_draft.source_thought_id
        )

    # Pha 2: Gọi AI ngoài transaction; giữ snapshot làm ngữ cảnh, không tạo Task.
    availability = await _summary_availability(snapshot_draft.summary, user_id, db)
    summary = snapshot_draft.summary
    tc = summary.time_constraint
    timezone_name = (
        summary.availability.timezone
        if summary.availability is not None
        else tc.input_timezone
        if tc is not None
        else availability.timezone
        if availability is not None
        else "Asia/Ho_Chi_Minh"
    )
    base = summary.availability or availability
    windows = snapshot_draft.ai_context.get(
        "availability_windows", _free_windows(base) if base else []
    )
    # Giờ của nháp đã có trong previous_draft. Chỉ đưa lịch chung vào ngữ cảnh
    # khi người dùng chủ động yêu cầu, tránh AI coi đó là giờ vừa khai báo.
    input_text = "\n".join(value for value in (payload.raw_input, payload.message) if value)
    user_default_avail = None
    if _user_requests_default_availability(input_text):
        user_default_avail = availability
        if user_default_avail is None and db is not None:
            user_default_avail = await get_user_availability(user_id, db)
    default_free_windows = _free_windows(user_default_avail) if user_default_avail else []
    # T4.4 (RISK-01): Cắt mềm tiêu đề > 100 ký tự khi tạo DTO cho AI thay vì ném 422 cứng.
    previous = LLMTaskExtractionPayload(
        title=(summary.title[:100].rstrip() if summary.title else None),
        goal=summary.goal,
        time_constraint=ExtractedTimeConstraint.model_validate(
            tc.model_dump(mode="json")
            if tc
            else snapshot_draft.ai_context.get("time_constraint") or {}
        ),
        clarification_issues=[
            i
            for i in summary.clarification_issues
            if i.code.startswith("AI_") and i.code != "AI_FALLBACK_NOTICE"
        ],
        content=summary.description,
        scope=summary.scope,
        deadline=(tc.deadline_at if tc.kind == "deadline" else tc.finish_by_at) if tc else None,
        extra_requirements=list(summary.extra_requirements),
        structured_free_windows=windows,
        summary=summary.description or "Bản nháp công việc",
    )
    locked_fields = [
        field_name
        for field_name in (
            "title",
            "description",
            "goal",
            "scope",
            "time_constraint",
            "availability",
        )
        if getattr(summary, field_name) is not None
        and not (field_name == "title" and summary.title is not None and len(summary.title) > 100)
        and (src := summary.field_sources.get(field_name)) is not None
        and src.source in {"user_confirmed", "user_input"}
        and src.source_ref != "raw_input"
    ]
    if db is not None and db.in_transaction():
        await db.rollback()
    latest_message = (payload.message or "").strip()
    new_raw_text = (payload.raw_input or "").strip()
    raw_changed = new_raw_text != (snapshot_draft.raw_input or "").strip()
    edit_text = latest_message or (new_raw_text if raw_changed else "")
    never_analyzed = (
        not snapshot_draft.ai_context.get("uf1_analyzed")
        and not any(s.source == "ai_suggested" for s in summary.field_sources.values())
        and not any(i.code.startswith("AI_") for i in summary.clarification_issues)
    )
    latest_text = edit_text or (
        new_raw_text if (snapshot_draft.summary_revision == 1 or never_analyzed) else ""
    )
    requested_edits = _uf1_requested_edits(edit_text, summary)
    pending_fields = tuple(
        dict.fromkeys(
            _canonical_uf1_issue_field_path(issue, code=issue.code).split(".")[0]
            for issue in summary.clarification_issues
            if issue.code == "AI_FALLBACK_REVIEW_REQUIRED"
        )
    )
    kept_pending_fields = _uf1_kept_pending_fields(edit_text, pending_fields, requested_edits)
    active_pending_fields = set(pending_fields) - kept_pending_fields
    review_pending_fields = tuple(
        dict.fromkeys(
            _canonical_uf1_issue_field_path(issue, code=issue.code).split(".")[0]
            for issue in summary.clarification_issues
            if issue.code
            in {
                "AI_AVAILABILITY_REVIEW_REQUIRED",
                "AI_TIME_REVIEW_REQUIRED",
                "AI_FIELD_REVIEW_REQUIRED",
            }
        )
    )
    incomplete_avail_pending = any(
        issue.code == "AI_AVAILABILITY_INCOMPLETE"
        for issue in summary.clarification_issues
    )
    kept_review_fields = _uf1_kept_pending_fields(
        edit_text, review_pending_fields, requested_edits
    )
    old_avail_is_valid = bool(
        summary.availability_ref is not None
        or (
            summary.availability is not None
            and (
                summary.availability.weekly_rules
                or any(ov.intervals for ov in summary.availability.date_overrides)
            )
        )
    )
    kept_incomplete_avail = bool(
        incomplete_avail_pending
        and old_avail_is_valid
        and edit_text
        and _UF1_KEEP_CURRENT_RE.search(edit_text)
        and "availability" not in requested_edits
    )
    reviewed_edits = set(requested_edits)
    if pending_fields and not latest_message and new_raw_text:
        reviewed_edits.update(_uf1_requested_edits(new_raw_text, summary))
    normalized_latest = normalize_vietnamese_transcript(latest_text) if latest_text else ""
    normalized_edit = normalize_vietnamese_transcript(edit_text) if edit_text else ""
    scope_needs_choice = any(
        (
            _UF1_SCOPE_CHOICE_RE.search(candidate_txt)
            and _UF1_SCOPE_ALTERNATIVES_RE.search(candidate_txt)
        )
        or (
            _UF1_SCOPE_UNDECIDED_RE.search(candidate_txt)
            and _UF1_SCOPE_ALT_DELIVERABLE_RE.search(candidate_txt)
        )
        for candidate_txt in (latest_text, normalized_latest)
        if candidate_txt
    )
    scope_choice_pending = any(
        issue.code == "AI_SCOPE_CHOICE_REQUIRED" for issue in summary.clarification_issues
    )
    has_explicit_decision_verb = bool(
        re.search(r"\b(?:chốt|chọn|quyết\s+định)\b", edit_text, re.IGNORECASE)
    )
    has_disjunction = _has_unnegated_disjunction(edit_text)
    qualitative_scope_selected = bool(
        _UF1_SCOPE_QUALITATIVE_SELECTION_RE.search(edit_text)
        or _UF1_SCOPE_QUALITATIVE_SELECTION_RE.search(normalized_edit)
    )
    user_selected_scope = bool(
        not scope_needs_choice
        and not has_disjunction
        and (
            _UF1_SCOPE_SELECTION_RE.search(edit_text)
            or _UF1_SCOPE_SELECTION_RE.search(normalized_edit)
        )
        and (
            has_explicit_decision_verb
            or not (
                _UF1_SCOPE_DISJUNCTIVE_DELIVERABLE_RE.search(edit_text)
                or _UF1_SCOPE_DISJUNCTIVE_DELIVERABLE_RE.search(normalized_edit)
            )
        )
    )
    needs_scope_decision = scope_needs_choice or (scope_choice_pending and not user_selected_scope)
    normalized_input = normalize_vietnamese_transcript(input_text)
    normalized_followup = (
        normalize_vietnamese_transcript(latest_message) if latest_message else None
    )
    prior_raw_clean = (
        normalize_vietnamese_transcript(snapshot_draft.raw_input or "").strip().lower()
    )
    msg_norm_low = (normalized_followup or "").strip().lower()
    has_prior_unrepeated_seed = bool(
        latest_message
        and (
            prior_raw_clean
            or (summary.title and summary.title.strip())
            or (summary.description and summary.description.strip())
        )
        and (not prior_raw_clean or prior_raw_clean not in msg_norm_low)
    )
    initial_turn_for_i4 = bool(never_analyzed and not has_prior_unrepeated_seed)
    received_at = datetime_cls().now(UTC)
    try:
        extracted = TaskExtractionResult.model_validate(
            await get_ai_service().extract_task_intent(
                normalized_input,
                timezone=timezone_name,
                previous_draft=previous,
                default_free_windows=default_free_windows,
                locked_fields=locked_fields or None,
                followup_message=normalized_followup,
                requested_edit_fields=tuple(sorted(reviewed_edits | active_pending_fields)),
                needs_user_decision=needs_scope_decision,
                retrying_fallback_edit=bool(active_pending_fields),
                is_initial_turn=initial_turn_for_i4,
            )
        )
    except (TimeoutError, ValidationError) as exc:
        raise AppError(
            status_code=503,
            code="AI_UNAVAILABLE",
            message="Chưa phân tích được nội dung. Bản nháp được giữ nguyên để bạn sửa hoặc thử lại.",
            retryable=True,
            next_action="retry_or_edit_manually",
        ) from exc

    # Pha 3: Kiểm tra lại revision hiện tại của Draft trước khi merge (T03: Chống kết quả AI cũ đè dữ liệu mới)
    current_draft = await get_draft_by_id(user_id=user_id, draft_id=draft_id, db=db)
    _assert_draft_not_confirmed(current_draft)
    current_draft = _without_legacy_window_questions(current_draft)
    if (
        current_draft.summary_revision != snapshot_draft.summary_revision
        or current_draft.planning_input_revision != snapshot_draft.planning_input_revision
    ):
        raise AppError(
            status_code=409,
            code="REVISION_CONFLICT",
            message=(
                "Dữ liệu đã thay đổi so với phiên bản gửi lên. "
                "Tải bản hiện tại và xem lại trước khi gửi yêu cầu mới."
            ),
            current_revisions={
                "summary_revision": current_draft.summary_revision,
                "planning_input_revision": current_draft.planning_input_revision,
            },
            next_action="reload_and_review",
        )

    if availability is not None:
        fresh_availability = await _summary_availability(current_draft.summary, user_id, db)
        if fresh_availability is None or fresh_availability.revision != availability.revision:
            raise AppError(
                status_code=409,
                code="SOURCE_CHANGED",
                message="Bộ giờ rảnh đã đổi trong lúc AI xử lý; hãy tải lại và phân tích lại.",
                next_action="reload_and_review",
            )

    next_summary_rev = current_draft.summary_revision + 1
    next_input_rev = current_draft.planning_input_revision + 1
    new_field_sources = dict(current_draft.summary.field_sources)

    merged_updates: dict[str, object] = {}
    ai_issues: list[ClarificationIssue] = []
    has_followup_message = bool(payload.message and payload.message.strip())
    used_fallback = extracted.generation_tier == "tier_3_rule_based"
    if (
        scope_choice_pending
        and not user_selected_scope
        and not scope_needs_choice
        and not has_disjunction
        and not used_fallback
        and qualitative_scope_selected
        and extracted.scope is not None
        and bool(extracted.scope.strip())
    ):
        user_selected_scope = True
        needs_scope_decision = False
    if used_fallback:
        frozen_fields = set(pending_fields) | set(requested_edits) | set(kept_review_fields)
    else:
        frozen_fields = set(kept_pending_fields) | set(kept_review_fields)
    if kept_incomplete_avail:
        frozen_fields.add("availability")
    if needs_scope_decision:
        frozen_fields.add("scope")
    context = dict(current_draft.ai_context)
    resolved_review_fields: set[str] = set()
    if "availability" in kept_review_fields or kept_incomplete_avail:
        context.pop("availability_proposal", None)
        context.pop("availability_windows", None)
    if "time_constraint" in kept_review_fields:
        context.pop("time_constraint_proposal", None)
    if isinstance(context.get("field_proposals"), dict):
        fp_kept = {
            k: v
            for k, v in context["field_proposals"].items()
            if k not in kept_review_fields
        }
        if fp_kept:
            context["field_proposals"] = fp_kept
        else:
            context.pop("field_proposals", None)

    def _clear_field_proposal(f_name: str) -> None:
        if isinstance(context.get("field_proposals"), dict):
            fp_next = dict(context["field_proposals"])
            fp_next.pop(f_name, None)
            if fp_next:
                context["field_proposals"] = fp_next
            else:
                context.pop("field_proposals", None)

    single_pending_review = len(review_pending_fields) == 1
    for field_name, proposed_val in (
        ("title", extracted.title),
        ("description", extracted.content),
        ("goal", extracted.goal),
        ("scope", extracted.scope),
    ):
        if field_name in frozen_fields:
            continue
        current_value = getattr(current_draft.summary, field_name)
        is_overlong_title = (
            field_name == "title"
            and isinstance(current_value, str)
            and len(current_value) > 100
        )
        if is_overlong_title:
            if proposed_val is not None and proposed_val.strip():
                merged_updates["title"] = proposed_val[:100].rstrip()
                new_field_sources["title"] = FieldSource(
                    source="ai_suggested",
                    source_ref=f"summary_revision:{next_summary_rev}",
                )
            continue

        field_under_review = (
            field_name in review_pending_fields
            and field_name not in kept_review_fields
            and has_followup_message
            and not used_fallback
        )
        if (
            field_under_review
            and _user_accepts_review_proposal(edit_text, target_field=field_name)
            and not _user_provides_review_field_value(
                edit_text,
                field_name,
                proposed_val,
                single_pending_review=single_pending_review,
            )
        ):
            fp_map = context.get("field_proposals")
            if isinstance(fp_map, dict) and field_name in fp_map:
                accepted_val = fp_map[field_name]
                if accepted_val is not None:
                    if accepted_val != current_value:
                        merged_updates[field_name] = accepted_val
                    new_field_sources[field_name] = FieldSource(
                        source="user_confirmed",
                        source_ref=f"summary_revision:{next_summary_rev}",
                    )
                    _clear_field_proposal(field_name)
                    resolved_review_fields.add(field_name)
                    continue

        if proposed_val is None or proposed_val == current_value:
            if (
                field_under_review
                and current_value is not None
                and _user_provides_review_field_value(
                    edit_text,
                    field_name,
                    str(current_value),
                    single_pending_review=single_pending_review,
                )
            ):
                new_field_sources[field_name] = FieldSource(
                    source="user_confirmed",
                    source_ref=f"summary_revision:{next_summary_rev}",
                )
                _clear_field_proposal(field_name)
                resolved_review_fields.add(field_name)
            continue
        source = current_draft.summary.field_sources.get(field_name)
        if (
            source is not None
            and source.source in {"user_confirmed", "user_input"}
            and source.source_ref != "raw_input"
        ):
            if field_under_review and _user_provides_review_field_value(
                edit_text,
                field_name,
                proposed_val,
                single_pending_review=single_pending_review,
            ):
                merged_updates[field_name] = proposed_val
                new_field_sources[field_name] = FieldSource(
                    source="user_confirmed",
                    source_ref=f"summary_revision:{next_summary_rev}",
                )
                _clear_field_proposal(field_name)
                resolved_review_fields.add(field_name)
                continue
            if (
                has_followup_message
                and field_name not in active_pending_fields
                and not _user_explicitly_edits_field(payload.message, field_name)
            ):
                continue
            fp_next = dict(context.get("field_proposals") or {})
            fp_next[field_name] = proposed_val
            context["field_proposals"] = fp_next
            field_note = extracted.field_review_notes.get(
                field_name,
                "Chưa đủ dữ liệu để kết luận bất lợi; bạn có quyền giữ giá trị cũ.",
            ).strip()
            field_question = (
                f"Bạn muốn giữ giá trị hiện tại hay đổi trường {field_name} thành: {proposed_val}?"
            )
            if field_note:
                field_question = f"{field_question} {field_note}"
            ai_issues.append(
                ClarificationIssue(
                    code="AI_FIELD_REVIEW_REQUIRED",
                    field_path=field_name,
                    message="Kết quả AI khác trường bạn đã chỉnh/xác nhận; giá trị cũ được giữ nguyên.",
                    question=field_question,
                    blocking=True,
                )
            )
            continue
        merged_updates[field_name] = proposed_val
        new_field_sources[field_name] = FieldSource(
            source="ai_suggested",
            source_ref=f"summary_revision:{next_summary_rev}",
        )
        _clear_field_proposal(field_name)
    if (
        current_draft.summary.title is not None
        and len(current_draft.summary.title) > 100
        and "title" not in merged_updates
    ):
        merged_updates["title"] = current_draft.summary.title[:100].rstrip()
        new_field_sources["title"] = FieldSource(
            source="ai_suggested",
            source_ref=f"summary_revision:{next_summary_rev}",
        )
    requirements = list(current_draft.summary.extra_requirements)
    seen_requirements = {item.strip() for item in requirements}
    if used_fallback and frozen_fields:
        accepted_requirements: tuple[str, ...] | list[str] = ()
    elif needs_scope_decision:
        accepted_requirements = [
            item
            for item in extracted.extra_requirements
            if not _is_scope_choice_requirement(item)
        ]
    else:
        accepted_requirements = extracted.extra_requirements
    for item in accepted_requirements:
        cleaned = item.strip()
        if cleaned and cleaned not in seen_requirements:
            requirements.append(cleaned)
            seen_requirements.add(cleaned)
    if requirements != current_draft.summary.extra_requirements:
        merged_updates["extra_requirements"] = requirements
        new_field_sources["extra_requirements"] = FieldSource(
            source="ai_suggested",
            source_ref=f"summary_revision:{next_summary_rev}",
        )
    try:
        avail_tz = ZoneInfo(timezone_name)
    except ZoneInfoNotFoundError:
        avail_tz = UTC
    followup_temporal_anchors = (
        extract_temporal_anchors(
            normalized_followup,
            reference_now=datetime_cls().now(avail_tz),
            timezone=timezone_name,
        )
        if normalized_followup
        else []
    )
    time_ai_issues: list[ClarificationIssue] = []
    complete_time: TimeConstraint | None = None
    proposed_time = extracted.time_constraint
    has_proposed_time = proposed_time is not None and any(
        getattr(proposed_time, field) is not None
        for field in ("start_at", "deadline_at", "finish_by_at")
    )
    tc_under_review = (
        "time_constraint" in review_pending_fields
        and "time_constraint" not in kept_review_fields
        and has_followup_message
        and not used_fallback
    )
    tc_accepted_stored = False
    if (
        tc_under_review
        and _user_accepts_review_proposal(edit_text, target_field="time_constraint")
        and not followup_temporal_anchors
        and isinstance(context.get("time_constraint_proposal"), dict)
    ):
        try:
            stored_tc = TimeConstraint.model_validate(context["time_constraint_proposal"])
        except ValidationError:
            stored_tc = None
        if stored_tc is not None:
            if stored_tc != current_draft.summary.time_constraint:
                merged_updates["time_constraint"] = stored_tc
            new_field_sources["time_constraint"] = FieldSource(
                source="user_confirmed",
                source_ref=f"summary_revision:{next_summary_rev}",
            )
            context["time_constraint"] = stored_tc.model_dump(mode="json")
            context.pop("time_constraint_proposal", None)
            complete_time = stored_tc
            resolved_review_fields.add("time_constraint")
            tc_accepted_stored = True

    if (
        not tc_accepted_stored
        and "time_constraint" not in frozen_fields
        and (has_proposed_time or extracted.deadline is not None)
    ):
        old_time = current_draft.summary.time_constraint
        values = (
            old_time.model_dump(mode="json")
            if old_time
            else dict(context.get("time_constraint") or {})
        )
        incoming = (
            proposed_time.model_dump(mode="json", exclude_none=True)
            if proposed_time is not None
            else {}
        )
        if incoming.get("kind") and incoming["kind"] != values.get("kind"):
            values.pop("deadline_at", None)
            values.pop("finish_by_at", None)
        values.update(incoming)
        if (
            values.get("deadline_at") is None
            and values.get("finish_by_at") is None
            and extracted.deadline is not None
        ):
            values["deadline_at"] = extracted.deadline.isoformat()
            values.setdefault("kind", "deadline")

        raw_tz = str(values.get("input_timezone") or timezone_name or "Asia/Ho_Chi_Minh").strip()
        try:
            tz_info = ZoneInfo(raw_tz)
            resolved_tz = raw_tz
        except ZoneInfoNotFoundError:
            try:
                tz_info = ZoneInfo(timezone_name)
                resolved_tz = timezone_name
            except ZoneInfoNotFoundError:
                tz_info = UTC
                resolved_tz = "UTC"
        values["input_timezone"] = resolved_tz
        if values.get("finish_by_at") is not None and values.get("deadline_at") is None:
            values["kind"] = "window"
        else:
            values["kind"] = str(values.get("kind") or "deadline")
            if values["kind"] == "window" and values.get("finish_by_at") is None:
                values["kind"] = "deadline"

        for dt_key in ("start_at", "deadline_at", "finish_by_at"):
            raw_dt = values.get(dt_key)
            if isinstance(raw_dt, str):
                parsed_dt = datetime.fromisoformat(raw_dt)
                if parsed_dt.tzinfo is None:
                    parsed_dt = parsed_dt.replace(tzinfo=tz_info)
                values[dt_key] = parsed_dt.isoformat()
            elif isinstance(raw_dt, datetime):
                parsed_dt = raw_dt if raw_dt.tzinfo is not None else raw_dt.replace(tzinfo=tz_info)
                values[dt_key] = parsed_dt.isoformat()

        end_key = "deadline_at" if values["kind"] == "deadline" else "finish_by_at"
        end_raw = values.get(end_key)
        if end_raw is not None and values.get("start_at") is None:
            now_in_tz = datetime_cls().now(tz_info)
            end_dt = datetime.fromisoformat(str(end_raw))
            if end_dt > now_in_tz:
                values["start_at"] = now_in_tz.isoformat()

        context["time_constraint"] = values
        try:
            complete_time = TimeConstraint.model_validate(values)
        except ValidationError:
            complete_time = None
            time_issue_code = "AI_TIME_INCOMPLETE"
            time_issue_message = "Thời gian trích xuất chưa đầy đủ hoặc chưa hợp lệ."
            if end_raw is None:
                time_question = UF1_FALLBACK_QUESTIONS["time_constraint"]
            elif values.get("start_at") is None:
                time_question = "Bạn bắt đầu được từ khi nào?"
            elif datetime.fromisoformat(values["start_at"]) >= datetime.fromisoformat(end_raw):
                time_issue_code = "AI_INVALID_TIME_ORDER"
                time_issue_message = "Mốc bắt đầu phải trước hạn chót."
                time_question = "Bạn muốn đổi giờ bắt đầu hay hạn chót?"
            else:
                time_question = "Bạn muốn sửa mốc thời gian nào?"
            time_ai_issues.append(
                ClarificationIssue(
                    code=time_issue_code,
                    field_path="time_constraint",
                    message=time_issue_message,
                    question=time_question,
                    blocking=True,
                )
            )
        if complete_time is not None:
            source = current_draft.summary.field_sources.get("time_constraint")
            tc_protected = (
                old_time is not None
                and source is not None
                and source.source in {"user_input", "user_confirmed"}
            )
            has_explicit_new_time_signal = bool(followup_temporal_anchors)
            if tc_under_review and has_explicit_new_time_signal:
                if complete_time != old_time:
                    merged_updates["time_constraint"] = complete_time
                new_field_sources["time_constraint"] = FieldSource(
                    source="user_confirmed",
                    source_ref=f"summary_revision:{next_summary_rev}",
                )
                context.pop("time_constraint_proposal", None)
                resolved_review_fields.add("time_constraint")
            elif complete_time != old_time:
                if tc_protected:
                    if not (
                        has_followup_message
                        and "time_constraint" not in active_pending_fields
                        and not _user_explicitly_edits_field(payload.message, "time_constraint")
                    ):
                        context["time_constraint_proposal"] = complete_time.model_dump(mode="json")
                        time_ai_issues.append(
                            ClarificationIssue(
                                code="AI_TIME_REVIEW_REQUIRED",
                                field_path="time_constraint",
                                message="AI đề xuất thời gian khác bản bạn đã nhập; bản cũ được giữ nguyên.",
                                question="Bạn muốn giữ thời gian cũ hay sửa theo đề xuất mới?",
                                blocking=True,
                            )
                        )
                else:
                    merged_updates["time_constraint"] = complete_time
                    new_field_sources["time_constraint"] = FieldSource(
                        source="ai_suggested", source_ref=f"summary_revision:{next_summary_rev}"
                    )
                    context.pop("time_constraint_proposal", None)

    effective_time = complete_time or current_draft.summary.time_constraint
    if not extracted.structured_free_windows and default_free_windows:
        default_windows_objs = [
            ExtractedFreeWindowSchema.model_validate(item) for item in default_free_windows
        ]
        extracted = extracted.model_copy(
            update={
                "structured_free_windows": default_windows_objs,
                "free_time_slots": [w.raw_phrase for w in default_windows_objs],
            }
        )
    completed_fallback_slot = False
    relative_slot = None
    if "availability" not in frozen_fields:
        relative_slot = relative_availability(
            normalized_latest,
            now=received_at.astimezone(avail_tz),
            answering_availability=has_followup_message and any(
                issue.blocking and issue.field_path == "availability"
                for issue in current_draft.summary.clarification_issues
            ),
        )
        if relative_slot:
            # Chỉ ghi nhận khung vừa nói. Lớp merge giữ các khung đã lưu và các khoảng bận.
            grounded_windows = [
                w for w in extracted.structured_free_windows
                if w.is_excluded or w.op not in ("add", "replace_day")
            ] + [relative_slot]
        else:
            grounded_windows = ground_availability_starts(
                normalized_latest, extracted.structured_free_windows,
                now=received_at.astimezone(avail_tz), timezone=timezone_name,
            )
        if used_fallback and incomplete_avail_pending and has_followup_message:
            # Dùng trọn danh sách trước đó, thay đúng khung đang hỏi để tránh
            # ghép lại câu hỏi cũ khi chỉ còn thiếu ngày.
            updated = complete_fallback_window(
                normalized_latest, previous.structured_free_windows,
                now=datetime_cls().now(avail_tz), timezone=timezone_name,
            )
            if updated != previous.structured_free_windows:
                completed_fallback_slot = True
                extracted = extracted.model_copy(update={
                    "structured_free_windows": updated, "availability_update_mode": "replace",
                })
        if not completed_fallback_slot and grounded_windows != extracted.structured_free_windows:
            extracted = extracted.model_copy(update={"structured_free_windows": grounded_windows})

    dur_text = edit_text or latest_message
    dur = None if relative_slot else _extract_explicit_duration_minutes(
        normalize_vietnamese_transcript(dur_text)
    )
    if dur is not None and extracted.availability_update_mode != "replace":
        raw_prev_windows = current_draft.ai_context.get("availability_windows") or []
        open_ended_old = next(
            (
                (w.model_dump(mode="json") if isinstance(w, ExtractedFreeWindowSchema) else w)
                for w in raw_prev_windows
                if isinstance(w, (dict, ExtractedFreeWindowSchema))
                and (
                    (
                        w.get("is_ambiguous")
                        and w.get("start_local")
                        and not w.get("end_local")
                        and not w.get("is_excluded")
                    )
                    if isinstance(w, dict)
                    else (
                        w.is_ambiguous
                        and w.start_local is not None
                        and w.end_local is None
                        and not w.is_excluded
                    )
                )
            ),
            None,
        )
        has_exclude_or_reset = any(
            w.is_excluded or w.op in ("exclude", "reset_override")
            for w in extracted.structured_free_windows
        )
        has_completion_window = any(
            w.end_local is not None
            or w.duration_minutes is not None
            or (
                w.start_local is None
                and not w.is_excluded
                and w.op in ("add", "replace_day")
                and _extract_explicit_duration_minutes(w.raw_phrase) is not None
            )
            for w in extracted.structured_free_windows
        )
        if open_ended_old is not None and not has_exclude_or_reset and not has_completion_window:
            safe_raw_phrase = (
                dur_text[:200].strip()
                or str(open_ended_old.get("raw_phrase") or "bổ sung thời lượng")[:200].strip()
            )
            synth = ExtractedFreeWindowSchema(
                kind=open_ended_old.get("kind", "daily"),
                date=open_ended_old.get("date"),
                weekday=open_ended_old.get("weekday"),
                weekdays=open_ended_old.get("weekdays"),
                date_from=open_ended_old.get("date_from"),
                date_to=open_ended_old.get("date_to"),
                raw_phrase=safe_raw_phrase,
                duration_minutes=dur,
                op="add",
            )
            extracted = extracted.model_copy(
                update={
                    "structured_free_windows": [*extracted.structured_free_windows, synth],
                }
            )
    proposed_availability, availability_state = None, None
    cleaned_prev_zone2_windows = False
    if "availability" not in frozen_fields:
        avail_extracted = extracted
        if (
            has_followup_message
            and not extracted.structured_free_windows
            and extracted.availability_update_mode == "replace"
            and not _user_explicitly_edits_field(edit_text, "availability")
            and not _UF1_FIELD_MENTION_PATTERNS["availability"].search(edit_text)
        ):
            avail_extracted = extracted.model_copy(update={"availability_update_mode": "merge"})

        has_concrete_free_avail = any(
            not w.is_excluded
            and w.op in ("add", "replace_day")
            and not w.is_ambiguous
            and w.start_local is not None
            and w.end_local is not None
            for w in avail_extracted.structured_free_windows
        ) or bool(
            current_draft.summary.availability is not None
            and (
                current_draft.summary.availability.weekly_rules
                or any(ov.intervals for ov in current_draft.summary.availability.date_overrides)
            )
        )
        if has_concrete_free_avail and avail_extracted.structured_free_windows:
            filtered_incoming_wins = [
                w
                for w in avail_extracted.structured_free_windows
                if not _is_spurious_zone2_homophone_window(w)
            ]
            if len(filtered_incoming_wins) != len(avail_extracted.structured_free_windows):
                avail_extracted = avail_extracted.model_copy(
                    update={"structured_free_windows": filtered_incoming_wins}
                )

        draft_for_avail = current_draft
        raw_prev_avail_wins = current_draft.ai_context.get("availability_windows")
        if (
            isinstance(raw_prev_avail_wins, list)
            and raw_prev_avail_wins
            and (
                complete_time is not None
                or _is_zone2_meeting_clarification_response(latest_text)
                or has_concrete_free_avail
            )
        ):
            cleaned_prev_wins = [
                w for w in raw_prev_avail_wins if not _is_spurious_zone2_homophone_window(w)
            ]
            if len(cleaned_prev_wins) != len(raw_prev_avail_wins):
                cleaned_prev_zone2_windows = True
                cleaned_ctx = dict(current_draft.ai_context)
                if cleaned_prev_wins:
                    cleaned_ctx["availability_windows"] = cleaned_prev_wins
                else:
                    cleaned_ctx.pop("availability_windows", None)
                draft_for_avail = current_draft.model_copy(update={"ai_context": cleaned_ctx})
                if cleaned_prev_wins:
                    context["availability_windows"] = cleaned_prev_wins
                else:
                    context.pop("availability_windows", None)

        proposed_availability, availability_state = _availability_proposal(
            avail_extracted,
            draft_for_avail,
            availability,
            timezone_name,
            effective_time=effective_time,
        )
    avail_review_resolved_by_accept = False
    accepts_avail_proposal_phrase = bool(
        has_followup_message
        and not used_fallback
        and "availability" in review_pending_fields
        and "availability" not in kept_review_fields
        and _user_accepts_review_proposal(edit_text, target_field="availability")
    )
    has_explicit_new_avail_signal = bool(
        has_followup_message
        and (
            any(
                anchor.has_explicit_clock_time
                and not _is_deadline_or_busy_only_anchor(
                    anchor, normalized_followup or ""
                )
                for anchor in followup_temporal_anchors
            )
            or dur is not None
            or relative_slot is not None
            or _user_requests_default_availability(edit_text)
        )
    )
    has_any_followup_avail_cue = bool(
        has_explicit_new_avail_signal
        or any(
            not _is_deadline_or_busy_only_anchor(anchor, normalized_followup or "")
            for anchor in followup_temporal_anchors
        )
        or _user_explicitly_edits_field(edit_text, "availability")
        or _UF1_FIELD_MENTION_PATTERNS["availability"].search(edit_text)
    )
    followup_targets_availability = has_any_followup_avail_cue and (
        (
            not requested_edits
            and "time_constraint" not in (active_pending_fields | resolved_review_fields)
        )
        or "availability" in requested_edits
        or _UF1_FIELD_MENTION_PATTERNS["availability"].search(edit_text) is not None
        or re.search(r"\b(?:thêm|đổi|sửa|chỉnh|mở)\s+(?:thêm\s+)?khung\b", edit_text, re.IGNORECASE)
        is not None
    )
    keep_pending_avail_clarification = (
        has_followup_message
        and incomplete_avail_pending
        and old_avail_is_valid
        and not completed_fallback_slot
        and not kept_incomplete_avail
        and not followup_targets_availability
        and not cleaned_prev_zone2_windows
        and not _is_zone2_meeting_clarification_response(latest_text)
    )
    preserve_pending_avail_review = bool(
        has_followup_message
        and not used_fallback
        and "availability" in review_pending_fields
        and "availability" not in kept_review_fields
        and not accepts_avail_proposal_phrase
        and not has_any_followup_avail_cue
        and isinstance(current_draft.ai_context.get("availability_proposal"), dict)
    )
    if (
        accepts_avail_proposal_phrase
        and not has_explicit_new_avail_signal
        and isinstance(current_draft.ai_context.get("availability_proposal"), dict)
    ):
        # User chốt phương án đề xuất đang hiển thị trên UI -> nạp thẳng proposal và bỏ qua unresolved của LLM Turn 2.
        try:
            stored_prop = DraftAvailability.model_validate(
                current_draft.ai_context["availability_proposal"]
            )
        except ValidationError:
            stored_prop = None
        if stored_prop is not None:
            if stored_prop != current_draft.summary.availability:
                merged_updates["availability"] = stored_prop
                merged_updates["availability_ref"] = None
            new_field_sources["availability"] = FieldSource(
                source="user_confirmed",
                source_ref=f"summary_revision:{next_summary_rev}",
            )
            context.pop("availability_proposal", None)
            context.pop("availability_windows", None)
            avail_review_resolved_by_accept = True
        unresolved = []
    elif preserve_pending_avail_review or keep_pending_avail_clarification:
        # Lượt ngoài lề giữ vấn đề giờ rảnh đang chờ, kể cả khi LLM lặp lại khung giờ cũ.
        availability_state = None
        unresolved = []
    elif availability_state is not None and proposed_availability is not None:
        proposal_windows, unresolved = availability_state
        old_availability = current_draft.summary.availability
        source = current_draft.summary.field_sources.get("availability")
        protected = source is not None and source.source in {"user_input", "user_confirmed"}
        if unresolved:
            # Kiểm tra unresolved trước protected để không bị bỏ qua hoặc nuốt mất khung giờ mơ hồ.
            context["availability_windows"] = [
                item.model_dump(mode="json") for item in proposal_windows
            ]
            context.pop("availability_proposal", None)
            for question in _availability_clarification_questions(unresolved):
                ai_issues.append(
                    ClarificationIssue(
                        code="AI_AVAILABILITY_INCOMPLETE",
                        field_path="availability",
                        message="Khung giờ rảnh chưa rõ ngày hoặc giờ.",
                        question=question,
                        blocking=True,
                    )
                )
        else:
            followup_has_avail_evidence = bool(
                has_explicit_new_avail_signal
                or (
                    has_followup_message
                    and _user_explicitly_edits_field(edit_text, "availability")
                )
            )
            has_positive_proposal = bool(
                proposed_availability.weekly_rules
                or any(ov.intervals for ov in proposed_availability.date_overrides)
            )
            resolving_active_avail_prompt = bool(
                has_followup_message
                and not used_fallback
                and ("availability" in review_pending_fields or incomplete_avail_pending)
                and "availability" not in kept_review_fields
                and has_positive_proposal
                and followup_has_avail_evidence
            )
            if (
                proposed_availability != old_availability
                and protected
                and not resolving_active_avail_prompt
            ):
                if not (
                    has_followup_message
                    and "availability" not in active_pending_fields
                    and not _user_explicitly_edits_field(payload.message, "availability")
                ):
                    context["availability_proposal"] = proposed_availability.model_dump(mode="json")
                    proposed_label = _format_availability_for_review(
                        proposed_availability,
                        reference_tz=timezone_name,
                    )
                    avail_review_note = extracted.field_review_notes.get("availability", "").strip()
                    avail_review_question = (
                        f"Bạn muốn giữ giờ rảnh hiện tại hay sửa thành {proposed_label}?"
                    )
                    if avail_review_note:
                        avail_review_question = f"{avail_review_question} {avail_review_note}"
                    ai_issues.append(
                        ClarificationIssue(
                            code="AI_AVAILABILITY_REVIEW_REQUIRED",
                            field_path="availability",
                            message="AI đề xuất giờ rảnh khác giá trị bạn đã nhập; giờ cũ được giữ nguyên.",
                            question=avail_review_question,
                            blocking=True,
                        )
                    )
            else:
                keep_avail_proposal_pending = bool(
                    proposed_availability == old_availability
                    and "availability" in review_pending_fields
                    and not resolving_active_avail_prompt
                )
                if not keep_avail_proposal_pending:
                    context.pop("availability_windows", None)
                    context.pop("availability_proposal", None)
                if proposed_availability != old_availability:
                    merged_updates["availability"] = proposed_availability
                    merged_updates["availability_ref"] = None
                    new_field_sources["availability"] = FieldSource(
                        source="user_confirmed" if resolving_active_avail_prompt else "ai_suggested",
                        source_ref=f"summary_revision:{next_summary_rev}",
                    )
                elif resolving_active_avail_prompt:
                    new_field_sources["availability"] = FieldSource(
                        source="user_confirmed",
                        source_ref=f"summary_revision:{next_summary_rev}",
                    )
                    avail_review_resolved_by_accept = True
    else:
        unresolved = []

    ai_issues.extend(time_ai_issues)
    for field in requested_edits if used_fallback else ():
        if field in pending_fields:
            continue
        label = _UF1_REVIEW_FIELD_LABELS[field]
        ai_issues.append(
            ClarificationIssue(
                code="AI_FALLBACK_REVIEW_REQUIRED",
                field_path=field,
                message=f"Yêu cầu đổi {label} chưa được áp dụng. Bản nháp vẫn giữ giá trị hiện tại.",
                question=f"Bạn muốn giữ {label} hiện tại hay cập nhật lại?",
                blocking=True,
            )
        )
    if scope_needs_choice:
        ai_issues.append(
            ClarificationIssue(
                code="AI_SCOPE_CHOICE_REQUIRED",
                field_path="scope",
                message="Phạm vi còn nhiều phương án chưa chốt.",
                question="Bạn muốn chốt phương án đầu ra nào cho việc này?",
                blocking=True,
            )
        )

    eff_title = merged_updates.get("title", current_draft.summary.title)
    eff_desc = merged_updates.get("description", current_draft.summary.description)
    eff_goal = merged_updates.get("goal", current_draft.summary.goal)
    eff_scope = merged_updates.get("scope", current_draft.summary.scope)
    eff_tc = merged_updates.get("time_constraint", current_draft.summary.time_constraint)
    eff_avail = merged_updates.get("availability", current_draft.summary.availability)
    eff_avail_ref = (
        None
        if "availability_ref" in merged_updates and merged_updates["availability_ref"] is None
        else (merged_updates.get("availability_ref") or current_draft.summary.availability_ref)
    )
    has_title = isinstance(eff_title, str) and bool(eff_title.strip())
    has_content = (isinstance(eff_desc, str) and bool(eff_desc.strip())) or (
        isinstance(eff_goal, str) and bool(eff_goal.strip())
    )
    has_scope = isinstance(eff_scope, str) and bool(eff_scope.strip())
    has_tc = eff_tc is not None
    has_avail = eff_avail_ref is not None or (
        isinstance(eff_avail, DraftAvailability)
        and bool(
            eff_avail.weekly_rules or any(ov.intervals for ov in eff_avail.date_overrides)
        )
    )

    zone2_source_text = latest_text if latest_text.strip() else normalized_input
    speculative_homophone_tc = (
        has_tc
        and "time_constraint" not in locked_fields
        and current_draft.summary.time_constraint is None
        and getattr(eff_tc, "kind", None) != "window"
        and not _has_explicit_deadline_marker(zone2_source_text)
    )
    if (
        (not has_tc or speculative_homophone_tc)
        and not extracted.has_conflict
        and not any(
            i.field_path == "time_constraint" or i.field_path.startswith("time_constraint.")
            for i in ai_issues
        )
    ):
        try:
            zone2_tz = ZoneInfo(timezone_name)
        except ZoneInfoNotFoundError:
            zone2_tz = UTC
        zone2_issue = _detect_zone2_deadline_confirmation_issue(
            zone2_source_text,
            timezone_name=timezone_name,
            reference_now=datetime_cls().now(zone2_tz),
        )
        if zone2_issue is not None:
            ai_issues.append(zone2_issue)
            if speculative_homophone_tc:
                merged_updates.pop("time_constraint", None)
                context.pop("time_constraint", None)
                new_field_sources.pop("time_constraint", None)
                complete_time = None
                eff_tc = None
                has_tc = False

    availability_kept_by_user = bool(
        "availability" in kept_review_fields or kept_incomplete_avail
    )
    needs_availability_followup = (
        has_avail
        and has_followup_message
        and followup_targets_availability
        and not availability_kept_by_user
        and not preserve_pending_avail_review
        and not avail_review_resolved_by_accept
        and (bool(unresolved) or "availability" not in merged_updates)
        and not any(i.code == "AI_AVAILABILITY_REVIEW_REQUIRED" for i in ai_issues)
    )
    availability_resolved_cleanly = (
        availability_state is not None
        and not unresolved
        and proposed_availability is not None
        and bool(
            proposed_availability.weekly_rules
            or any(ov.intervals for ov in proposed_availability.date_overrides)
        )
    ) or (
        cleaned_prev_zone2_windows and not unresolved and has_avail
    ) or (
        avail_review_resolved_by_accept and has_avail
    )
    avail_bypass_issues = (
        availability_resolved_cleanly
        or (availability_kept_by_user and has_avail)
        or preserve_pending_avail_review
    )
    time_kept_by_user = bool(
        ("time_constraint" in kept_review_fields or "time_constraint" in kept_pending_fields)
        and has_tc
    )
    kept_semantic_fields = {
        f
        for f in ("title", "scope", "description", "goal")
        if f in kept_review_fields or f in kept_pending_fields
    }
    prev_avail_issue_questions = {
        i.question.strip()
        for i in current_draft.summary.clarification_issues
        if i.code in {"AI_AVAILABILITY_INCOMPLETE", "AI_AVAILABILITY_REVIEW_REQUIRED"}
        and i.question
    }
    prev_avail_raw_phrases = {
        str(w.get("raw_phrase") or "").strip().lower()
        for w in (current_draft.ai_context.get("availability_windows") or [])
        if isinstance(w, dict) and w.get("raw_phrase")
    }
    prev_time_issue_questions = {
        i.question.strip()
        for i in current_draft.summary.clarification_issues
        if i.field_path == "time_constraint" and i.question
    }
    prev_kept_field_questions = {
        i.question.strip()
        for i in current_draft.summary.clarification_issues
        if i.field_path in kept_semantic_fields and i.question
    }

    abandoned_terms = _uf1_abandoned_question_terms(
        normalized_followup or normalized_input, extracted.abandoned_phrases
    )
    known_points = {
        point for point, present in {
            "availability": has_avail,
            "description": has_content,
            "title": has_title,
            "scope": has_scope,
            "deadline": has_tc,
            "start": has_tc,
        }.items() if present
    }
    unresolved_labels = [
        _uf1_question_key(normalize_vietnamese_transcript(str(window["raw_phrase"])))
        .removeprefix("rảnh ")
        for window in unresolved
    ]
    generated_slot_issue_index = None
    generated_slot_issue = None
    matched_slot_question_key = None
    slot_echoes_saved_availability = False
    if needs_availability_followup and len(unresolved) == 1 and unresolved_labels[0]:
        slot = unresolved[0]
        if not slot.get("start_local") or not slot.get("end_local"):
            generated_slot_issue_index = next(
                (index for index, i in enumerate(ai_issues)
                 if i.code == "AI_AVAILABILITY_INCOMPLETE"),
                None,
            )
            if generated_slot_issue_index is not None:
                generated_slot_issue = ai_issues[generated_slot_issue_index]
            # Bỏ câu hỏi sinh từ khung cũ nếu LLM đã nhắc lại đúng ngày và hai mốc giờ.
            if isinstance(eff_avail, DraftAvailability) and slot.get("op") == "add":
                raw_times = re.findall(r"\b\d{1,2}:\d{2}\b", slot["raw_phrase"])
                slot_echoes_saved_availability = any(
                    all(slot.get(key) == window.get(key) for key in ("kind", "weekday", "date"))
                    and raw_times == [window["start_local"], window["end_local"]]
                    for window in _free_windows(eff_avail)
                )
                if slot_echoes_saved_availability:
                    # Khung đã lưu không phải dữ liệu còn thiếu ở lượt trả lời sau.
                    context["availability_windows"] = [
                        w for w in context.get("availability_windows", [])
                        if not (w["raw_phrase"] == slot["raw_phrase"] and w["is_ambiguous"])
                    ]

    for item in extracted.clarification_issues:
        if _uf1_question_mentions_abandoned(item.question, abandoned_terms):
            continue
        normalized_code = f"AI_{item.code.strip().upper().removeprefix('AI_')}"
        if (
            used_fallback and (availability_resolved_cleanly or completed_fallback_slot)
            and normalized_code == "AI_AVAILABILITY_INCOMPLETE"
            and item.question.strip() in prev_avail_issue_questions
        ):
            continue
        if normalized_code in {"AI_FALLBACK_REVIEW_REQUIRED", "AI_SCOPE_CHOICE_REQUIRED"}:
            continue
        canonical_fp = _canonical_uf1_issue_field_path(item, code=normalized_code)
        point = _uf1_issue_point(item)
        if relative_slot and point not in _UF1_CONFLICT_POINTS and (
            canonical_fp == "availability" or point == "availability"
        ) and len(unresolved) <= 1 and normalized_code != "AI_AVAILABILITY_REVIEW_REQUIRED":
            continue
        if point == "availability" and needs_availability_followup:
            current_issue = item.model_copy(update={
                "code": "AI_AVAILABILITY_INCOMPLETE",
                "field_path": "availability",
                "blocking": True,
            })
            if generated_slot_issue is not None and generated_slot_issue_index is not None:
                question_key = _uf1_question_key(normalize_vietnamese_transcript(item.question))
                if _uf1_asks_about_availability_slot(item.question):
                    if f" {unresolved_labels[0]} " in f" {question_key} ":
                        if matched_slot_question_key is None:
                            ai_issues[generated_slot_issue_index] = current_issue
                            matched_slot_question_key = question_key
                        elif matched_slot_question_key != question_key:
                            # Câu chung của window giữ đủ cả mốc bắt đầu lẫn kết thúc.
                            ai_issues[generated_slot_issue_index] = generated_slot_issue
                        continue
                    if slot_echoes_saved_availability and matched_slot_question_key is None:
                        ai_issues[generated_slot_issue_index] = current_issue
                        generated_slot_issue_index = None
                        continue
            ai_issues.append(current_issue)
            continue
        forced_blocking = item.blocking or (
            normalized_code in _UF1_FORCE_BLOCKING_AI_CODES or point in _UF1_MISSING_POINTS
        )
        if point in known_points:
            continue
        if canonical_fp == "availability" and point not in _UF1_CONFLICT_POINTS and (
            availability_kept_by_user or preserve_pending_avail_review
            or (
                unresolved_labels
                and (
                    normalized_code.startswith("AI_AMBIGUOUS_")
                    or normalized_code == "AI_AVAILABILITY_INCOMPLETE"
                )
                and any(label and label in _uf1_question_key(
                    normalize_vietnamese_transcript(f"{item.message} {item.question}")
                ) for label in unresolved_labels)
            )
        ):
            continue
        if time_kept_by_user and (
            canonical_fp == "time_constraint"
            or normalized_code
            in {
                "AI_TIME_REVIEW_REQUIRED",
                "AI_TIME_INCOMPLETE",
                "AI_MISSING_TIME_CONSTRAINT",
                "AI_MISSING_DEADLINE",
                "AI_DEADLINE_CONFIRMATION_NEEDED",
            }
        ):
            continue
        if canonical_fp.split(".")[0] in kept_semantic_fields:
            continue
        if (
            has_tc
            and not extracted.has_conflict
            and not time_ai_issues
            and normalized_code in {"AI_TIME_INCOMPLETE", "AI_DEADLINE_CONFIRMATION_NEEDED"}
        ):
            continue
        ai_issues.append(
            item.model_copy(
                update={
                    "code": normalized_code,
                    "field_path": canonical_fp,
                    "blocking": forced_blocking,
                }
            )
        )

    ambiguous_windows = [
        w for w in extracted.structured_free_windows if _window_needs_clarification(w)
    ]
    ambiguous_phrases = [w.raw_phrase for w in ambiguous_windows]
    generated_availability_questions = {
        w.clarification_hint or f"'{w.raw_phrase}': bạn rảnh từ mấy giờ đến mấy giờ?"
        for w in ambiguous_windows
    }
    default_guardrail_questions = set(UF1_FALLBACK_QUESTIONS.values()) | {
        "Phạm vi hoặc kết quả đầu ra mong muốn của việc này là gì (ví dụ: số trang, số bài, mức độ hoàn thiện)?",
        "Bạn thường rảnh vào những khung giờ nào để mình xếp phiên tập trung phù hợp?",
        "Khi nào bạn cần hoàn thành xong công việc này (hạn chót)?",
    }
    has_incomplete_avail_issue = any(
        i.code in {"AI_AVAILABILITY_INCOMPLETE", "AI_AVAILABILITY_REVIEW_REQUIRED"}
        for i in ai_issues
    )
    if extracted.generation_tier == "tier_3_rule_based":
        ai_issues.append(_fallback_notice())
    for index, question in enumerate(dict.fromkeys(extracted.clarification_questions)):
        if extracted.generation_tier == "tier_3_rule_based" and (
            question in UF1_FALLBACK_QUESTIONS.values() or question == UF1_FALLBACK_NOTICE
        ):
            # Validator UF1 hỏi đúng trường còn thiếu sau khi đã hợp nhất bản tóm tắt.
            continue
        point = _uf1_question_point(question)
        if relative_slot and len(unresolved) <= 1 and (
            point == "availability" or _uf1_asks_about_availability_slot(question)
        ):
            continue
        availability_followup_question = point == "availability" and needs_availability_followup
        if question in default_guardrail_questions and not availability_followup_question:
            continue
        if _uf1_question_mentions_abandoned(question, abandoned_terms):
            continue
        question_key = _uf1_question_key(question)
        if not question_key or any(
            _uf1_question_key(issue.question) == question_key for issue in ai_issues
        ):
            continue
        mentions_slot = False
        if needs_availability_followup and (point == "availability" or (
            point is None and "rảnh" in question_key.split()
        )):
            mentions_slot = bool(extract_temporal_anchors(
                question, reference_now=datetime_cls().now(UTC), timezone=timezone_name,
            ))
        if (
            question in generated_availability_questions or availability_followup_question
            or mentions_slot
        ):
            if avail_bypass_issues and not (availability_followup_question or mentions_slot):
                continue
            if mentions_slot and any(
                label and f" {label} " in f" {_uf1_question_key(normalize_vietnamese_transcript(question))} "
                for label in unresolved_labels
            ):
                continue
            if (
                (availability_followup_question or mentions_slot)
                and slot_echoes_saved_availability
                and generated_slot_issue_index is not None
                and ai_issues[generated_slot_issue_index] is generated_slot_issue
            ):
                ai_issues.pop(generated_slot_issue_index)
                generated_slot_issue_index = None
            if not mentions_slot and any(
                i.blocking and i.field_path == "availability" for i in ai_issues
            ):
                continue
            ai_issues.append(
                ClarificationIssue(
                    code="AI_AVAILABILITY_INCOMPLETE",
                    field_path="availability",
                    message=question,
                    question=question,
                    blocking=True,
                )
            )
            continue
        q_stripped = question.strip()
        q_low = q_stripped.lower()
        if point in _UF1_CONFLICT_POINTS:
            ai_issues.append(
                ClarificationIssue(
                    code="AI_CLARIFICATION",
                    field_path=f"clarification_questions[{index}]",
                    message=question,
                    question=question,
                    blocking=True,
                )
            )
            continue
        if point in known_points:
            continue
        if availability_kept_by_user and has_avail and (
            q_stripped in prev_avail_issue_questions
            or any(
                kw in q_low
                for kw in (
                    "giờ bắt đầu–kết thúc",
                    "giờ bắt đầu-kết thúc",
                    "làm rõ ngày và giờ",
                    "giờ rảnh",
                    "khung giờ",
                    "lịch rảnh",
                    "lịch mặc định",
                    "rảnh vào",
                )
            )
            or (
                ("làm rõ" in q_low or "giờ bắt đầu" in q_low or "từ mấy giờ" in q_low)
                and any(phrase in q_low for phrase in prev_avail_raw_phrases if phrase)
            )
        ):
            continue
        if time_kept_by_user and (
            q_stripped in prev_time_issue_questions
            or any(
                kw in q_low
                for kw in ("thời gian cũ", "thời gian hiện tại", "hạn chót", "deadline")
            )
        ):
            continue
        if kept_semantic_fields and (
            q_stripped in prev_kept_field_questions
            or any(
                pattern.search(q_low)
                for f in kept_semantic_fields
                if (pattern := _UF1_FIELD_MENTION_PATTERNS.get(f)) is not None
            )
        ):
            continue
        if (availability_resolved_cleanly or preserve_pending_avail_review) and any(
            kw in q_low
            for kw in ("khung giờ", "giờ rảnh", "lịch rảnh", "lịch mặc định", "rảnh vào")
        ):
            continue
        if has_incomplete_avail_issue and (
            any(phrase.lower() in q_low for phrase in ambiguous_phrases if phrase)
            or any(
                kw in q_low
                for kw in ("khung giờ", "giờ rảnh", "rảnh từ", "mấy giờ", "cuộc họp", "sự kiện")
            )
        ):
            continue
        if (not has_scope or any(i.blocking and i.field_path == "scope" for i in ai_issues)) and any(
            kw in q_low
            for kw in (
                "phạm vi",
                "đầu ra",
                "kết quả mong muốn",
                "bao nhiêu trang",
                "bao nhiêu chương",
                "số trang",
                "số chương",
                "số bài",
            )
        ):
            continue
        _redundant_scope_qty_kws = (
            "số lượng cụ thể",
            "bao nhiêu trang",
            "bao nhiêu câu",
            "bao nhiêu bài",
            "bao nhiêu chương",
            "bao nhiêu slide",
            "bao nhiêu phần",
            "mấy trang",
            "mấy bài",
            "mấy slide",
            "mấy phần",
            "số trang",
            "số chương",
            "số bài",
            "số câu",
            "chưa rõ phạm vi",
            "phạm vi công việc là gì",
            "phạm vi hoặc kết quả đầu ra mong muốn",
        )
        if (
            has_scope
            and not extracted.has_conflict
            and not any(i.field_path == "scope" for i in ai_issues)
            and any(kw in q_low for kw in _redundant_scope_qty_kws)
            and (
                (isinstance(eff_scope, str) and bool(re.search(r"\d+", eff_scope)))
                or not any(
                    keep_kw in q_low
                    for keep_kw in ("định dạng", "format", "chuẩn", "mẫu nào", "công cụ nào")
                )
            )
        ):
            continue
        if (
            not has_tc
            or any(
                i.blocking
                and (
                    i.field_path == "time_constraint"
                    or i.field_path.startswith("time_constraint.")
                )
                for i in ai_issues
            )
        ) and any(
            kw in q_low
            for kw in ("hạn chót", "deadline", "khi nào cần hoàn thành", "hoàn tất trước")
        ):
            continue
        ai_issues.append(
            ClarificationIssue(
                code="AI_CLARIFICATION",
                field_path=f"clarification_questions[{index}]",
                message=question,
                question=question,
                blocking=True,
            )
        )
    summary_semantically_ready = (
        has_title
        and has_content
        and has_scope
        and has_tc
        and has_avail
        and not unresolved
    )
    effectively_complete = bool(extracted.is_complete and summary_semantically_ready)

    active_keys = {
        f"{i.code}|{i.field_path}|{i.question}": i
        for i in current_draft.summary.clarification_issues
        if i.code.startswith("AI_") and i.code != "AI_FALLBACK_NOTICE"
    }
    for key, issue in active_keys.items():
        if completed_fallback_slot and issue.code == "AI_AVAILABILITY_INCOMPLETE":
            # Các câu còn thiếu đã được dựng lại từ toàn bộ danh sách khung vừa cập nhật.
            continue
        if _uf1_question_mentions_abandoned(issue.question, abandoned_terms):
            continue
        if _uf1_issue_point(issue) in known_points:
            continue
        canonical_issue_fp = _canonical_uf1_issue_field_path(issue, code=issue.code)
        canonical_issue = (
            issue.model_copy(update={"field_path": canonical_issue_fp})
            if canonical_issue_fp != issue.field_path
            else issue
        )
        if issue.code == "AI_AVAILABILITY_INCOMPLETE" and keep_pending_avail_clarification:
            if canonical_issue not in ai_issues:
                ai_issues.append(canonical_issue)
            continue
        if issue.code == "AI_SCOPE_CHOICE_REQUIRED":
            same_scope_confirmed = (
                extracted.scope is not None
                and current_draft.summary.scope is not None
                and extracted.scope.strip() == current_draft.summary.scope.strip()
            )
            if (
                not scope_needs_choice
                and not used_fallback
                and user_selected_scope
                and (
                    "scope" in merged_updates
                    or same_scope_confirmed
                    or any(
                        current.field_path == "scope" and current.code == "AI_FIELD_REVIEW_REQUIRED"
                        for current in ai_issues
                    )
                )
            ):
                continue
            if canonical_issue not in ai_issues:
                ai_issues.append(canonical_issue)
            continue
        if issue.code in {
            "AI_AVAILABILITY_REVIEW_REQUIRED",
            "AI_TIME_REVIEW_REQUIRED",
            "AI_FIELD_REVIEW_REQUIRED",
        }:
            if (
                canonical_issue_fp in kept_review_fields
                or canonical_issue_fp in resolved_review_fields
                or issue.field_path in kept_review_fields
                or issue.field_path in resolved_review_fields
            ):
                continue
            if any(
                current.code == issue.code and current.field_path == canonical_issue_fp
                for current in ai_issues
            ):
                continue
            if issue.code == "AI_AVAILABILITY_REVIEW_REQUIRED" and not used_fallback:
                has_new_avail_review = any(
                    current.code == "AI_AVAILABILITY_REVIEW_REQUIRED"
                    for current in ai_issues
                )
                has_new_avail_incomplete = any(
                    current.code == "AI_AVAILABILITY_INCOMPLETE"
                    for current in ai_issues
                )
                if (
                    ("availability" in merged_updates or avail_review_resolved_by_accept)
                    and not has_new_avail_review
                    and not has_new_avail_incomplete
                ):
                    continue
                if has_new_avail_incomplete:
                    continue
            if canonical_issue not in ai_issues:
                ai_issues.append(canonical_issue)
            continue
        if (
            issue.code == "AI_AVAILABILITY_INCOMPLETE"
            and kept_incomplete_avail
            and not any(current.code == "AI_AVAILABILITY_INCOMPLETE" for current in ai_issues)
        ):
            continue
        if (
            avail_bypass_issues
            and not issue.code.endswith("_REVIEW_REQUIRED")
            and _is_availability_clarification_issue(canonical_issue)
            and _uf1_issue_point(issue) not in _UF1_CONFLICT_POINTS
        ):
            continue
        if issue.code == "AI_FALLBACK_REVIEW_REQUIRED":
            kept_by_user = (
                canonical_issue_fp in kept_pending_fields
                and canonical_issue_fp not in requested_edits
            )
            resolved_by_ai = not used_fallback and (
                canonical_issue_fp in merged_updates
                or any(
                    current.field_path == canonical_issue_fp
                    and current.code.endswith("_REVIEW_REQUIRED")
                    and current.code != "AI_FALLBACK_REVIEW_REQUIRED"
                    for current in ai_issues
                )
            )
            if kept_by_user or resolved_by_ai:
                continue
            if canonical_issue not in ai_issues:
                ai_issues.append(canonical_issue)
            continue
        if issue.code == "AI_TITLE_CONFIRMATION_REQUIRED":
            raw_title_code = issue.code.removeprefix("AI_")
            user_confirmed_title_in_turn = bool(
                edit_text
                and (
                    _user_explicitly_edits_field(edit_text, "title")
                    or _UF1_FIELD_MENTION_PATTERNS["title"].search(edit_text)
                    or _UF1_TITLE_CONFIRM_PHRASE_RE.search(edit_text)
                )
            )
            title_resolved_explicitly = not used_fallback and (
                "title" in merged_updates
                or user_confirmed_title_in_turn
                or key in extracted.resolved_issue_keys
                or issue.code in extracted.resolved_issue_keys
                or raw_title_code in extracted.resolved_issue_keys
                or "title" in extracted.resolved_issue_keys
                or issue.question in extracted.resolved_issue_keys
                or any(
                    current.field_path == "title" and current.code == "AI_FIELD_REVIEW_REQUIRED"
                    for current in ai_issues
                )
            )
            if title_resolved_explicitly:
                continue
            if canonical_issue not in ai_issues:
                ai_issues.append(canonical_issue)
            continue
        if issue.code == "AI_DEADLINE_CONFIRMATION_NEEDED" and (
            any(
                i.field_path == "time_constraint" or i.field_path.startswith("time_constraint.")
                for i in ai_issues
            )
            or _is_zone2_meeting_clarification_response(latest_text)
        ):
            continue
        if (
            issue.code == "AI_AVAILABILITY_INCOMPLETE"
            and cleaned_prev_zone2_windows
            and not unresolved
            and has_avail
        ):
            continue
        if (
            not issue.code.endswith("_REVIEW_REQUIRED")
            and (
                (
                    issue.code
                    in {
                        "AI_TIME_INCOMPLETE",
                        "AI_MISSING_TIME_CONSTRAINT",
                        "AI_TIME_CONSTRAINT_REQUIRED",
                        "AI_MISSING_DEADLINE",
                        "AI_DEADLINE_CONFIRMATION_NEEDED",
                    }
                    and (complete_time is not None or current_draft.summary.time_constraint is not None)
                )
                or (
                    canonical_issue_fp == "time_constraint"
                    and not used_fallback
                    and not extracted.has_conflict
                    and complete_time is not None
                    and complete_time != current_draft.summary.time_constraint
                )
            )
        ):
            continue
        if (
            not issue.code.endswith("_REVIEW_REQUIRED")
            and _is_availability_clarification_issue(canonical_issue)
            and availability_state is not None
            and not unresolved
            and has_avail
            and _uf1_issue_point(issue) not in _UF1_CONFLICT_POINTS
        ):
            continue
        if (
            not issue.code.endswith("_REVIEW_REQUIRED")
            and canonical_issue_fp in {"scope", "title", "description", "goal"}
            and bool(
                merged_updates.get(canonical_issue_fp)
                or getattr(current_draft.summary, canonical_issue_fp, None)
            )
            and (
                effectively_complete
                or (
                    extracted.generation_tier != "tier_3_rule_based"
                    and not any(i.field_path == canonical_issue_fp for i in ai_issues)
                )
            )
        ):
            continue
        field_still_missing = (
            (canonical_issue_fp == "title" and not has_title)
            or (canonical_issue_fp in {"description", "goal"} and not has_content)
            or (canonical_issue_fp == "scope" and not has_scope)
            or (
                (
                    canonical_issue_fp == "time_constraint"
                    or issue.code
                    in {
                        "AI_TIME_INCOMPLETE",
                        "AI_MISSING_TIME_CONSTRAINT",
                        "AI_DEADLINE_CONFIRMATION_NEEDED",
                    }
                )
                and not has_tc
            )
            or (
                _is_availability_clarification_issue(canonical_issue)
                and (not has_avail or bool(unresolved))
            )
        )
        # Field-review decisions stay with the user; generic semantic resolutions
        # accept exact/short resolved keys, completion, or removal on a non-fallback AI pass.
        raw_code = issue.code.removeprefix("AI_")
        canonical_key = f"{issue.code}|{canonical_issue_fp}|{issue.question}"
        resolved = (
            not issue.code.endswith("_REVIEW_REQUIRED")
            and not field_still_missing
            and (
                effectively_complete
                or (
                    bool(input_text)
                    and (
                        key in extracted.resolved_issue_keys
                        or canonical_key in extracted.resolved_issue_keys
                        or issue.code in extracted.resolved_issue_keys
                        or raw_code in extracted.resolved_issue_keys
                        or issue.field_path in extracted.resolved_issue_keys
                        or canonical_issue_fp in extracted.resolved_issue_keys
                        or issue.question in extracted.resolved_issue_keys
                        or (
                            extracted.generation_tier != "tier_3_rule_based"
                            and issue.question not in extracted.clarification_questions
                            and not any(
                                i.code == issue.code and i.field_path == canonical_issue_fp
                                for i in ai_issues
                            )
                        )
                    )
                )
            )
        )
        if not resolved and canonical_issue not in ai_issues:
            ai_issues.append(canonical_issue)
    merged_summary = TaskSummary.model_validate(
        {
            **current_draft.summary.model_dump(),
            **merged_updates,
            "field_sources": new_field_sources,
        }
    )
    deterministic_issues, _ = await _evaluate_summary_for_user(merged_summary, user_id, db)
    # Xung đột đã kiểm chứng phải đứng trước lời nhắc của LLM về cùng vấn đề.
    deterministic_conflicts = {
        point for issue in deterministic_issues
        if (point := _uf1_issue_point(issue)) in _UF1_CONFLICT_POINTS
    }
    structured_ai_issues = [i for i in ai_issues if i.code != "AI_CLARIFICATION"]
    specific_blocking = [i for i in structured_ai_issues if i.blocking]
    represented_fields = {i.field_path for i in specific_blocking}
    represented_points = {_uf1_issue_point(i) for i in specific_blocking}
    deterministic_missing_covered = {
        "MISSING_TITLE": "title",
        "MISSING_CONTENT": "description",
        "DESCRIPTION_REQUIRED": "description",
        "MISSING_SCOPE": "scope",
        "SCOPE_REQUIRED": "scope",
    }
    deadline_question_covers_missing = any(
        i.code in {"AI_TIME_INCOMPLETE", "AI_INVALID_TIME_ORDER", "AI_DEADLINE_CONFIRMATION_NEEDED"}
        for i in specific_blocking
    )
    availability_question_covers_missing = any(
        i.code in {"AI_AVAILABILITY_INCOMPLETE", "AI_AVAILABILITY_REVIEW_REQUIRED"}
        or _uf1_issue_point(i) == "availability"
        for i in specific_blocking
    )
    issues: list[ClarificationIssue] = []
    for issue in deterministic_issues:
        point = _uf1_issue_point(issue)
        if point in _UF1_MISSING_POINTS and (
            point in represented_points
            or deterministic_missing_covered.get(issue.code) in represented_fields
            or (point == "availability" and availability_question_covers_missing)
            or (
                issue.code in {"MISSING_TIME_CONSTRAINT", "TIME_CONSTRAINT_REQUIRED"}
                and deadline_question_covers_missing
            )
        ):
            continue
        issues.append(issue)

    # Ưu tiên issue có cấu trúc. Câu hỏi tự do chỉ bổ sung điểm chưa được biểu diễn.
    issue_index: dict[tuple[str, str], int] = {}
    for index, issue in enumerate(issues):
        issue_index[("question", _uf1_question_key(issue.question))] = index
        if (point := _uf1_issue_point(issue)) is not None:
            issue_index[("point", point)] = index
    other_ai_issues = [i for i in ai_issues if i.code == "AI_CLARIFICATION"]
    for issue in structured_ai_issues + other_ai_issues:
        point = _uf1_issue_point(issue)
        if point in known_points or point in deterministic_conflicts:
            continue
        if issue.code in _UF1_FORCE_BLOCKING_AI_CODES and not issue.blocking:
            issue = issue.model_copy(update={"blocking": True})
        key = ("question", _uf1_question_key(issue.question))
        point_key = ("point", point) if point else key
        existing_idx = issue_index.get(key, issue_index.get(point_key))
        if existing_idx is not None:
            if issue.blocking and not issues[existing_idx].blocking:
                issues[existing_idx] = issues[existing_idx].model_copy(update={"blocking": True})
            continue
        issue_index[key] = issue_index[point_key] = len(issues)
        issues.append(issue)

    if extracted.has_conflict and not any(
        _uf1_issue_point(i) in _UF1_CONFLICT_POINTS
        or "CONFLICT" in i.code
        or "mâu thuẫn" in i.message.casefold()
        for i in issues if i.blocking
    ):
        issues.append(
            ClarificationIssue(
                code="AI_CONFLICT",
                field_path="summary",
                message="Bản tóm tắt có thông tin chưa khớp.",
                question="Bạn muốn sửa thông tin nào?",
                blocking=True,
            )
        )
    can_plan = not any(issue.blocking for issue in issues)
    final_summary = merged_summary.model_copy(
        update={
            "clarification_issues": issues,
            "can_plan": can_plan,
        }
    )
    new_raw_input = payload.raw_input if payload.raw_input is not None else current_draft.raw_input
    if payload.message is not None:
        new_raw_input = "\n".join(value for value in (new_raw_input, payload.message) if value)

    context["uf1_analyzed"] = True
    updated_draft = current_draft.model_copy(
        update={
            "raw_input": new_raw_input,
            "ai_context": context,
            "source_thought_id": (payload.source_thought_id or current_draft.source_thought_id),
            "summary": final_summary,
            "summary_revision": next_summary_rev,
            "summary_confirmed_revision": None,
            "planning_input_revision": next_input_rev,
            "stage": "summary_review" if can_plan else "collecting",
        }
    )
    await _persist_draft_to_db(db, user_id, updated_draft, expected=snapshot_draft)
    return updated_draft


async def analyze_draft(
    *,
    user_id: str,
    draft_id: str,
    idempotency_key: str,
    payload: DraftAnalyzeRequest,
    db: AsyncSession | None = None,
) -> PlanningDraft:
    """Dòng 5 (POST /api/v1/drafts/{draft_id}/analyze): Gọi AI trích xuất & làm rõ 1 vòng có khóa single-flight (I01, A01/A02.1, T03, T18, T4.2)."""
    if not idempotency_key:
        return await _analyze_draft_impl(
            user_id=user_id,
            draft_id=draft_id,
            idempotency_key=idempotency_key,
            payload=payload,
            db=db,
        )
    lock_key = (user_id, draft_id, idempotency_key)
    flight = _INFLIGHT_ANALYZE_LOCKS.get(lock_key)
    if flight is None:
        flight = _AnalyzeFlightLock()
        _INFLIGHT_ANALYZE_LOCKS[lock_key] = flight
    flight.ref_count += 1
    try:
        async with flight.lock:
            if db is not None and db.in_transaction():
                await db.rollback()
            return await _analyze_draft_impl(
                user_id=user_id,
                draft_id=draft_id,
                idempotency_key=idempotency_key,
                payload=payload,
                db=db,
            )
    finally:
        flight.ref_count -= 1
        if flight.ref_count <= 0 and _INFLIGHT_ANALYZE_LOCKS.get(lock_key) is flight:
            _INFLIGHT_ANALYZE_LOCKS.pop(lock_key, None)

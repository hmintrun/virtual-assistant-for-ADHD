"""Sinh thông điệp đồng cảm Guilt-free UF6 và fallback Python không khóa."""

from __future__ import annotations

import inspect
import logging
from typing import Any

from app.schemas.reschedule import (
    ProposedChanges,
)
from app.schemas.schedule import RescheduleEmpatheticResult
from app.services.ai_service import AIService
from app.services.reschedule._facade import get_ai_service, get_generate_uf6_fn
from app.services.reschedule.constants import FeasibilityData, GenerationTier

logger = logging.getLogger(__name__)

_UF6_REASON_MAP: dict[str, str] = {
    "checkin_busy": "busy",
    "busy": "busy",
    "checkin_incomplete": "incomplete",
    "incomplete": "incomplete",
    "partial": "incomplete",
    "checkin_skipped": "skipped",
    "skipped": "skipped",
    "settings_change": "setting_changed",
    "setting_changed": "setting_changed",
    "early_completion_pull_forward": "step_completed_early",
    "step_completed_early": "step_completed_early",
    "missed_start": "missed_session",
    "missed_session": "missed_session",
    "no_response": "missed_session",
    "no_respond": "missed_session",
    "user_reschedule": "manual",
    "user_requested": "manual",
    "manual": "manual",
    "expand_next_horizon": "expand_horizon",
    "expand_horizon": "expand_horizon",
    "deadline_risk": "deadline_risk",
}


def _has_schedule_diff(changes: ProposedChanges) -> bool:
    """Kiểm tra phương án đề xuất có thay đổi lịch, bước, deadline hoặc giờ rảnh hay không."""
    return bool(
        any(
            (move.from_start, move.from_end) != (move.to_start, move.to_end)
            for move in changes.sessions_to_move
        )
        or changes.sessions_to_add
        or changes.sessions_to_cancel
        or changes.steps_to_add
        or changes.steps_to_skip
        or changes.proposed_time_constraint is not None
        or changes.proposed_availability is not None
    )


def _resolve_uf6_empathy_inputs(
    trigger_reason: str,
    feasibility: FeasibilityData,
    *,
    has_schedule_diff: bool = True,
) -> tuple[str, bool, int | None]:
    """Chuẩn hóa tham số sinh thông điệp UF6 từ trigger_reason, feasibility và diff."""
    mapped_reason = _UF6_REASON_MAP.get(
        (trigger_reason or "").strip().lower(),
        "deadline_risk",
    )
    deficit_secs = feasibility.deficit_seconds or 0
    deficit_minutes = (deficit_secs + 59) // 60 if deficit_secs > 0 else None
    proposal_available = feasibility.status in ("feasible", "valid") and feasibility.confirmable
    if (
        mapped_reason == "setting_changed"
        and proposal_available
        and not has_schedule_diff
        and deficit_minutes is None
    ):
        mapped_reason = "setting_changed_no_schedule_diff"
    return mapped_reason, proposal_available, deficit_minutes


def _format_uf6_explanation(
    empathy: Any,
    feasibility: FeasibilityData,
) -> tuple[str, GenerationTier]:
    """Ghép note/tip thành explanation hoàn chỉnh kèm generation_tier."""
    parts = [empathy.empathetic_note.strip()]
    if feasibility.status == "insufficient_data":
        parts.append("Mình giữ nguyên lịch cũ và cần bạn xác nhận lại giờ rảnh trước khi xếp lịch mới.")
    if empathy.encouragement_tip and empathy.encouragement_tip.strip():
        parts.append(empathy.encouragement_tip.strip())
    explanation = " ".join(part for part in parts if part)
    return explanation, empathy.generation_tier


def _build_uf6_fallback_explanation_and_tier(
    trigger_reason: str,
    feasibility: FeasibilityData,
    *,
    has_schedule_diff: bool = True,
) -> tuple[str, GenerationTier]:
    """Sinh lời giải thích Python xác định (không gọi mạng/LLM) để dùng khi đang giữ khóa ghi DB."""
    mapped_reason, proposal_available, deficit_minutes = _resolve_uf6_empathy_inputs(
        trigger_reason,
        feasibility,
        has_schedule_diff=has_schedule_diff,
    )
    fallback_fn = getattr(get_ai_service(), "_fallback_reschedule_empathy", None)
    if callable(fallback_fn):
        empathy = fallback_fn(
            mapped_reason,
            proposal_available=proposal_available,
            deficit_minutes=deficit_minutes,
        )
    else:
        notes, tip = AIService._reschedule_copy(
            mapped_reason,
            proposal_available,
            deficit_minutes=deficit_minutes,
        )
        empathy = RescheduleEmpatheticResult(
            empathetic_note=notes[0],
            encouragement_tip=tip,
            generation_tier="tier_3_rule_based",
        )
    return _format_uf6_explanation(empathy, feasibility)


async def _generate_uf6_explanation_and_tier(
    trigger_reason: str,
    feasibility: FeasibilityData,
    *,
    has_schedule_diff: bool = True,
) -> tuple[str, GenerationTier]:
    """Sinh lời giải thích Guilt-free UF6 qua AI Service (fallback Python an toàn)."""
    mapped_reason, proposal_available, deficit_minutes = _resolve_uf6_empathy_inputs(
        trigger_reason,
        feasibility,
        has_schedule_diff=has_schedule_diff,
    )
    empathy = await get_ai_service().generate_reschedule_empathy(
        trigger_reason=mapped_reason,
        task_title=None,
        proposal_available=proposal_available,
        deficit_minutes=deficit_minutes,
    )
    return _format_uf6_explanation(empathy, feasibility)


async def _call_uf6_explanation_and_tier(
    trigger_reason: str,
    feasibility: FeasibilityData,
    *,
    has_schedule_diff: bool = True,
) -> tuple[str, GenerationTier]:
    """Gọi _generate_uf6_explanation_and_tier tương thích ngược với các monkeypatch 2 tham số."""
    gen_fn = get_generate_uf6_fn()
    target = getattr(gen_fn, "side_effect", None)
    sig_target = target if callable(target) else gen_fn
    params = inspect.signature(sig_target).parameters
    if "has_schedule_diff" in params or any(
        p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values()
    ):
        return await gen_fn(
            trigger_reason,
            feasibility,
            has_schedule_diff=has_schedule_diff,
        )
    return await gen_fn(trigger_reason, feasibility)

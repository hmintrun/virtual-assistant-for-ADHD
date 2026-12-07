"""Làm giàu nội dung từng phiên (Nhịp 1B), text Google Calendar và fallback nối mạch."""

from __future__ import annotations

from typing import Any

from pydantic import ValidationError

from app.schemas.planning import (
    CandidateSession,
    PlanCandidate,
)
from app.schemas.task import (
    SplitSessionInputItem,
)
from app.services.plan._facade import get_ai_service


def build_calendar_event_text(
    session_title: str | None,
    step_title: str | None,
    session_goal: str | None,
    expected_output: str | None,
) -> tuple[str, str | None]:
    """Tạo cặp (summary, description) chuẩn hóa cho Google Calendar event từ session & step."""
    clean_title = (session_title or "").strip() or (step_title or "").strip() or "Focus Session"
    summary = f"[ProPlan] {clean_title}"[:200]
    desc_parts: list[str] = []
    if session_goal and session_goal.strip():
        desc_parts.append(f"Mục tiêu: {session_goal.strip()}")
    if expected_output and expected_output.strip():
        desc_parts.append(f"Đầu ra dự kiến: {expected_output.strip()}")
    description = "\n".join(desc_parts) if desc_parts else None
    return summary, description


def _fallback_continuation_micro(clean_title: str, part_index: int, total: int) -> str | None:
    """Tạo tín hiệu nối mạch dự phòng cho phiên >= 2 trong step tách nhiều phiên (giữ hậu tố <= 300 chars)."""
    if part_index < 2:
        return None
    prefix_txt = "Mở lại tài liệu đang làm dở của '"
    suffix_txt = f"', xem nhanh 3 dòng cuối phần trước và làm tiếp phần {part_index}/{total}."
    max_title = max(20, min(120, 300 - len(prefix_txt) - len(suffix_txt)))
    return f"{prefix_txt}{clean_title[:max_title].rstrip()}{suffix_txt}"


async def _enrich_candidate_sessions(candidate: PlanCandidate, task_title: str) -> PlanCandidate:
    """Làm giàu title/session_goal/expected_output/micro_task_text cho sessions (chạy không giữ lock DB)."""
    if not candidate.sessions:
        return candidate

    step_map = {step.client_step_key: step for step in candidate.steps}
    grouped: dict[str, list[CandidateSession]] = {}
    for sess in sorted(candidate.sessions, key=lambda item: item.scheduled_start):
        grouped.setdefault(sess.client_step_key, []).append(sess)

    updates_by_key: dict[str, dict[str, Any]] = {}
    split_inputs: list[SplitSessionInputItem] = []
    split_part_index: dict[str, int] = {}

    def _build_single_update(
        sess: CandidateSession,
        *,
        title: str,
        expected_output: str,
        continuation_micro: str | None = None,
    ) -> dict[str, Any]:
        input_micro = (
            continuation_micro if continuation_micro is not None else sess.micro_task_text
        )
        enriched = get_ai_service().build_single_session_enrichment(
            client_session_key=sess.client_session_key,
            step_title=title,
            step_expected_output=expected_output,
            micro_task_text=input_micro,
        )
        has_micro = bool(sess.micro_task_text and sess.micro_task_text.strip())
        return {
            "title": enriched.title,
            "session_goal": enriched.session_goal,
            "expected_output": enriched.expected_output,
            "micro_task_text": (
                enriched.micro_task_text
                if (continuation_micro is not None or not has_micro)
                else sess.micro_task_text
            ),
        }

    for step_key, group in grouped.items():
        step = step_map.get(step_key)
        if step is None:
            continue
        clean_title = (step.title or "").strip() or "Bước hiện tại"
        clean_output = (step.expected_output or "").strip() or clean_title
        if len(group) == 1:
            sess = group[0]
            updates_by_key[sess.client_session_key] = _build_single_update(
                sess,
                title=clean_title,
                expected_output=clean_output,
            )
        elif len(group) <= 50:
            total = len(group)
            group_inputs: list[SplitSessionInputItem] = []
            try:
                for idx, sess in enumerate(group):
                    part_index = idx + 1
                    split_part_index[sess.client_session_key] = part_index
                    group_inputs.append(
                        SplitSessionInputItem(
                            client_session_key=sess.client_session_key,
                            client_step_key=step.client_step_key,
                            step_title=clean_title[:255],
                            step_expected_output=clean_output[:500],
                            step_micro_task_prompt=(
                                sess.micro_task_text.strip()[:300]
                                if sess.micro_task_text and sess.micro_task_text.strip()
                                else None
                            ),
                            session_index=part_index,
                            total_sessions_in_step=total,
                            work_minutes=max(1, min(480, round(sess.work_seconds / 60))),
                        )
                    )
                split_inputs.extend(group_inputs)
            except ValidationError:
                for idx, sess in enumerate(group):
                    part_index = idx + 1
                    updates_by_key[sess.client_session_key] = _build_single_update(
                        sess,
                        title=f"{clean_title} (Phần {part_index}/{total})",
                        expected_output=clean_output,
                        continuation_micro=_fallback_continuation_micro(
                            clean_title, part_index, total
                        ),
                    )
        else:
            total = len(group)
            for idx, sess in enumerate(group):
                part_index = idx + 1
                updates_by_key[sess.client_session_key] = _build_single_update(
                    sess,
                    title=f"{clean_title} (Phần {part_index}/{total})",
                    expected_output=clean_output,
                    continuation_micro=_fallback_continuation_micro(
                        clean_title, part_index, total
                    ),
                )

    if split_inputs:
        enrichment_results: list[Any] = []
        try:
            for start in range(0, len(split_inputs), 60):
                chunk = split_inputs[start : start + 60]
                res = await get_ai_service().enrich_split_sessions(
                    split_sessions=chunk, task_title=task_title
                )
                enrichment_results.extend(res.sessions)
        except (ValidationError, ValueError):
            enrichment_results = []
        enriched_map = {item.client_session_key: item for item in enrichment_results}
        for sess in candidate.sessions:
            if sess.client_session_key not in split_part_index:
                continue
            item = enriched_map.get(sess.client_session_key)
            part_index = split_part_index[sess.client_session_key]
            if item is None:
                step = step_map.get(sess.client_step_key)
                clean_title = (step.title if step else "").strip() or "Bước hiện tại"
                clean_output = (step.expected_output if step else "").strip() or clean_title
                total = len(grouped.get(sess.client_step_key, [sess]))
                updates_by_key[sess.client_session_key] = _build_single_update(
                    sess,
                    title=f"{clean_title} (Phần {part_index}/{total})",
                    expected_output=clean_output,
                    continuation_micro=_fallback_continuation_micro(
                        clean_title, part_index, total
                    ),
                )
                continue
            has_micro = bool(sess.micro_task_text and sess.micro_task_text.strip())
            updates_by_key[sess.client_session_key] = {
                "title": item.title,
                "session_goal": item.session_goal,
                "expected_output": item.expected_output,
                "micro_task_text": (
                    item.micro_task_text
                    if (part_index >= 2 or not has_micro)
                    else sess.micro_task_text
                ),
            }

    if not updates_by_key:
        return candidate

    enriched_sessions = [
        sess.model_copy(update=updates_by_key[sess.client_session_key])
        if sess.client_session_key in updates_by_key
        else sess
        for sess in candidate.sessions
    ]
    return candidate.model_copy(update={"sessions": enriched_sessions})

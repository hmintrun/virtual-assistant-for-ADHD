"""Áp dụng chỉnh sửa cấu trúc/ngôn ngữ tự nhiên và hoàn tác (undo) Candidate UF2."""

from __future__ import annotations

import copy
from collections.abc import Sequence
from datetime import datetime, timedelta
from typing import Any

from pydantic import BaseModel, ValidationError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.planning import PlanCandidate as CandidateRow
from app.schemas.common import (
    CandidateRef,
    FieldError,
)
from app.schemas.planning import (
    CandidateEdits,
    CandidateSession,
    CandidateStep,
    CandidateVerificationScope,
    PlanCandidate,
    UndoCandidateRequest,
    UpdateCandidateRequest,
)
from app.schemas.task import CandidateAdjustmentResult
from app.services.ai.sanitization import sanitize_uf2_estimation_rationale
from app.services.plan._facade import get_ai_service, get_sources_fn
from app.services.plan.candidates import (
    _USER_ESTIMATE_RATIONALE,
    _candidate_pace_basis,
    _candidate_payload,
    _candidate_values,
    _extract_feasibility_and_reasoning,
    _micro_tasks,
    _read_candidate,
    _refine_recovery_with_extended_calendar,
    _reschedule,
    _review_feasibility,
    _selection,
    _with_step_buffer_fields,
)
from app.services.plan.enrichment import _enrich_candidate_sessions
from app.services.plan.helpers import (
    PlanningSources,
    _error,
    _full_project_end,
    _hash,
    _invalid,
    _lock_user,
    _read_draft,
    _receipt,
    _record,
    _require_draft,
    _update_draft,
)
from app.services.planning.adaptation import classify_cognitive_group

_MANUAL_DURATION_RATIONALE = "Thời lượng do bạn chỉnh sửa."
_MANUAL_MERGE_RATIONALE = "Thời lượng do bạn nhập cho bước gộp."
_COMBINED_MERGE_RATIONALE = "Thời lượng gốc cộng từ các bước được chọn, theo giới hạn của bước gộp."
_MANUAL_SPLIT_RATIONALE = "Thời lượng do bạn nhập cho bước mới khi tách."
_MANUAL_ADD_RATIONALE = "Thời lượng do bạn nhập cho bước mới."
_MANUAL_ESTIMATION_RATIONALES = {
    _USER_ESTIMATE_RATIONALE,
    _MANUAL_DURATION_RATIONALE,
    _MANUAL_MERGE_RATIONALE,
    _COMBINED_MERGE_RATIONALE,
    _MANUAL_SPLIT_RATIONALE,
    _MANUAL_ADD_RATIONALE,
}


def _next_step_key(existing_keys: set[str]) -> str:
    """Sinh client_step_key dạng 'step-{n}' chưa tồn tại trong tập khóa hiện có."""
    max_num = 0
    for key in existing_keys:
        if key.startswith("step-"):
            suffix = key[5:]
            if suffix.isdigit():
                max_num = max(max_num, int(suffix))
    candidate_num = max_num + 1
    while f"step-{candidate_num}" in existing_keys:
        candidate_num += 1
    return f"step-{candidate_num}"


def _apply_structural_step_ops(
    steps: list[CandidateStep],
    micro_tasks: dict[str, str],
    edits: CandidateEdits,
    *,
    default_buffer: float,
    tracked_scope: set[str] | None = None,
    adjustment: CandidateAdjustmentResult | None = None,
    rationale_grounding: tuple[str, ...] = (),
) -> tuple[list[CandidateStep], dict[str, str], dict[str, str], bool]:
    """Áp dụng delete, merge, split, add và edit lên CandidateSteps; giữ và cập nhật tập khóa scope nếu truyền vào."""
    work_steps = list(steps)
    work_micro = dict(micro_tasks)
    step_micro_updates: dict[str, str] = {}
    existing_keys = {step.client_step_key for step in work_steps}
    in_scope = set(tracked_scope or ())
    all_were_in_scope = tracked_scope is not None and tracked_scope >= existing_keys

    edited_keys = [edit.client_step_key for edit in (edits.steps or [])]
    deleted_keys = list(edits.delete_step_keys or [])
    merged_keys = [key for op in (edits.merge_steps or []) for key in op.source_step_keys]
    split_keys = [op.source_step_key for op in (edits.split_steps or [])]

    for collection_name, keys in (
        ("edits.steps", edited_keys),
        ("edits.delete_step_keys", deleted_keys),
        ("edits.merge_steps", merged_keys),
        ("edits.split_steps", split_keys),
    ):
        if len(set(keys)) != len(keys):
            raise _invalid("Client key không tồn tại hoặc bị gửi trùng.", collection_name)
        if any(key not in existing_keys for key in keys):
            raise _invalid("Client key bước không tồn tại trong phương án.", collection_name)

    edited_set = set(edited_keys)
    deleted_set = set(deleted_keys)
    merged_set = set(merged_keys)
    split_set = set(split_keys)
    combined_sets = edited_set | deleted_set | merged_set | split_set
    if len(edited_set) + len(deleted_set) + len(merged_set) + len(split_set) != len(combined_sets):
        raise _invalid("Không thể thực hiện nhiều thao tác xung đột trên cùng một bước.", "edits")

    structural_changed = bool(
        edits.delete_step_keys or edits.merge_steps or edits.split_steps or edits.add_steps
    )
    used_keys = set(existing_keys)

    if edits.delete_step_keys:
        work_steps = [step for step in work_steps if step.client_step_key not in deleted_set]
        for key in deleted_set:
            work_micro.pop(key, None)
        in_scope -= deleted_set

    def structural_rationale(
        manual: str,
        *,
        proposal: BaseModel | None,
        title: str,
        output: str,
        base_seconds: int,
    ) -> str:
        if proposal is None:
            return manual
        return sanitize_uf2_estimation_rationale(
            getattr(proposal, "estimation_rationale", None),
            title=title,
            expected_output=output,
            estimated_base_seconds=base_seconds,
            grounding=rationale_grounding,
        )

    for merge_index, merge_op in enumerate(edits.merge_steps or []):
        src_set = set(merge_op.source_step_keys)
        src_indices = [
            idx for idx, step in enumerate(work_steps) if step.client_step_key in src_set
        ]
        if len(src_indices) != len(src_set):
            raise _invalid("Client key bước cần gộp không còn tồn tại.", "edits.merge_steps")
        src_steps = [work_steps[idx] for idx in src_indices]
        insert_pos = min(src_indices)
        merged_key = _next_step_key(used_keys)
        used_keys.add(merged_key)
        merged_base_seconds = (
            merge_op.estimated_base_seconds
            if merge_op.estimated_base_seconds is not None
            else min(28800, max(300, sum(s.estimated_base_seconds for s in src_steps)))
        )
        merged_step = _with_step_buffer_fields(
            CandidateStep(
                client_step_key=merged_key,
                title=merge_op.title,
                expected_output=merge_op.expected_output,
                order_index=0,
                estimated_base_seconds=merged_base_seconds,
                remaining_base_seconds=merged_base_seconds,
                buffer_multiplier=default_buffer,
                estimate_source="user_confirmed",
                status="pending",
                estimation_rationale=structural_rationale(
                    (
                        _MANUAL_MERGE_RATIONALE
                        if merge_op.estimated_base_seconds is not None
                        else _COMBINED_MERGE_RATIONALE
                    ),
                    proposal=adjustment.merge_steps[merge_index] if adjustment is not None else None,
                    title=merge_op.title,
                    output=merge_op.expected_output,
                    base_seconds=merged_base_seconds,
                ),
            )
        )
        merged_micro = (
            merge_op.micro_task_text
            or work_micro.get(src_steps[0].client_step_key)
            or f"Chuẩn bị cho bước: {merge_op.title}"
        )
        for key in src_set:
            work_micro.pop(key, None)
        work_micro[merged_key] = merged_micro
        work_steps = [step for step in work_steps if step.client_step_key not in src_set]
        work_steps.insert(insert_pos, merged_step)
        if any(key in in_scope for key in src_set):
            in_scope -= src_set
            in_scope.add(merged_key)

    for split_index, split_op in enumerate(edits.split_steps or []):
        matches = [
            idx
            for idx, step in enumerate(work_steps)
            if step.client_step_key == split_op.source_step_key
        ]
        if not matches:
            raise _invalid("Client key bước cần tách không còn tồn tại.", "edits.split_steps")
        split_idx = matches[0]
        work_micro.pop(split_op.source_step_key, None)
        child_steps: list[CandidateStep] = []
        child_keys: list[str] = []
        for child_index, item in enumerate(split_op.new_steps):
            child_key = _next_step_key(used_keys)
            used_keys.add(child_key)
            child_keys.append(child_key)
            child_steps.append(
                _with_step_buffer_fields(
                    CandidateStep(
                        client_step_key=child_key,
                        title=item.title,
                        expected_output=item.expected_output,
                        order_index=0,
                        estimated_base_seconds=item.estimated_base_seconds,
                        remaining_base_seconds=item.estimated_base_seconds,
                        buffer_multiplier=default_buffer,
                        estimate_source="user_confirmed",
                        status="pending",
                        estimation_rationale=structural_rationale(
                            _MANUAL_SPLIT_RATIONALE,
                            proposal=(
                                adjustment.split_steps[split_index].new_steps[child_index]
                                if adjustment is not None
                                else None
                            ),
                            title=item.title,
                            output=item.expected_output,
                            base_seconds=item.estimated_base_seconds,
                        ),
                    )
                )
            )
            work_micro[child_key] = item.micro_task_text or f"Chuẩn bị cho bước: {item.title}"
        work_steps = work_steps[:split_idx] + child_steps + work_steps[split_idx + 1 :]
        if split_op.source_step_key in in_scope:
            in_scope.discard(split_op.source_step_key)
            in_scope.update(child_keys)

    for add_index, add_item in enumerate(edits.add_steps or []):
        new_key = _next_step_key(used_keys)
        used_keys.add(new_key)
        new_step = _with_step_buffer_fields(
            CandidateStep(
                client_step_key=new_key,
                title=add_item.title,
                expected_output=add_item.expected_output,
                order_index=0,
                estimated_base_seconds=add_item.estimated_base_seconds,
                remaining_base_seconds=add_item.estimated_base_seconds,
                buffer_multiplier=default_buffer,
                estimate_source="user_confirmed",
                status="pending",
                estimation_rationale=structural_rationale(
                    _MANUAL_ADD_RATIONALE,
                    proposal=adjustment.add_steps[add_index] if adjustment is not None else None,
                    title=add_item.title,
                    output=add_item.expected_output,
                    base_seconds=add_item.estimated_base_seconds,
                ),
            )
        )
        work_micro[new_key] = add_item.micro_task_text or f"Chuẩn bị cho bước: {add_item.title}"
        if add_item.insert_at_index is not None:
            pos = max(0, min(add_item.insert_at_index, len(work_steps)))
            if all_were_in_scope or all(
                s.client_step_key in in_scope for s in work_steps[:pos]
            ):
                in_scope.add(new_key)
            work_steps.insert(pos, new_step)
        else:
            if all_were_in_scope:
                in_scope.add(new_key)
            work_steps.append(new_step)

    if structural_changed:
        work_steps = [
            step.model_copy(update={"order_index": idx}) for idx, step in enumerate(work_steps)
        ]

    if not 1 <= len(work_steps) <= 20:
        raise _invalid("Số lượng bước trong phương án phải nằm trong khoảng 1..20.", "edits")

    if edits.steps:
        step_index_by_key = {step.client_step_key: idx for idx, step in enumerate(work_steps)}
        for edit in edits.steps:
            idx = step_index_by_key[edit.client_step_key]
            old_step = work_steps[idx]
            changes = edit.model_dump(
                exclude_unset=True, exclude={"client_step_key", "micro_task_text"}
            )
            if changes:
                updated_step = CandidateStep.model_validate({**old_step.model_dump(), **changes})
                if updated_step.estimated_base_seconds != old_step.estimated_base_seconds:
                    updated_step = _with_step_buffer_fields(
                        updated_step.model_copy(
                            update={
                                "remaining_base_seconds": updated_step.estimated_base_seconds,
                                "estimate_source": "user_confirmed",
                                "estimation_rationale": _MANUAL_DURATION_RATIONALE,
                            }
                        )
                    )
                # Bước thêm bằng NL vẫn có thể mang rationale về đầu ra do AI sinh.
                elif old_step.estimation_rationale not in _MANUAL_ESTIMATION_RATIONALES:
                    output_changed = (
                        updated_step.expected_output.split() != old_step.expected_output.split()
                    )
                    title_changed = updated_step.title.split() != old_step.title.split()
                    if output_changed or title_changed:
                        updated_step.estimation_rationale = sanitize_uf2_estimation_rationale(
                            None if output_changed else old_step.estimation_rationale,
                            title=updated_step.title,
                            expected_output=updated_step.expected_output,
                            estimated_base_seconds=updated_step.estimated_base_seconds,
                            grounding=(updated_step.title, updated_step.expected_output),
                        )
                work_steps[idx] = updated_step
            if edit.micro_task_text is not None:
                work_micro[edit.client_step_key] = edit.micro_task_text
                step_micro_updates[edit.client_step_key] = edit.micro_task_text

    if len({step.order_index for step in work_steps}) != len(work_steps):
        raise _invalid("Thứ tự bước không được trùng.", "edits.steps")
    work_steps = sorted(work_steps, key=lambda step: step.order_index)

    if tracked_scope is not None:
        tracked_scope.clear()
        if all_were_in_scope:
            tracked_scope.update(step.client_step_key for step in work_steps)
        else:
            tracked_scope.update(in_scope)

    return work_steps, work_micro, step_micro_updates, structural_changed


def _make_undo_snapshot(row: CandidateRow) -> dict[str, Any]:
    """Chụp snapshot JSON đầy đủ (gồm cả _micro_task_text trong steps) để hỗ trợ hoàn tác 1 bước."""
    return copy.deepcopy(
        {
            "steps": row.steps,
            "sessions": row.sessions,
            "feasibility": row.feasibility,
            "decomposition_state": row.decomposition_state,
            "unexpanded_scope": row.unexpanded_scope,
            "planning_horizon": row.planning_horizon,
            "review_revision": row.review_revision,
        }
    )

def _apply_edits[ModelT: BaseModel](
    items: list[ModelT],
    edits: Sequence[BaseModel] | None,
    key_name: str,
    model: type[ModelT],
) -> list[ModelT]:
    result = list(items)
    seen = set()
    for edit in edits or []:
        key = getattr(edit, key_name)
        indexes = [index for index, item in enumerate(result) if getattr(item, key_name) == key]
        if not indexes or key in seen:
            raise _invalid("Client key không tồn tại hoặc bị gửi trùng.", f"edits.{key_name}")
        seen.add(key)
        changes = edit.model_dump(exclude_unset=True, exclude={key_name, "micro_task_text"})
        if "estimated_base_seconds" in changes:
            changes["remaining_base_seconds"] = changes["estimated_base_seconds"]
            changes["estimate_source"] = "user_confirmed"
        if changes:
            result[indexes[0]] = model.model_validate({**result[indexes[0]].model_dump(), **changes})
    return result


def _apply_session_edits(
    sessions: list[CandidateSession],
    session_edits: Sequence[Any] | None,
    micro_tasks: dict[str, str],
) -> list[CandidateSession]:
    """Áp dụng chỉnh sửa lên CandidateSessions (thời gian, title, session_goal, expected_output, micro_task_text)."""
    result = list(sessions)
    first_session_by_step: dict[str, str] = {}
    for sess in sorted(result, key=lambda item: item.scheduled_start):
        first_session_by_step.setdefault(sess.client_step_key, sess.client_session_key)
    seen: set[str] = set()
    for edit in session_edits or []:
        indexes = [
            index
            for index, item in enumerate(result)
            if item.client_session_key == edit.client_session_key
        ]
        if not indexes or edit.client_session_key in seen:
            raise _invalid(
                "Không tìm thấy phiên hoặc client_session_key bị trùng.", "edits.sessions"
            )
        seen.add(edit.client_session_key)
        index = indexes[0]
        changes = edit.model_dump(exclude_unset=True, exclude={"client_session_key"})
        if (
            "scheduled_start" in changes
            and "scheduled_end" not in changes
            and changes["scheduled_start"] is not None
        ):
            changes["scheduled_end"] = changes["scheduled_start"] + timedelta(
                seconds=result[index].duration_seconds
            )
        elif (
            "scheduled_end" in changes
            and "scheduled_start" not in changes
            and changes["scheduled_end"] is not None
        ):
            changes["scheduled_start"] = changes["scheduled_end"] - timedelta(
                seconds=result[index].duration_seconds
            )
        if "scheduled_start" in changes and changes["scheduled_start"] is not None:
            changes["start_decision_due_at"] = changes["scheduled_start"] + timedelta(seconds=900)
        if "scheduled_start" in changes or "scheduled_end" in changes:
            changes["slot_rationale"] = "Phiên được đặt theo khung giờ bạn tự chỉnh sửa."
        result[index] = CandidateSession.model_validate({**result[index].model_dump(), **changes})
        if edit.micro_task_text is not None:
            step_key = result[index].client_step_key
            if first_session_by_step.get(step_key) == edit.client_session_key:
                micro_tasks[step_key] = edit.micro_task_text
    return result


def _resolve_selected_steps_after_ops(
    snapshot: PlanCandidate,
    new_steps: list[CandidateStep],
    *,
    full_end: datetime,
    structural_changed: bool,
    tracked_scope: set[str] | None = None,
) -> list[str]:
    """Xác định tập bước trong verification_scope sau khi áp dụng thay đổi hoặc thao tác cấu trúc."""
    scope = snapshot.feasibility.verification_scope
    if not isinstance(scope, CandidateVerificationScope):
        raise _invalid("Phạm vi Candidate không hợp lệ.")
    is_horizon_sliced = (
        full_end > snapshot.planning_horizon.end_at
        and not snapshot.unexpanded_scope
        and (
            snapshot.feasibility.extension_candidate_at is not None
            or len(scope.client_step_keys) < len(snapshot.steps)
        )
    )
    if is_horizon_sliced:
        return [step.client_step_key for step in new_steps]
    if not structural_changed:
        return _selection(new_steps, list(scope.client_step_keys))
    if set(scope.client_step_keys) >= {step.client_step_key for step in snapshot.steps}:
        return [step.client_step_key for step in new_steps]
    ordered = [step.client_step_key for step in sorted(new_steps, key=lambda item: item.order_index)]
    in_scope = tracked_scope if tracked_scope is not None else set(scope.client_step_keys)
    selected_indices = [idx for idx, key in enumerate(ordered) if key in in_scope]
    if not selected_indices:
        return [ordered[0]]
    return ordered[: max(selected_indices) + 1]


def _nl_adjustment_to_edits(
    adjustment: Any,
    snapshot: PlanCandidate,
    current_micro_tasks: dict[str, str],
) -> CandidateEdits:
    """Chuyển đổi 5 mảng thao tác từ NL adjustment sang CandidateEdits đã kiểm chứng."""
    existing = {step.client_step_key: step for step in snapshot.steps}
    step_changes: list[dict[str, Any]] = []
    for edit in adjustment.step_edits:
        old_step = existing.get(edit.client_step_key)
        if old_step is None:
            raise _invalid("AI trả về khóa bước không có trong phương án.", "user_instruction")
        values = edit.model_dump(exclude_none=True)
        est_mins = values.pop("estimated_minutes", None)
        if values.get("estimated_base_seconds") is None and est_mins is not None:
            values["estimated_base_seconds"] = est_mins * 60
        filtered: dict[str, Any] = {"client_step_key": edit.client_step_key}
        for key, value in values.items():
            if key == "client_step_key":
                continue
            if key == "micro_task_text":
                if current_micro_tasks.get(edit.client_step_key) != value:
                    filtered[key] = value
            elif getattr(old_step, key) != value:
                filtered[key] = value
        if len(filtered) > 1:
            step_changes.append(filtered)

    added_steps = [
        {
            "title": item.title,
            "expected_output": item.expected_output,
            "estimated_base_seconds": (
                item.estimated_base_seconds
                if item.estimated_base_seconds is not None
                else (item.estimated_minutes * 60 if item.estimated_minutes else 1500)
            ),
            "micro_task_text": item.micro_task_prompt,
            "insert_at_index": item.insert_at_index,
        }
        for item in adjustment.add_steps
    ]
    deleted_keys = list(adjustment.delete_step_keys)
    merged_steps = [
        {
            "source_step_keys": list(item.source_step_keys),
            "title": item.title,
            "expected_output": item.expected_output,
            "estimated_base_seconds": (
                item.estimated_base_seconds
                if item.estimated_base_seconds is not None
                else (item.estimated_minutes * 60 if item.estimated_minutes is not None else None)
            ),
            "micro_task_text": item.micro_task_prompt,
        }
        for item in adjustment.merge_steps
    ]
    split_steps = [
        {
            "source_step_key": item.source_step_key,
            "new_steps": [
                {
                    "title": sub.title,
                    "expected_output": sub.expected_output,
                    "estimated_base_seconds": (
                        sub.estimated_base_seconds
                        if sub.estimated_base_seconds is not None
                        else (sub.estimated_minutes * 60 if sub.estimated_minutes else 1500)
                    ),
                    "micro_task_text": sub.micro_task_prompt,
                    "insert_at_index": sub.insert_at_index,
                }
                for sub in item.new_steps
            ],
        }
        for item in adjustment.split_steps
    ]

    edits_dict: dict[str, Any] = {}
    if step_changes:
        edits_dict["steps"] = step_changes
    if added_steps:
        edits_dict["add_steps"] = added_steps
    if deleted_keys:
        edits_dict["delete_step_keys"] = deleted_keys
    if merged_steps:
        edits_dict["merge_steps"] = merged_steps
    if split_steps:
        edits_dict["split_steps"] = split_steps
    if not edits_dict:
        raise _error(
            "NO_CANDIDATE_CHANGES",
            "Chưa có thay đổi hợp lệ; phương án được giữ nguyên.",
            422,
            "review_candidate",
        )
    try:
        return CandidateEdits.model_validate(edits_dict)
    except ValidationError as exc:
        raise _invalid(
            "AI chưa trả chỉnh sửa hợp lệ; phương án được giữ nguyên.", "user_instruction"
        ) from exc


async def patch_candidate(
    *,
    user_id: str,
    candidate_id: str,
    idempotency_key: str,
    payload: UpdateCandidateRequest,
    db: AsyncSession,
) -> PlanCandidate:
    digest = _hash(
        "patch_candidate", candidate_id, payload.model_dump(mode="json", exclude_unset=True)
    )
    edits = payload.edits
    snapshot: PlanCandidate | None = None
    initial_source: PlanningSources | None = None
    initial_micro_tasks: dict[str, str] | None = None
    task_title_text = ""
    full_end: datetime | None = None
    extra_requirements: list[str] = []
    adjustment: CandidateAdjustmentResult | None = None
    rationale_grounding: tuple[str, ...] = ()

    if payload.user_instruction is not None:
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return PlanCandidate.model_validate(_candidate_payload(saved))
        row, draft, snapshot = await _read_candidate(db, user_id, candidate_id)
        _require_draft(
            draft, snapshot.source_summary_revision, snapshot.source_planning_input_revision
        )
        if payload.expected_review_revision != snapshot.review_revision:
            raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")
        initial_source = await get_sources_fn()(
            db,
            user_id,
            draft,
            snapshot.planning_horizon,
            context_ref=snapshot.source_revisions.calendar_context,
            read_only=True,
        )
        if snapshot.stale or initial_source.revisions != snapshot.source_revisions:
            raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã đổi; cần tạo phương án mới.")
        initial_micro_tasks = _micro_tasks(row)
        task_title_text = draft.summary.title or draft.summary.description or ""
        extra_requirements = list(draft.summary.extra_requirements or [])
        rationale_grounding = (
            payload.user_instruction,
            task_title_text,
            draft.summary.description or "",
            draft.summary.scope or "",
            draft.summary.goal or "",
            draft.user_step_proposal or "",
            *extra_requirements,
        )
        full_end = max(snapshot.planning_horizon.end_at, _full_project_end(draft))
        # Chụp DTO trước khi chờ AI; không giữ transaction/khóa DB khi gọi provider.
        await db.rollback()
        try:
            adjustment = await get_ai_service().adjust_candidate_by_nl(
                payload.user_instruction,
                current_steps=[
                    step.model_dump(mode="json", exclude={"estimation_basis"})
                    for step in snapshot.steps
                ],
                time_constraint=draft.summary.time_constraint,
                availability=draft.summary.availability,
                unexpanded_scope=snapshot.unexpanded_scope,
            )
        except (ValidationError, ValueError, TimeoutError) as exc:
            raise _error(
                "AI_UNAVAILABLE",
                "Chưa phân tích được yêu cầu; phương án cũ được giữ nguyên.",
                503,
                "retry",
            ) from exc
        if adjustment.requires_draft_update:
            raise AppError(
                status_code=422,
                code="DRAFT_UPDATE_REQUIRED",
                message="Yêu cầu đổi giờ rảnh/thời hạn cần sửa và xác nhận lại tóm tắt UF1 trước.",
                next_action="edit_draft_and_reconfirm",
                field_errors=[
                    FieldError(
                        field_path="user_instruction",
                        message=adjustment.clarification_question or adjustment.assistant_note,
                    )
                ],
            )
        if adjustment.requires_clarification or adjustment.unsupported_changes:
            question = adjustment.clarification_question or adjustment.assistant_note
            raise AppError(
                status_code=422,
                code="UNSUPPORTED_CANDIDATE_CHANGE"
                if adjustment.unsupported_changes
                else "ADJUSTMENT_REQUIRES_CLARIFICATION",
                message=question,
                next_action="clarify_candidate_adjustment",
                field_errors=[FieldError(field_path="user_instruction", message=question)],
            )
        edits = _nl_adjustment_to_edits(adjustment, snapshot, initial_micro_tasks)

    if edits is None:
        raise _invalid("Cần nội dung chỉnh phương án.", "edits")

    has_structural_ops = bool(
        edits.add_steps or edits.delete_step_keys or edits.merge_steps or edits.split_steps
    )
    timing_fields = {"estimated_base_seconds", "order_index"}
    has_timing_fields = any(
        timing_fields & edit.model_fields_set for edit in edits.steps or []
    )
    timing_requested = has_structural_ops or has_timing_fields
    if timing_requested and edits.sessions:
        raise _invalid(
            "Không thể đồng thời đổi thời lượng/thứ tự bước và chỉnh giờ phiên trong cùng một yêu cầu; hãy áp thay đổi bước trước.",
            "edits",
        )
    if timing_requested and snapshot is None:
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return PlanCandidate.model_validate(_candidate_payload(saved))
        row, draft, snapshot = await _read_candidate(db, user_id, candidate_id)
        _require_draft(
            draft, snapshot.source_summary_revision, snapshot.source_planning_input_revision
        )
        if payload.expected_review_revision != snapshot.review_revision:
            raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")

    changed_timing = has_structural_ops
    if has_timing_fields and not has_structural_ops:
        assert snapshot is not None
        steps_by_key = {step.client_step_key: step for step in snapshot.steps}
        changed_timing = any(
            getattr(edit, field) != getattr(step, field)
            for edit in edits.steps or []
            if (step := steps_by_key.get(edit.client_step_key)) is not None
            for field in timing_fields & edit.model_fields_set
        )
    if changed_timing:
        assert snapshot is not None
        if initial_source is None:
            initial_source = await get_sources_fn()(
                db,
                user_id,
                draft,
                snapshot.planning_horizon,
                context_ref=snapshot.source_revisions.calendar_context,
                read_only=True,
            )
            if snapshot.stale or initial_source.revisions != snapshot.source_revisions:
                raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã đổi; cần tạo phương án mới.")
            initial_micro_tasks = _micro_tasks(row)
            task_title_text = draft.summary.title or draft.summary.description or ""
            extra_requirements = list(draft.summary.extra_requirements or [])
            full_end = max(snapshot.planning_horizon.end_at, _full_project_end(draft))
            await db.rollback()

        assert full_end is not None
        assert initial_micro_tasks is not None
        scope = snapshot.feasibility.verification_scope
        if not isinstance(scope, CandidateVerificationScope):
            raise _invalid("Phạm vi Candidate không hợp lệ.")
        tracked_scope = set(scope.client_step_keys)
        try:
            new_steps, new_micro_tasks, _, structural_changed = _apply_structural_step_ops(
                list(snapshot.steps),
                initial_micro_tasks,
                edits,
                default_buffer=initial_source.preferences.buffer_multiplier,
                tracked_scope=tracked_scope,
                adjustment=adjustment,
                rationale_grounding=rationale_grounding,
            )
            new_keys = {item.client_step_key for item in new_steps} - {
                item.client_step_key for item in snapshot.steps
            }
            if new_keys:
                pace_basis = await _candidate_pace_basis(
                    db, user_id, initial_source.preferences.buffer_multiplier
                )
                await db.rollback()
                new_steps = [
                    item.model_copy(update={
                        "estimation_basis": pace_basis[classify_cognitive_group(step_title=item.title)]
                    })
                    if item.client_step_key in new_keys
                    else item
                    for item in new_steps
                ]
            selected = _resolve_selected_steps_after_ops(
                snapshot,
                new_steps,
                full_end=full_end,
                structural_changed=structural_changed,
                tracked_scope=tracked_scope,
            )
            tentative = PlanCandidate.model_validate(
                {
                    **snapshot.model_dump(),
                    "steps": new_steps,
                    "sessions": [],
                    "review_revision": snapshot.review_revision + 1,
                }
            )
        except ValidationError as exc:
            raise _invalid(
                "Giá trị sửa không hợp lệ hoặc thời lượng phiên không khớp.", "edits"
            ) from exc
        tentative = _reschedule(
            tentative,
            initial_source,
            new_micro_tasks,
            selected,
            full_end=full_end,
            extra_requirements=extra_requirements,
            allow_horizon_slice=(
                not snapshot.unexpanded_scope and full_end > snapshot.planning_horizon.end_at
            ),
        )
        tentative = await _enrich_candidate_sessions(tentative, task_title_text)
        tentative = _review_feasibility(tentative, initial_source)
        tentative = await _refine_recovery_with_extended_calendar(
            db=db,
            user_id=user_id,
            candidate=tentative,
            source=initial_source,
            selected=selected,
            full_end=full_end,
            extra_requirements=extra_requirements,
        )

        async with db.begin():
            await _lock_user(db, user_id)
            saved = await _receipt(db, user_id, idempotency_key, digest)
            if saved is not None:
                return PlanCandidate.model_validate(_candidate_payload(saved))
            row, draft, candidate = await _read_candidate(db, user_id, candidate_id)
            _require_draft(
                draft, candidate.source_summary_revision, candidate.source_planning_input_revision
            )
            if payload.expected_review_revision != candidate.review_revision:
                raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")
            source = await get_sources_fn()(
                db,
                user_id,
                draft,
                candidate.planning_horizon,
                context_ref=candidate.source_revisions.calendar_context,
            )
            if (
                source.revisions != candidate.source_revisions
                or source.revisions != initial_source.revisions
            ):
                raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã đổi; cần tạo phương án mới.")
            if candidate.stale:
                raise _error("SOURCE_CHANGED", "Phương án cũ cần tạo lại theo hợp đồng mới.")
            existing_user_selected = (
                list(row.feasibility["_user_selected_step_keys"])
                if isinstance(row.feasibility, dict)
                and isinstance(row.feasibility.get("_user_selected_step_keys"), list)
                and row.feasibility["_user_selected_step_keys"]
                else None
            )
            row.previous_snapshot = _make_undo_snapshot(row)
            updated = tentative.model_copy(update={"can_undo": True})
            for name, value in _candidate_values(
                updated,
                new_micro_tasks,
                user_selected_step_keys=(
                    list(selected) if existing_user_selected is not None else None
                ),
                decomposition_metadata=row.feasibility,
            ).items():
                setattr(row, name, value)
            await db.flush()
            draft_row, current = await _read_draft(db, user_id, draft.draft_id)
            if (
                current.candidate_ref is not None
                and current.candidate_ref.candidate_id == candidate_id
            ):
                await _update_draft(
                    db,
                    draft_row,
                    current.model_copy(
                        update={
                            "candidate_ref": CandidateRef(
                                candidate_id=candidate_id, review_revision=updated.review_revision
                            )
                        }
                    ),
                )
            _record(
                db,
                user_id,
                idempotency_key,
                digest,
                "patch_candidate",
                updated,
                candidate_id=candidate_id,
            )
        return updated

    await db.rollback()
    async with db.begin():
        await _lock_user(db, user_id)
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return PlanCandidate.model_validate(_candidate_payload(saved))
        row, draft, candidate = await _read_candidate(db, user_id, candidate_id)
        _require_draft(
            draft, candidate.source_summary_revision, candidate.source_planning_input_revision
        )
        if payload.expected_review_revision != candidate.review_revision:
            raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")
        source = await get_sources_fn()(
            db,
            user_id,
            draft,
            candidate.planning_horizon,
            context_ref=candidate.source_revisions.calendar_context,
        )
        if source.revisions != candidate.source_revisions:
            raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã đổi; cần tạo phương án mới.")
        if candidate.stale:
            raise _error("SOURCE_CHANGED", "Phương án cũ cần tạo lại theo hợp đồng mới.")
        try:
            steps, micro_tasks, step_micro_updates, _ = _apply_structural_step_ops(
                list(candidate.steps),
                _micro_tasks(row),
                edits,
                default_buffer=source.preferences.buffer_multiplier,
            )
            sessions = list(candidate.sessions)
            if step_micro_updates:
                first_session_by_step: dict[str, str] = {}
                for sess in sorted(sessions, key=lambda item: item.scheduled_start):
                    first_session_by_step.setdefault(sess.client_step_key, sess.client_session_key)
                sessions = [
                    item.model_copy(
                        update={"micro_task_text": step_micro_updates[item.client_step_key]}
                    )
                    if (
                        item.client_step_key in step_micro_updates
                        and first_session_by_step.get(item.client_step_key)
                        == item.client_session_key
                    )
                    else item
                    for item in sessions
                ]
            sessions = _apply_session_edits(sessions, edits.sessions, micro_tasks)
            updated = PlanCandidate.model_validate(
                {
                    **candidate.model_dump(),
                    "steps": steps,
                    "sessions": sessions,
                    "review_revision": candidate.review_revision + 1,
                }
            )
        except ValidationError as exc:
            raise _invalid(
                "Giá trị sửa không hợp lệ hoặc thời lượng phiên không khớp.", "edits"
            ) from exc
        # Kiểm lại lịch cụ thể, không suy khả thi chỉ từ tổng phút.
        updated = _review_feasibility(updated, source)
        existing_user_selected = (
            list(row.feasibility["_user_selected_step_keys"])
            if isinstance(row.feasibility, dict)
            and isinstance(row.feasibility.get("_user_selected_step_keys"), list)
            and row.feasibility["_user_selected_step_keys"]
            else None
        )
        row.previous_snapshot = _make_undo_snapshot(row)
        updated = updated.model_copy(update={"can_undo": True})
        for name, value in _candidate_values(
            updated,
            micro_tasks,
            user_selected_step_keys=existing_user_selected,
            decomposition_metadata=row.feasibility,
        ).items():
            setattr(row, name, value)
        await db.flush()
        draft_row, current = await _read_draft(db, user_id, draft.draft_id)
        if current.candidate_ref is not None and current.candidate_ref.candidate_id == candidate_id:
            await _update_draft(
                db,
                draft_row,
                current.model_copy(
                    update={
                        "candidate_ref": CandidateRef(
                            candidate_id=candidate_id, review_revision=updated.review_revision
                        )
                    }
                ),
            )
        _record(
            db,
            user_id,
            idempotency_key,
            digest,
            "patch_candidate",
            updated,
            candidate_id=candidate_id,
        )
    return updated


async def undo_candidate_edit(
    *,
    user_id: str,
    candidate_id: str,
    idempotency_key: str,
    payload: UndoCandidateRequest,
    db: AsyncSession,
) -> PlanCandidate:
    """Hoàn tác 1 bước chỉnh sửa gần nhất trên Candidate trước khi Confirm (UF2)."""
    digest = _hash("undo_candidate", candidate_id, payload.model_dump(mode="json"))
    await db.rollback()
    async with db.begin():
        await _lock_user(db, user_id)
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return PlanCandidate.model_validate(_candidate_payload(saved))
        row, draft, candidate = await _read_candidate(db, user_id, candidate_id)
        _require_draft(
            draft, candidate.source_summary_revision, candidate.source_planning_input_revision
        )
        if payload.expected_review_revision != row.review_revision:
            raise _error("REVISION_CONFLICT", "Phiên bản phương án đã thay đổi.")
        if row.previous_snapshot is None:
            raise _error(
                "UNDO_UNAVAILABLE",
                "Không còn thao tác chỉnh sửa nào để hoàn tác.",
                409,
                "review_candidate",
            )
        source = await get_sources_fn()(
            db,
            user_id,
            draft,
            candidate.planning_horizon,
            context_ref=candidate.source_revisions.calendar_context,
        )
        if source.revisions != candidate.source_revisions:
            raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã đổi; cần tạo phương án mới.")
        if candidate.stale:
            raise _error("SOURCE_CHANGED", "Phương án cũ cần tạo lại theo hợp đồng mới.")

        snap = copy.deepcopy(row.previous_snapshot)
        snap_steps = snap["steps"]
        restored_micro_tasks = {
            item["client_step_key"]: item.get(
                "_micro_task_text", f"Chuẩn bị cho bước: {item['title']}"
            )
            for item in snap_steps
        }
        clean_steps = [
            _with_step_buffer_fields(
                CandidateStep.model_validate({k: v for k, v in item.items() if not k.startswith("_")})
            )
            for item in snap_steps
        ]
        clean_feasibility, restored_reasoning = _extract_feasibility_and_reasoning(
            snap["feasibility"]
        )
        restored = PlanCandidate.model_validate(
            {
                "candidate_id": str(row.id),
                "draft_id": draft.draft_id,
                "source_summary_revision": row.source_summary_revision,
                "source_planning_input_revision": row.source_planning_input_revision,
                "review_revision": candidate.review_revision + 1,
                "decomposition_state": snap["decomposition_state"],
                "unexpanded_scope": snap["unexpanded_scope"],
                "steps": clean_steps,
                "sessions": snap["sessions"],
                "planning_horizon": snap["planning_horizon"],
                "source_revisions": candidate.source_revisions.model_dump(mode="json"),
                "min_inter_session_gap_seconds": candidate.min_inter_session_gap_seconds,
                "feasibility": clean_feasibility,
                "stale": False,
                "can_undo": False,
                "user_step_proposal": candidate.user_step_proposal,
                "plan_reasoning": restored_reasoning,
                "decomposition_reused": candidate.decomposition_reused,
                "reused_from_candidate_id": candidate.reused_from_candidate_id,
            }
        )
        restored = _review_feasibility(restored, source)
        restored = restored.model_copy(update={"can_undo": False})
        restored_user_selected = (
            list(snap["feasibility"]["_user_selected_step_keys"])
            if isinstance(snap.get("feasibility"), dict)
            and isinstance(snap["feasibility"].get("_user_selected_step_keys"), list)
            and snap["feasibility"]["_user_selected_step_keys"]
            else None
        )
        row.previous_snapshot = None
        for name, value in _candidate_values(
            restored,
            restored_micro_tasks,
            user_selected_step_keys=restored_user_selected,
            decomposition_metadata=snap["feasibility"],
        ).items():
            setattr(row, name, value)
        await db.flush()
        draft_row, current = await _read_draft(db, user_id, draft.draft_id)
        if current.candidate_ref is not None and current.candidate_ref.candidate_id == candidate_id:
            await _update_draft(
                db,
                draft_row,
                current.model_copy(
                    update={
                        "candidate_ref": CandidateRef(
                            candidate_id=candidate_id, review_revision=restored.review_revision
                        )
                    }
                ),
            )
        _record(
            db,
            user_id,
            idempotency_key,
            digest,
            "undo_candidate",
            restored,
            candidate_id=candidate_id,
        )
    return restored

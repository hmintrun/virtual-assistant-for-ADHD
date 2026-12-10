"""Các luồng nghiệp vụ AI cấp cao cho UF1, UF2 và UF6."""

from __future__ import annotations

import asyncio
import io
import json
import logging
import time
from collections.abc import Awaitable, Callable, Sequence
from datetime import datetime
from typing import Any

from google.genai import types
from pydantic import BaseModel, Field

from app.schemas.availability import DraftAvailability
from app.schemas.common import TimeConstraint
from app.schemas.schedule import (
    LLMRescheduleEmpathyPayload,
    RescheduleEmpatheticResult,
)
from app.schemas.task import (
    AudioNativeExtractionPayload,
    CandidateAdjustmentResult,
    CandidateStepAdjustment,
    ExtractedTimeConstraint,
    LLMCandidateAdjustmentPayload,
    LLMPlanAdjustmentPayload,
    LLMSessionEnrichmentPayload,
    LLMStrictTaskDecompositionPayload,
    LLMTaskExtractionPayload,
    NLCandidateStepAdd,
    NLCandidateStepMerge,
    NLCandidateStepSplit,
    PlanAdjustmentResult,
    SessionEnrichmentResult,
    SplitSessionInputItem,
    StepPromptItem,
    TaskDecompositionResult,
    TaskExtractionResult,
)
from app.services.ai.errors import (
    AudioNativeDisabledError,
    _classify_provider_error,
    _NoEligibleProvider,
    _ProviderAttemptsExhausted,
    _UF1DeadlineExceeded,
)
from app.services.ai.fallbacks import AIFallbackBase
from app.services.ai.prompts import (
    UF1_AUDIO_NATIVE_SYSTEM_PROMPT,
    UF1_EXTRACTION_SYSTEM_PROMPT,
    UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT,
    UF2_DECOMPOSITION_SYSTEM_PROMPT,
    UF2_PLAN_ADJUSTMENT_SYSTEM_PROMPT,
    UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT,
    UF6_EMPATHETIC_SYSTEM_PROMPT,
)
from app.services.ai.sanitization import (
    _UF1_AUDIO_INLINE_MAX_BYTES,
    _UF1_AUDIO_NO_SPEECH_SENTINEL_RE,
    _is_degenerate_uf1_extraction,
    _normalize_audio_mime_type,
    _sanitize_audio_contextual_hints,
    sanitize_uf2_estimation_rationale,
)
from app.services.ai.uf1_guardrails import enforce_uf1_temporal_guardrails
from app.services.planning.complexity import (
    calibrate_decomposition_for_complexity,
    classify_task_complexity,
)
from app.utils.temporal_parser import TemporalAnchor, extract_temporal_anchors
from app.utils.vietnamese_itn import normalize_vietnamese_transcript

logger = logging.getLogger(__name__)


class _StepEstimationRationale(BaseModel):
    estimation_rationale: str | None = Field(
        default=None,
        description="Một câu tiếng Việt tối đa 160 ký tự giải thích cơ sở thời lượng gốc theo đầu ra.",
    )


class _NLCandidateStepAdd(NLCandidateStepAdd, _StepEstimationRationale):
    pass


class _NLCandidateStepMerge(NLCandidateStepMerge, _StepEstimationRationale):
    pass


class _NLCandidateStepSplit(NLCandidateStepSplit):
    new_steps: list[_NLCandidateStepAdd] = Field(  # ty: ignore[invalid-attribute-override]
        min_length=2, max_length=10
    )


class _UF2AdjustmentPayload(LLMCandidateAdjustmentPayload):
    """Wire schema nội bộ cho phần giải thích của các bước mới."""

    add_steps: list[_NLCandidateStepAdd] = Field(default_factory=list)  # ty: ignore[invalid-attribute-override]
    merge_steps: list[_NLCandidateStepMerge] = Field(default_factory=list)  # ty: ignore[invalid-attribute-override]
    split_steps: list[_NLCandidateStepSplit] = Field(default_factory=list)  # ty: ignore[invalid-attribute-override]


class _UF2AdjustmentResult(_UF2AdjustmentPayload, CandidateAdjustmentResult):
    pass


class AIWorkflowBase(AIFallbackBase):
    """Triển khai các hàm public LLM đa tầng cho Draft/Planning/Reschedule."""

    async def extract_task_intent(
        self,
        user_input: str,
        *,
        timezone: str = "Asia/Ho_Chi_Minh",
        busy_intervals: list[dict[str, str]] | None = None,
        previous_draft: LLMTaskExtractionPayload | dict[str, Any] | None = None,
        default_free_windows: list[dict[str, Any]] | None = None,
        locked_fields: list[str] | None = None,
        reference_now: datetime | None = None,
        followup_message: str | None = None,
        requested_edit_fields: tuple[str, ...] = (),
        needs_user_decision: bool = False,
        retrying_fallback_edit: bool = False,
        is_initial_turn: bool | None = None,
    ) -> TaskExtractionResult:
        """
        Trích xuất 4 trường bắt buộc ở UF1 (hỗ trợ hợp nhất `previous_draft` khi người dùng trả lời
        bổ sung) theo cơ chế Quality-First Hedged Execution + Python Temporal Verification.
        Lưu ý bảo mật: Tuyệt đối không đưa nội dung `user_input` vào log kỹ thuật.
        """
        parsed_draft: LLMTaskExtractionPayload | None = None
        if isinstance(previous_draft, LLMTaskExtractionPayload):
            parsed_draft = previous_draft
        elif isinstance(previous_draft, dict):
            parsed_draft = LLMTaskExtractionPayload.model_validate(previous_draft)

        cleaned_input = user_input.strip()
        current_dt = self._resolve_current_dt(timezone, reference_now)
        if not cleaned_input:
            return self._fallback_extract_task(
                "",
                previous_draft=parsed_draft,
                timezone=timezone,
                reference_now=current_dt,
            )

        anchors = extract_temporal_anchors(
            cleaned_input,
            reference_now=current_dt,
            timezone=timezone,
        )
        profile_anchors = (
            anchors
            if followup_message is None
            else extract_temporal_anchors(
                followup_message.strip(),
                reference_now=current_dt,
                timezone=timezone,
            )
        )

        context_payload: dict[str, Any] = {
            "current_datetime": current_dt.isoformat(),
            "user_timezone": timezone,
            "relative_calendar_anchor": self._build_relative_calendar_anchor(current_dt),
            "detected_temporal_anchors": [
                a.model_dump(mode="json", exclude_none=True) for a in anchors
            ],
            "previous_draft": (
                parsed_draft.model_dump(mode="json", exclude_none=True)
                if parsed_draft is not None
                else None
            ),
            "default_free_windows": default_free_windows or [],
            "busy_intervals_from_calendar": busy_intervals or [],
            "user_raw_input": cleaned_input,
        }
        if locked_fields:
            context_payload["locked_fields"] = list(locked_fields)
        user_prompt = json.dumps(context_payload, ensure_ascii=False, separators=(",", ":"))
        profile = self._extraction_profile(
            followup_message if followup_message is not None else cleaned_input,
            followup=followup_message is not None,
            edits_locked_field=bool(set(locked_fields or ()).intersection(requested_edit_fields)),
            needs_user_decision=needs_user_decision,
            retrying_fallback_edit=retrying_fallback_edit,
            anchor_count=len(profile_anchors),
        )
        started = time.perf_counter()

        try:
            llm_payload, winner_tier = await self._execute_hedged_structured(
                flow_name="UF1",
                system_prompt=UF1_EXTRACTION_SYSTEM_PROMPT,
                user_prompt=user_prompt,
                schema_cls=LLMTaskExtractionPayload,
                profile=profile,
                result_validator=lambda payload: not _is_degenerate_uf1_extraction(
                    payload, cleaned_input, parsed_draft
                ),
            )
            result = TaskExtractionResult(
                **llm_payload.model_dump(),
                generation_tier=winner_tier,
            )
            verified = self._enforce_uf1_temporal_guardrails(
                result,
                current_dt=current_dt,
                timezone=timezone,
                previous_time_constraint=(
                    parsed_draft.time_constraint if parsed_draft is not None else None
                ),
                user_input=cleaned_input,
                temporal_anchors=anchors,
                previous_draft=parsed_draft,
                followup_message=followup_message,
                followup_anchors=profile_anchors if followup_message is not None else None,
                is_initial_turn=is_initial_turn,
            )
            logger.info(
                "UF1 extraction tier=%s budget_s=%.2f latency_ms=%d",
                winner_tier,
                profile.hard_timeout,
                round((time.perf_counter() - started) * 1000),
            )
            return verified
        except Exception as exc:
            if isinstance(exc, _UF1DeadlineExceeded):
                reason = "deadline_exhausted"
            elif isinstance(exc, _NoEligibleProvider):
                reason = "no_eligible_provider"
            elif isinstance(exc, _ProviderAttemptsExhausted):
                reason = "provider_attempts_exhausted"
            else:
                reason = _classify_provider_error(exc)[0]
            logger.warning(
                "UF1 fallback reason=%s error=%s budget_s=%.2f latency_ms=%d",
                reason,
                type(exc).__name__,
                profile.hard_timeout,
                round((time.perf_counter() - started) * 1000),
            )
            return self._fallback_extract_task(
                cleaned_input,
                previous_draft=parsed_draft,
                timezone=timezone,
                reference_now=current_dt,
            )

    async def extract_task_intent_from_audio(
        self,
        audio: bytes,
        mime_type: str,
        *,
        timezone: str = "Asia/Ho_Chi_Minh",
        previous_draft: LLMTaskExtractionPayload | dict[str, Any] | None = None,
        default_free_windows: list[dict[str, Any]] | None = None,
        busy_intervals: list[dict[str, str]] | None = None,
        contextual_hints: list[str] | None = None,
        reference_now: datetime | None = None,
        followup_message: str | None = None,
        is_initial_turn: bool | None = None,
        locked_fields: list[str] | None = None,
    ) -> tuple[str, TaskExtractionResult]:
        """Trụ cột 1c: Trích xuất 1-Hop Audio-Native qua Gemini multimodal sau Feature Flag.

        Bắt buộc đi qua ITN + Mini-Duckling AST + 5 Universal Invariants (I1–I5) trước khi trả kết quả.
        Tuyệt đối không log nội dung audio, transcript, contextual_hints hay API keys.
        """
        if not self._settings.UF1_AUDIO_NATIVE_ENABLED:
            raise AudioNativeDisabledError(
                "Luồng UF1 1-Hop Audio-Native đang tắt (UF1_AUDIO_NATIVE_ENABLED=False)."
            )
        if not isinstance(audio, (bytes, bytearray, memoryview)) or len(audio) == 0:
            raise ValueError("audio payload must not be empty.")
        audio_bytes = bytes(audio)
        if len(audio_bytes) > self._settings.VOICE_MAX_AUDIO_BYTES:
            raise ValueError("Audio payload exceeds maximum size")
        norm_mime = _normalize_audio_mime_type(mime_type)

        client = self._get_gemini_client()
        if client is None:
            raise RuntimeError("Chưa cấu hình chứng thực Gemini cho luồng UF1 1-Hop Audio-Native.")

        parsed_draft: LLMTaskExtractionPayload | None = None
        if isinstance(previous_draft, LLMTaskExtractionPayload):
            parsed_draft = previous_draft
        elif isinstance(previous_draft, dict):
            parsed_draft = LLMTaskExtractionPayload.model_validate(previous_draft)

        current_dt = self._resolve_current_dt(timezone, reference_now)
        clean_hints = _sanitize_audio_contextual_hints(contextual_hints)
        clean_followup = (
            followup_message.strip()
            if isinstance(followup_message, str) and followup_message.strip()
            else None
        )
        context_payload: dict[str, Any] = {
            "current_datetime": current_dt.isoformat(),
            "user_timezone": timezone,
            "relative_calendar_anchor": self._build_relative_calendar_anchor(current_dt),
            "previous_draft": (
                parsed_draft.model_dump(mode="json", exclude_none=True)
                if parsed_draft is not None
                else None
            ),
            "default_free_windows": default_free_windows or [],
            "busy_intervals_from_calendar": busy_intervals or [],
            "contextual_hints": clean_hints,
            "followup_message": clean_followup,
        }
        if locked_fields:
            context_payload["locked_fields"] = list(locked_fields)
        context_json = json.dumps(context_payload, ensure_ascii=False, separators=(",", ":"))

        target_model = (
            self._settings.GEMINI_UF1_MODEL.strip() or self._settings.GEMINI_FLASH_MODEL.strip()
        )
        thinking_level = (
            types.ThinkingLevel.MINIMAL
            if ("flash-lite" in target_model.lower() or target_model == self._settings.GEMINI_UF1_MODEL.strip())
            else types.ThinkingLevel.LOW
        )
        timeout_s = self._extraction_profile(
            clean_followup or "",
            followup=clean_followup is not None,
        ).hard_timeout

        if not self._health.acquire_attempt("gemini", target_model):
            raise RuntimeError(f"Gemini ({target_model}) đang tạm ngưng (Circuit Breaker OPEN).")

        started = time.perf_counter()
        uploaded: Any = None
        try:
            if len(audio_bytes) <= _UF1_AUDIO_INLINE_MAX_BYTES:
                audio_part = types.Part.from_bytes(data=audio_bytes, mime_type=norm_mime)
            else:
                uploaded = await asyncio.wait_for(
                    client.aio.files.upload(
                        file=io.BytesIO(audio_bytes),
                        config={"mime_type": norm_mime},
                    ),
                    timeout=timeout_s,
                )
                uploaded_uri = getattr(uploaded, "uri", None)
                if not uploaded_uri:
                    raise RuntimeError("Gemini Files API did not return a valid file URI.")
                audio_part = types.Part.from_uri(
                    file_uri=uploaded_uri,
                    mime_type=getattr(uploaded, "mime_type", None) or norm_mime,
                )

            remaining_s = max(0.1, timeout_s - (time.perf_counter() - started))
            response = await asyncio.wait_for(
                client.aio.models.generate_content(
                    model=target_model,
                    contents=[audio_part, context_json],
                    config=types.GenerateContentConfig(
                        system_instruction=UF1_AUDIO_NATIVE_SYSTEM_PROMPT,
                        response_mime_type="application/json",
                        response_json_schema=AudioNativeExtractionPayload.model_json_schema(),
                        thinking_config=types.ThinkingConfig(thinking_level=thinking_level),
                    ),
                ),
                timeout=remaining_s,
            )
            raw_text = getattr(response, "text", None)
            if not isinstance(raw_text, str) or not raw_text.strip():
                raise ValueError(f"Gemini ({target_model}) trả về nội dung rỗng.")
            audio_payload = AudioNativeExtractionPayload.model_validate_json(raw_text)
            latency_ms = int((time.perf_counter() - started) * 1000)
            self._health.record_success("gemini", target_model, latency_ms=latency_ms)
        except asyncio.CancelledError:
            self._health.release_probe("gemini", target_model)
            raise
        except Exception as exc:
            latency_ms = int((time.perf_counter() - started) * 1000)
            self._health.record_failure("gemini", target_model, exc, latency_ms=latency_ms)
            raise
        finally:
            uploaded_name = getattr(uploaded, "name", None) if uploaded is not None else None
            if uploaded_name:
                try:
                    await asyncio.wait_for(
                        client.aio.files.delete(name=uploaded_name),
                        timeout=min(5.0, timeout_s),
                    )
                except Exception as del_exc:  # noqa: BLE001
                    logger.warning(
                        "Không xóa được file audio tạm trên Gemini (%s).",
                        type(del_exc).__name__,
                    )

        raw_transcript = audio_payload.verbatim_transcript.strip()
        if _UF1_AUDIO_NO_SPEECH_SENTINEL_RE.match(raw_transcript):
            raw_transcript = ""
        if not raw_transcript and audio_payload.content:
            candidate_content = audio_payload.content.strip()
            if not _UF1_AUDIO_NO_SPEECH_SENTINEL_RE.match(candidate_content):
                raw_transcript = candidate_content
        if not raw_transcript:
            raise ValueError("empty_transcript")

        normalized_transcript = normalize_vietnamese_transcript(raw_transcript).strip()
        if not normalized_transcript:
            raise ValueError("empty_transcript")

        anchors = extract_temporal_anchors(
            normalized_transcript,
            reference_now=current_dt,
            timezone=timezone,
        )
        followup_anchors: list[TemporalAnchor] | None = None
        normalized_followup: str | None = None
        if clean_followup is not None:
            normalized_followup = normalize_vietnamese_transcript(clean_followup).strip()
            followup_anchors = extract_temporal_anchors(
                normalized_followup,
                reference_now=current_dt,
                timezone=timezone,
            )

        raw_result = TaskExtractionResult(
            **audio_payload.model_dump(exclude={"verbatim_transcript"}),
            generation_tier="tier_1_gemini",
        )
        verified_result = self._enforce_uf1_temporal_guardrails(
            raw_result,
            current_dt=current_dt,
            timezone=timezone,
            previous_time_constraint=(
                parsed_draft.time_constraint if parsed_draft is not None else None
            ),
            user_input=normalized_transcript,
            temporal_anchors=anchors,
            previous_draft=parsed_draft,
            followup_message=normalized_followup,
            followup_anchors=followup_anchors,
            is_initial_turn=is_initial_turn,
        )
        logger.info(
            "UF1 audio-native extraction tier=tier_1_gemini budget_s=%.2f latency_ms=%d",
            timeout_s,
            round((time.perf_counter() - started) * 1000),
        )
        return normalized_transcript, verified_result

    async def extract_task_intent_with_audio_fallback(
        self,
        audio: bytes,
        mime_type: str,
        *,
        transcribe_fn: Callable[[bytes, str], Awaitable[str]],
        timezone: str = "Asia/Ho_Chi_Minh",
        busy_intervals: list[dict[str, str]] | None = None,
        previous_draft: LLMTaskExtractionPayload | dict[str, Any] | None = None,
        default_free_windows: list[dict[str, Any]] | None = None,
        locked_fields: list[str] | None = None,
        contextual_hints: list[str] | None = None,
        reference_now: datetime | None = None,
        followup_message: str | None = None,
        is_initial_turn: bool | None = None,
    ) -> tuple[str, TaskExtractionResult]:
        """Điều phối an toàn 1-Hop Audio-Native kèm fallback sạch sang 2-Hop (STT -> ITN -> LLM)."""
        if self._settings.UF1_AUDIO_NATIVE_ENABLED:
            try:
                return await self.extract_task_intent_from_audio(
                    audio,
                    mime_type,
                    timezone=timezone,
                    previous_draft=previous_draft,
                    default_free_windows=default_free_windows,
                    busy_intervals=busy_intervals,
                    contextual_hints=contextual_hints,
                    reference_now=reference_now,
                    followup_message=followup_message,
                    is_initial_turn=is_initial_turn,
                    locked_fields=locked_fields,
                )
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # noqa: BLE001
                logger.warning(
                    "UF1 1-Hop audio-native failed (category=%s, error=%s); falling back to 2-Hop.",
                    _classify_provider_error(exc)[0],
                    type(exc).__name__,
                )
        else:
            logger.warning(
                "UF1 1-Hop audio-native disabled (UF1_AUDIO_NATIVE_ENABLED=False); routing to 2-Hop."
            )

        raw_stt = await transcribe_fn(audio, mime_type)
        normalized_transcript = normalize_vietnamese_transcript(raw_stt or "").strip()
        normalized_followup = (
            normalize_vietnamese_transcript(followup_message).strip()
            if isinstance(followup_message, str) and followup_message.strip()
            else None
        )
        extracted = await self.extract_task_intent(
            normalized_transcript,
            timezone=timezone,
            busy_intervals=busy_intervals,
            previous_draft=previous_draft,
            default_free_windows=default_free_windows,
            locked_fields=locked_fields,
            reference_now=reference_now,
            followup_message=normalized_followup,
            is_initial_turn=is_initial_turn,
        )
        return normalized_transcript, extracted


    @classmethod
    def _enforce_uf1_temporal_guardrails(
        cls,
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
        return enforce_uf1_temporal_guardrails(
            result,
            current_dt=current_dt,
            timezone=timezone,
            previous_time_constraint=previous_time_constraint,
            user_input=user_input,
            temporal_anchors=temporal_anchors,
            previous_draft=previous_draft,
            followup_message=followup_message,
            followup_anchors=followup_anchors,
            is_initial_turn=is_initial_turn,
        )

    async def decompose_task(
        self,
        *,
        task_title: str,
        scope: str | None = None,
        goal: str | None = None,
        extra_requirements: list[str] | None = None,
        user_step_proposal: str | None = None,
        user_focus_duration: int = 25,
        planning_horizon_days: int = 14,
        total_project_days: int | None = None,
        total_free_hours: float | None = None,
    ) -> TaskDecompositionResult:
        """
        Sinh Default Decomposition Proposal ở UF2 kèm phân loại độ phức tạp & gắn mục tiêu (`goal`).
        Hỗ trợ `user_step_proposal` (O05) và hiệu chỉnh chống thổi phồng cho việc đơn giản.
        """
        cleaned_title = task_title.strip() or "Công việc cần thực hiện"
        cleaned_goal = goal.strip() if goal and goal.strip() else None
        cleaned_proposal = (
            user_step_proposal.strip()
            if user_step_proposal and user_step_proposal.strip()
            else None
        )
        eff_days = total_project_days if total_project_days is not None else planning_horizon_days
        eff_free_hours = float(total_free_hours) if total_free_hours is not None else 0.0
        complexity_profile = classify_task_complexity(
            task_title=cleaned_title,
            scope=scope,
            total_project_days=eff_days,
        )
        context_payload: dict[str, Any] = {
            "task_title": cleaned_title,
            "scope": scope,
            "goal": cleaned_goal,
            "complexity_tier": complexity_profile.tier,
            "recommended_step_range": [
                complexity_profile.min_steps,
                complexity_profile.max_steps,
            ],
            "recommended_total_minutes_range": [
                complexity_profile.target_total_minutes_min,
                complexity_profile.target_total_minutes_max,
            ],
            "extra_requirements": extra_requirements or [],
            "user_step_proposal": cleaned_proposal,
            "preferred_focus_duration_minutes": user_focus_duration,
            "planning_horizon_days": planning_horizon_days,
            "total_project_days": eff_days,
            "total_free_hours": eff_free_hours,
        }
        user_prompt = json.dumps(context_payload, ensure_ascii=False)

        try:
            llm_payload, winner_tier = await self._execute_hedged_structured(
                flow_name="UF2",
                system_prompt=UF2_DECOMPOSITION_SYSTEM_PROMPT,
                user_prompt=user_prompt,
                schema_cls=LLMStrictTaskDecompositionPayload,
                profile=self._decomposition_profile(
                    total_project_days=eff_days,
                    total_free_hours=eff_free_hours,
                ),
                force_minimal_thinking=(eff_days > 14),
            )
            if not llm_payload.requires_clarification and any(
                not step.expected_output or not step.expected_output.strip()
                for step in llm_payload.steps
            ):
                raise ValueError("AI decomposition is missing expected outputs")
            raw_result = TaskDecompositionResult(
                **llm_payload.model_dump(),
                generation_tier=winner_tier,
            )
            rationale_grounding = (
                cleaned_title, scope or "", cleaned_goal or "", cleaned_proposal or "",
                *(extra_requirements or []),
            )
            calibrated = calibrate_decomposition_for_complexity(
                raw_result,
                profile=complexity_profile,
                goal=cleaned_goal,
                user_step_proposal=cleaned_proposal,
                rationale_grounding=rationale_grounding,
            )
            return calibrated.model_copy(
                update={
                    "steps": [
                        step.model_copy(
                            update={
                                "complexity_tier": step.complexity_tier or complexity_profile.tier,
                                "estimation_rationale": sanitize_uf2_estimation_rationale(
                                    step.estimation_rationale,
                                    title=step.title,
                                    expected_output=step.expected_output or "",
                                    estimated_base_seconds=step.estimated_base_seconds,
                                    grounding=rationale_grounding,
                                ),
                            }
                        )
                        for step in calibrated.steps
                    ]
                }
            )
        except Exception as exc:
            logger.warning(
                "UF2 dùng phương án Python dự phòng do lỗi: %s",
                type(exc).__name__,
            )
            return self._fallback_decompose_task(
                cleaned_title,
                user_focus_duration=user_focus_duration,
                scope=scope,
                goal=cleaned_goal,
                user_step_proposal=cleaned_proposal,
                extra_requirements=extra_requirements,
                planning_horizon_days=planning_horizon_days,
                total_project_days=eff_days,
            )


    async def adjust_candidate_by_nl(
        self,
        user_instruction: str,
        *,
        current_steps: Sequence[BaseModel | dict[str, Any]],
        time_constraint: TimeConstraint | None = None,
        availability: DraftAvailability | None = None,
        unexpanded_scope: str | None = None,
    ) -> CandidateAdjustmentResult:
        """Hiểu edit keyed và thao tác cấu trúc Step của Candidate; không đổi nguồn Draft hoặc tạo lịch thay user."""
        instruction = user_instruction.strip()
        if not instruction:
            raise ValueError("user_instruction không được rỗng.")
        snapshots = [
            step.model_dump(mode="json") if isinstance(step, BaseModel) else dict(step)
            for step in current_steps
        ]
        keys = [step.get("client_step_key") for step in snapshots]
        if not snapshots or any(not isinstance(key, str) or not key.strip() for key in keys):
            raise ValueError("current_steps cần client keys hợp lệ.")
        if len(set(keys)) != len(keys):
            raise ValueError("Client Step key bị trùng.")
        current = {step["client_step_key"]: step for step in snapshots}
        context = {
            "user_instruction": instruction,
            "current_steps": snapshots,
            "time_constraint": time_constraint.model_dump(mode="json") if time_constraint else None,
            "availability": availability.model_dump(mode="json") if availability else None,
            "unexpanded_scope": unexpanded_scope,
        }
        try:
            payload, tier = await self._execute_hedged_structured(
                flow_name="UF2_Candidate_Adjust",
                system_prompt=UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT,
                user_prompt=json.dumps(context, ensure_ascii=False),
                schema_cls=_UF2AdjustmentPayload,
                profile=self._interactive_profile(),
            )
            effective_edits: list[CandidateStepAdjustment] = []
            if not payload.requires_clarification:
                edited_keys = [edit.client_step_key for edit in payload.step_edits]
                if len(set(edited_keys)) != len(edited_keys) or any(
                    key not in current for key in edited_keys
                ):
                    raise ValueError("AI trả key không có trong Candidate hoặc key trùng.")
                if len(set(payload.delete_step_keys)) != len(payload.delete_step_keys) or any(
                    key not in current for key in payload.delete_step_keys
                ):
                    raise ValueError("AI trả delete_step_keys không có trong Candidate hoặc trùng.")
                merge_keys = [
                    key for merge_op in payload.merge_steps for key in merge_op.source_step_keys
                ]
                if len(set(merge_keys)) != len(merge_keys) or any(
                    key not in current for key in merge_keys
                ):
                    raise ValueError("AI trả merge_steps chứa key không hợp lệ hoặc bị trùng.")
                split_keys = [split_op.source_step_key for split_op in payload.split_steps]
                if len(set(split_keys)) != len(split_keys) or any(
                    key not in current for key in split_keys
                ):
                    raise ValueError("AI trả split_steps chứa key không hợp lệ hoặc bị trùng.")

                edited_set = set(edited_keys)
                deleted_set = set(payload.delete_step_keys)
                merged_set = set(merge_keys)
                split_set = set(split_keys)
                combined_sets = edited_set | deleted_set | merged_set | split_set
                if (
                    len(edited_set) + len(deleted_set) + len(merged_set) + len(split_set)
                    != len(combined_sets)
                ):
                    raise ValueError("AI đề xuất nhiều thao tác xung đột trên cùng một bước.")

                projected_count = (
                    len(current)
                    + len(payload.add_steps)
                    - len(payload.delete_step_keys)
                    - sum(len(m.source_step_keys) - 1 for m in payload.merge_steps)
                    + sum(len(s.new_steps) - 1 for s in payload.split_steps)
                )
                if not 1 <= projected_count <= 20:
                    raise ValueError("Số lượng bước sau điều chỉnh phải nằm trong khoảng 1..20.")

                for edit in payload.step_edits:
                    edit_dump = edit.model_dump(exclude_none=True)
                    changed_fields = {
                        field: value
                        for field, value in edit_dump.items()
                        if field not in {"client_step_key", "estimated_minutes"}
                        and current[edit.client_step_key].get(field) != value
                    }
                    if changed_fields:
                        effective_edits.append(
                            CandidateStepAdjustment(
                                client_step_key=edit.client_step_key, **changed_fields
                            )
                        )
            values = payload.model_dump()
            values["step_edits"] = effective_edits
            return _UF2AdjustmentResult(**values, generation_tier=tier)
        except Exception as exc:
            logger.warning("UF2 Candidate edit chưa hợp lệ: %s", type(exc).__name__)
            fallback = self._fallback_adjust_candidate_by_nl(instruction, snapshots)
            if fallback is not None:
                return fallback
            raise TimeoutError(
                "AI Candidate adjustment unavailable; keep the current plan"
            ) from exc


    async def enrich_split_sessions(
        self,
        split_sessions: Sequence[SplitSessionInputItem | dict[str, Any]],
        *,
        task_title: str | None = None,
    ) -> SessionEnrichmentResult:
        """
        Làm giàu ngữ nghĩa (`title`, `session_goal`, `expected_output`, `micro_task_text`) cho các
        phiên của Step tách >= 2 phiên theo Khung thời gian C (3.0s).
        - Nếu `split_sessions` rỗng: trả kết quả rỗng ngay (0ms, không gọi provider).
        - Nếu LLM khớp một phần key: giữ kết quả AI cho key khớp và điền fallback cho key thiếu.
        - Nếu 0 key khớp, timeout hoặc lỗi: trả toàn bộ fallback Python (`tier_3_rule_based`).
        """
        if not split_sessions:
            return SessionEnrichmentResult(sessions=[], generation_tier="tier_3_rule_based")

        validated = self._validate_split_session_inputs(split_sessions)
        cleaned_title = (task_title or "").strip() or None
        context_payload: dict[str, Any] = {
            "task_title": cleaned_title,
            "sessions": [item.model_dump(mode="json") for item in validated],
        }
        try:
            llm_payload, winner_tier = await self._execute_hedged_structured(
                flow_name="UF2_Enrich",
                system_prompt=UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT,
                user_prompt=json.dumps(context_payload, ensure_ascii=False),
                schema_cls=LLMSessionEnrichmentPayload,
                profile=self._session_enrichment_profile(),
                force_minimal_thinking=True,
            )
            input_keys = [item.client_session_key for item in validated]
            input_key_set = set(input_keys)
            valid_map = {
                enriched.client_session_key: enriched
                for enriched in llm_payload.sessions
                if enriched.client_session_key in input_key_set
            }
            if len(valid_map) == len(validated):
                return SessionEnrichmentResult(
                    sessions=[valid_map[key] for key in input_keys],
                    generation_tier=winner_tier,
                )
            if valid_map:
                fallback_map = {
                    fb.client_session_key: fb
                    for fb in self._fallback_enrich_split_sessions(validated).sessions
                }
                return SessionEnrichmentResult(
                    sessions=[valid_map.get(key) or fallback_map[key] for key in input_keys],
                    generation_tier=winner_tier,
                )
            logger.warning("UF2_Enrich không khớp client_session_key nào; dùng Python fallback.")
            return self._fallback_enrich_split_sessions(validated)
        except Exception as exc:
            logger.warning(
                "UF2_Enrich dùng phương án Python dự phòng do lỗi: %s",
                type(exc).__name__,
            )
            return self._fallback_enrich_split_sessions(validated)

    async def adjust_plan_by_nl(
        self,
        user_instruction: str,
        *,
        current_steps: Sequence[StepPromptItem | dict[str, Any]],
        current_deadline: datetime | None = None,
        current_free_slots: Sequence[str] | None = None,
        busy_intervals: Sequence[dict[str, str]] | None = None,
        timezone: str = "Asia/Ho_Chi_Minh",
        reference_now: datetime | None = None,
    ) -> PlanAdjustmentResult:
        """
        [DEPRECATED - Legacy UF2 path; active production flow uses adjust_candidate_by_nl]

        Phân tích yêu cầu chỉnh sửa kế hoạch bằng ngôn ngữ tự nhiên ở UF2 Bước 4.
        Chỉ trích xuất thay đổi ngữ nghĩa (bước làm, giờ rảnh mở thêm/gỡ bỏ, deadline mới);
        100% phép toán xếp lại phiên và kiểm tra khả thi do `scheduler_engine.py` thực hiện.
        """
        validated_steps = [
            s if isinstance(s, StepPromptItem) else StepPromptItem.model_validate(s)
            for s in current_steps
        ]
        if not validated_steps:
            raise ValueError("current_steps không được rỗng khi điều chỉnh kế hoạch UF2.")

        cleaned_instruction = user_instruction.strip()
        if not cleaned_instruction:
            return self._fallback_adjust_plan(validated_steps)

        current_dt = self._resolve_current_dt(timezone, reference_now)
        context_payload: dict[str, Any] = {
            "current_datetime": current_dt.isoformat(),
            "user_timezone": timezone,
            "current_steps": [s.model_dump(mode="json") for s in validated_steps],
            "current_deadline": current_deadline.isoformat() if current_deadline else None,
            "current_free_slots": current_free_slots or [],
            "busy_intervals_read_only": busy_intervals or [],
            "user_instruction": cleaned_instruction,
        }
        user_prompt = json.dumps(context_payload, ensure_ascii=False)

        try:
            llm_payload, winner_tier = await self._execute_hedged_structured(
                flow_name="UF2_Adjust",
                system_prompt=UF2_PLAN_ADJUSTMENT_SYSTEM_PROMPT,
                user_prompt=user_prompt,
                schema_cls=LLMPlanAdjustmentPayload,
                profile=self._interactive_profile(),
            )
            result = PlanAdjustmentResult(
                **llm_payload.model_dump(),
                generation_tier=winner_tier,
            )
            if result.updated_deadline is not None:
                norm_dl = self._normalize_dt_for_compare(result.updated_deadline, current_dt)
                if norm_dl <= current_dt:
                    return result.model_copy(
                        update={
                            "updated_deadline": None,
                            "requires_clarification": True,
                            "clarification_question": (
                                "Hạn chót mới bạn vừa nêu đang nằm ở quá khứ, bạn chọn lại thời điểm trong tương lai giúp mình nhé?"
                            ),
                        }
                    )
            return result
        except Exception as exc:
            logger.warning(
                "UF2_Adjust chuyển sang Tier 3 Rule-based do lỗi: %s",
                type(exc).__name__,
            )
            return self._fallback_adjust_plan(validated_steps)


    async def generate_reschedule_empathy(
        self,
        trigger_reason: str,
        *,
        task_title: str | None = None,
        proposal_available: bool = False,
        deficit_minutes: int | None = None,
    ) -> RescheduleEmpatheticResult:
        """Sinh câu giải thích dời lịch ấm áp, không phán xét ở UF6 từ danh sách câu đã kiểm chứng."""
        _ = task_title  # Giữ tham số tương thích ngược, không gửi task_title thô lên LLM.
        notes, tip = self._reschedule_copy(
            trigger_reason,
            proposal_available,
            deficit_minutes=deficit_minutes,
        )
        context_payload: dict[str, Any] = {
            "allowed_notes": notes,
            "allowed_tip": tip,
        }
        user_prompt = json.dumps(context_payload, ensure_ascii=False)

        try:
            llm_payload, winner_tier = await self._execute_hedged_structured(
                flow_name="UF6",
                system_prompt=UF6_EMPATHETIC_SYSTEM_PROMPT,
                user_prompt=user_prompt,
                schema_cls=LLMRescheduleEmpathyPayload,
                profile=self._interactive_profile(),
            )
            if (
                llm_payload.empathetic_note not in notes
                or llm_payload.encouragement_tip not in (None, tip)
            ):
                raise ValueError(
                    "LLM trả về nội dung nằm ngoài danh sách allowed_notes/allowed_tip đã kiểm chứng."
                )
            return RescheduleEmpatheticResult(
                **llm_payload.model_dump(),
                generation_tier=winner_tier,
            )
        except Exception as exc:
            logger.warning(
                "UF6 chuyển sang Tier 3 Rule-based do lỗi: %s",
                type(exc).__name__,
            )
            return self._fallback_reschedule_empathy(
                trigger_reason,
                proposal_available=proposal_available,
                deficit_minutes=deficit_minutes,
            )

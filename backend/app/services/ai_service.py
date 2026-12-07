"""Facade tương thích ngược cho AIService; mã nguồn chi tiết nằm trong `app.services.ai`."""

from __future__ import annotations

import asyncio as asyncio
from datetime import datetime as datetime

from app.schemas.task import TaskExtractionResult as TaskExtractionResult
from app.services.ai.errors import (
    AudioNativeDisabledError as AudioNativeDisabledError,
)
from app.services.ai.errors import (
    ExecutionTimingProfile as ExecutionTimingProfile,
)
from app.services.ai.errors import (
    _NoEligibleProvider as _NoEligibleProvider,
)
from app.services.ai.errors import (
    _ProviderAttemptsExhausted as _ProviderAttemptsExhausted,
)
from app.services.ai.errors import (
    _UF1DeadlineExceeded as _UF1DeadlineExceeded,
)
from app.services.ai.health import (
    ModelHealthRecord as ModelHealthRecord,
)
from app.services.ai.health import (
    ProviderHealthTracker as ProviderHealthTracker,
)
from app.services.ai.prompts import (
    UF1_AUDIO_NATIVE_SYSTEM_PROMPT as UF1_AUDIO_NATIVE_SYSTEM_PROMPT,
)
from app.services.ai.prompts import (
    UF1_EXTRACTION_SYSTEM_PROMPT as UF1_EXTRACTION_SYSTEM_PROMPT,
)
from app.services.ai.prompts import (
    UF1_FALLBACK_NOTICE as UF1_FALLBACK_NOTICE,
)
from app.services.ai.prompts import (
    UF1_FALLBACK_QUESTIONS as UF1_FALLBACK_QUESTIONS,
)
from app.services.ai.prompts import (
    UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT as UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT,
)
from app.services.ai.prompts import (
    UF2_DECOMPOSITION_SYSTEM_PROMPT as UF2_DECOMPOSITION_SYSTEM_PROMPT,
)

# [DEPRECATED - Legacy UF2 prompt retained for semantic regression checks]
from app.services.ai.prompts import (
    UF2_PLAN_ADJUSTMENT_SYSTEM_PROMPT as UF2_PLAN_ADJUSTMENT_SYSTEM_PROMPT,
)
from app.services.ai.prompts import (
    UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT as UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT,
)
from app.services.ai.prompts import (
    UF6_EMPATHETIC_SYSTEM_PROMPT as UF6_EMPATHETIC_SYSTEM_PROMPT,
)
from app.services.ai.sanitization import (
    _UF1_AUDIO_INLINE_MAX_BYTES as _UF1_AUDIO_INLINE_MAX_BYTES,
)
from app.services.ai.sanitization import (
    _is_degenerate_uf1_extraction as _is_degenerate_uf1_extraction,
)
from app.services.ai.sanitization import (
    _is_predominantly_english as _is_predominantly_english,
)
from app.services.ai.sanitization import (
    _requests_default_availability as _requests_default_availability,
)
from app.services.ai.temporal_anchoring import (
    _ABANDONED_REPAIR_PIVOT_RE as _ABANDONED_REPAIR_PIVOT_RE,
)
from app.services.ai.temporal_anchoring import (
    _filter_abandoned_temporal_anchors as _filter_abandoned_temporal_anchors,
)
from app.services.ai.temporal_anchoring import (
    _is_deadline_or_busy_only_anchor as _is_deadline_or_busy_only_anchor,
)
from app.services.ai.workflows import AIWorkflowBase


class AIService(AIWorkflowBase):
    """Điều phối gọi LLM theo kiến trúc Quality-First Warm Backup + Cross-Provider Fallback."""


ai_service = AIService()

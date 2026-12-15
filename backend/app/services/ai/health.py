"""Circuit breaker & bộ đếm trạng thái sức khỏe theo từng provider/model."""

from __future__ import annotations

import logging
import time
from dataclasses import dataclass
from datetime import UTC
from typing import Any, Literal

from pydantic import BaseModel

from app.services.ai._facade import datetime_cls
from app.services.ai.errors import (
    CircuitState,
    ErrorCategory,
    _classify_provider_error,
    _extract_error_http_status,
)

logger = logging.getLogger(__name__)

@dataclass(slots=True)
class ModelHealthRecord:
    """Trạng thái sức khỏe và Circuit Breaker của một model AI."""

    provider: Literal["gemini", "groq"]
    model: str
    state: CircuitState = "closed"
    consecutive_failures: int = 0
    open_until: float | None = None
    probe_in_flight: bool = False
    last_checked_at: str | None = None
    last_latency_ms: int | None = None
    last_error_type: str | None = None
    last_error_category: ErrorCategory | None = None


class _ProbePingSchema(BaseModel):
    """Schema tối giản cho active probe kiểm tra provider còn hoạt động."""

    ok: bool = True


class ProviderHealthTracker:
    """Theo dõi trạng thái sức khỏe từng `(provider, model)` với Circuit Breaker trong RAM."""

    def __init__(
        self,
        *,
        failure_threshold: int = 2,
        cooldown_seconds: float = 30.0,
        auth_cooldown_seconds: float = 120.0,
    ) -> None:
        self._failure_threshold = max(1, failure_threshold)
        self._cooldown_seconds = max(0.05, cooldown_seconds)
        self._auth_cooldown_seconds = max(0.05, auth_cooldown_seconds)
        self._records: dict[tuple[str, str], ModelHealthRecord] = {}

    def _get_or_create(self, provider: Literal["gemini", "groq"], model: str) -> ModelHealthRecord:
        key = (provider, model)
        rec = self._records.get(key)
        if rec is None:
            rec = ModelHealthRecord(provider=provider, model=model)
            self._records[key] = rec
        return rec

    def can_attempt(self, provider: Literal["gemini", "groq"], model: str) -> bool:
        """Đọc nhanh (<0.01ms) xem model có khả dụng hay đang bị ngắt cầu dao (không đổi state)."""
        rec = self._records.get((provider, model))
        if rec is None or rec.state == "closed":
            return True

        now = time.monotonic()
        if rec.state == "open":
            return rec.open_until is not None and now >= rec.open_until

        return not rec.probe_in_flight

    def acquire_attempt(self, provider: Literal["gemini", "groq"], model: str) -> bool:
        """Kiểm tra và giữ slot thăm dò nếu đang ở trạng thái `half_open`."""
        rec = self._records.get((provider, model))
        if rec is None or rec.state == "closed":
            return True

        now = time.monotonic()
        if rec.state == "open":
            if rec.open_until is not None and now >= rec.open_until:
                rec.state = "half_open"
                rec.probe_in_flight = True
                return True
            return False

        if not rec.probe_in_flight:
            rec.probe_in_flight = True
            return True
        return False

    # Giữ alias ngắn gọn để bên ngoài kiểm tra nhanh
    is_model_available = can_attempt

    def release_probe(self, provider: Literal["gemini", "groq"], model: str) -> None:
        """Giải phóng cờ thăm dò khi request `half_open` bị hủy do nhánh khác thắng."""
        rec = self._records.get((provider, model))
        if rec is not None:
            rec.probe_in_flight = False

    def record_success(
        self,
        provider: Literal["gemini", "groq"],
        model: str,
        *,
        latency_ms: int | None = None,
    ) -> None:
        rec = self._get_or_create(provider, model)
        rec.state = "closed"
        rec.consecutive_failures = 0
        rec.open_until = None
        rec.probe_in_flight = False
        rec.last_checked_at = datetime_cls().now(UTC).isoformat()
        rec.last_latency_ms = latency_ms
        rec.last_error_type = None
        rec.last_error_category = None

    def record_failure(
        self,
        provider: Literal["gemini", "groq"],
        model: str,
        exc: BaseException,
        *,
        latency_ms: int | None = None,
        failure_threshold_override: int | None = None,
        cooldown_override: float | None = None,
    ) -> tuple[ErrorCategory, bool]:
        """Ghi nhận lỗi provider; bỏ qua `CancelledError` vì đó là hủy tác vụ sau khi có winner."""
        category, retryable, explicit_cooldown = _classify_provider_error(exc)
        rec = self._get_or_create(provider, model)
        if category == "client":
            rec.probe_in_flight = False
            logger.warning(
                "AI %s (%s) từ chối yêu cầu LLM với HTTP %s (%s).",
                provider,
                model,
                _extract_error_http_status(exc),
                type(exc).__name__,
            )
            return category, retryable

        was_half_open = rec.state == "half_open"
        rec.consecutive_failures += 1
        rec.probe_in_flight = False
        rec.last_checked_at = datetime_cls().now(UTC).isoformat()
        rec.last_latency_ms = latency_ms
        rec.last_error_type = type(exc).__name__
        rec.last_error_category = category

        threshold = (
            max(1, failure_threshold_override)
            if failure_threshold_override is not None
            else self._failure_threshold
        )
        should_open = (
            was_half_open
            or category == "auth"
            or (category == "rate_limit" and explicit_cooldown is not None)
            or rec.consecutive_failures >= threshold
        )
        if should_open:
            cooldown = (
                self._auth_cooldown_seconds
                if category == "auth"
                else (
                    min(60.0, max(1.0, explicit_cooldown))
                    if explicit_cooldown is not None
                    else (
                        max(0.05, cooldown_override)
                        if cooldown_override is not None
                        else self._cooldown_seconds
                    )
                )
            )
            rec.state = "open"
            rec.open_until = time.monotonic() + cooldown

        return category, retryable

    def reset(
        self,
        provider: Literal["gemini", "groq"] | None = None,
        model: str | None = None,
    ) -> None:
        if provider is None and model is None:
            self._records.clear()
            return
        for key in list(self._records):
            if (provider is None or key[0] == provider) and (model is None or key[1] == model):
                del self._records[key]

    def snapshot(self) -> dict[str, dict[str, Any]]:
        """Trả về ảnh chụp trạng thái sức khỏe từng `(provider, model)` để theo dõi/giám sát."""
        now = time.monotonic()
        out: dict[str, dict[str, Any]] = {}
        for (provider, model), rec in self._records.items():
            remaining = (
                round(max(0.0, rec.open_until - now), 3)
                if rec.state == "open" and rec.open_until is not None
                else 0.0
            )
            effective_state: CircuitState = (
                "half_open"
                if rec.state == "open" and rec.open_until is not None and now >= rec.open_until
                else rec.state
            )
            out[f"{provider}:{model}"] = {
                "provider": provider,
                "model": model,
                "state": effective_state,
                "healthy": effective_state != "open",
                "consecutive_failures": rec.consecutive_failures,
                "cooldown_remaining_s": remaining,
                "last_checked_at": rec.last_checked_at,
                "last_latency_ms": rec.last_latency_ms,
                "last_error_type": rec.last_error_type,
                "last_error_category": rec.last_error_category,
            }
        return out

"""Ngoại lệ, profile timeout và phân loại lỗi provider cho AIService."""

from __future__ import annotations

import logging
import re
from typing import Literal, NamedTuple, TypeVar

from pydantic import BaseModel

logger = logging.getLogger(__name__)

SchemaT = TypeVar("SchemaT", bound=BaseModel)

_CLOUD_PLATFORM_SCOPES = ["https://www.googleapis.com/auth/cloud-platform"]



class ExecutionTimingProfile(NamedTuple):
    """Cấu hình các mốc thời gian (giây) cho bộ điều phối Quality-First Hedged Execution."""

    hard_timeout: float
    primary_priority_until: float
    warm_backup_at: float
    groq_hedge_at: float | None


class _UF1DeadlineExceeded(TimeoutError):
    """The UF1 request budget expired independently of the provider's timeout."""


class _NoEligibleProvider(RuntimeError):
    """None of the configured models can accept a request right now."""


class _ProviderAttemptsExhausted(RuntimeError):
    """The available branches ended without a usable response."""


class AudioNativeDisabledError(RuntimeError):
    """Ném ra khi gọi luồng 1-Hop Audio-Native UF1 trong khi UF1_AUDIO_NATIVE_ENABLED đang tắt."""


CircuitState = Literal["closed", "open", "half_open"]
ErrorCategory = Literal["auth", "rate_limit", "timeout", "transient", "client"]


_RETRY_AFTER_SEC_RE = re.compile(r"try again in\s+(\d+(?:\.\d+)?)s", re.IGNORECASE)
_RETRY_AFTER_MS_RE = re.compile(r"try again in\s+(\d+(?:\.\d+)?)ms", re.IGNORECASE)


def _extract_error_http_status(exc: BaseException) -> int | None:
    for attr in ("status_code", "code"):
        val = getattr(exc, attr, None)
        if isinstance(val, int):
            return val
    return None


def _extract_retry_after_s(exc: BaseException) -> float | None:
    msg = str(exc)
    if m := _RETRY_AFTER_SEC_RE.search(msg):
        return float(m.group(1))
    if m_ms := _RETRY_AFTER_MS_RE.search(msg):
        return float(m_ms.group(1)) / 1000.0
    return None


def _classify_provider_error(exc: BaseException) -> tuple[ErrorCategory, bool, float | None]:
    """
    Phân loại lỗi gọi AI thành `(category, retryable, explicit_cooldown_s)`:
    - `auth`: Lỗi khóa/quyền (401/403/PermissionError) -> KHÔNG retry, mở cầu dao ngay.
    - `rate_limit`: 429 / hết TPM-OTPM -> KHÔNG retry cùng model, nhảy model/tầng khác.
    - `timeout`: Timeout / 504 -> KHÔNG retry khi quá hạn.
    - `client`: Lỗi 4xx của request -> chỉ chuyển tầng cho request này.
    - `transient`: Lỗi mạng, 500/502/503, JSON/schema lỗi nhất thời -> CHO PHÉP retry nếu còn ngân sách.
    """
    status = _extract_error_http_status(exc)
    type_name = type(exc).__name__.lower()
    msg = str(exc).lower()

    if (
        status in (401, 403)
        or isinstance(exc, PermissionError)
        or "permission" in type_name
        or "authentication" in type_name
        or "unauthorized" in msg
        or "forbidden" in msg
        or "api key not valid" in msg
        or "invalid api key" in msg
        or "invalid key" in msg
        or "invalid_api_key" in msg
    ):
        return "auth", False, None

    if (
        status == 429
        or "ratelimit" in type_name
        or "rate limit" in msg
        or "rate_limit" in msg
        or "resource_exhausted" in msg
    ):
        return "rate_limit", False, _extract_retry_after_s(exc)

    if (
        status == 504
        or isinstance(exc, TimeoutError)
        or "timeout" in type_name
        or "deadline_exceeded" in msg
    ):
        return "timeout", False, None

    if status is not None and 400 <= status < 500:
        return "client", False, None

    return "transient", True, None

"""Khởi tạo client Gemini/Groq, gọi structured LLM có retry và health probe."""

from __future__ import annotations

import asyncio
import json
import logging
import time
from collections.abc import Awaitable
from datetime import UTC
from typing import Any

from google import genai
from google.genai import types
from google.oauth2 import service_account
from groq import AsyncGroq

from app.core.config import Settings, settings
from app.schemas.task import LLMSessionEnrichmentPayload
from app.services.ai._facade import datetime_cls
from app.services.ai.errors import (
    _CLOUD_PLATFORM_SCOPES,
    SchemaT,
    _classify_provider_error,
    _extract_error_http_status,
    _extract_retry_after_s,
)
from app.services.ai.health import ProviderHealthTracker, _ProbePingSchema

logger = logging.getLogger(__name__)


def _gemini_response_schema(schema_cls: type[SchemaT]) -> dict[str, Any]:
    schema = schema_cls.model_json_schema()
    if schema_cls is not LLMSessionEnrichmentPayload:
        return schema

    # Gemini compiles its response schema into a grammar. Python still validates
    # the returned JSON against the full model, including length and extra fields.
    nodes = [schema]
    while nodes:
        node = nodes.pop()
        for keyword in (
            "title", "description", "default", "maxItems", "minLength",
            "maxLength", "additionalProperties",
        ):
            node.pop(keyword, None)
        for name_map in ("properties", "$defs"):
            nodes.extend(node.get(name_map, {}).values())
        items = node.get("items")
        if isinstance(items, dict):
            nodes.append(items)
    schema["required"] = ["sessions"]
    return schema


class AIProviderBase:
    """Lớp nền quản lý chứng thực, client LLM và trạng thái sức khỏe provider."""

    def __init__(
        self,
        app_settings: Settings | None = None,
        *,
        failure_threshold: int = 2,
        cooldown_seconds: float = 30.0,
        auth_cooldown_seconds: float = 120.0,
        max_transient_retries: int = 1,
        min_retry_budget_seconds: float = 1.2,
        retry_backoff_seconds: float = 0.08,
    ) -> None:
        self._settings = app_settings or settings
        self._gemini_client: genai.Client | None = None
        self._groq_client: AsyncGroq | None = None
        self._cancelling_provider_tasks: set[asyncio.Task[Any]] = set()
        self._health = ProviderHealthTracker(
            failure_threshold=failure_threshold,
            cooldown_seconds=cooldown_seconds,
            auth_cooldown_seconds=auth_cooldown_seconds,
        )
        self._max_transient_retries = max(0, max_transient_retries)
        self._min_retry_budget_seconds = max(0.0, min_retry_budget_seconds)
        self._retry_backoff_seconds = max(0.0, retry_backoff_seconds)

    @property
    def health(self) -> ProviderHealthTracker:
        """Truy cập bộ theo dõi trạng thái sức khỏe provider/model."""
        return self._health


    def _get_gemini_client(self) -> genai.Client | None:
        """
        Khởi tạo lười (lazy-init) Gemini Client với retry=1 để lỗi là nhảy tầng tức thì:
        - Ưu tiên 1: Chuỗi `GEMINI_API_KEY` trên cổng Gemini Developer API.
        - Dự phòng phụ: File JSON Service Account nếu được cấu hình rõ ràng.
        """
        if self._gemini_client is not None:
            return self._gemini_client

        http_opts = types.HttpOptions(
            retry_options=types.HttpRetryOptions(attempts=1),
        )

        if self._settings.has_gemini_key:
            self._gemini_client = genai.Client(
                api_key=self._settings.GEMINI_API_KEY,
                http_options=http_opts,
            )
            return self._gemini_client

        cred_file = self._settings.resolved_google_credentials_file
        if cred_file is not None:
            try:
                raw_meta = json.loads(cred_file.read_text(encoding="utf-8"))
                project_id = (
                    self._settings.GOOGLE_CLOUD_PROJECT.strip()
                    or str(raw_meta.get("project_id", "")).strip()
                )
                if project_id:
                    sa_creds = service_account.Credentials.from_service_account_file(
                        str(cred_file),
                        scopes=_CLOUD_PLATFORM_SCOPES,
                    )
                    self._gemini_client = genai.Client(
                        enterprise=True,
                        credentials=sa_creds,
                        project=project_id,
                        location=self._settings.GOOGLE_CLOUD_LOCATION,
                        http_options=http_opts,
                    )
                    return self._gemini_client
            except Exception as exc:
                logger.warning(
                    "Không thể nạp Service Account (%s).",
                    type(exc).__name__,
                )

        return None

    def _get_groq_client(self) -> AsyncGroq | None:
        """Khởi tạo lười (lazy-init) AsyncGroq Client với max_retries=0 để không ngâm lỗi ngầm."""
        if not self._settings.has_groq_key:
            return None
        if self._groq_client is None:
            self._groq_client = AsyncGroq(
                api_key=self._settings.GROQ_API_KEY,
                max_retries=0,
            )
        return self._groq_client


    async def _call_gemini_structured(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        schema_cls: type[SchemaT],
        model_name: str | None = None,
        thinking_level: types.ThinkingLevel = types.ThinkingLevel.LOW,
    ) -> SchemaT:
        """Gọi Gemini đơn lượt (generate_content) với JSON Schema nghiêm ngặt và không lưu trữ trạng thái."""
        client = self._get_gemini_client()
        if client is None:
            raise RuntimeError(
                "Chưa cấu hình chứng thực Gemini (GEMINI_API_KEY)."
            )

        target_model = model_name or self._settings.GEMINI_FLASH_MODEL
        response = await client.aio.models.generate_content(
            model=target_model,
            contents=user_prompt,
            config=types.GenerateContentConfig(
                system_instruction=system_prompt,
                response_mime_type="application/json",
                response_json_schema=_gemini_response_schema(schema_cls),
                thinking_config=types.ThinkingConfig(thinking_level=thinking_level),
            ),
        )
        raw_text = getattr(response, "text", None)
        if not isinstance(raw_text, str) or not raw_text.strip():
            raise ValueError(f"Gemini ({target_model}) trả về nội dung rỗng.")
        return schema_cls.model_validate_json(raw_text)

    def _eligible_groq_models(self, *, allow_secondary: bool = True) -> list[str]:
        candidates = [self._settings.GROQ_FALLBACK_MODEL.strip()]
        secondary = self._settings.GROQ_SECONDARY_FALLBACK_MODEL.strip()
        if allow_secondary and secondary and secondary not in candidates:
            candidates.append(secondary)
        return [m for m in candidates if m]

    async def _invoke_gemini_with_retry(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        schema_cls: type[SchemaT],
        model_name: str,
        thinking_level: types.ThinkingLevel,
        deadline: float,
        allow_retry: bool,
        max_retries_override: int | None = None,
        fast_retry_max_elapsed_s: float | None = None,
        fast_retry_delay_s: float | None = None,
        min_retry_budget_override_s: float | None = None,
    ) -> SchemaT:
        """Gọi Gemini có ghi nhận sức khỏe Circuit Breaker và micro-retry theo ngân sách thời gian."""
        loop = asyncio.get_running_loop()
        if not self._health.acquire_attempt("gemini", model_name):
            raise RuntimeError(f"Gemini ({model_name}) đang tạm ngưng (Circuit Breaker OPEN).")

        rec = self._health._records.get(("gemini", model_name))
        is_half_open = rec is not None and rec.state == "half_open"
        effective_retries = (
            self._max_transient_retries
            if max_retries_override is None
            else min(self._max_transient_retries, max_retries_override)
        )
        max_attempts = 1 + (effective_retries if (allow_retry and not is_half_open) else 0)
        min_budget = (
            min_retry_budget_override_s
            if min_retry_budget_override_s is not None
            else self._min_retry_budget_seconds
        )
        retry_delay = (
            fast_retry_delay_s if fast_retry_delay_s is not None else self._retry_backoff_seconds
        )

        for attempt in range(1, max_attempts + 1):
            t_call = time.perf_counter()
            try:
                result = await self._call_gemini_structured(
                    system_prompt=system_prompt,
                    user_prompt=user_prompt,
                    schema_cls=schema_cls,
                    model_name=model_name,
                    thinking_level=thinking_level,
                )
                latency_ms = int((time.perf_counter() - t_call) * 1000)
                self._health.record_success("gemini", model_name, latency_ms=latency_ms)
                return result
            except asyncio.CancelledError:
                self._health.release_probe("gemini", model_name)
                raise
            except Exception as exc:
                call_elapsed = time.perf_counter() - t_call
                latency_ms = int(call_elapsed * 1000)
                category, retryable, _ = _classify_provider_error(exc)
                remaining = deadline - loop.time()
                within_fast_window = (
                    fast_retry_max_elapsed_s is None or call_elapsed < fast_retry_max_elapsed_s
                )
                will_retry = (
                    attempt < max_attempts
                    and category == "transient"
                    and retryable
                    and within_fast_window
                    and remaining >= min_budget
                )
                if will_retry:
                    logger.warning(
                        "Gemini (%s) lỗi %s (%s); retry lần %d (còn %.2fs).",
                        model_name,
                        category,
                        type(exc).__name__,
                        attempt,
                        remaining,
                    )
                    if retry_delay > 0:
                        await asyncio.sleep(min(retry_delay, max(0.0, remaining)))
                    continue
                self._health.record_failure(
                    "gemini", model_name, exc, latency_ms=latency_ms
                )
                raise

        raise RuntimeError(f"Gemini ({model_name}) thất bại.")

    async def _call_groq_structured(
        self,
        *,
        system_prompt: str,
        user_prompt: str,
        schema_cls: type[SchemaT],
        allow_secondary: bool = True,
        deadline: float | None = None,
        allow_retry: bool = False,
        active_model_ref: list[str] | None = None,
    ) -> SchemaT:
        """
        Tầng 2: Dự phòng qua Groq Cloud (`qwen/qwen3.8-27b`).
        Tự động kiểm tra trạng thái sức khỏe từng model, chuyển qua GPT-OSS khi cần
        và retry lỗi tạm thời nếu còn ngân sách thời gian.
        """
        client = self._get_groq_client()
        if client is None:
            raise RuntimeError("GROQ_API_KEY chưa được cấu hình.")

        schema_json = json.dumps(
            schema_cls.model_json_schema(), ensure_ascii=False, separators=(",", ":")
        )
        strict_system_prompt = (
            f"{system_prompt}\n\n"
            "BẮT BUỘC chỉ trả về duy nhất một đối tượng JSON hợp lệ khớp chính xác với JSON Schema sau "
            f"(không bọc markdown): {schema_json}"
        )

        eligible = self._eligible_groq_models(allow_secondary=allow_secondary)
        available_models = [m for m in eligible if self._health.can_attempt("groq", m)]
        if not available_models and not allow_secondary:
            primary_groq = self._settings.GROQ_FALLBACK_MODEL.strip()
            rec = self._health._records.get(("groq", primary_groq))
            secondary = self._settings.GROQ_SECONDARY_FALLBACK_MODEL.strip()
            if (
                rec is not None
                and rec.last_error_category == "rate_limit"
                and "ratelimit" in (rec.last_error_type or "").lower()
                and secondary
                and self._health.can_attempt("groq", secondary)
            ):
                available_models = [secondary]
        if not available_models:
            raise RuntimeError("Toàn bộ model Groq đang tạm ngưng (Circuit Breaker OPEN).")

        loop = asyncio.get_running_loop()
        last_exc: Exception | None = None
        idx = 0
        while idx < len(available_models):
            groq_model = available_models[idx]
            idx += 1
            if not self._health.acquire_attempt("groq", groq_model):
                continue
            is_last_model = idx == len(available_models)
            max_attempts = 1 + (
                self._max_transient_retries if (allow_retry and is_last_model) else 0
            )
            for attempt in range(1, max_attempts + 1):
                t_call = time.perf_counter()
                if active_model_ref is not None:
                    active_model_ref[:] = [groq_model]
                try:
                    create_kwargs: dict[str, Any] = {
                        "model": groq_model,
                        "messages": [
                            {"role": "system", "content": strict_system_prompt},
                            {"role": "user", "content": user_prompt},
                        ],
                        "response_format": {"type": "json_object"},
                        "temperature": 0.2,
                    }
                    if "gpt-oss" in groq_model.lower():
                        create_kwargs["reasoning_effort"] = "low"
                    if deadline is not None:
                        create_kwargs["timeout"] = max(1.0, deadline - loop.time())
                    completion = await client.chat.completions.create(**create_kwargs)
                    content = completion.choices[0].message.content
                    if not content:
                        raise ValueError(f"Groq ({groq_model}) trả về message content rỗng.")
                    parsed = schema_cls.model_validate_json(content)
                    latency_ms = int((time.perf_counter() - t_call) * 1000)
                    self._health.record_success("groq", groq_model, latency_ms=latency_ms)
                    if active_model_ref is not None:
                        active_model_ref.clear()
                    return parsed
                except asyncio.CancelledError:
                    if active_model_ref is not None:
                        active_model_ref.clear()
                    self._health.release_probe("groq", groq_model)
                    raise
                except Exception as exc:
                    last_exc = exc
                    if active_model_ref is not None:
                        active_model_ref.clear()
                    latency_ms = int((time.perf_counter() - t_call) * 1000)
                    category, retryable = self._health.record_failure(
                        "groq", groq_model, exc, latency_ms=latency_ms
                    )
                    logger.warning(
                        "Groq model '%s' thất bại (%s / %s).",
                        groq_model,
                        category,
                        type(exc).__name__,
                    )
                    rec_after = self._health._records.get(("groq", groq_model))
                    is_sdk_rate_limit = (
                        _extract_error_http_status(exc) == 429
                        or "ratelimit" in type(exc).__name__.lower()
                        or _extract_retry_after_s(exc) is not None
                    )
                    if (
                        not allow_secondary
                        and category == "rate_limit"
                        and (
                            is_sdk_rate_limit
                            or (
                                rec_after is not None
                                and rec_after.consecutive_failures
                                < self._health._failure_threshold
                            )
                        )
                    ):
                        secondary = self._settings.GROQ_SECONDARY_FALLBACK_MODEL.strip()
                        if (
                            secondary
                            and secondary not in available_models
                            and self._health.can_attempt("groq", secondary)
                        ):
                            available_models.append(secondary)
                            break
                    remaining = (deadline - loop.time()) if deadline is not None else 0.0
                    if (
                        attempt < max_attempts
                        and retryable
                        and remaining >= self._min_retry_budget_seconds
                    ):
                        if self._retry_backoff_seconds > 0:
                            await asyncio.sleep(
                                min(self._retry_backoff_seconds, max(0.0, remaining))
                            )
                        continue
                    break

        raise last_exc or RuntimeError("Không có model Groq khả dụng.")

    async def check_providers_status(
        self,
        *,
        probe_live: bool = False,
        timeout_seconds: float = 3.0,
    ) -> dict[str, Any]:
        """
        Kiểm tra trạng thái sức khỏe các provider/model trước khi gọi:
        - `probe_live=False`: đọc tức thì (<1ms) từ Circuit Breaker trong RAM + cấu hình auth.
        - `probe_live=True`: chủ động gửi ping nhẹ song song (trong `timeout_seconds`) để
          kiểm tra sống/chết thật của từng model và cập nhật ngay vào Circuit Breaker.
        """
        has_gemini = self._get_gemini_client() is not None
        has_groq = self._get_groq_client() is not None

        gemini_models = list(
            dict.fromkeys(
                m.strip()
                for m in (
                    self._settings.GEMINI_UF1_MODEL,
                    self._settings.GEMINI_UF1_BACKUP_MODEL,
                    self._settings.GEMINI_FLASH_MODEL,
                    self._settings.GEMINI_BACKUP_MODEL,
                )
                if m and m.strip()
            )
        )
        groq_models = list(
            dict.fromkeys(
                m.strip()
                for m in (
                    self._settings.GROQ_FALLBACK_MODEL,
                    self._settings.GROQ_SECONDARY_FALLBACK_MODEL,
                )
                if m and m.strip()
            )
        )

        if probe_live:
            probe_tasks: list[Awaitable[None]] = []

            async def _probe_gemini(model_name: str) -> None:
                t_call = time.perf_counter()
                probe_thinking = (
                    types.ThinkingLevel.MINIMAL
                    if "flash-lite" in model_name.lower()
                    else types.ThinkingLevel.LOW
                )
                try:
                    await asyncio.wait_for(
                        self._call_gemini_structured(
                            system_prompt='Trả về đúng JSON {"ok": true}.',
                            user_prompt="ping",
                            schema_cls=_ProbePingSchema,
                            model_name=model_name,
                            thinking_level=probe_thinking,
                        ),
                        timeout=timeout_seconds,
                    )
                    self._health.record_success(
                        "gemini", model_name, latency_ms=int((time.perf_counter() - t_call) * 1000)
                    )
                except Exception as exc:  # noqa: BLE001
                    self._health.record_failure(
                        "gemini",
                        model_name,
                        exc,
                        latency_ms=int((time.perf_counter() - t_call) * 1000),
                    )

            async def _probe_groq(model_name: str) -> None:
                groq_client = self._get_groq_client()
                if groq_client is None:
                    return
                t_call = time.perf_counter()
                try:
                    completion = await asyncio.wait_for(
                        groq_client.chat.completions.create(
                            model=model_name,
                            messages=[{"role": "user", "content": 'Return JSON {"ok": true}'}],
                            response_format={"type": "json_object"},
                            max_tokens=256,
                            temperature=0.0,
                        ),
                        timeout=timeout_seconds,
                    )
                    content = completion.choices[0].message.content
                    if not content:
                        raise ValueError(f"Groq ({model_name}) probe trả rỗng.")
                    _ProbePingSchema.model_validate_json(content)
                    self._health.record_success(
                        "groq", model_name, latency_ms=int((time.perf_counter() - t_call) * 1000)
                    )
                except Exception as exc:  # noqa: BLE001
                    self._health.record_failure(
                        "groq",
                        model_name,
                        exc,
                        latency_ms=int((time.perf_counter() - t_call) * 1000),
                    )

            if has_gemini:
                probe_tasks.extend(_probe_gemini(m) for m in gemini_models)
            if has_groq:
                probe_tasks.extend(_probe_groq(m) for m in groq_models)
            if probe_tasks:
                await asyncio.gather(*probe_tasks, return_exceptions=True)

        snapshots = self._health.snapshot()
        providers: dict[str, dict[str, Any]] = {}
        for provider_name, models, configured in (
            ("gemini", gemini_models, has_gemini),
            ("groq", groq_models, has_groq),
        ):
            for model_name in models:
                key = f"{provider_name}:{model_name}"
                snap = snapshots.get(key)
                if not configured:
                    providers[key] = {
                        "provider": provider_name,
                        "model": model_name,
                        "configured": False,
                        "state": "unconfigured",
                        "healthy": False,
                        "consecutive_failures": 0,
                        "cooldown_remaining_s": 0.0,
                        "last_checked_at": None,
                        "last_latency_ms": None,
                        "last_error_type": None,
                        "last_error_category": None,
                    }
                elif snap is not None:
                    providers[key] = {"configured": True, **snap}
                else:
                    providers[key] = {
                        "provider": provider_name,
                        "model": model_name,
                        "configured": True,
                        "state": "closed",
                        "healthy": True,
                        "consecutive_failures": 0,
                        "cooldown_remaining_s": 0.0,
                        "last_checked_at": None,
                        "last_latency_ms": None,
                        "last_error_type": None,
                        "last_error_category": None,
                    }

        return {
            "checked_at": datetime_cls().now(UTC).isoformat(),
            "probe_live": probe_live,
            "any_provider_available": any(v["healthy"] for v in providers.values()),
            "providers": providers,
        }

"""Điều phối Hedged Requests đa tầng (Warm Backup + Cross-Provider Failover)."""

from __future__ import annotations

import asyncio
import logging
from collections.abc import Callable
from typing import Any

from google.genai import types

from app.schemas.task import (
    GenerationTier,
)
from app.services.ai._facade import asyncio_mod
from app.services.ai.errors import (
    ExecutionTimingProfile,
    SchemaT,
    _NoEligibleProvider,
    _ProviderAttemptsExhausted,
    _UF1DeadlineExceeded,
)
from app.services.ai.providers import AIProviderBase
from app.services.ai.sanitization import (
    _TIER3_NON_WEEKDAY_ORDINAL_RE,
    _UF1_CORRECTION_RE,
    _UF1_DEFAULT_SCHED_RE,
    _UF1_EXCEPTION_RE,
    _UF1_FOLLOWUP_FIELDS,
    _UF1_RELATIVE_DATE_RE,
    _UF1_TIME_RANGE_RE,
    _UF1_WEEKDAY_RE,
)

logger = logging.getLogger(__name__)

class AIHedgingBase(AIProviderBase):
    """Lớp điều phối profile thời gian và hedged execution giữa Gemini/Groq."""

    def _cancel_provider_task(self, task: asyncio.Task[Any]) -> None:
        if not task.done():
            # Việc dọn kết nối của SDK không được trì hoãn kết quả trả về cho người dùng.
            self._cancelling_provider_tasks.add(task)
            task.add_done_callback(self._finish_provider_task)
            task.cancel()
        else:
            self._finish_provider_task(task)

    def _finish_provider_task(self, task: asyncio.Task[Any]) -> None:
        self._cancelling_provider_tasks.discard(task)
        if not task.cancelled():
            task.exception()


    def _extraction_profile(
        self,
        text: str = "",
        *,
        followup: bool = False,
        edits_locked_field: bool = False,
        needs_user_decision: bool = False,
        retrying_fallback_edit: bool = False,
        anchor_count: int = 0,
    ) -> ExecutionTimingProfile:
        """Budget semantic work from the current turn and cap every provider at the same deadline.

        ``needs_user_decision`` được giữ tương thích chữ ký cho ``draft_service`` nhưng cố ý
        không cộng thêm ngân sách để lượt chưa chốt phạm vi đơn thuần vẫn giữ mốc cơ sở 6.0s.
        """
        _ = needs_user_decision
        hard = self._settings.AI_UF1_TIMEOUT_SECONDS
        if self._settings.AI_UF1_ADAPTIVE_TIMEOUT_ENABLED and hard >= 1.0:
            spans = len(_UF1_TIME_RANGE_RE.findall(text))
            exceptions = len(_UF1_EXCEPTION_RE.findall(text))
            relative_dates = len(_UF1_RELATIVE_DATE_RE.findall(text))
            cleaned_text = _TIER3_NON_WEEKDAY_ORDINAL_RE.sub(" ", text)
            weekdays = len(_UF1_WEEKDAY_RE.findall(cleaned_text))
            has_default_sched = bool(_UF1_DEFAULT_SCHED_RE.search(text))
            if (
                edits_locked_field
                or spans >= 3
                or exceptions >= 2
                or (exceptions and spans >= 2)
                or weekdays >= 3
                or anchor_count >= 3
            ):
                hard = min(15.0, hard + 4.0)
            elif (
                retrying_fallback_edit
                or spans >= 2
                or relative_dates >= 2
                or (relative_dates and spans)
                or weekdays >= 2
                or (weekdays >= 1 and (relative_dates or spans or exceptions))
                or anchor_count >= 2
                or has_default_sched
                or _UF1_CORRECTION_RE.search(text)
                or (followup and sum(bool(pattern.search(text)) for pattern in _UF1_FOLLOWUP_FIELDS) >= 2)
            ):
                hard = min(15.0, hard + 2.0)
        fast_fail = self._settings.AI_UF1_GROQ_FAST_FAIL_SECONDS
        groq_hedge_at = fast_fail if (fast_fail >= 1.0 and hard - fast_fail >= 1.0) else None
        priority = min(hard, self._settings.AI_UF1_PRIMARY_PRIORITY_SECONDS)
        uf1_backup = self._settings.GEMINI_UF1_BACKUP_MODEL.strip()
        uf1_primary = self._settings.GEMINI_UF1_MODEL.strip()
        warm_backup_at = (
            min(hard, self._settings.AI_WARM_BACKUP_DELAY_SECONDS)
            if (uf1_backup and uf1_backup != uf1_primary)
            else hard
        )
        return ExecutionTimingProfile(hard, priority, warm_backup_at, groq_hedge_at=groq_hedge_at)

    def _interactive_profile(self) -> ExecutionTimingProfile:
        """Khung thời gian A cho chỉnh kế hoạch bằng ngôn ngữ tự nhiên và UF6."""
        hard = self._settings.AI_TIMEOUT_SECONDS
        return ExecutionTimingProfile(
            hard_timeout=hard,
            primary_priority_until=min(hard, self._settings.AI_PRIMARY_PRIORITY_SECONDS),
            warm_backup_at=min(hard, self._settings.AI_WARM_BACKUP_DELAY_SECONDS),
            groq_hedge_at=min(hard, self._settings.AI_GROQ_HEDGE_DELAY_SECONDS),
        )

    def _decomposition_profile(
        self,
        *,
        total_project_days: int = 14,
        total_free_hours: float = 0.0,
    ) -> ExecutionTimingProfile:
        """Khung thời gian B 3 bậc theo quy mô công việc (RISK-UF2-03)."""
        base_hard = self._settings.AI_UF2_TIMEOUT_SECONDS
        if base_hard < 1.0 or (total_project_days <= 14 and total_free_hours <= 20.0):
            return ExecutionTimingProfile(
                hard_timeout=base_hard,
                primary_priority_until=min(base_hard, self._settings.AI_UF2_PRIMARY_PRIORITY_SECONDS),
                warm_backup_at=min(base_hard, self._settings.AI_UF2_WARM_BACKUP_DELAY_SECONDS),
                groq_hedge_at=min(base_hard, self._settings.AI_UF2_GROQ_HEDGE_DELAY_SECONDS),
            )
        if total_project_days >= 46 or total_free_hours > 60.0:
            hard = min(25.0, max(base_hard, 20.0))
            return ExecutionTimingProfile(
                hard_timeout=hard,
                primary_priority_until=min(hard, 7.0),
                warm_backup_at=min(hard, 3.0),
                groq_hedge_at=min(hard, 6.5),
            )
        hard = min(25.0, max(base_hard, 14.0))
        return ExecutionTimingProfile(
            hard_timeout=hard,
            primary_priority_until=min(hard, 5.5),
            warm_backup_at=min(hard, 2.5),
            groq_hedge_at=min(hard, 5.5),
        )

    def _session_enrichment_profile(self) -> ExecutionTimingProfile:
        """Khung thời gian C cho làm giàu ngữ nghĩa từng phiên (UF2 Nhịp 1B)."""
        hard = self._settings.AI_UF2_ENRICH_TIMEOUT_SECONDS
        return ExecutionTimingProfile(
            hard_timeout=hard,
            primary_priority_until=min(hard, self._settings.AI_UF2_ENRICH_PRIMARY_PRIORITY_SECONDS),
            warm_backup_at=min(hard, self._settings.AI_UF2_ENRICH_WARM_BACKUP_DELAY_SECONDS),
            groq_hedge_at=min(hard, self._settings.AI_UF2_ENRICH_GROQ_HEDGE_DELAY_SECONDS),
        )


    async def _execute_hedged_structured(
        self,
        *,
        flow_name: str,
        system_prompt: str,
        user_prompt: str,
        schema_cls: type[SchemaT],
        profile: ExecutionTimingProfile,
        force_minimal_thinking: bool = False,
        result_validator: Callable[[SchemaT], bool] | None = None,
    ) -> tuple[SchemaT, GenerationTier]:
        """
        UF1 chạy Gemini và có thể hedge sang Groq trong cùng ngân sách.
        Các luồng còn lại dùng điều phối ưu tiên chất lượng:
        0. Pre-check Circuit Breaker (<0.01ms): bỏ qua model/provider đang OPEN để không chờ vô ích.
        1. `0.0s`: Chạy Primary. Nếu xong trước `primary_priority_until` -> nhận ngay.
        2. `warm_backup_at`: Khởi chạy ngầm Warm Backup lưu sẵn vào RAM.
        3. `groq_hedge_at` (hoặc nhảy ngay khi Google lỗi/OPEN): Gọi chéo hãng sang Groq.
        4. Budget-aware micro-retry khi nhánh cuối gặp lỗi thoáng qua mà vẫn còn đủ thời gian.
        5. `hard_timeout`: Ngắt cứng toàn bộ để trả về Tầng 3 (Python Rule-based Fallback).
        """
        loop = asyncio.get_running_loop()
        t0 = loop.time()
        deadline = t0 + profile.hard_timeout
        priority_deadline = min(deadline, t0 + profile.primary_priority_until)
        is_uf1 = flow_name == "UF1"
        groq_hedge_at = profile.groq_hedge_at

        has_gemini_client = self._get_gemini_client() is not None
        has_groq_client = self._get_groq_client() is not None

        primary_model = (
            self._settings.GEMINI_UF1_MODEL if is_uf1 else self._settings.GEMINI_FLASH_MODEL
        ).strip()
        backup_model = (
            self._settings.GEMINI_UF1_BACKUP_MODEL if is_uf1 else self._settings.GEMINI_BACKUP_MODEL
        ).strip()

        primary_available = (
            has_gemini_client
            and bool(primary_model)
            and self._health.can_attempt("gemini", primary_model)
        )
        can_use_backup = (
            has_gemini_client
            and bool(backup_model and backup_model != primary_model)
            and self._health.can_attempt("gemini", backup_model)
        )
        eligible_groq = self._eligible_groq_models(allow_secondary=not is_uf1)
        if is_uf1:
            primary_groq = self._settings.GROQ_FALLBACK_MODEL.strip()
            secondary_groq = self._settings.GROQ_SECONDARY_FALLBACK_MODEL.strip()
            rec_groq = self._health._records.get(("groq", primary_groq))
            if (
                not any(self._health.can_attempt("groq", m) for m in eligible_groq)
                and rec_groq is not None
                and rec_groq.last_error_category == "rate_limit"
                and "ratelimit" in (rec_groq.last_error_type or "").lower()
                and secondary_groq
                and secondary_groq not in eligible_groq
                and self._health.can_attempt("groq", secondary_groq)
            ):
                eligible_groq = [*eligible_groq, secondary_groq]
        has_groq = has_groq_client and any(
            self._health.can_attempt("groq", m) for m in eligible_groq
        )

        # Trường hợp cả Gemini lẫn Groq đều không có chứng thực hoặc đang OPEN toàn bộ -> thoát ngay <1ms
        if not primary_available and not can_use_backup and not has_groq:
            raise _NoEligibleProvider(
                f"{flow_name}: Toàn bộ provider AI chưa cấu hình hoặc đang tạm ngưng (Circuit Breaker OPEN)."
            )

        uf1_timeout_threshold = max(4, self._health._failure_threshold * 2) if is_uf1 else None
        uf1_timeout_cooldown = min(15.0, self._health._cooldown_seconds) if is_uf1 else None

        def _record_groq_timeout(active_model_ref: list[str]) -> None:
            targets = active_model_ref or [
                gm for gm in eligible_groq if self._health.can_attempt("groq", gm)
            ]
            for gm in targets:
                self._health.record_failure(
                    "groq",
                    gm,
                    TimeoutError(f"{flow_name} timeout"),
                    failure_threshold_override=uf1_timeout_threshold,
                    cooldown_override=uf1_timeout_cooldown,
                )

        # Không có Gemini khả dụng (chưa cấu hình hoặc cả Primary+Backup đều OPEN) -> chạy thẳng Groq ở 0.0s
        if not primary_available and not can_use_backup:
            groq_only_active_model: list[str] = []
            groq_only = asyncio.create_task(
                self._call_groq_structured(
                    system_prompt=system_prompt,
                    user_prompt=user_prompt,
                    schema_cls=schema_cls,
                    allow_secondary=not is_uf1,
                    deadline=deadline,
                    allow_retry=True,
                    active_model_ref=groq_only_active_model,
                )
            )
            try:
                await asyncio_mod().wait({groq_only}, timeout=max(0.0, deadline - loop.time()))
                if (
                    groq_only.done()
                    and not groq_only.cancelled()
                    and groq_only.exception() is None
                ):
                    groq_only_res = groq_only.result()
                    if result_validator is not None and not result_validator(groq_only_res):
                        raise ValueError("Degenerate structured extraction output")
                    return groq_only_res, "tier_2_groq"
                if groq_only.done() and loop.time() < deadline:
                    return groq_only.result(), "tier_2_groq"
                if not groq_only.done():
                    _record_groq_timeout(groq_only_active_model)
                if is_uf1:
                    raise _UF1DeadlineExceeded(f"UF1 vượt trần {profile.hard_timeout}s.")
                raise TimeoutError(f"{flow_name} vượt trần thời gian xử lý ({profile.hard_timeout}s).")
            finally:
                self._cancel_provider_task(groq_only)

        primary_thinking_level = (
            types.ThinkingLevel.MINIMAL
            if force_minimal_thinking or is_uf1 or "flash-lite" in primary_model.lower()
            else types.ThinkingLevel.LOW
        )
        primary_task: asyncio.Task[SchemaT] | None = None
        primary_failed = not primary_available
        if primary_available:
            # UF1 bật 1x Same-Tier Fast Retry (delay 0.2s) khi lỗi transient nhanh (<1.5s) và còn >=2.0s;
            # hoặc retry chuẩn khi không còn fallback nào khác cho luồng này.
            uf1_fast_retry = is_uf1 and (can_use_backup or has_groq)
            primary_allow_retry = is_uf1 or (not can_use_backup and not has_groq)
            primary_task = asyncio.create_task(
                self._invoke_gemini_with_retry(
                    system_prompt=system_prompt,
                    user_prompt=user_prompt,
                    schema_cls=schema_cls,
                    model_name=primary_model,
                    thinking_level=primary_thinking_level,
                    deadline=deadline,
                    allow_retry=primary_allow_retry,
                    max_retries_override=1 if uf1_fast_retry else None,
                    fast_retry_max_elapsed_s=1.5 if uf1_fast_retry else None,
                    fast_retry_delay_s=0.2 if uf1_fast_retry else None,
                    min_retry_budget_override_s=2.0 if uf1_fast_retry else None,
                )
            )

        backup_task: asyncio.Task[SchemaT] | None = None
        groq_task: asyncio.Task[SchemaT] | None = None
        groq_active_model: list[str] = []

        backup_harvested = False
        groq_harvested = False
        warm_result: tuple[SchemaT, GenerationTier] | None = None

        def _start_backup() -> None:
            nonlocal backup_task
            if backup_task is None and can_use_backup:
                backup_task = asyncio.create_task(
                    self._invoke_gemini_with_retry(
                        system_prompt=system_prompt,
                        user_prompt=user_prompt,
                        schema_cls=schema_cls,
                        model_name=backup_model,
                        thinking_level=types.ThinkingLevel.MINIMAL,
                        deadline=deadline,
                        allow_retry=(primary_failed and not has_groq),
                    )
                )

        def _start_groq(*, from_hedge: bool = False) -> None:
            nonlocal groq_task
            if (
                is_uf1
                and not from_hedge
                and self._settings.AI_UF1_GROQ_FAST_FAIL_SECONDS > 0
                and loop.time() > min(deadline, t0 + self._settings.AI_UF1_GROQ_FAST_FAIL_SECONDS)
            ):
                return
            if groq_task is None and has_groq:
                groq_task = asyncio.create_task(
                    self._call_groq_structured(
                        system_prompt=system_prompt,
                        user_prompt=user_prompt,
                        schema_cls=schema_cls,
                        allow_secondary=not is_uf1,
                        deadline=deadline,
                        allow_retry=(primary_failed and (not can_use_backup or backup_harvested)),
                        active_model_ref=groq_active_model,
                    )
                )

        # Nếu Primary đang OPEN nhưng Warm Backup sẵn sàng -> kích hoạt Backup ngay tại 0.0s
        if primary_failed and can_use_backup:
            _start_backup()

        try:
            while True:
                now = loop.time()

                if now >= deadline:
                    if warm_result is not None:
                        return warm_result
                    if primary_task is not None and not primary_task.done():
                        self._health.record_failure(
                            "gemini",
                            primary_model,
                            TimeoutError(f"{flow_name} timeout"),
                            failure_threshold_override=uf1_timeout_threshold,
                            cooldown_override=uf1_timeout_cooldown,
                        )
                    if backup_task is not None and not backup_task.done():
                        self._health.record_failure(
                            "gemini",
                            backup_model,
                            TimeoutError(f"{flow_name} timeout"),
                            failure_threshold_override=uf1_timeout_threshold,
                            cooldown_override=uf1_timeout_cooldown,
                        )
                    if groq_task is not None and not groq_task.done():
                        _record_groq_timeout(groq_active_model)
                    if is_uf1:
                        # Local deadline cancels valid in-flight work; only prolonged
                        # repeated UF1 timeouts should trip the breaker (threshold >= 4).
                        raise _UF1DeadlineExceeded(f"UF1 vượt trần {profile.hard_timeout}s.")
                    raise TimeoutError(
                        f"{flow_name} vượt trần thời gian xử lý ({profile.hard_timeout}s)."
                    )

                # 1. Luôn kiểm tra nhánh Primary trước tiên để đảm bảo chất lượng cao nhất
                if primary_task is not None and primary_task.done() and not primary_failed:
                    exc = primary_task.exception()
                    if exc is None:
                        primary_res = primary_task.result()
                        if result_validator is not None and not result_validator(primary_res):
                            exc = ValueError("Degenerate structured extraction output")
                        else:
                            return primary_res, "tier_1_gemini"
                    primary_failed = True
                    logger.warning(
                        "%s Primary (%s) thất bại (%s).",
                        flow_name,
                        primary_model,
                        type(exc).__name__,
                    )
                    if warm_result is not None:
                        return warm_result
                    if can_use_backup and not backup_harvested:
                        _start_backup()
                    else:
                        _start_groq()

                # 2. Thu hoạch kết quả Warm Backup Gemini (3.5-flash-lite) nếu đã chạy xong
                if backup_task is not None and backup_task.done() and not backup_harvested:
                    backup_harvested = True
                    exc_b = backup_task.exception()
                    if exc_b is None:
                        backup_res = backup_task.result()
                        if result_validator is not None and not result_validator(backup_res):
                            exc_b = ValueError("Degenerate structured extraction output")
                        else:
                            warm_result = (backup_res, "tier_1_gemini")
                            if primary_failed or now >= priority_deadline:
                                return warm_result
                    if exc_b is not None:
                        logger.warning(
                            "%s Warm Backup (%s) thất bại (%s).",
                            flow_name,
                            backup_model,
                            type(exc_b).__name__,
                        )
                        if primary_failed:
                            _start_groq()

                # 3. Thu hoạch kết quả Groq (Tier 2) nếu đã chạy xong
                if groq_task is not None and groq_task.done() and not groq_harvested:
                    groq_harvested = True
                    exc_g = groq_task.exception()
                    if exc_g is None:
                        groq_res = groq_task.result()
                        if result_validator is not None and not result_validator(groq_res):
                            exc_g = ValueError("Degenerate structured extraction output")
                        else:
                            groq_pair: tuple[SchemaT, GenerationTier] = (
                                groq_res,
                                "tier_2_groq",
                            )
                            all_gemini_failed = primary_failed and (
                                not can_use_backup or backup_harvested
                            )
                            if all_gemini_failed or now >= priority_deadline:
                                return warm_result or groq_pair
                            if warm_result is None:
                                warm_result = groq_pair
                    if exc_g is not None:
                        logger.warning(
                            "%s Tier 2 (Groq) thất bại (%s).",
                            flow_name,
                            type(exc_g).__name__,
                        )

                # 4. Nếu đã chạm mốc kết thúc cửa sổ ưu tiên Primary mà trong RAM có sẵn Warm Backup -> trả ngay
                if now >= priority_deadline and warm_result is not None:
                    return warm_result

                # 5. Kích hoạt theo mốc thời gian cho Warm Backup & Groq Hedge (chỉ gọi Groq nếu chưa có bản RAM)
                if backup_task is None and can_use_backup and now >= t0 + profile.warm_backup_at:
                    _start_backup()
                if (
                    groq_task is None
                    and has_groq
                    and warm_result is None
                    and groq_hedge_at is not None
                    and now >= t0 + groq_hedge_at
                ):
                    _start_groq(from_hedge=True)

                # 6. Nếu toàn bộ các nhánh có thể chạy đều đã thất bại -> thoát sớm về Tier 3 Rule-based
                backup_exhausted = not can_use_backup or (
                    backup_task is not None and backup_harvested
                )
                groq_exhausted = not has_groq or groq_harvested or (is_uf1 and groq_task is None)
                if primary_failed and backup_exhausted and groq_exhausted and warm_result is None:
                    raise _ProviderAttemptsExhausted(f"{flow_name}: Toàn bộ các tầng AI đều thất bại.")

                # 7. Tính mốc đánh thức gần nhất để không dùng vòng lặp bận (no busy-polling)
                next_wake = deadline
                if not primary_failed and warm_result is not None and now < priority_deadline:
                    next_wake = min(next_wake, priority_deadline)
                if backup_task is None and can_use_backup:
                    next_wake = min(next_wake, t0 + profile.warm_backup_at)
                if groq_task is None and has_groq and warm_result is None and groq_hedge_at is not None:
                    next_wake = min(next_wake, t0 + groq_hedge_at)

                active_tasks = [
                    t
                    for t in (primary_task, backup_task, groq_task)
                    if t is not None and not t.done()
                ]
                sleep_budget = max(0.0, next_wake - now)
                if active_tasks:
                    await asyncio_mod().wait(
                        active_tasks,
                        timeout=sleep_budget,
                        return_when=asyncio.FIRST_COMPLETED,
                    )
                else:
                    await asyncio.sleep(sleep_budget)
        finally:
            for task in (primary_task, backup_task, groq_task):
                if task is not None:
                    self._cancel_provider_task(task)


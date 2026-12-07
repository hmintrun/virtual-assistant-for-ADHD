"""Trình phân giải hook động từ facade `app.services.reschedule_service` cho test monkeypatch."""

from __future__ import annotations

import sys
from datetime import datetime
from typing import Any

from app.services.ai_service import ai_service


def datetime_cls() -> Any:
    """Trả về `reschedule_service.datetime` nếu đã được patch; ngược lại trả stdlib datetime."""
    mod = sys.modules.get("app.services.reschedule_service")
    candidate = getattr(mod, "datetime", None) if mod is not None else None
    return candidate if candidate is not None else datetime


def current_utc_now(now: datetime | None = None) -> datetime:
    """Ủy quyền sang `reschedule_service._current_utc_now` nếu bị patch, giữ đồng bộ simulated_clock."""
    from app.services.reschedule.availability import _current_utc_now

    mod = sys.modules.get("app.services.reschedule_service")
    fn = getattr(mod, "_current_utc_now", None) if mod is not None else None
    if callable(fn) and fn is not _current_utc_now:
        return fn(now)
    return _current_utc_now(now)


def get_ai_service() -> Any:
    """Trả về `reschedule_service.ai_service` nếu đã bị patch; ngược lại trả singleton thật."""
    mod = sys.modules.get("app.services.reschedule_service")
    candidate = getattr(mod, "ai_service", None) if mod is not None else None
    return candidate if candidate is not None else ai_service


def get_generate_uf6_fn() -> Any:
    from app.services.reschedule.empathy import _generate_uf6_explanation_and_tier

    mod = sys.modules.get("app.services.reschedule_service")
    candidate = (
        getattr(mod, "_generate_uf6_explanation_and_tier", None) if mod is not None else None
    )
    return candidate if candidate is not None else _generate_uf6_explanation_and_tier


def get_call_uf6_fn() -> Any:
    from app.services.reschedule.empathy import _call_uf6_explanation_and_tier

    mod = sys.modules.get("app.services.reschedule_service")
    candidate = getattr(mod, "_call_uf6_explanation_and_tier", None) if mod is not None else None
    return candidate if candidate is not None else _call_uf6_explanation_and_tier

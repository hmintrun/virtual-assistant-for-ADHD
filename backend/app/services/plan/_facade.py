"""Trình phân giải hook động từ facade `app.services.plan_service` cho test monkeypatch."""

from __future__ import annotations

import sys
from datetime import datetime
from typing import Any

from app.services.ai_service import ai_service


def datetime_cls() -> Any:
    """Trả về `plan_service.datetime` nếu đã được patch; ngược lại trả stdlib datetime."""
    mod = sys.modules.get("app.services.plan_service")
    candidate = getattr(mod, "datetime", None) if mod is not None else None
    return candidate if candidate is not None else datetime


def get_ai_service() -> Any:
    """Trả về `plan_service.ai_service` nếu đã được patch; ngược lại trả singleton thật."""
    mod = sys.modules.get("app.services.plan_service")
    candidate = getattr(mod, "ai_service", None) if mod is not None else None
    return candidate if candidate is not None else ai_service


def get_sources_fn() -> Any:
    from app.services.plan.contexts import _sources

    mod = sys.modules.get("app.services.plan_service")
    candidate = getattr(mod, "_sources", None) if mod is not None else None
    return candidate if candidate is not None else _sources


def get_concrete_issues_fn() -> Any:
    from app.services.plan.candidates import _concrete_issues

    mod = sys.modules.get("app.services.plan_service")
    candidate = getattr(mod, "_concrete_issues", None) if mod is not None else None
    return candidate if candidate is not None else _concrete_issues


def get_task_by_id_fn() -> Any:
    from app.services.plan.tasks_schedule import get_task_by_id

    mod = sys.modules.get("app.services.plan_service")
    candidate = getattr(mod, "get_task_by_id", None) if mod is not None else None
    return candidate if candidate is not None else get_task_by_id

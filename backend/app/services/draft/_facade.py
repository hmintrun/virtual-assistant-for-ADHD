"""Trình phân giải hook động từ facade `app.services.draft_service` cho test monkeypatch."""

from __future__ import annotations

import sys
from datetime import datetime
from typing import Any

from app.services.ai_service import ai_service
from app.services.command_service import lock_owner


def datetime_cls() -> Any:
    """Trả về `draft_service.datetime` nếu đã được patch; ngược lại trả stdlib datetime."""
    mod = sys.modules.get("app.services.draft_service")
    candidate = getattr(mod, "datetime", None) if mod is not None else None
    return candidate if candidate is not None else datetime


def get_ai_service() -> Any:
    """Trả về `draft_service.ai_service` để giữ nguyên monkeypatch trong test."""
    mod = sys.modules.get("app.services.draft_service")
    candidate = getattr(mod, "ai_service", None) if mod is not None else None
    return candidate if candidate is not None else ai_service


def get_lock_owner() -> Any:
    """Trả về `draft_service.lock_owner` để giữ nguyên patch `lock_owner`."""
    mod = sys.modules.get("app.services.draft_service")
    candidate = getattr(mod, "lock_owner", None) if mod is not None else None
    return candidate if candidate is not None else lock_owner

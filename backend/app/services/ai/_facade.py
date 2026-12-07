"""Trình phân giải hook động từ facade `app.services.ai_service` cho test monkeypatch."""

from __future__ import annotations

import asyncio
import sys
from datetime import datetime
from typing import Any


def datetime_cls() -> Any:
    """Trả về `ai_service.datetime` nếu đã được patch; ngược lại trả stdlib datetime."""
    mod = sys.modules.get("app.services.ai_service")
    candidate = getattr(mod, "datetime", None) if mod is not None else None
    return candidate if candidate is not None else datetime


def asyncio_mod() -> Any:
    """Trả về `ai_service.asyncio` để giữ nguyên patch `app.services.ai_service.asyncio.wait`."""
    mod = sys.modules.get("app.services.ai_service")
    candidate = getattr(mod, "asyncio", None) if mod is not None else None
    return candidate if candidate is not None else asyncio

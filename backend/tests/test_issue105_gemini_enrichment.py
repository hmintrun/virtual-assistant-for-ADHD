"""Giữ lỗi cấu trúc UF2_Enrich trong phạm vi request và kiểm tra Gemini wire schema."""

from __future__ import annotations

import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from pydantic import ValidationError

from app.schemas.task import LLMSessionEnrichmentPayload, LLMStrictTaskDecompositionPayload
from app.services.ai.health import ProviderHealthTracker
from app.services.ai.providers import AIProviderBase, _gemini_response_schema

MODEL = "gemini-3.5-flash-lite"


class HttpError(Exception):
    def __init__(self, status_code: int, message: str = "request rejected") -> None:
        super().__init__(message)
        self.status_code = status_code


@pytest.mark.parametrize("status_code", [400, 404, 422])
def test_client_error_does_not_open_shared_gemini_circuit(status_code, caplog):
    tracker = ProviderHealthTracker()
    tracker.record_failure("gemini", MODEL, HttpError(503))
    assert tracker.record_failure(
        "gemini", MODEL, HttpError(status_code, "internal fixture secret")
    ) == ("client", False)
    assert tracker.record_failure("gemini", MODEL, HttpError(status_code)) == ("client", False)
    state = tracker.snapshot()[f"gemini:{MODEL}"]
    assert state["state"] == "closed"
    assert state["consecutive_failures"] == 1
    assert tracker.can_attempt("gemini", MODEL)
    assert f"HTTP {status_code}" in caplog.text
    assert "internal fixture secret" not in caplog.text

    tracker.record_failure("gemini", MODEL, HttpError(503))
    assert tracker.snapshot()[f"gemini:{MODEL}"]["state"] == "open"


def test_client_error_releases_half_open_probe_without_extending_cooldown():
    tracker = ProviderHealthTracker(failure_threshold=1)
    tracker.record_failure("gemini", MODEL, HttpError(503))
    tracker._records[("gemini", MODEL)].open_until = 0.0
    assert tracker.acquire_attempt("gemini", MODEL)
    assert not tracker.acquire_attempt("gemini", MODEL)

    tracker.record_failure("gemini", MODEL, HttpError(400))
    state = tracker.snapshot()[f"gemini:{MODEL}"]
    assert state["state"] == "half_open"
    assert state["consecutive_failures"] == 1
    assert tracker.acquire_attempt("gemini", MODEL)
    tracker.record_success("gemini", MODEL)
    assert tracker.snapshot()[f"gemini:{MODEL}"]["state"] == "closed"


def test_http_400_invalid_key_still_opens_auth_circuit():
    tracker = ProviderHealthTracker()
    assert tracker.record_failure("gemini", MODEL, HttpError(400, "API key not valid")) == (
        "auth", False,
    )
    state = tracker.snapshot()[f"gemini:{MODEL}"]
    assert state["state"] == "open"
    assert state["last_error_category"] == "auth"


@pytest.mark.asyncio
async def test_gemini_enrichment_sends_simple_schema_and_validates_full_response(monkeypatch):
    session = {
        "client_session_key": "session-1",
        "title": "Ôn TCP",
        "session_goal": "Nêu vai trò của TCP",
        "expected_output": "Ba ý chính về TCP",
        "micro_task_text": "Mở trang ghi chú TCP",
    }
    generate = AsyncMock(return_value=SimpleNamespace(text=json.dumps({"sessions": [session]})))
    client = SimpleNamespace(aio=SimpleNamespace(models=SimpleNamespace(generate_content=generate)))
    provider = AIProviderBase()
    monkeypatch.setattr(provider, "_get_gemini_client", lambda: client)
    params = {
        "system_prompt": "Tạo hướng dẫn phiên học.",
        "user_prompt": "Ôn giao thức TCP.",
        "schema_cls": LLMSessionEnrichmentPayload,
        "model_name": MODEL,
    }
    result = await provider._call_gemini_structured(**params)
    assert result.sessions[0].model_dump() == session

    wire = generate.await_args.kwargs["config"].response_json_schema
    stored = LLMSessionEnrichmentPayload.model_json_schema()
    item = wire["$defs"]["LLMSessionEnrichmentItem"]
    assert wire["required"] == ["sessions"]
    assert wire["properties"]["sessions"] == {
        "items": {"$ref": "#/$defs/LLMSessionEnrichmentItem"}, "type": "array",
    }
    assert set(item["required"]) == set(session)
    assert item["properties"] == {field: {"type": "string"} for field in session}
    assert "additionalProperties" not in wire and "additionalProperties" not in item
    assert stored["properties"]["sessions"]["maxItems"] == 60
    assert _gemini_response_schema(
        LLMStrictTaskDecompositionPayload
    ) == LLMStrictTaskDecompositionPayload.model_json_schema()

    for invalid in (dict(session, title="a" * 161), dict(session, private_field="unexpected")):
        generate.return_value = SimpleNamespace(text=json.dumps({"sessions": [invalid]}))
        with pytest.raises(ValidationError):
            await provider._call_gemini_structured(**params)
    generate.return_value = SimpleNamespace(text=json.dumps({"sessions": [session] * 2}))
    with pytest.raises(ValidationError, match="không được trùng lặp"):
        await provider._call_gemini_structured(**params)

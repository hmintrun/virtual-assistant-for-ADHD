"""Kiểm thử hồi quy phân loại HTTP 400/415/422 và failover STT đa tầng (UF1)."""

from __future__ import annotations

import logging
from types import SimpleNamespace
from typing import Any
from unittest.mock import AsyncMock, patch

import httpx
import pytest

from app.services.voice_service import (
    FallbackSttProvider,
    GeminiSttProvider,
    SttError,
    SttErrorCode,
    SttProviderDetails,
    _has_valid_audio_container_signature,
    _parse_rest_stt_json_response,
    map_provider_exception,
)


def _valid_m4a_bytes() -> bytes:
    """Header ISO BMFF tối thiểu giống file MP4/M4A từ MediaMuxer Android."""
    return b"\x00\x00\x00\x1cftypmp42\x00\x00\x00\x00mp42isom\x00\x00\x00\x08mdat" + (b"\x01" * 64)


class _StubSttProvider:
    def __init__(self, name: str, result: str | Exception) -> None:
        self.name = name
        self._result = result
        self.calls: int = 0

    async def transcribe(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> str:
        self.calls += 1
        if isinstance(self._result, Exception):
            raise self._result
        return self._result

    async def transcribe_verbose(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> SttProviderDetails:
        text = await self.transcribe(audio, mime_type, contextual_hints=contextual_hints)
        return SttProviderDetails(text=text)


class _FakeGoogleClientError(Exception):
    def __init__(
        self,
        code: int,
        status: str | None = None,
        message: str | None = None,
        details: object = None,
    ) -> None:
        super().__init__(message or f"HTTP {code}")
        self.code = code
        self.status = status
        self.message = message
        self.details = details


def test_map_provider_exception_classifies_google_http_400_api_key_invalid_without_leaking_text() -> None:
    exc = _FakeGoogleClientError(
        code=400,
        status="INVALID_ARGUMENT",
        message="API key not valid. FakeSecretXYZ-12345 should never appear.",
        details={
            "error": {
                "code": 400,
                "message": "API key not valid.",
                "status": "INVALID_ARGUMENT",
                "details": [{"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "API_KEY_INVALID"}],
            }
        },
    )
    mapped = map_provider_exception(exc)
    assert mapped.code == SttErrorCode.PROVIDER_UNAVAILABLE
    assert mapped.detail == "http_400:api_key_invalid"
    assert "FakeSecret" not in mapped.detail


@pytest.mark.parametrize(
    ("status", "message", "details", "expected_code"),
    [
        (400, "User location is not supported for the API use.", None, SttErrorCode.PROVIDER_UNAVAILABLE),
        (400, "Model gemini-x is not found for API version v1beta.", None, SttErrorCode.PROVIDER_UNAVAILABLE),
        (400, "Billing account for project is disabled.", None, SttErrorCode.PROVIDER_UNAVAILABLE),
        (400, "You exceeded your current quota.", {"error": {"status": "RESOURCE_EXHAUSTED"}}, SttErrorCode.RATE_LIMITED),
        (400, "Unable to process input audio.", None, SttErrorCode.UNSUPPORTED_AUDIO),
        (415, "Unsupported media type", None, SttErrorCode.UNSUPPORTED_AUDIO),
    ],
)
def test_map_provider_exception_4xx_variants(
    status: int,
    message: str,
    details: object,
    expected_code: SttErrorCode,
) -> None:
    exc = _FakeGoogleClientError(code=status, status="INVALID_ARGUMENT", message=message, details=details)
    mapped = map_provider_exception(exc)
    assert mapped.code == expected_code


def test_parse_rest_stt_json_response_distinguishes_rest_400_422_reasons() -> None:
    eleven_unusual = httpx.Response(
        400,
        json={"detail": {"status": "detected_unusual_activity", "message": "Unusual activity detected"}},
    )
    with pytest.raises(SttError) as err1:
        _parse_rest_stt_json_response(eleven_unusual)
    assert err1.value.code == SttErrorCode.PROVIDER_UNAVAILABLE
    assert "unusual_activity" in err1.value.detail

    deepgram_bad_key = httpx.Response(
        400,
        json={"err_code": "INVALID_API_KEY", "err_msg": "Invalid key sk-secret"},
    )
    with pytest.raises(SttError) as err2:
        _parse_rest_stt_json_response(deepgram_bad_key)
    assert err2.value.code == SttErrorCode.PROVIDER_UNAVAILABLE
    assert "sk-secret" not in err2.value.detail

    eleven_quota = httpx.Response(
        422,
        json={"detail": {"status": "quota_exceeded", "message": "Quota exceeded"}},
    )
    with pytest.raises(SttError) as err3:
        _parse_rest_stt_json_response(eleven_quota)
    assert err3.value.code == SttErrorCode.RATE_LIMITED

    eleven_concurrent = httpx.Response(
        422,
        json={"detail": {"status": "too_many_concurrent_requests"}},
    )
    with pytest.raises(SttError) as err_concurrent:
        _parse_rest_stt_json_response(eleven_concurrent)
    assert err_concurrent.value.code == SttErrorCode.RATE_LIMITED

    deepgram_err_msg = httpx.Response(
        400,
        json={"err_code": "UNKNOWN", "err_msg": "Invalid API key supplied"},
    )
    with pytest.raises(SttError) as err_dg_msg:
        _parse_rest_stt_json_response(deepgram_err_msg)
    assert err_dg_msg.value.code == SttErrorCode.PROVIDER_UNAVAILABLE

    string_detail_err = httpx.Response(400, json={"detail": "api-key-invalid"})
    with pytest.raises(SttError) as err_str_detail:
        _parse_rest_stt_json_response(string_detail_err)
    assert err_str_detail.value.code == SttErrorCode.PROVIDER_UNAVAILABLE

    plain_bad_audio = httpx.Response(400, text="bad audio payload")
    with pytest.raises(SttError) as err4:
        _parse_rest_stt_json_response(plain_bad_audio)
    assert err4.value.code == SttErrorCode.UNSUPPORTED_AUDIO
    assert err4.value.detail == "http_400"


def test_has_valid_audio_container_signature_checks_headers() -> None:
    assert _has_valid_audio_container_signature(_valid_m4a_bytes(), "audio/m4a") is True
    assert _has_valid_audio_container_signature(_valid_m4a_bytes(), "audio/mp4") is True
    assert _has_valid_audio_container_signature(b"RIFF\x24\x00\x00\x00WAVEfmt ", "audio/wav") is True
    assert _has_valid_audio_container_signature(b"OggS\x00\x02" + b"\x00" * 16, "audio/opus") is True
    assert _has_valid_audio_container_signature(b"ID3\x03\x00\x00\x00\x00\x00\x01\x00\xff\xf1\x50\x80\x00\xe0\xfc", "audio/aac") is True
    assert _has_valid_audio_container_signature(b"not-valid-audio-bytes", "audio/m4a") is False
    assert _has_valid_audio_container_signature(b"\x00\x00\x00", "audio/mp4") is False


@pytest.mark.asyncio
async def test_gemini_retries_audio_mp4_when_audio_m4a_gets_http_400() -> None:
    seen_mimes: list[str] = []

    async def _fake_gen(**kwargs: Any) -> object:
        contents = kwargs["contents"]
        seen_mimes.append(contents[0].inline_data.mime_type)
        if len(seen_mimes) == 1:
            raise _FakeGoogleClientError(code=400, message="Unsupported MIME type audio/m4a")
        return SimpleNamespace(
            candidates=[SimpleNamespace(content=SimpleNamespace(parts=[SimpleNamespace(text="ôn tập giải tích")]))]
        )

    client = SimpleNamespace(aio=SimpleNamespace(models=SimpleNamespace(generate_content=AsyncMock(side_effect=_fake_gen))))
    provider = GeminiSttProvider(
        api_key="k",
        model="gemini-3.5-transcribe",
        mode="verbatim",
        language_code="vi-VN",
        transport="auto",
    )
    with patch.object(provider, "_get_client", return_value=client):
        transcript = await provider.transcribe(_valid_m4a_bytes(), "audio/m4a")

    assert transcript == "ôn tập giải tích"
    assert seen_mimes == ["audio/m4a", "audio/mp4"]


@pytest.mark.asyncio
async def test_gemini_valid_m4a_rejected_400_becomes_retryable_for_fallback_while_garbage_stops() -> None:
    bad_audio_exc = _FakeGoogleClientError(code=400, message="Unable to process input audio")
    client = SimpleNamespace(
        aio=SimpleNamespace(models=SimpleNamespace(generate_content=AsyncMock(side_effect=bad_audio_exc)))
    )
    provider = GeminiSttProvider(
        api_key="k",
        model="gemini-3.5-transcribe",
        mode="verbatim",
        language_code="vi-VN",
        transport="auto",
    )

    with patch.object(provider, "_get_client", return_value=client):
        with pytest.raises(SttError) as valid_err:
            await provider.transcribe(_valid_m4a_bytes(), "audio/m4a")
        assert valid_err.value.code == SttErrorCode.PROVIDER_ERROR
        assert valid_err.value.retryable is True
        assert valid_err.value.detail == "http_400:gemini_decode_rejected"

        with pytest.raises(SttError) as garbage_err:
            await provider.transcribe(b"not-valid-audio-bytes", "audio/m4a")
        assert garbage_err.value.code == SttErrorCode.UNSUPPORTED_AUDIO
        assert garbage_err.value.retryable is False


@pytest.mark.asyncio
async def test_gemini_api_key_invalid_skips_mp4_retry_and_falls_back_through_three_tiers(
    caplog: pytest.LogCaptureFixture,
) -> None:
    key_exc = _FakeGoogleClientError(
        code=400,
        status="INVALID_ARGUMENT",
        message="API key not valid.",
        details={"error": {"details": [{"reason": "API_KEY_INVALID"}]}},
    )
    gen_mock = AsyncMock(side_effect=key_exc)
    client = SimpleNamespace(aio=SimpleNamespace(models=SimpleNamespace(generate_content=gen_mock)))
    gemini = GeminiSttProvider(
        api_key="bad-key",
        model="gemini-3.5-transcribe",
        mode="verbatim",
        language_code="vi-VN",
        transport="auto",
    )

    eleven_stub = _StubSttProvider(
        "elevenlabs",
        SttError(SttErrorCode.PROVIDER_UNAVAILABLE, "http_400:detected_unusual_activity"),
    )
    deepgram_stub = _StubSttProvider("deepgram", "nộp bài tập tuần này")

    fallback = FallbackSttProvider(
        primary=gemini,
        fallback=eleven_stub,  # type: ignore[arg-type]
        tertiary=deepgram_stub,  # type: ignore[arg-type]
        primary_timeout_seconds=3.0,
        total_timeout_seconds=9.0,
    )

    with caplog.at_level(logging.WARNING):
        with patch.object(gemini, "_get_client", return_value=client):
            result, used_provider = await fallback.transcribe_verbose_with_provider(
                _valid_m4a_bytes(),
                "audio/m4a",
            )

    assert gen_mock.await_count == 1
    assert eleven_stub.calls == 1
    assert deepgram_stub.calls == 1
    assert result.text == "nộp bài tập tuần này"
    assert used_provider == "deepgram"
    assert "http_400:api_key_invalid" in caplog.text
    assert "http_400:detected_unusual_activity" in caplog.text

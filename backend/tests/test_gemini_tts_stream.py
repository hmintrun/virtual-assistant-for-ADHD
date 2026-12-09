"""Gemini TTS stream (UF2 Melbel đọc kế hoạch): mẩu đầu, cache, lỗi → JSON, endpoint stream."""

from __future__ import annotations

import asyncio
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from fastapi.testclient import TestClient

from app.api.deps import get_current_user
from app.api.v1 import voice as voice_router
from app.core.security import resolve_dev_current_user
from app.main import app
from app.services.voice_service import GeminiTtsStreamer, TtsError, TtsErrorCode


def _response(*chunks: bytes) -> SimpleNamespace:
    parts = [SimpleNamespace(inline_data=SimpleNamespace(data=c)) for c in chunks]
    return SimpleNamespace(candidates=[SimpleNamespace(content=SimpleNamespace(parts=parts))])


class _FakeModels:
    def __init__(self, responses=(), error: BaseException | None = None, delay: float = 0.0):
        self.responses = list(responses)
        self.error = error
        self.delay = delay
        self.calls: list[dict] = []

    async def generate_content_stream(self, **kwargs):
        self.calls.append(kwargs)
        if self.error is not None:
            raise self.error
        responses, delay = self.responses, self.delay

        async def gen():
            for r in responses:
                if delay:
                    await asyncio.sleep(delay)
                yield r

        return gen()


def _streamer(models: _FakeModels, **kwargs) -> GeminiTtsStreamer:
    client = SimpleNamespace(aio=SimpleNamespace(models=models))
    return GeminiTtsStreamer(
        api_key="fake",
        model="gemini-3.8-flash-lite-tts",
        voice="Sulafat",
        style="Giọng ấm áp",
        client=client,
        **kwargs,
    )


async def _drain(iterator) -> bytes:
    return b"".join([chunk async for chunk in iterator])


def test_stream_yields_all_chunks_with_voice_and_style() -> None:
    models = _FakeModels([_response(b"\x01\x00"), _response(b"\x02\x00", b"\x03\x00")])
    streamer = _streamer(models)

    async def run():
        chunks, cached = await streamer.open_stream("Chào   bạn!")
        return await _drain(chunks), cached

    audio, cached = asyncio.run(run())
    assert audio == b"\x01\x00\x02\x00\x03\x00"
    assert cached is False
    call = models.calls[0]
    assert call["model"] == "gemini-3.8-flash-lite-tts"
    assert call["contents"] == "Giọng ấm áp: Chào bạn!"
    voice = call["config"].speech_config.voice_config.prebuilt_voice_config.voice_name
    assert voice == "Sulafat"


def test_second_request_served_from_cache_without_quota() -> None:
    models = _FakeModels([_response(b"\x01\x00" * 10)])
    streamer = _streamer(models)

    async def run():
        first, _ = await streamer.open_stream("Câu lặp lại")
        await _drain(first)
        second, cached = await streamer.open_stream("Câu lặp lại")
        return await _drain(second), cached

    audio, cached = asyncio.run(run())
    assert cached is True
    assert audio == b"\x01\x00" * 10
    assert len(models.calls) == 1


@pytest.mark.parametrize(
    ("error", "code"),
    [
        (type("ClientError", (Exception,), {"code": 429})(), TtsErrorCode.PROVIDER_UNAVAILABLE),
        (type("ServerError", (Exception,), {"code": 500})(), TtsErrorCode.PROVIDER_ERROR),
    ],
)
def test_error_before_first_chunk_maps_to_tts_error(error, code) -> None:
    streamer = _streamer(_FakeModels(error=error))
    with pytest.raises(TtsError) as info:
        asyncio.run(streamer.open_stream("Xin chào"))
    assert info.value.code == code


def test_slow_first_chunk_times_out() -> None:
    streamer = _streamer(
        _FakeModels([_response(b"\x01\x00")], delay=0.3), first_chunk_timeout=0.05
    )
    with pytest.raises(TtsError) as info:
        asyncio.run(streamer.open_stream("Xin chào"))
    assert info.value.code == TtsErrorCode.TIMEOUT


def test_empty_stream_is_empty_audio() -> None:
    streamer = _streamer(_FakeModels([]))
    with pytest.raises(TtsError) as info:
        asyncio.run(streamer.open_stream("Xin chào"))
    assert info.value.code == TtsErrorCode.EMPTY_AUDIO


def test_text_validation() -> None:
    streamer = _streamer(_FakeModels([]), max_chars=10)
    with pytest.raises(TtsError) as empty:
        asyncio.run(streamer.open_stream("   "))
    assert empty.value.code == TtsErrorCode.INVALID_INPUT
    with pytest.raises(TtsError) as long:
        asyncio.run(streamer.open_stream("x" * 11))
    assert long.value.code == TtsErrorCode.TEXT_TOO_LONG


@pytest.fixture
def client():
    app.dependency_overrides[get_current_user] = resolve_dev_current_user
    try:
        with TestClient(app) as c:
            yield c
    finally:
        app.dependency_overrides.clear()


def test_endpoint_streams_pcm_with_audio_headers(client) -> None:
    streamer = _streamer(_FakeModels([_response(b"\x01\x00\x02\x00")]))
    with patch.object(voice_router, "get_gemini_tts_streamer", return_value=streamer):
        resp = client.post("/api/v1/voice/tts/stream", json={"text": "Chào bạn!"})
    assert resp.status_code == 200, resp.text
    assert resp.content == b"\x01\x00\x02\x00"
    assert resp.headers["x-audio-sample-rate"] == "24000"
    assert resp.headers["x-audio-format"] == "pcm_s16le"
    assert resp.headers["x-tts-voice"] == "Sulafat"


def test_endpoint_disabled_returns_json_error_for_fallback(client) -> None:
    with patch.object(voice_router, "get_gemini_tts_streamer", return_value=None):
        resp = client.post("/api/v1/voice/tts/stream", json={"text": "Chào bạn!"})
    assert resp.status_code == 503
    assert resp.json()["error"]["next_action"] == "use_on_device_tts"


def test_endpoint_quota_error_returns_json_before_streaming(client) -> None:
    quota = type("ClientError", (Exception,), {"code": 429})()
    streamer = _streamer(_FakeModels(error=quota))
    with patch.object(voice_router, "get_gemini_tts_streamer", return_value=streamer):
        resp = client.post("/api/v1/voice/tts/stream", json={"text": "Chào bạn!"})
    assert resp.status_code == 503
    assert resp.json()["error"]["code"] == "TTS_UNAVAILABLE"


def test_no_style_sends_only_the_text_so_nothing_extra_is_read_aloud() -> None:
    """Model TTS đọc to cả câu mô tả phong cách nếu ghép trước nội dung → mặc định để trống."""
    models = _FakeModels([_response(b"\x01\x00")])
    client = SimpleNamespace(aio=SimpleNamespace(models=models))
    streamer = GeminiTtsStreamer(
        api_key="fake", model="m", voice="Sulafat", style="", client=client
    )

    async def run():
        chunks, _ = await streamer.open_stream("Chào bạn! Mình chia xong rồi nè.")
        await _drain(chunks)

    asyncio.run(run())
    assert models.calls[0]["contents"] == "Chào bạn! Mình chia xong rồi nè."


def test_default_settings_have_no_style_prefix() -> None:
    from app.core.config import Settings

    assert Settings().GEMINI_TTS_STYLE == ""


def test_edge_tts_reads_at_configured_rate_to_match_gemini_pace() -> None:
    """Edge-TTS (giọng dự phòng) đọc chậm ~10% cho khớp nhịp Gemini trên app."""
    from app.core.config import Settings
    from app.services.voice_service import build_tts_service

    seen: dict[str, str] = {}

    class _FakeCommunicate:
        def __init__(self, text: str, voice: str, rate: str = "+0%", receive_timeout: int = 15) -> None:
            seen["rate"] = rate

        async def stream(self):  # type: ignore[no-untyped-def]
            yield {"type": "audio", "data": b"ID3-mp3"}

    assert Settings(_env_file=None).VOICE_TTS_RATE == "-10%"
    with patch("app.services.voice_service.edge_tts.Communicate", _FakeCommunicate):
        service = build_tts_service(
            Settings(_env_file=None, VOICE_TTS_PROVIDER="edge_tts", VOICE_TTS_RATE="-15%")
        )
        asyncio.run(service.synthesize("Xin chào bạn"))
    assert seen["rate"] == "-15%"


def test_edge_tts_rate_rejects_malformed_value() -> None:
    from pydantic import ValidationError

    from app.core.config import Settings

    with pytest.raises(ValidationError):
        Settings(_env_file=None, VOICE_TTS_RATE="slow")

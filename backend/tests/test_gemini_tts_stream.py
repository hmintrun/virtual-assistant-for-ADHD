"""Gemini TTS stream (UF2 Melbel đọc kế hoạch): mẩu đầu, cache, lỗi → JSON, endpoint stream."""

from __future__ import annotations

import asyncio
from types import SimpleNamespace
from typing import Any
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


def _streamer(models: Any, **kwargs: Any) -> GeminiTtsStreamer:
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

    cfg = Settings(_env_file=None)
    assert cfg.GEMINI_TTS_STYLE == ""
    assert cfg.GEMINI_TTS_COOLDOWN_SECONDS == 60.0
    assert cfg.GEMINI_TTS_MAX_COOLDOWN_SECONDS == 1800.0


def test_429_opens_cooldown_serves_cache_and_recovers_after_probe() -> None:
    """Sau 429: tạm dừng gọi mới, vẫn phục vụ câu có cache, backoff khi probe tiếp tục 429 và hồi phục khi thành công."""
    now = [100.0]

    class _ClockedModels:
        def __init__(self) -> None:
            self.calls: list[dict] = []
            self.mode: str = "ok"

        async def generate_content_stream(self, **kwargs):
            self.calls.append(kwargs)
            if self.mode == "429":
                raise type("ClientError", (Exception,), {"code": 429})()
            chunks = [_response(b"\x01\x00\x02\x00")]

            async def gen():
                for item in chunks:
                    yield item

            return gen()

    models = _ClockedModels()
    streamer = _streamer(
        models,
        rate_limit_cooldown_seconds=60.0,
        max_cooldown_seconds=300.0,
        clock=lambda: now[0],
    )

    async def run() -> None:
        # 1. Nạp sẵn 1 câu vào cache
        first, cached = await streamer.open_stream("Câu đã có cache")
        assert cached is False
        assert await _drain(first) == b"\x01\x00\x02\x00"
        assert len(models.calls) == 1

        # 2. Upstream báo 429 -> mở cầu dao ngay (60s)
        models.mode = "429"
        with pytest.raises(TtsError) as err1:
            await streamer.open_stream("Câu mới 1")
        assert err1.value.code == TtsErrorCode.PROVIDER_UNAVAILABLE
        assert err1.value.detail == "http_429"
        assert len(models.calls) == 2
        assert streamer.health_snapshot()["state"] == "open"
        assert streamer.health_snapshot()["cooldown_remaining_s"] == pytest.approx(60.0)

        # 3. 3 câu chưa có cache liên tiếp bị chặn ngay không gọi upstream
        for idx in range(2, 5):
            with pytest.raises(TtsError) as blocked:
                await streamer.open_stream(f"Câu mới {idx}")
            assert blocked.value.code == TtsErrorCode.PROVIDER_UNAVAILABLE
            assert blocked.value.detail == "circuit_open:http_429"
        assert len(models.calls) == 2

        # 4. Câu đã có cache vẫn trả 200 ngay khi circuit đang mở
        replay, is_cached = await streamer.open_stream("Câu đã có cache")
        assert is_cached is True
        assert await _drain(replay) == b"\x01\x00\x02\x00"
        assert len(models.calls) == 2

        # 5. Validate input vẫn trả INVALID_INPUT khi circuit mở
        with pytest.raises(TtsError) as invalid:
            await streamer.open_stream("   ")
        assert invalid.value.code == TtsErrorCode.INVALID_INPUT

        # 6. Hết 60s -> probe half-open gặp 429 tiếp -> backoff lên 120s
        now[0] += 60.0
        with pytest.raises(TtsError) as err_probe:
            await streamer.open_stream("Câu probe 1")
        assert err_probe.value.detail == "http_429"
        assert len(models.calls) == 3
        assert streamer.health_snapshot()["cooldown_remaining_s"] == pytest.approx(120.0)

        # Trước 120s vẫn fail-fast
        now[0] += 119.0
        with pytest.raises(TtsError) as still_open:
            await streamer.open_stream("Câu giữa backoff")
        assert still_open.value.detail == "circuit_open:http_429"
        assert len(models.calls) == 3

        # 7. Hết 120s và upstream hồi phục -> 1 probe thành công đóng lại cầu dao
        now[0] += 1.0
        models.mode = "ok"
        recovered, rec_cached = await streamer.open_stream("Câu phục hồi")
        assert rec_cached is False
        assert await _drain(recovered) == b"\x01\x00\x02\x00"
        assert len(models.calls) == 4
        snap = streamer.health_snapshot()
        assert snap["state"] == "closed"
        assert snap["healthy"] is True
        assert snap["open_strikes"] == 0

    asyncio.run(run())


def test_half_open_blocks_concurrent_stampede_and_releases_on_cancel() -> None:
    """Khi đang có 1 probe half-open: request song song fail-fast; nếu probe bị hủy thì nhả slot."""
    now = [50.0]
    probe_started = asyncio.Event()
    release_probe = asyncio.Event()
    calls = 0

    class _GatedModels:
        async def generate_content_stream(self, **kwargs):
            nonlocal calls
            del kwargs
            calls += 1
            if calls == 1:
                raise type("ClientError", (Exception,), {"code": 429})()
            if calls == 2:
                probe_started.set()
                await release_probe.wait()
            chunks = [_response(b"\x01\x00")]

            async def gen():
                for item in chunks:
                    yield item

            return gen()

    streamer = _streamer(
        _GatedModels(),
        rate_limit_cooldown_seconds=10.0,
        clock=lambda: now[0],
    )

    async def run() -> None:
        with pytest.raises(TtsError):
            await streamer.open_stream("Mở cầu dao")
        assert calls == 1

        now[0] += 10.0
        probe_task = asyncio.create_task(streamer.open_stream("Probe 1"))
        await probe_started.wait()

        # Request đồng thời trong lúc probe đang chạy phải fail-fast (không gọi thêm upstream)
        with pytest.raises(TtsError) as concurrent_err:
            await streamer.open_stream("Song song lúc probe")
        assert concurrent_err.value.code == TtsErrorCode.PROVIDER_UNAVAILABLE
        assert concurrent_err.value.detail == "circuit_open:http_429"
        assert calls == 2

        # Hủy probe -> slot thăm dò được nhả cho request tiếp theo
        probe_task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await probe_task
        assert streamer.health_snapshot()["probe_in_flight"] is False

        ok_stream, cached = await streamer.open_stream("Probe sau hủy")
        assert cached is False
        assert await _drain(ok_stream) == b"\x01\x00"
        assert calls == 3
        assert streamer.health_snapshot()["state"] == "closed"

    asyncio.run(run())


def test_endpoint_429_cooldown_returns_503_fast_without_rehitting_upstream(client) -> None:
    """4 yêu cầu không có cache liên tiếp sau 429 chỉ gọi Gemini đúng 1 lần và đều trả 503 JSON."""
    quota = type("ClientError", (Exception,), {"code": 429})()
    models = _FakeModels(error=quota)
    streamer = _streamer(models, rate_limit_cooldown_seconds=60.0)
    with patch.object(voice_router, "get_gemini_tts_streamer", return_value=streamer):
        for idx in range(4):
            resp = client.post("/api/v1/voice/tts/stream", json={"text": f"Chào bạn {idx}"})
            assert resp.status_code == 503
            body = resp.json()["error"]
            assert body["code"] == "TTS_UNAVAILABLE"
            assert body["next_action"] == "use_on_device_tts"
    assert len(models.calls) == 1

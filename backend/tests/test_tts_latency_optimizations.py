"""Kiểm thử tối ưu độ trễ TTS (hedged request, gộp request trùng, cache kết quả về muộn, prewarm).

Số đo dẫn tới thiết kế: docs/backend/VOICE_STT_BENCHMARK.md §8 (Edge-TTS ~0,6s nhưng có đợt chậm 4–10s).
Provider giả lập, không gọi mạng.
"""

from __future__ import annotations

import asyncio

import pytest

from app.core.config import Settings
from app.services.tts_prewarm import prewarm_uf5_checkin_audio, uf5_checkin_prewarm_texts
from app.services.voice_service import TtsError, TtsErrorCode, TtsService, build_tts_service


class _ScriptedProvider:
    """Mỗi lần gọi lấy (độ trễ, kết quả|lỗi) theo kịch bản."""

    name = "scripted"

    def __init__(self, script: list[tuple[float, bytes | Exception]]) -> None:
        self._script = list(script)
        self.calls = 0
        self.cancelled = 0

    async def synthesize(self, text: str, voice: str) -> tuple[bytes, str]:
        delay, outcome = self._script[min(self.calls, len(self._script) - 1)]
        self.calls += 1
        try:
            await asyncio.sleep(delay)
        except asyncio.CancelledError:
            self.cancelled += 1
            raise
        if isinstance(outcome, Exception):
            raise outcome
        return outcome, "audio/mpeg"


def _svc(provider: _ScriptedProvider, **kw: float) -> TtsService:
    return TtsService(provider, timeout_seconds=kw.get("timeout", 2.0), hedge_delay_seconds=kw.get("hedge", 0.05))


@pytest.mark.asyncio
async def test_fast_request_does_not_hedge() -> None:
    provider = _ScriptedProvider([(0.0, b"fast")])
    svc = _svc(provider)
    result = await svc.synthesize("Xin chào")
    assert result.audio_bytes == b"fast"
    assert provider.calls == 1
    assert svc.hedges_started == 0


@pytest.mark.asyncio
async def test_slow_first_request_is_beaten_by_hedge_and_loser_cancelled() -> None:
    # Lần 1 chậm 5s (Edge vào đợt chậm), lần 2 (hedge) 0.01s → trả sau ~hedge + 0.01s.
    provider = _ScriptedProvider([(5.0, b"slow"), (0.01, b"hedged")])
    svc = _svc(provider)
    loop = asyncio.get_running_loop()
    started = loop.time()
    result = await svc.synthesize("Phiên vừa rồi thế nào?")
    elapsed = loop.time() - started

    assert result.audio_bytes == b"hedged"
    assert svc.hedges_started == 1
    assert elapsed < 0.5
    await asyncio.sleep(0)
    assert provider.cancelled == 1  # request chậm bị hủy, không chạy tiếp vô ích


@pytest.mark.asyncio
async def test_hedge_still_succeeds_when_one_attempt_fails() -> None:
    provider = _ScriptedProvider(
        [(0.2, TtsError(TtsErrorCode.PROVIDER_ERROR, "boom")), (0.3, b"second-ok")]
    )
    result = await _svc(provider).synthesize("Câu A")
    assert result.audio_bytes == b"second-ok"


@pytest.mark.asyncio
async def test_both_attempts_fail_raises_tts_error() -> None:
    provider = _ScriptedProvider([(0.1, TtsError(TtsErrorCode.EMPTY_AUDIO, "x"))])
    with pytest.raises(TtsError) as exc_info:
        await _svc(provider).synthesize("Câu B")
    assert exc_info.value.code == TtsErrorCode.EMPTY_AUDIO
    assert provider.calls == 2


@pytest.mark.asyncio
async def test_hedge_disabled_keeps_single_request() -> None:
    provider = _ScriptedProvider([(0.1, b"only")])
    svc = _svc(provider, hedge=0.0)
    assert (await svc.synthesize("Câu C")).audio_bytes == b"only"
    assert provider.calls == 1


@pytest.mark.asyncio
async def test_concurrent_same_text_synthesized_once() -> None:
    provider = _ScriptedProvider([(0.02, b"shared")])
    svc = _svc(provider, hedge=0.0)
    results = await asyncio.gather(*(svc.synthesize("Câu  giống   nhau") for _ in range(5)))
    assert {r.audio_bytes for r in results} == {b"shared"}
    assert provider.calls == 1


@pytest.mark.asyncio
async def test_late_result_after_timeout_is_cached_for_next_request() -> None:
    provider = _ScriptedProvider([(0.3, b"late")])
    svc = _svc(provider, timeout=0.05, hedge=0.0)
    with pytest.raises(TtsError) as exc_info:
        await svc.synthesize("Câu về muộn")
    assert exc_info.value.code == TtsErrorCode.TIMEOUT

    await asyncio.sleep(0.4)  # request vẫn chạy tiếp (shield) và lưu cache
    again = await svc.synthesize("Câu về muộn")
    assert again.cached is True
    assert again.audio_bytes == b"late"
    assert provider.calls == 1


def test_prewarm_texts_cover_all_uf5_templates_without_duplicates() -> None:
    texts = uf5_checkin_prewarm_texts()
    assert len(texts) == len(set(texts)) >= 5
    assert all(t == " ".join(t.split()) for t in texts)


@pytest.mark.asyncio
async def test_prewarm_fills_cache_so_checkin_prompt_is_instant() -> None:
    provider = _ScriptedProvider([(0.0, b"mp3")])
    svc = _svc(provider, hedge=0.0)
    ready = await prewarm_uf5_checkin_audio(svc)
    texts = uf5_checkin_prewarm_texts()
    assert ready == len(texts)

    calls_after_prewarm = provider.calls
    for text in texts:
        assert (await svc.synthesize(text)).cached is True
    assert provider.calls == calls_after_prewarm


@pytest.mark.asyncio
async def test_prewarm_skips_failures_without_raising() -> None:
    provider = _ScriptedProvider([(0.0, TtsError(TtsErrorCode.PROVIDER_ERROR, "down"))])
    assert await _svc(provider, hedge=0.0).prewarm(["A", "B"]) == 0


def test_settings_defaults_enable_hedge_and_prewarm() -> None:
    cfg = Settings(_env_file=None)
    assert cfg.VOICE_TTS_HEDGE_DELAY_SECONDS == 1.2
    assert cfg.VOICE_TTS_PREWARM is True
    assert build_tts_service(cfg)._hedge_delay_seconds == 1.2


@pytest.mark.asyncio
async def test_hedge_consumes_sibling_exception_on_same_tick_win() -> None:
    """PR #22 Minor #4: Nếu winner và task lỗi xong cùng tick, .exception() của sibling phải được thu hồi."""
    import gc

    class _SameTickRaceProvider:
        name = "same-tick-race"

        def __init__(self) -> None:
            self.calls = 0
            self.release = asyncio.Event()

        async def synthesize(self, text: str, voice: str) -> tuple[bytes, str]:
            del text, voice
            call_idx = self.calls
            self.calls += 1
            if call_idx == 0:
                await self.release.wait()
                return b"winner-audio", "audio/mpeg"
            self.release.set()
            raise TtsError(TtsErrorCode.PROVIDER_ERROR, "sibling-boom")

    loop = asyncio.get_running_loop()
    loop_errors: list[dict[str, object]] = []
    prev_handler = loop.get_exception_handler()

    def _capture_handler(_loop, context: dict[str, object]) -> None:
        loop_errors.append(context)

    loop.set_exception_handler(_capture_handler)
    try:
        provider = _SameTickRaceProvider()
        svc = TtsService(provider, timeout_seconds=2.0, hedge_delay_seconds=0.02)
        res = await svc.synthesize("Kiểm tra hedge cùng tick")
        assert res.audio_bytes == b"winner-audio"
        assert svc.hedges_started == 1
        await asyncio.sleep(0.01)
        gc.collect()
        assert not loop_errors
    finally:
        loop.set_exception_handler(prev_handler)


@pytest.mark.asyncio
async def test_build_tts_service_limits_edge_internal_retries_when_hedged(monkeypatch) -> None:
    """Khi bật hedge song song, mỗi nhánh Edge chỉ thử 1 lần để tránh nhân 2x2=4 lần NoAudioReceived."""
    from app.services.voice_service import EdgeTtsProvider

    hedged_cfg = Settings(_env_file=None, VOICE_TTS_PROVIDER="edge_tts", VOICE_TTS_HEDGE_DELAY_SECONDS=1.2)
    hedged_svc = build_tts_service(hedged_cfg)
    assert isinstance(hedged_svc._provider, EdgeTtsProvider)
    assert hedged_svc._provider._max_attempts == 1

    unhedged_cfg = Settings(_env_file=None, VOICE_TTS_PROVIDER="edge_tts", VOICE_TTS_HEDGE_DELAY_SECONDS=0.0)
    unhedged_svc = build_tts_service(unhedged_cfg)
    assert isinstance(unhedged_svc._provider, EdgeTtsProvider)
    assert unhedged_svc._provider._max_attempts == 2

    # Mô phỏng Edge chậm > hedge_delay rồi ném NoAudioReceived: tối đa 2 lần gọi tổng (không còn 4 lần)
    class NoAudioReceived(Exception):
        pass

    stream_calls = 0

    class _SlowFailingCommunicate:
        def __init__(self, text: str, voice: str, receive_timeout: int = 15) -> None:
            del text, voice, receive_timeout

        async def stream(self):  # type: ignore[no-untyped-def]
            nonlocal stream_calls
            stream_calls += 1
            await asyncio.sleep(0.06)
            raise NoAudioReceived("No audio was received")
            if False:  # pragma: no cover
                yield {}

    monkeypatch.setattr("app.services.voice_service.edge_tts.Communicate", _SlowFailingCommunicate)
    fast_hedged_cfg = Settings(
        _env_file=None,
        VOICE_TTS_PROVIDER="edge_tts",
        VOICE_TTS_HEDGE_DELAY_SECONDS=0.02,
        VOICE_TTS_TIMEOUT_SECONDS=2.0,
    )
    svc = build_tts_service(fast_hedged_cfg)
    with pytest.raises(TtsError) as exc_info:
        await svc.synthesize("Kiểm tra không nhân đôi retry")
    assert exc_info.value.code == TtsErrorCode.EMPTY_AUDIO
    assert stream_calls == 2


@pytest.mark.asyncio
async def test_edge_circuit_breaker_opens_serves_cache_skips_hedge_on_probe_and_recovers() -> None:
    """Sau N lỗi liên tiếp: Edge mở cầu dao, ưu tiên cache, probe phục hồi chỉ gửi 1 request không hedge."""
    now = [200.0]
    provider = _ScriptedProvider(
        [
            (0.0, b"cached-ok"),
            (0.0, TtsError(TtsErrorCode.EMPTY_AUDIO, "NoAudioReceived")),
            (0.0, TtsError(TtsErrorCode.EMPTY_AUDIO, "NoAudioReceived")),
            # Probe phục hồi chậm hơn hedge_delay (0.08 > 0.02) nhưng không được bắn thêm hedge
            (0.08, b"probe-recovered"),
        ]
    )
    svc = TtsService(
        provider,
        timeout_seconds=2.0,
        hedge_delay_seconds=0.02,
        failure_threshold=2,
        cooldown_seconds=30.0,
        max_cooldown_seconds=120.0,
        clock=lambda: now[0],
    )

    first = await svc.synthesize("Câu có cache")
    assert first.audio_bytes == b"cached-ok"
    assert provider.calls == 1

    # 2 lỗi liên tiếp -> mở cầu dao Edge
    for idx in range(2):
        with pytest.raises(TtsError) as err:
            await svc.synthesize(f"Câu lỗi {idx}")
        assert err.value.code == TtsErrorCode.EMPTY_AUDIO
    assert provider.calls == 3
    assert svc.health_snapshot()["state"] == "open"
    assert svc.health_snapshot()["cooldown_remaining_s"] == pytest.approx(30.0)

    # Request mới fail-fast (<1ms), không gọi thêm provider
    with pytest.raises(TtsError) as blocked:
        await svc.synthesize("Câu bị chặn nhanh")
    assert blocked.value.code == TtsErrorCode.PROVIDER_UNAVAILABLE
    assert blocked.value.detail == "circuit_open:NoAudioReceived"
    assert provider.calls == 3

    # Câu trong cache vẫn trả 200
    hit = await svc.synthesize("Câu có cache")
    assert hit.cached is True
    assert hit.audio_bytes == b"cached-ok"
    assert provider.calls == 3

    # Hết 30s -> probe half-open thành công mà không bắn hedge song song
    now[0] += 30.0
    recovered = await svc.synthesize("Câu phục hồi Edge")
    assert recovered.audio_bytes == b"probe-recovered"
    assert provider.calls == 4
    assert svc.hedges_started == 0
    assert svc.health_snapshot()["state"] == "closed"
    assert svc.health_snapshot()["healthy"] is True


@pytest.mark.asyncio
async def test_edge_prewarm_stops_early_when_circuit_opens() -> None:
    """Prewarm dừng sớm ngay khi Edge mở cầu dao thay vì lặp qua toàn bộ câu mẫu."""
    provider = _ScriptedProvider([(0.0, TtsError(TtsErrorCode.EMPTY_AUDIO, "NoAudioReceived"))])
    svc = TtsService(
        provider,
        timeout_seconds=1.0,
        hedge_delay_seconds=0.0,
        failure_threshold=2,
        cooldown_seconds=30.0,
    )
    ready = await svc.prewarm(["Câu 1", "Câu 2", "Câu 3", "Câu 4", "Câu 5"])
    assert ready == 0
    assert provider.calls == 2
    assert svc.health_snapshot()["state"] == "open"


@pytest.mark.asyncio
async def test_provider_health_tracked_independently_for_gemini_and_edge() -> None:
    """Lỗi 429 của Gemini TTS và lỗi NoAudio của Edge TTS được theo dõi tách biệt hoàn toàn."""
    from types import SimpleNamespace

    from app.services.voice_service import GeminiTtsStreamer

    class _FailingGeminiModels:
        async def generate_content_stream(self, **kwargs):
            del kwargs
            raise type("ClientError", (Exception,), {"code": 429})()

    gemini = GeminiTtsStreamer(
        api_key="fake",
        model="gemini-3.8-flash-lite-tts",
        voice="Sulafat",
        style="",
        client=SimpleNamespace(aio=SimpleNamespace(models=_FailingGeminiModels())),
        rate_limit_cooldown_seconds=60.0,
    )
    edge_provider = _ScriptedProvider([(0.0, b"edge-healthy")])
    edge = TtsService(edge_provider, timeout_seconds=2.0, hedge_delay_seconds=0.0)

    with pytest.raises(TtsError):
        await gemini.open_stream("Kích hoạt 429")
    assert gemini.health_snapshot()["state"] == "open"
    assert edge.health_snapshot()["state"] == "closed"

    # Edge vẫn chạy bình thường khi Gemini đang mở circuit
    edge_res = await edge.synthesize("Edge vẫn khỏe")
    assert edge_res.audio_bytes == b"edge-healthy"
    assert edge.health_snapshot()["healthy"] is True
    assert gemini.health_snapshot()["healthy"] is False


@pytest.mark.asyncio
async def test_edge_timeout_counts_once_and_late_success_heals_circuit() -> None:
    """Timeout từ caller chỉ tính 1 lần lỗi (không cộng đúp khi task nền lỗi) và kết quả về muộn tự phục hồi circuit."""
    provider = _ScriptedProvider([(0.12, b"late-healed")])
    svc = TtsService(
        provider,
        timeout_seconds=0.03,
        hedge_delay_seconds=0.0,
        failure_threshold=1,
        cooldown_seconds=30.0,
    )
    with pytest.raises(TtsError) as exc_info:
        await svc.synthesize("Câu chậm tự phục hồi")
    assert exc_info.value.code == TtsErrorCode.TIMEOUT
    assert svc.health_snapshot()["state"] == "open"
    assert svc.health_snapshot()["consecutive_failures"] == 1

    # Khi task nền hoàn tất muộn -> lưu cache và tự đóng cầu dao lại
    await asyncio.sleep(0.18)
    assert svc.health_snapshot()["state"] == "closed"
    assert svc.health_snapshot()["consecutive_failures"] == 0
    cached = await svc.synthesize("Câu chậm tự phục hồi")
    assert cached.cached is True
    assert cached.audio_bytes == b"late-healed"

    # Trường hợp task nền cũng lỗi sau khi caller timeout -> vẫn chỉ đếm đúng 1 lỗi
    fail_provider = _ScriptedProvider([(0.08, TtsError(TtsErrorCode.EMPTY_AUDIO, "late-empty"))])
    fail_svc = TtsService(
        fail_provider,
        timeout_seconds=0.02,
        hedge_delay_seconds=0.0,
        failure_threshold=2,
        cooldown_seconds=30.0,
    )
    with pytest.raises(TtsError) as err2:
        await fail_svc.synthesize("Câu chậm rồi lỗi")
    assert err2.value.code == TtsErrorCode.TIMEOUT
    await asyncio.sleep(0.12)
    assert fail_svc.health_snapshot()["consecutive_failures"] == 1
    assert fail_svc.health_snapshot()["state"] == "closed"

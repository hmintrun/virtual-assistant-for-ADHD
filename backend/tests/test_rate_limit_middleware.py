"""Kiểm thử toàn diện cho Pure ASGI Sliding-Window Rate Limiting Middleware (WS2)."""

from __future__ import annotations

from uuid import uuid4

import pytest
from httpx import ASGITransport, AsyncClient
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker
from starlette.middleware.base import BaseHTTPMiddleware

from app.api.deps import get_db
from app.core.config import settings
from app.core.database import make_engine
from app.core.middleware import (
    RateLimitMiddleware,
    SlidingWindowRateLimiter,
    get_http_observations_snapshot,
    reset_rate_limiter,
)
from app.core.security import issue_app_access_token
from app.main import app
from app.models import Base, User


@pytest.fixture(autouse=True)
def _isolated_limiter():
    reset_rate_limiter()
    try:
        yield
    finally:
        reset_rate_limiter()


def test_rate_limit_middleware_is_pure_asgi():
    assert not issubclass(RateLimitMiddleware, BaseHTTPMiddleware)


def test_sliding_window_lru_eviction_bounds_memory():
    now_box = [100.0]
    limiter = SlidingWindowRateLimiter(clock=lambda: now_box[0], max_keys=2)

    d1 = limiter.check_and_consume(bucket="voice", subject_key="u1", limit=2, window_seconds=60)
    assert d1.allowed and d1.remaining == 1
    assert limiter.key_count() == 1

    now_box[0] = 110.0
    d2 = limiter.check_and_consume(bucket="voice", subject_key="u2", limit=2, window_seconds=60)
    assert d2.allowed
    assert limiter.key_count() == 2

    # Touch u1 để u2 thành LRU cũ nhất, rồi thêm u3 -> u2 bị đẩy ra ngoài
    now_box[0] = 120.0
    limiter.check_and_consume(bucket="voice", subject_key="u1", limit=2, window_seconds=60)
    limiter.check_and_consume(bucket="voice", subject_key="u3", limit=2, window_seconds=60)
    assert limiter.key_count() == 2

    # u1 vẫn đã dùng 2 lượt trong cửa sổ 60s -> lần 3 bị chặn với Retry-After dương
    d3 = limiter.check_and_consume(bucket="voice", subject_key="u1", limit=2, window_seconds=60)
    assert not d3.allowed
    assert d3.remaining == 0
    assert d3.retry_after_seconds >= 1

    # Tiến thời gian vượt quá window -> mở lại cửa sổ mới
    now_box[0] = 181.0
    d4 = limiter.check_and_consume(bucket="voice", subject_key="u1", limit=2, window_seconds=60)
    assert d4.allowed
    assert d4.remaining == 1


@pytest.mark.asyncio
async def test_rate_limit_passthrough_non_http_and_options_and_client_none():
    seen: list[str] = []

    async def dummy_app(scope, receive, send):
        seen.append(f"{scope['type']}:{scope.get('method', '')}")
        if scope["type"] == "http":
            await send({"type": "http.response.start", "status": 204, "headers": []})
            await send({"type": "http.response.body", "body": b""})

    limiter = SlidingWindowRateLimiter(max_keys=10)
    mw = RateLimitMiddleware(dummy_app, limiter=limiter)

    await mw({"type": "websocket", "path": "/api/v1/voice/tts"}, None, None)  # type: ignore[arg-type]

    messages: list[dict] = []

    async def capture_send(msg):
        messages.append(msg)

    await mw(
        {"type": "http", "method": "OPTIONS", "path": "/api/v1/auth/google", "headers": []},
        None,  # type: ignore[arg-type]
        capture_send,
    )
    assert seen == ["websocket:", "http:OPTIONS"]
    assert limiter.key_count() == 0

    # scope["client"] = None -> fallback an toàn sang "unknown", không crash
    old_enabled = settings.RATE_LIMIT_ENABLED
    old_auth_limit = settings.RATE_LIMIT_AUTH_MAX_REQUESTS
    settings.RATE_LIMIT_ENABLED = True
    settings.RATE_LIMIT_AUTH_MAX_REQUESTS = 1
    try:
        messages.clear()
        await mw(
            {"type": "http", "method": "POST", "path": "/api/v1/auth/google", "headers": [], "client": None},
            None,  # type: ignore[arg-type]
            capture_send,
        )
        assert messages[0]["status"] == 204

        messages.clear()
        await mw(
            {"type": "http", "method": "POST", "path": "/api/v1/auth/google", "headers": [], "client": None},
            None,  # type: ignore[arg-type]
            capture_send,
        )
        assert messages[0]["status"] == 429
    finally:
        settings.RATE_LIMIT_ENABLED = old_enabled
        settings.RATE_LIMIT_AUTH_MAX_REQUESTS = old_auth_limit


@pytest.mark.asyncio
async def test_rate_limit_user_ip_isolation_429_envelope_and_proxy_anti_spoofing(
    monkeypatch, auth_config
):
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    sf = async_sessionmaker(engine, expire_on_commit=False, class_=AsyncSession)

    async def override_get_db():
        async with sf() as session:
            yield session

    uid1 = uuid4()
    uid2 = uuid4()
    async with sf() as db:
        db.add(User(id=uid1, email="rl1@example.com", display_name="RL1", is_active=True))
        db.add(User(id=uid2, email="rl2@example.com", display_name="RL2", is_active=True))
        await db.commit()

    token1 = issue_app_access_token(uid1).access_token
    token2 = issue_app_access_token(uid2).access_token

    monkeypatch.setattr(settings, "RATE_LIMIT_ENABLED", True)
    monkeypatch.setattr(settings, "RATE_LIMIT_WINDOW_SECONDS", 60)
    monkeypatch.setattr(settings, "RATE_LIMIT_VOICE_MAX_REQUESTS", 2)
    monkeypatch.setattr(settings, "RATE_LIMIT_ANALYZE_MAX_REQUESTS", 1)
    monkeypatch.setattr(settings, "RATE_LIMIT_AUTH_MAX_REQUESTS", 2)
    monkeypatch.setattr(settings, "RATE_LIMIT_TRUST_PROXY_HEADERS", False)

    app.dependency_overrides[get_db] = override_get_db
    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            # 1. User 1 gọi /voice/tts vượt ngưỡng -> User 2 cùng IP vẫn được phép
            for i in range(2):
                r = await client.post(
                    "/api/v1/voice/tts",
                    headers={"Authorization": f"Bearer {token1}", "Origin": "http://localhost:8080"},
                    json={"text": f"Xin chao {i}"},
                )
                assert r.status_code == 200
                assert r.headers.get("x-ratelimit-limit") == "2"
                assert r.headers.get("x-ratelimit-remaining") == str(1 - i)
                exposed = r.headers.get("access-control-expose-headers", "").lower()
                assert "retry-after" in exposed
                assert "x-ratelimit-limit" in exposed

            r_blocked = await client.post(
                "/api/v1/voice/tts",
                headers={
                    "Authorization": f"Bearer {token1}",
                    "X-Request-ID": "rl-trace-429",
                    "Origin": "http://localhost:8080",
                },
                json={"text": "Qua nguong"},
            )
            assert r_blocked.status_code == 429
            body = r_blocked.json()
            assert body["error"]["code"] == "RATE_LIMITED"
            assert body["error"]["retryable"] is True
            assert body["error"]["next_action"] == "retry_later"
            assert body["meta"]["request_id"] == "rl-trace-429"
            assert r_blocked.headers.get("x-request-id") == "rl-trace-429"
            assert int(r_blocked.headers["retry-after"]) >= 1
            assert r_blocked.headers.get("x-ratelimit-remaining") == "0"
            assert "retry-after" in r_blocked.headers.get("access-control-expose-headers", "").lower()

            # ObservabilityMiddleware phải ghi nhận 429
            snap = get_http_observations_snapshot()
            assert any(status == 429 for (_, _, status) in snap)

            # User 2 dùng JWT riêng vẫn qua bình thường
            r_u2 = await client.post(
                "/api/v1/voice/tts",
                headers={"Authorization": f"Bearer {token2}"},
                json={"text": "User khac"},
            )
            assert r_u2.status_code == 200

            # 2. Route không thuộc bucket (/capabilities) không bị chặn bởi bucket của analyze/voice
            for _ in range(5):
                r_cap = await client.get(
                    "/api/v1/capabilities",
                    headers={"Authorization": f"Bearer {token1}"},
                )
                assert r_cap.status_code == 200

            # 3. POST /auth/* giới hạn theo IP và giữ SecurityHeaders (Cache-Control: no-store);
            # giả mạo X-Forwarded-For khi TRUST_PROXY_HEADERS=False không lách được limit.
            for idx in range(2):
                r_auth = await client.post(
                    "/api/v1/auth/refresh",
                    headers={"X-Forwarded-For": f"203.0.113.{10 + idx}"},
                    json={"refresh_token": "not-a-valid-jwt"},
                )
                assert r_auth.status_code == 401
            r_auth_429 = await client.post(
                "/api/v1/auth/refresh",
                headers={"X-Forwarded-For": "203.0.113.99"},
                json={"refresh_token": "not-a-valid-jwt"},
            )
            assert r_auth_429.status_code == 429
            assert r_auth_429.headers.get("cache-control") == "no-store"
            assert r_auth_429.headers.get("x-content-type-options") == "nosniff"

            # Khi bật TRUST_PROXY_HEADERS=True thì mỗi IP sau proxy có bucket riêng
            monkeypatch.setattr(settings, "RATE_LIMIT_TRUST_PROXY_HEADERS", True)
            r_auth_proxy = await client.post(
                "/api/v1/auth/refresh",
                headers={"X-Forwarded-For": "198.51.100.77, 10.0.0.1"},
                json={"refresh_token": "not-a-valid-jwt"},
            )
            assert r_auth_proxy.status_code == 401

            # 4. Bearer token hỏng hoặc chứa ký tự latin-1 non-ASCII KHÔNG được gây 500 ở middleware
            r_bad_bearer = await client.post(
                "/api/v1/drafts/draft_1/analyze",
                headers=[(b"authorization", b"Bearer caf\xe9")],
                json={"expected_summary_revision": 1, "expected_planning_input_revision": 1},
            )
            assert r_bad_bearer.status_code == 401
    finally:
        app.dependency_overrides.pop(get_db, None)
        await engine.dispose()


@pytest.mark.asyncio
async def test_rate_limit_dev_user_non_ascii_bearer_never_500s(monkeypatch):
    """Đảm bảo ở AUTH_MODE=dev_user (JWT_SECRET_KEY rỗng), decode_app_access_token không bao giờ làm nổ AppError->500."""
    monkeypatch.setattr(settings, "AUTH_MODE", "dev_user")
    monkeypatch.setattr(settings, "JWT_SECRET_KEY", "")
    monkeypatch.setattr(settings, "RATE_LIMIT_ENABLED", True)
    monkeypatch.setattr(settings, "RATE_LIMIT_ANALYZE_MAX_REQUESTS", 5)

    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
        res = await client.post(
            "/api/v1/drafts/draft_1/analyze",
            headers=[(b"authorization", b"Bearer caf\xe9")],
            json={"expected_summary_revision": 1, "expected_planning_input_revision": 1},
        )
        assert res.status_code == 401
        assert "bearer" in res.headers.get("www-authenticate", "").lower()

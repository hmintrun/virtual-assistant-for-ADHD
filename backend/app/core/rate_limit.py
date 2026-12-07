"""Pure ASGI sliding-window rate limiting middleware bảo vệ các endpoint tốn chi phí cloud và auth."""

from __future__ import annotations

import math
import re
import threading
import time
from collections import OrderedDict, deque
from collections.abc import Callable
from dataclasses import dataclass

from starlette.types import ASGIApp, Message, Receive, Scope, Send

from app.core.config import settings

_ANALYZE_PATH_RE = re.compile(r"^/api/v1/drafts/[^/]+/analyze/?$")
_VOICE_PATH_RE = re.compile(r"^/api/v1/voice(?:/|$)")
_AUTH_ME_PATH_RE = re.compile(r"^/api/v1/auth/me/?$")
_AUTH_PATH_RE = re.compile(r"^/api/v1/auth(?:/|$)")


@dataclass(frozen=True)
class RateLimitDecision:
    """Kết quả đánh giá 1 request theo sliding-window."""

    allowed: bool
    limit: int
    remaining: int
    reset_after_seconds: int
    retry_after_seconds: int


@dataclass(frozen=True)
class _RateLimitRule:
    bucket: str
    max_requests: int
    key_by_user: bool


class SlidingWindowRateLimiter:
    """Bộ đếm sliding-window thread-safe trong bộ nhớ với giới hạn khóa LRU O(1)."""

    def __init__(
        self,
        *,
        clock: Callable[[], float] | None = None,
        max_keys: int | None = None,
    ) -> None:
        self._clock = clock or time.monotonic
        self._max_keys = max_keys
        self._lock = threading.Lock()
        self._buckets: OrderedDict[tuple[str, str], deque[float]] = OrderedDict()

    def reset(self) -> None:
        """Xóa toàn bộ lịch sử đếm trong bộ nhớ."""
        with self._lock:
            self._buckets.clear()

    def key_count(self) -> int:
        """Trả về số khóa đang lưu để kiểm thử giới hạn bộ nhớ."""
        with self._lock:
            return len(self._buckets)

    def check_and_consume(
        self,
        *,
        bucket: str,
        subject_key: str,
        limit: int,
        window_seconds: int,
    ) -> RateLimitDecision:
        """Kiểm tra ngưỡng cửa sổ trượt; chỉ ghi nhận timestamp khi được phép."""
        safe_limit = max(1, int(limit))
        safe_window = max(1.0, float(window_seconds))
        key_cap = (
            max(1, int(self._max_keys))
            if self._max_keys is not None
            else max(1, int(settings.RATE_LIMIT_MAX_KEYS))
        )
        now = float(self._clock())
        cutoff = now - safe_window
        cache_key = (bucket, subject_key)

        with self._lock:
            timestamps = self._buckets.get(cache_key)
            if timestamps is not None:
                while timestamps and timestamps[0] <= cutoff:
                    timestamps.popleft()
                if not timestamps:
                    self._buckets.pop(cache_key, None)
                    timestamps = None
                else:
                    self._buckets.move_to_end(cache_key)

            if timestamps is None:
                while len(self._buckets) >= key_cap:
                    self._buckets.popitem(last=False)
                timestamps = deque()
                self._buckets[cache_key] = timestamps

            used = len(timestamps)
            if used >= safe_limit:
                oldest = timestamps[0]
                wait_seconds = max(1, math.ceil((oldest + safe_window) - now))
                return RateLimitDecision(
                    allowed=False,
                    limit=safe_limit,
                    remaining=0,
                    reset_after_seconds=wait_seconds,
                    retry_after_seconds=wait_seconds,
                )

            timestamps.append(now)
            self._buckets.move_to_end(cache_key)
            remaining = max(0, safe_limit - len(timestamps))
            oldest_after = timestamps[0]
            reset_after = max(1, math.ceil((oldest_after + safe_window) - now))
            return RateLimitDecision(
                allowed=True,
                limit=safe_limit,
                remaining=remaining,
                reset_after_seconds=reset_after,
                retry_after_seconds=0,
            )


_default_rate_limiter = SlidingWindowRateLimiter()


def reset_rate_limiter() -> None:
    """Đặt lại bộ đếm mặc định dùng bởi RateLimitMiddleware (hữu ích giữa các ca test)."""
    _default_rate_limiter.reset()


def _match_rate_limit_rule(method: str, path: str) -> _RateLimitRule | None:
    """Ánh xạ (method, path) sang bucket rate limit phù hợp hoặc None nếu không giới hạn."""
    upper_method = method.upper()
    if upper_method == "POST":
        if _ANALYZE_PATH_RE.match(path):
            return _RateLimitRule(
                bucket="analyze",
                max_requests=int(settings.RATE_LIMIT_ANALYZE_MAX_REQUESTS),
                key_by_user=True,
            )
        if _VOICE_PATH_RE.match(path):
            return _RateLimitRule(
                bucket="voice",
                max_requests=int(settings.RATE_LIMIT_VOICE_MAX_REQUESTS),
                key_by_user=True,
            )
        if _AUTH_PATH_RE.match(path):
            return _RateLimitRule(
                bucket="auth",
                max_requests=int(settings.RATE_LIMIT_AUTH_MAX_REQUESTS),
                key_by_user=False,
            )
    elif upper_method == "GET" and _AUTH_ME_PATH_RE.match(path):
        return _RateLimitRule(
            bucket="auth_me",
            max_requests=int(settings.RATE_LIMIT_AUTH_ME_MAX_REQUESTS),
            key_by_user=True,
        )
    return None


def _get_header_latin1(scope: Scope, target_name: bytes) -> str | None:
    """Đọc header đầu tiên khớp tên theo chuẩn latin-1 để không văng UnicodeDecodeError."""
    lower_target = target_name.lower()
    for name, value in scope.get("headers", ()):
        if name.lower() == lower_target:
            return value.decode("latin-1").strip()
    return None


def _extract_client_ip(scope: Scope) -> str:
    """Lấy IP client an toàn; chỉ tin X-Forwarded-For khi cấu hình RATE_LIMIT_TRUST_PROXY_HEADERS=True."""
    if settings.RATE_LIMIT_TRUST_PROXY_HEADERS:
        forwarded_for = _get_header_latin1(scope, b"x-forwarded-for")
        if forwarded_for:
            first_hop = forwarded_for.split(",", 1)[0].strip()
            if first_hop:
                return first_hop
    client = scope.get("client")
    if isinstance(client, tuple) and client and isinstance(client[0], str) and client[0].strip():
        return client[0].strip()
    return "unknown"


def _extract_subject_key(scope: Scope, *, key_by_user: bool) -> str:
    """Xác định khóa giới hạn theo user JWT đã xác thực (nếu hợp lệ) hoặc theo IP client."""
    client_ip = _extract_client_ip(scope)
    if not key_by_user:
        return f"ip:{client_ip}"

    # Chỉ giải mã Bearer JWT khi cấu hình Google Sign-In đã nạp khóa ký hợp lệ;
    # mọi lỗi (AppError / ValueError / token hỏng) đều rơi êm về khóa IP để router/deps trả 401 chuẩn.
    if settings.AUTH_MODE == "google" and settings.JWT_SECRET_KEY.strip():
        auth_header = _get_header_latin1(scope, b"authorization")
        if auth_header:
            parts = auth_header.split()
            if len(parts) == 2 and parts[0].lower() == "bearer":
                try:
                    from app.core.security import decode_app_access_token

                    claims = decode_app_access_token(parts[1])
                    return f"user:{claims.user_id}"
                except Exception:
                    pass
    return f"ip:{client_ip}"


def _build_rate_limit_headers(decision: RateLimitDecision) -> dict[str, str]:
    headers = {
        "X-RateLimit-Limit": str(decision.limit),
        "X-RateLimit-Remaining": str(decision.remaining),
        "X-RateLimit-Reset": str(decision.reset_after_seconds),
    }
    if not decision.allowed:
        headers["Retry-After"] = str(decision.retry_after_seconds)
    return headers


class RateLimitMiddleware:
    """Pure ASGI middleware giới hạn tần suất gọi API theo user/IP bằng cửa sổ trượt."""

    def __init__(
        self,
        app: ASGIApp,
        *,
        limiter: SlidingWindowRateLimiter | None = None,
    ) -> None:
        self.app = app
        self._limiter = limiter

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http" or not settings.RATE_LIMIT_ENABLED:
            await self.app(scope, receive, send)
            return

        method = str(scope.get("method", "GET")).upper()
        if method == "OPTIONS":
            await self.app(scope, receive, send)
            return

        path = str(scope.get("path", ""))
        rule = _match_rate_limit_rule(method, path)
        if rule is None:
            await self.app(scope, receive, send)
            return

        limiter = self._limiter or _default_rate_limiter
        subject_key = _extract_subject_key(scope, key_by_user=rule.key_by_user)
        decision = limiter.check_and_consume(
            bucket=rule.bucket,
            subject_key=subject_key,
            limit=rule.max_requests,
            window_seconds=settings.RATE_LIMIT_WINDOW_SECONDS,
        )
        rl_headers = _build_rate_limit_headers(decision)

        if not decision.allowed:
            from app.core.middleware import _send_json_error

            await _send_json_error(
                scope,
                receive,
                send,
                status_code=429,
                code="RATE_LIMITED",
                message="Bạn thao tác quá nhanh, vui lòng thử lại sau ít giây.",
                next_action="retry_later",
                retryable=True,
                headers=rl_headers,
            )
            return

        encoded_headers = [
            (k.lower().encode("ascii"), v.encode("ascii")) for k, v in rl_headers.items()
        ]
        header_names = {k for k, _ in encoded_headers}

        async def send_wrapper(message: Message) -> None:
            if message["type"] == "http.response.start":
                headers = [
                    (k, v)
                    for k, v in message.get("headers", [])
                    if k.lower() not in header_names
                ]
                headers.extend(encoded_headers)
                message = {**message, "headers": headers}
            await send(message)

        await self.app(scope, receive, send_wrapper)

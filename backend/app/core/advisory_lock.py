"""Khóa điều phối phân tán đa worker bằng PostgreSQL Advisory Lock và fallback SQLite."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from dataclasses import dataclass

from sqlalchemy import text
from sqlalchemy.ext.asyncio import AsyncConnection, AsyncEngine

ADVISORY_LOCK_CALENDAR_SYNC = 4820101
ADVISORY_LOCK_MAINTENANCE = 4820102


@dataclass
class _LocalLockEntry:
    lock: asyncio.Lock
    waiters: int = 0


_LOCAL_LOCKS: dict[tuple[int, int, int], _LocalLockEntry] = {}


@asynccontextmanager
async def _sqlite_nonblocking_lock(engine: AsyncEngine, lock_key: int) -> AsyncGenerator[bool]:
    loop_id = id(asyncio.get_running_loop())
    registry_key = (loop_id, id(engine), int(lock_key))
    entry = _LOCAL_LOCKS.get(registry_key)
    if entry is None:
        entry = _LocalLockEntry(lock=asyncio.Lock())
        _LOCAL_LOCKS[registry_key] = entry

    if entry.lock.locked():
        yield False
        return

    entry.waiters += 1
    acquired = False
    try:
        await entry.lock.acquire()
        acquired = True
        yield True
    finally:
        if acquired and entry.lock.locked():
            entry.lock.release()
        entry.waiters -= 1
        if entry.waiters <= 0 and not entry.lock.locked():
            if _LOCAL_LOCKS.get(registry_key) is entry:
                _LOCAL_LOCKS.pop(registry_key, None)


@asynccontextmanager
async def advisory_lock(
    engine: AsyncEngine,
    lock_key: int,
    *,
    unlock_timeout_seconds: float = 5.0,
) -> AsyncGenerator[bool]:
    """Thử giữ khóa advisory non-blocking; tự hủy kết nối PG nếu không thể nhả khóa an toàn."""
    dialect_name = engine.dialect.name
    if dialect_name != "postgresql":
        async with _sqlite_nonblocking_lock(engine, lock_key) as acquired:
            yield acquired
        return

    conn: AsyncConnection | None = None
    acquired = False
    unlocked = False
    try:
        async with engine.connect() as raw_conn:
            conn = await raw_conn.execution_options(isolation_level="AUTOCOMMIT")
            result = await conn.execute(
                text("SELECT pg_try_advisory_lock(CAST(:k AS bigint))"),
                {"k": int(lock_key)},
            )
            acquired = bool(result.scalar())
            if not acquired:
                yield False
                return
            try:
                yield True
            finally:
                unlock_task = asyncio.ensure_future(
                    conn.execute(
                        text("SELECT pg_advisory_unlock(CAST(:k AS bigint))"),
                        {"k": int(lock_key)},
                    )
                )
                try:
                    await asyncio.wait_for(
                        asyncio.shield(unlock_task),
                        timeout=max(0.5, float(unlock_timeout_seconds)),
                    )
                    unlocked = True
                except BaseException:
                    # Tiêu thụ ngoại lệ nếu task tách rời tiếp tục fail sau invalidate.
                    unlock_task.add_done_callback(
                        lambda t: t.exception() if not t.cancelled() else None
                    )
                    # pg_try_advisory_lock giữ ở mức phiên PG; nếu unlock thất bại hoặc bị hủy
                    # thì bắt buộc hủy kết nối vật lý để không trả connection vẫn giữ lock về pool.
                    if not conn.invalidated:
                        await conn.invalidate()
                    raise
    except BaseException:
        if conn is not None and acquired and not unlocked and not conn.invalidated:
            await conn.invalidate()
        raise

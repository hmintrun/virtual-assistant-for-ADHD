# Entrypoint FastAPI app và cấu hình middleware, router cho ProPlan VA
import asyncio
import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import PlainTextResponse

from app.api.deps import DbSessionDep
from app.api.v1.router import api_router
from app.api.v1.system import health_check, metrics_endpoint
from app.core.advisory_lock import ADVISORY_LOCK_CALENDAR_SYNC, advisory_lock
from app.core.config import settings
from app.core.database import get_engine, session_factory
from app.core.errors import register_exception_handlers
from app.core.middleware import (
    BodySizeLimitMiddleware,
    ObservabilityMiddleware,
    RateLimitMiddleware,
    RequestIdMiddleware,
    SecurityHeadersMiddleware,
    install_access_log_redaction_filter,
)
from app.core.security import validate_auth_configuration
from app.services.calendar_sync_worker import process_calendar_sync_jobs
from app.services.maintenance_worker import run_maintenance_cycle
from app.services.tts_prewarm import prewarm_uf5_checkin_audio
from app.services.voice_service import get_tts_service

logger = logging.getLogger(__name__)


async def _calendar_sync_background_loop():
    """Background task định kỳ quét và xử lý các Outbox sync jobs (bọc advisory lock mỗi tick)."""
    engine = get_engine()
    session_maker = session_factory(engine)
    while True:
        try:
            async with advisory_lock(engine, ADVISORY_LOCK_CALENDAR_SYNC) as acquired:
                if acquired:
                    async with session_maker() as session:
                        await process_calendar_sync_jobs(
                            session, limit=10, skip_busy_connections=True
                        )
        except asyncio.CancelledError:
            break
        except Exception as exc:
            logger.debug("[CalendarSyncWorker] Loop exception: %s", exc)
        await asyncio.sleep(settings.CALENDAR_SYNC_WORKER_INTERVAL_SECONDS)


async def _maintenance_background_loop():
    """Background task định kỳ quét gợi ý A20 và phát hiện đề xuất UF6 lỗi thời."""
    engine = get_engine()
    session_maker = session_factory(engine)
    try:
        initial_delay = max(0.0, float(settings.MAINTENANCE_WORKER_INITIAL_DELAY_SECONDS))
        if initial_delay > 0:
            await asyncio.sleep(initial_delay)
    except asyncio.CancelledError:
        return

    while True:
        try:
            await run_maintenance_cycle(
                session_maker,
                engine,
                a20_limit=settings.MAINTENANCE_A20_BATCH_LIMIT,
                stale_limit=settings.MAINTENANCE_STALE_PROPOSAL_BATCH_LIMIT,
            )
        except asyncio.CancelledError:
            break
        except Exception as exc:
            logger.debug("[MaintenanceWorker] Loop exception: %s", exc)
        await asyncio.sleep(settings.MAINTENANCE_WORKER_INTERVAL_SECONDS)


@asynccontextmanager
async def lifespan(app: FastAPI):
    validate_auth_configuration()
    worker_task = None
    maintenance_task = None
    testing = getattr(settings, "TESTING", False)
    if settings.ENABLE_CALENDAR_SYNC_WORKER and not testing:
        worker_task = asyncio.create_task(_calendar_sync_background_loop())
    if settings.ENABLE_MAINTENANCE_WORKER and not testing:
        maintenance_task = asyncio.create_task(_maintenance_background_loop())
    # Chạy nền, không chặn server mở cổng: render sẵn audio câu hỏi Check-in UF5.
    prewarm_task = None
    if settings.VOICE_TTS_PREWARM and settings.VOICE_TTS_PROVIDER == "edge_tts" and not testing:
        prewarm_task = asyncio.create_task(prewarm_uf5_checkin_audio(get_tts_service()))
    try:
        yield
    finally:
        for task in (worker_task, maintenance_task, prewarm_task):
            if task and not task.done():
                task.cancel()
                try:
                    await task
                except asyncio.CancelledError:
                    pass


install_access_log_redaction_filter()

app = FastAPI(title=settings.PROJECT_NAME, lifespan=lifespan)

app.add_middleware(BodySizeLimitMiddleware)
app.add_middleware(RateLimitMiddleware)
app.add_middleware(ObservabilityMiddleware)
app.add_middleware(
    CORSMiddleware,
    allow_origins=settings.browser_origins,
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
    expose_headers=[
        "X-Request-ID",
        "Retry-After",
        "X-RateLimit-Limit",
        "X-RateLimit-Remaining",
        "X-RateLimit-Reset",
    ],
)
app.add_middleware(RequestIdMiddleware)
app.add_middleware(SecurityHeadersMiddleware)

register_exception_handlers(app)
app.include_router(api_router)


@app.get("/health", include_in_schema=False)
async def root_health_check(db: DbSessionDep) -> dict[str, str]:
    return await health_check(db=db)


@app.get("/metrics", include_in_schema=False, response_class=PlainTextResponse)
async def root_metrics(request: Request, db: DbSessionDep) -> PlainTextResponse:
    return await metrics_endpoint(request=request, db=db)

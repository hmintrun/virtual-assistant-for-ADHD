"""Worker nền nhẹ chạy định kỳ cho A20 (gợi ý hệ số đệm UF7) và phát hiện đề xuất UF6 lỗi thời."""

from __future__ import annotations

import logging
import threading
from dataclasses import dataclass
from datetime import UTC, datetime
from uuid import UUID

from sqlalchemy import and_, exists, func, or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncEngine, AsyncSession, async_sessionmaker

from app.core.advisory_lock import ADVISORY_LOCK_MAINTENANCE, advisory_lock
from app.models.schedule_proposal import RescheduleProposal
from app.models.settings import AdaptationSuggestion as SuggestionRow
from app.models.step import Step as StepRow
from app.models.system import AuditEvent
from app.models.task import Task as TaskRow
from app.models.user import User as UserRow
from app.models.user import UserPreference as PreferenceRow
from app.services import reschedule_service, settings_service
from app.services.thought_audio_storage import get_thought_audio_storage

logger = logging.getLogger(__name__)

_state_lock = threading.Lock()
_a20_last_user_id: UUID | None = None
_stale_last_cursor: tuple[datetime, UUID] | None = None
_stale_known_ids: set[UUID] = set()
_snapshot: dict[str, int] = {
    "stale_pending_proposals": 0,
    "a20_suggestions_created_total": 0,
    "stale_events_recorded_total": 0,
    "thought_audio_blobs_expired_deleted_total": 0,
    "cycles_completed_total": 0,
    "cycles_skipped_lock_busy_total": 0,
}


@dataclass(frozen=True)
class ThoughtAudioCleanupStats:
    """Thống kê một lượt dọn dẹp audio blob của Thought quá hạn TTL 30 ngày."""

    blobs_deleted: int
    thoughts_cleared: int


@dataclass(frozen=True)
class A20SweepStats:
    """Thống kê một lượt quét gợi ý hệ số đệm A20."""

    users_scanned: int
    suggestions_created: int
    user_errors: int


@dataclass(frozen=True)
class StaleProposalSweepStats:
    """Thống kê một lượt kiểm tra đề xuất UF6 lỗi thời (chỉ đọc + ghi AuditEvent)."""

    proposals_scanned: int
    stale_count: int
    audit_events_recorded: int
    evaluation_errors: int


@dataclass(frozen=True)
class MaintenanceCycleResult:
    """Kết quả trọn vẹn 1 chu kỳ chạy của maintenance worker."""

    skipped_lock_busy: bool
    a20: A20SweepStats | None
    stale_proposals: StaleProposalSweepStats | None
    thought_audio_cleanup: ThoughtAudioCleanupStats | None = None


def get_maintenance_worker_snapshot() -> dict[str, int]:
    """Trả về bản sao thread-safe các bộ đếm/gauge nội bộ cho endpoint /metrics."""
    with _state_lock:
        return dict(_snapshot)


def reset_maintenance_worker_snapshot() -> None:
    """Đặt lại trạng thái nội bộ và cursor của maintenance worker (dùng trong test)."""
    global _a20_last_user_id, _stale_last_cursor
    with _state_lock:
        _a20_last_user_id = None
        _stale_last_cursor = None
        _stale_known_ids.clear()
        for key in _snapshot:
            _snapshot[key] = 0


def _ensure_utc_now(now: datetime | None) -> datetime:
    if now is None:
        return datetime.now(UTC)
    if now.tzinfo is None:
        return now.replace(tzinfo=UTC)
    return now.astimezone(UTC)


async def _fetch_a20_candidate_user_ids(
    db: AsyncSession,
    *,
    calc_now: datetime,
    limit: int,
    cursor: UUID | None,
) -> list[UUID]:
    safe_limit = max(1, int(limit))
    pending_sugg_exists = exists(
        select(1).where(
            SuggestionRow.user_id == UserRow.id,
            SuggestionRow.kind == "buffer_multiplier",
            SuggestionRow.status == "pending",
        )
    )
    active_cooldown_exists = exists(
        select(1).where(
            PreferenceRow.user_id == UserRow.id,
            PreferenceRow.suggestion_cooldown_until.is_not(None),
            PreferenceRow.suggestion_cooldown_until > calc_now,
        )
    )

    def _build_stmt(*, after_cursor: UUID | None, up_to_cursor: UUID | None, row_limit: int):
        stmt = (
            select(UserRow.id)
            .join(StepRow, StepRow.user_id == UserRow.id)
            .join(TaskRow, TaskRow.id == StepRow.task_id)
            .where(
                UserRow.is_active.is_(True),
                StepRow.status == "completed",
                StepRow.estimated_base_seconds > 0,
                StepRow.estimate_source != "scope_modified",
                TaskRow.status != "cancelled",
                ~pending_sugg_exists,
                ~active_cooldown_exists,
            )
            .group_by(UserRow.id)
            .having(func.count(StepRow.id) >= settings_service.SUGGESTION_MIN_SAMPLES)
        )
        if after_cursor is not None:
            stmt = stmt.where(UserRow.id > after_cursor)
        if up_to_cursor is not None:
            stmt = stmt.where(UserRow.id <= up_to_cursor)
        return stmt.order_by(UserRow.id.asc()).limit(row_limit)

    if cursor is None:
        return list((await db.scalars(_build_stmt(after_cursor=None, up_to_cursor=None, row_limit=safe_limit))).all())

    first_batch = list(
        (await db.scalars(_build_stmt(after_cursor=cursor, up_to_cursor=None, row_limit=safe_limit))).all()
    )
    if len(first_batch) >= safe_limit:
        return first_batch

    remaining = safe_limit - len(first_batch)
    wrap_batch = list(
        (await db.scalars(_build_stmt(after_cursor=None, up_to_cursor=cursor, row_limit=remaining))).all()
    )
    return [*first_batch, *wrap_batch]


async def run_a20_buffer_adaptation_sweep(
    session_maker: async_sessionmaker[AsyncSession],
    *,
    now: datetime | None = None,
    limit: int = 50,
) -> A20SweepStats:
    """Quét luân phiên từng người dùng đủ điều kiện để đánh giá A20 ở phiên DB riêng biệt."""
    global _a20_last_user_id
    calc_now = _ensure_utc_now(now)
    with _state_lock:
        cursor = _a20_last_user_id

    async with session_maker() as list_db:
        candidate_ids = await _fetch_a20_candidate_user_ids(
            list_db,
            calc_now=calc_now,
            limit=limit,
            cursor=cursor,
        )
        if list_db.in_transaction():
            await list_db.rollback()

    created_count = 0
    error_count = 0
    for uid in candidate_ids:
        try:
            async with session_maker() as user_db:
                try:
                    existing_pending = await user_db.scalar(
                        select(SuggestionRow.id)
                        .where(
                            SuggestionRow.user_id == uid,
                            SuggestionRow.kind == "buffer_multiplier",
                            SuggestionRow.status == "pending",
                        )
                        .limit(1)
                    )
                    if existing_pending is not None:
                        continue
                    suggestion = await settings_service.get_current_suggestion(
                        user_db,
                        user_id=str(uid),
                        kind="buffer_multiplier",
                        now=calc_now,
                        commit_if_created=True,
                    )
                    if suggestion is not None:
                        created_count += 1
                finally:
                    # Đảm bảo nhả sạch mọi khóa SELECT ... FOR UPDATE nếu hàm trả về None mà chưa commit.
                    if user_db.in_transaction():
                        await user_db.rollback()
        except Exception as exc:
            error_count += 1
            logger.warning("[MaintenanceWorker] A20 evaluation failed for user %s: %s", uid, exc)

    if candidate_ids:
        with _state_lock:
            _a20_last_user_id = candidate_ids[-1]

    if created_count > 0:
        with _state_lock:
            _snapshot["a20_suggestions_created_total"] += created_count

    return A20SweepStats(
        users_scanned=len(candidate_ids),
        suggestions_created=created_count,
        user_errors=error_count,
    )


async def _fetch_pending_proposals_batch(
    db: AsyncSession,
    *,
    limit: int,
    cursor: tuple[datetime, UUID] | None,
) -> list[RescheduleProposal]:
    """Lấy lô đề xuất `pending` xoay vòng theo keyset `(updated_at, id)` chống đói lô cuối."""
    safe_limit = max(1, int(limit))

    def _build_stmt(
        *,
        after_cursor: tuple[datetime, UUID] | None,
        up_to_cursor: tuple[datetime, UUID] | None,
        row_limit: int,
    ):
        stmt = select(RescheduleProposal).where(RescheduleProposal.status == "pending")
        if after_cursor is not None:
            c_ts, c_id = after_cursor
            stmt = stmt.where(
                or_(
                    RescheduleProposal.updated_at > c_ts,
                    and_(
                        RescheduleProposal.updated_at == c_ts,
                        RescheduleProposal.id > c_id,
                    ),
                )
            )
        if up_to_cursor is not None:
            c_ts, c_id = up_to_cursor
            stmt = stmt.where(
                or_(
                    RescheduleProposal.updated_at < c_ts,
                    and_(
                        RescheduleProposal.updated_at == c_ts,
                        RescheduleProposal.id <= c_id,
                    ),
                )
            )
        return stmt.order_by(
            RescheduleProposal.updated_at.asc(),
            RescheduleProposal.id.asc(),
        ).limit(row_limit)

    if cursor is None:
        return list(
            (await db.scalars(_build_stmt(after_cursor=None, up_to_cursor=None, row_limit=safe_limit))).all()
        )

    first_batch = list(
        (await db.scalars(_build_stmt(after_cursor=cursor, up_to_cursor=None, row_limit=safe_limit))).all()
    )
    if len(first_batch) >= safe_limit:
        return first_batch

    remaining = safe_limit - len(first_batch)
    wrap_batch = list(
        (await db.scalars(_build_stmt(after_cursor=None, up_to_cursor=cursor, row_limit=remaining))).all()
    )
    return [*first_batch, *wrap_batch]


async def run_stale_proposal_sweep(
    db: AsyncSession,
    *,
    now: datetime | None = None,
    limit: int = 100,
) -> StaleProposalSweepStats:
    """Quét read-only các đề xuất UF6 pending để ghi AuditEvent lỗi thời; giữ nguyên lịch chính thức."""
    global _stale_last_cursor
    calc_now = _ensure_utc_now(now)
    safe_limit = max(1, int(limit))
    with _state_lock:
        cursor = _stale_last_cursor

    pending_rows = await _fetch_pending_proposals_batch(
        db,
        limit=safe_limit,
        cursor=cursor,
    )

    stale_rows: list[RescheduleProposal] = []
    errored_ids: set[UUID] = set()
    eval_errors = 0
    for proposal in pending_rows:
        prop_id = proposal.id
        try:
            async with db.begin_nested():
                stale, _, _ = await reschedule_service._evaluate_proposal_staleness(
                    db,
                    proposal.user_id,
                    proposal,
                    calc_now,
                )
            if stale:
                stale_rows.append(proposal)
        except Exception as exc:
            eval_errors += 1
            errored_ids.add(prop_id)
            logger.warning(
                "[MaintenanceWorker] Stale check failed for proposal %s: %s",
                prop_id,
                exc,
            )

    recorded_count = 0
    if stale_rows:
        candidate_events: list[tuple[RescheduleProposal, str]] = [
            (prop, f"proposal_stale:{prop.id}:rev:{prop.proposal_revision}")
            for prop in stale_rows
        ]
        event_ids = [ev_id for _, ev_id in candidate_events]
        existing_ids = set(
            (
                await db.scalars(
                    select(AuditEvent.event_id).where(AuditEvent.event_id.in_(event_ids))
                )
            ).all()
        )
        next_cursor = (
            (_ensure_utc_now(pending_rows[-1].updated_at), pending_rows[-1].id)
            if pending_rows
            else None
        )
        stale_batch_ids = {p.id for p in stale_rows}
        scanned_ids = {p.id for p in pending_rows}

        missing = [(prop, ev_id) for prop, ev_id in candidate_events if ev_id not in existing_ids]
        for prop, ev_id in missing:
            try:
                async with db.begin_nested():
                    db.add(
                        AuditEvent(
                            user_id=prop.user_id,
                            event_id=ev_id,
                            event_type="proposal_stale_detected",
                            resource_ref={
                                "proposal_id": str(prop.id),
                                "trigger_reason": prop.trigger_reason,
                                "proposal_revision": prop.proposal_revision,
                            },
                            occurred_at=calc_now,
                            received_at=calc_now,
                            resource_revision=prop.proposal_revision,
                        )
                    )
                    await db.flush()
                recorded_count += 1
            except IntegrityError:
                continue

        if recorded_count > 0:
            await db.commit()
    else:
        next_cursor = (
            (_ensure_utc_now(pending_rows[-1].updated_at), pending_rows[-1].id)
            if pending_rows
            else None
        )
        stale_batch_ids: set[UUID] = set()
        scanned_ids = {p.id for p in pending_rows}

    active_pending_ids = set(
        (
            await db.scalars(
                select(RescheduleProposal.id).where(RescheduleProposal.status == "pending")
            )
        ).all()
    )

    if db.in_transaction():
        await db.rollback()

    with _state_lock:
        _stale_last_cursor = next_cursor
        _stale_known_ids.difference_update(scanned_ids - stale_batch_ids - errored_ids)
        _stale_known_ids.update(stale_batch_ids)
        _stale_known_ids.intersection_update(active_pending_ids)
        _snapshot["stale_pending_proposals"] = len(_stale_known_ids)
        _snapshot["stale_events_recorded_total"] += recorded_count

    return StaleProposalSweepStats(
        proposals_scanned=len(pending_rows),
        stale_count=len(stale_rows),
        audit_events_recorded=recorded_count,
        evaluation_errors=eval_errors,
    )


async def run_thought_audio_ttl_cleanup_sweep(
    db: AsyncSession,
    *,
    now: datetime | None = None,
    limit: int = 200,
) -> ThoughtAudioCleanupStats:
    """Xóa các audio blob đã quá `retention_expires_at` (TTL 30 ngày) và xóa `audio_storage_ref`."""
    calc_now = _ensure_utc_now(now)
    deleted_blobs, cleared_thoughts = await get_thought_audio_storage().delete_expired_blobs(
        db, now=calc_now, limit=limit
    )
    if deleted_blobs > 0 or cleared_thoughts > 0:
        await db.commit()
    elif db.in_transaction():
        await db.rollback()

    if deleted_blobs > 0:
        with _state_lock:
            _snapshot["thought_audio_blobs_expired_deleted_total"] += deleted_blobs

    return ThoughtAudioCleanupStats(
        blobs_deleted=deleted_blobs,
        thoughts_cleared=cleared_thoughts,
    )


async def run_maintenance_cycle(
    session_maker: async_sessionmaker[AsyncSession],
    engine: AsyncEngine,
    *,
    now: datetime | None = None,
    a20_limit: int = 50,
    stale_limit: int = 100,
) -> MaintenanceCycleResult:
    """Chạy 1 chu kỳ bảo trì hoàn chỉnh dưới PostgreSQL Advisory Lock (hoặc SQLite lock)."""
    async with advisory_lock(engine, ADVISORY_LOCK_MAINTENANCE) as acquired:
        if not acquired:
            with _state_lock:
                _snapshot["cycles_skipped_lock_busy_total"] += 1
            return MaintenanceCycleResult(
                skipped_lock_busy=True,
                a20=None,
                stale_proposals=None,
                thought_audio_cleanup=None,
            )

        a20_stats = await run_a20_buffer_adaptation_sweep(
            session_maker,
            now=now,
            limit=a20_limit,
        )
        async with session_maker() as stale_db:
            stale_stats = await run_stale_proposal_sweep(
                stale_db,
                now=now,
                limit=stale_limit,
            )
        async with session_maker() as cleanup_db:
            audio_cleanup_stats = await run_thought_audio_ttl_cleanup_sweep(
                cleanup_db,
                now=now,
            )

        with _state_lock:
            _snapshot["cycles_completed_total"] += 1

        return MaintenanceCycleResult(
            skipped_lock_busy=False,
            a20=a20_stats,
            stale_proposals=stale_stats,
            thought_audio_cleanup=audio_cleanup_stats,
        )

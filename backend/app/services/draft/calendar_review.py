"""UF1 – nguồn của các khung được chọn từ Calendar và rà soát khi đổi lịch đọc."""

from __future__ import annotations

import asyncio
from collections import defaultdict
from datetime import UTC, datetime, timedelta
from uuid import UUID
from zoneinfo import ZoneInfo

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import CalendarConnection
from app.models.planning import PlanningDraft as DraftRow
from app.schemas.availability import DraftAvailability
from app.schemas.calendar import CalendarSlotReview, CalendarSlotSelection
from app.schemas.draft import PlanningDraft
from app.services.calendar_service import CalendarService
from app.services.command_service import command_hash
from app.services.google_calendar_client import CalendarClientError
from app.services.planning.calendar_ingestion import normalize_google_event


def read_source_key(connection_id: UUID, account: str, calendar_ids: list[str]) -> str:
    """Đổi lịch ghi hay thứ tự ID không làm đổi tập nguồn đọc."""
    names = {name.strip() for name in calendar_ids if name.strip()} or {"primary"}
    if account in names:
        names.remove(account)
        names.add("primary")
    return command_hash("calendar_read_sources", str(connection_id), sorted(names))


def retained_selections(
    availability: DraftAvailability | None,
    selections: list[CalendarSlotSelection],
) -> list[CalendarSlotSelection]:
    if not availability or not selections:
        return []
    tz = ZoneInfo(availability.timezone)
    windows = {
        (
            datetime.combine(day.date, interval.start_local, tzinfo=tz).astimezone(UTC),
            datetime.combine(day.date, interval.end_local, tzinfo=tz).astimezone(UTC),
        )
        for day in availability.date_overrides
        for interval in day.intervals
    }
    return [item for item in selections if (item.start_at, item.end_at) in windows]


async def validate_selections(
    db: AsyncSession,
    owner: UUID,
    availability: DraftAvailability | None,
    selections: list[CalendarSlotSelection],
) -> None:
    ids = {item.connection_id for item in selections}
    owned = set(
        await db.scalars(
            select(CalendarConnection.id).where(
                CalendarConnection.user_id == owner, CalendarConnection.id.in_(ids)
            )
        )
    )
    if (
        owned != ids
        or len({(s.start_at, s.end_at) for s in selections}) != len(selections)
        or retained_selections(availability, selections) != selections
    ):
        raise AppError(
            status_code=422,
            code="VALIDATION_ERROR",
            message="Nguồn lịch hoặc khoảng đã chọn không khớp với giờ rảnh của bản nháp.",
            next_action="fix_request",
        )


def _unknown(item: CalendarSlotSelection) -> CalendarSlotReview:
    return CalendarSlotReview(selection=item, status="unverified", reason="CALENDAR_UNAVAILABLE")


async def _review_connection(
    service: CalendarService,
    owner: UUID,
    connection_id: UUID,
    selections: list[CalendarSlotSelection],
    timezone: str,
) -> list[CalendarSlotReview]:
    conn = await service.get_connection_by_id(owner, connection_id)
    if not conn or conn.connection_state in {"disconnected", "needs_reconnect"}:
        return [_unknown(item) for item in selections]

    read_ids = list(
        dict.fromkeys(cid.strip() for cid in conn.read_calendar_ids if cid.strip())
    ) or ["primary"]
    key = read_source_key(connection_id, conn.account_ref, read_ids)
    changed = [item for item in selections if item.read_source_key != key]
    if not changed:
        return []
    # Chỉ dùng dấu nguồn để quyết định rà soát. Quyền đọc và danh sách lịch
    # luôn theo kết nối hiện tại của chủ bản nháp.
    try:
        token = await service.get_valid_access_token(conn)
        if service.db.in_transaction():
            await service.db.rollback()
        busy = []
        pending = sorted(changed, key=lambda item: item.start_at)
        while pending:
            start = pending[0].start_at
            limit = start + timedelta(days=31)
            batch = [item for item in pending if item.end_at <= limit]
            pending = [item for item in pending if item.end_at > limit]
            end = max(item.end_at for item in batch)
            for cid in read_ids:
                events = await service.client.list_events(token, cid, start, end)
                for raw in events:
                    event = normalize_google_event(
                        raw, str(connection_id), cid, user_tz_name=timezone
                    )
                    if event:
                        busy.append((event.start_at, event.end_at))
    except (CalendarClientError, TimeoutError, ValueError):
        return [_unknown(item) for item in changed]

    live = await service.get_connection_by_id(owner, connection_id)
    if (
        not live
        or live.connection_state in {"disconnected", "needs_reconnect"}
        or read_source_key(connection_id, live.account_ref, live.read_calendar_ids) != key
    ):
        return [
            CalendarSlotReview(selection=item, status="unverified", reason="SOURCE_CHANGED")
            for item in selections
        ]

    reviews = []
    for item in changed:
        conflict = any(start < item.end_at and end > item.start_at for start, end in busy)
        reviews.append(
            CalendarSlotReview(
                selection=item,
                status="conflict" if conflict else "valid",
                reason="CALENDAR_BUSY" if conflict else "AVAILABLE",
            )
        )
    return reviews


async def review_sources(
    db: AsyncSession,
    owner: UUID,
    draft_id: UUID,
    draft: PlanningDraft,
) -> list[CalendarSlotReview]:
    """Chỉ chạy khi mở chi tiết nháp. Không lưu trạng thái tạm vào summary."""
    availability = draft.summary.availability
    if not availability:
        return []
    grouped: dict[UUID, list[CalendarSlotSelection]] = defaultdict(list)
    for item in retained_selections(availability, draft.calendar_selections):
        grouped[item.connection_id].append(item)
    service = CalendarService(db)
    reviews: list[CalendarSlotReview] = []
    try:
        async with asyncio.timeout(3):
            for cid, items in grouped.items():
                reviews.extend(
                    await _review_connection(service, owner, cid, items, availability.timezone)
                )
    except TimeoutError:
        return [_unknown(item) for item in draft.calendar_selections]
    if reviews:
        revision = await db.scalar(
            select(DraftRow.summary_revision).where(
                DraftRow.user_id == owner, DraftRow.id == draft_id
            )
        )
        if revision != draft.summary_revision:
            return [
                CalendarSlotReview(selection=item, status="unverified", reason="SOURCE_CHANGED")
                for item in draft.calendar_selections
            ]
    return reviews

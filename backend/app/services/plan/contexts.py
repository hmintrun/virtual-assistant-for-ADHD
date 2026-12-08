"""Quản lý CalendarContext và tổng hợp nguồn bận/rảnh (`_sources`) cho UF2."""

from __future__ import annotations

from datetime import UTC
from uuid import uuid4

from pydantic import ValidationError
from sqlalchemy import or_, select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.calendar import (
    CalendarConnection,
    CalendarEventLink,
    PlanningContext,
)
from app.models.session import Session as SessionRow
from app.schemas.calendar import (
    CalendarContext,
    PlanningContextCreateRequest,
)
from app.schemas.common import (
    AvailabilityRef,
    CalendarContextRef,
    FieldError,
    SourceRevisions,
    TimeInterval,
)
from app.schemas.draft import PlanningDraft
from app.services import draft_service
from app.services.plan._facade import datetime_cls
from app.services.plan.helpers import (
    PlanningSources,
    _availability,
    _error,
    _hash,
    _invalid,
    _lock_user,
    _read_draft,
    _receipt,
    _record,
    _require_draft,
    _schedule_revision,
    _session_schema,
    _uuid,
    get_preferences,
)
from app.services.scheduler_engine import (
    ingest_calendar_sources,
    validate_planning_prerequisites,
)


def _context_schema(row: PlanningContext, *, source_draft_id: str | None) -> CalendarContext:
    ref = None
    if row.availability_id is not None:
        revision = row.availability_revision
        if revision is None:
            raise _error("SOURCE_CHANGED", "Nguồn giờ cũ thiếu revision.")
        ref = AvailabilityRef(availability_id=str(row.availability_id), revision=revision)
    return CalendarContext(
        context_id=str(row.id),
        revision=row.revision,
        availability_ref=ref,
        source_draft_id=source_draft_id,
        source_summary_revision=row.source_summary_revision,
        availability_snapshot=row.availability_snapshot,
        selected_calendar_ids=row.selected_calendar_ids,
        query_start_end=TimeInterval(start_at=row.query_start, end_at=row.query_end),
        busy_intervals=row.busy_intervals,
        fetched_at=row.fetched_at,
        sync_state=row.sync_state,
        calendar_errors=row.calendar_errors,
        event_snapshots=row.event_snapshots,
        coverage_state=row.coverage_state,
        manual_busy_intervals=row.manual_busy_intervals,
        excluded_sources=row.excluded_sources,
        selected_calendar_sources=row.selected_calendar_sources,
    )


async def get_planning_context(
    *, user_id: str, context_id: str, db: AsyncSession
) -> CalendarContext:
    row = await db.scalar(
        select(PlanningContext)
        .where(
            PlanningContext.id == _uuid(context_id),
            PlanningContext.user_id == draft_service.resolve_user_uuid(user_id),
        )
        .execution_options(populate_existing=True)
    )
    if row is None:
        raise _error("RESOURCE_NOT_FOUND", "Không tìm thấy ngữ cảnh xếp lịch.", 404, "reload")
    source_draft_id = None
    if row.source_draft_id is not None:
        _, draft = await _read_draft(db, user_id, str(row.source_draft_id))
        source_draft_id = draft.draft_id
    return _context_schema(row, source_draft_id=source_draft_id)


async def _validate_context_sources_and_overlaps(
    db: AsyncSession,
    *,
    user_id: str,
    payload: PlanningContextCreateRequest,
    selected: set[tuple[str, str]],
    for_update: bool,
) -> PlanningDraft | None:
    """Validate draft/availability, selected calendar connections, and non-narrowing overlaps."""
    draft: PlanningDraft | None = None
    if payload.source_draft_id is not None:
        _, draft = await _read_draft(db, user_id, payload.source_draft_id)
        if draft.summary_revision != payload.expected_summary_revision:
            raise _error("REVISION_CONFLICT", "Bản tóm tắt đã thay đổi.")
        _require_draft(draft, draft.summary_revision, draft.planning_input_revision)
        if draft.summary.availability is None:
            raise _error("PLAN_NOT_CONFIRMABLE", "Draft chưa có giờ rảnh riêng được xác nhận.")
    else:
        if payload.availability_ref is None:
            raise _invalid("Thiếu nguồn giờ của Context.", "availability_ref")
        availability = await _availability(db, user_id, for_update=for_update)
        if (
            payload.availability_ref.availability_id != availability.availability_id
            or payload.availability_ref.revision != availability.revision
            or availability.confirmed_at is None
        ):
            raise _error("SOURCE_CHANGED", "Nguồn giờ rảnh cũ đã thay đổi.")

    owner_uuid = draft_service.resolve_user_uuid(user_id)
    for connection_id, calendar_id in selected:
        connection = await db.scalar(
            select(CalendarConnection)
            .where(
                CalendarConnection.id == _uuid(connection_id),
                CalendarConnection.user_id == owner_uuid,
            )
            .execution_options(populate_existing=True)
        )
        if connection is None or calendar_id not in connection.read_calendar_ids:
            raise _error(
                "RESOURCE_NOT_FOUND", "Không tìm thấy nguồn lịch được phép đọc.", 404, "reload"
            )
        if connection.connection_state == "disconnected":
            raise _error(
                "CALENDAR_CONTEXT_UNAVAILABLE",
                "Kết nối Google Calendar đã bị ngắt. Vui lòng kết nối lại.",
                action="connect_calendar",
            )

    if draft is not None:
        overlaps = (
            await db.scalars(
                select(PlanningContext).where(
                    PlanningContext.user_id == owner_uuid,
                    PlanningContext.source_draft_id
                    == draft_service.resolve_draft_uuid(draft.draft_id),
                    PlanningContext.source_summary_revision == draft.summary_revision,
                    PlanningContext.query_start < payload.to_at,
                    PlanningContext.query_end > payload.from_at,
                    PlanningContext.sync_state == "valid",
                )
            )
        ).all()
        if any(
            (row.busy_intervals or row.manual_busy_intervals or row.selected_calendar_sources)
            and (row.query_start < payload.from_at or row.query_end > payload.to_at)
            for row in overlaps
        ):
            raise _invalid(
                "Ngữ cảnh mới cần bao phủ ngữ cảnh cũ để không làm mất lịch bận ngoài khoảng cập nhật.",
                "from/to",
            )
    return draft


async def create_planning_context(
    *, user_id: str, payload: PlanningContextCreateRequest, idempotency_key: str, db: AsyncSession
) -> CalendarContext:
    digest = _hash("create_context", "", payload.model_dump(mode="json", by_alias=True))
    try:
        TimeInterval(start_at=payload.from_at, end_at=payload.to_at)
        for item in payload.manual_busy_intervals:
            TimeInterval(start_at=item.start_at, end_at=item.end_at)
    except ValidationError as exc:
        raise _invalid("Khoảng thời gian phải có múi giờ và bắt đầu trước kết thúc.") from exc
    if len({item.client_interval_id for item in payload.manual_busy_intervals}) != len(
        payload.manual_busy_intervals
    ):
        raise _invalid("Mã khoảng bận nhập tay bị trùng.", "manual_busy_intervals")

    selected = {
        (item.connection_id, item.google_calendar_id)
        for item in payload.selected_calendar_sources
    }
    excluded = {
        (item.connection_id, item.google_calendar_id) for item in payload.excluded_sources
    }
    if (
        len(selected) != len(payload.selected_calendar_sources)
        or len(excluded) != len(payload.excluded_sources)
        or not excluded.issubset(selected)
    ):
        raise _invalid(
            "Nguồn lịch bị trùng hoặc loại trừ nguồn chưa được chọn.",
            "selected_calendar_sources",
        )
    validation_now = datetime_cls().now(UTC)
    if any(
        item.user_confirmed_at.utcoffset() is None
        or item.user_confirmed_at > validation_now
        or not item.reason.strip()
        for item in payload.excluded_sources
    ):
        raise _invalid(
            "Cần lý do và thời điểm user đã xác nhận loại nguồn lịch.", "excluded_sources"
        )

    # Phase 1: kiểm tra điều kiện tiên quyết ở chế độ đọc, không giữ lock/transaction khi gọi Google HTTP.
    await db.rollback()
    saved = await _receipt(db, user_id, idempotency_key, digest)
    if saved is not None:
        await db.rollback()
        return CalendarContext.model_validate(saved)
    initial_draft = await _validate_context_sources_and_overlaps(
        db,
        user_id=user_id,
        payload=payload,
        selected=selected,
        for_update=False,
    )
    await db.rollback()

    # Phase 2: gọi Google Calendar HTTP và cập nhật token (nếu refresh/lỗi) ngoài transaction chính.
    ingestion = await ingest_calendar_sources(
        db=db,
        user_id=user_id,
        selected_sources=payload.selected_calendar_sources,
        excluded_sources=payload.excluded_sources,
        query_start=payload.from_at,
        query_end=payload.to_at,
        manual_busy_intervals=payload.manual_busy_intervals,
        target_task_id=initial_draft.confirmed_task_id if initial_draft else None,
    )
    await db.rollback()
    if ingestion.coverage_state == "degraded":
        raise _error(
            "CALENDAR_UNAVAILABLE",
            "Không thể đọc một hoặc nhiều nguồn lịch đã chọn. Vui lòng thử lại hoặc xác nhận loại trừ nguồn lỗi.",
            503,
            "retry_or_review_calendar_sources",
        )

    # Phase 3: khóa user và ghi PlanningContext + CommandReceipt nguyên tử.
    async with db.begin():
        await _lock_user(db, user_id)
        saved = await _receipt(db, user_id, idempotency_key, digest)
        if saved is not None:
            return CalendarContext.model_validate(saved)
        draft = await _validate_context_sources_and_overlaps(
            db,
            user_id=user_id,
            payload=payload,
            selected=selected,
            for_update=True,
        )
        if (
            initial_draft is not None
            and draft is not None
            and (
                draft.summary.availability != initial_draft.summary.availability
                or draft.confirmed_task_id != initial_draft.confirmed_task_id
            )
        ):
            raise _error("SOURCE_CHANGED", "Nguồn lập lịch đã thay đổi trong lúc đọc Google Calendar.")

        now = datetime_cls().now(UTC)
        result = CalendarContext(
            context_id=str(uuid4()),
            revision=1,
            availability_ref=payload.availability_ref,
            source_draft_id=draft.draft_id if draft else None,
            source_summary_revision=draft.summary_revision if draft else None,
            availability_snapshot=draft.summary.availability if draft else None,
            query_start_end=TimeInterval(start_at=payload.from_at, end_at=payload.to_at),
            fetched_at=now,
            selected_calendar_ids=[
                item.google_calendar_id for item in payload.selected_calendar_sources
            ],
            selected_calendar_sources=payload.selected_calendar_sources,
            busy_intervals=ingestion.busy_intervals,
            event_snapshots=ingestion.event_snapshots,
            manual_busy_intervals=payload.manual_busy_intervals,
            excluded_sources=payload.excluded_sources,
            calendar_errors=ingestion.calendar_errors,
            sync_state="valid",
            coverage_state=ingestion.coverage_state,
        )
        if draft is not None:
            await db.execute(
                update(PlanningContext)
                .where(
                    PlanningContext.user_id == draft_service.resolve_user_uuid(user_id),
                    PlanningContext.source_draft_id
                    == draft_service.resolve_draft_uuid(draft.draft_id),
                    PlanningContext.source_summary_revision == draft.summary_revision,
                    PlanningContext.query_start < payload.to_at,
                    PlanningContext.query_end > payload.from_at,
                    PlanningContext.sync_state == "valid",
                )
                .values(sync_state="superseded")
            )
        db.add(_context_row(user_id, result))
        _record(
            db,
            user_id,
            idempotency_key,
            digest,
            "create_context",
            result,
            context_id=result.context_id,
        )
    return result


def _context_row(user_id: str, context: CalendarContext) -> PlanningContext:
    data = context.model_dump(mode="json")
    return PlanningContext(
        id=_uuid(context.context_id),
        user_id=draft_service.resolve_user_uuid(user_id),
        availability_id=_uuid(context.availability_ref.availability_id)
        if context.availability_ref
        else None,
        availability_revision=context.availability_ref.revision
        if context.availability_ref
        else None,
        source_draft_id=draft_service.resolve_draft_uuid(context.source_draft_id)
        if context.source_draft_id
        else None,
        source_summary_revision=context.source_summary_revision,
        availability_snapshot=context.availability_snapshot.model_dump(mode="json")
        if context.availability_snapshot
        else None,
        query_start=context.query_start_end.start_at,
        query_end=context.query_start_end.end_at,
        fetched_at=context.fetched_at,
        sync_state=context.sync_state,
        coverage_state=context.coverage_state,
        selected_calendar_ids=data["selected_calendar_ids"],
        selected_calendar_sources=data["selected_calendar_sources"],
        busy_intervals=data["busy_intervals"],
        calendar_errors=data["calendar_errors"],
        event_snapshots=data["event_snapshots"],
        manual_busy_intervals=data["manual_busy_intervals"],
        excluded_sources=data["excluded_sources"],
        expires_at=None,
    )

async def _sources(
    db: AsyncSession,
    user_id: str,
    draft: PlanningDraft,
    horizon: TimeInterval,
    *,
    create_manual: bool = False,
    context_ref: CalendarContextRef | None = None,
    read_only: bool = False,
) -> PlanningSources:
    owner = draft_service.resolve_user_uuid(user_id)
    inline = draft.summary.availability
    ref = draft.summary.availability_ref
    legacy = None
    if inline is None:
        legacy = await _availability(db, user_id, for_update=not read_only)
        availability = legacy
        if (
            ref is None
            or ref.availability_id != legacy.availability_id
            or ref.revision != legacy.revision
        ):
            raise _error("SOURCE_CHANGED", "Nguồn giờ rảnh cũ đã thay đổi.")
    else:
        availability = inline
    valid, issues = validate_planning_prerequisites(draft.summary, availability, datetime_cls().now(UTC))
    if not valid:
        raise AppError(
            status_code=409,
            code="PLAN_NOT_CONFIRMABLE",
            message="Thông tin UF1 chưa đủ để xếp lịch.",
            field_errors=[
                FieldError(field_path=i.field_path, code=i.code, message=i.message) for i in issues
            ],
            next_action="fix_fields",
        )
    preferences = await get_preferences(
        user_id=user_id,
        db=db,
        commit_if_created=(create_manual and not read_only),
    )
    query = select(PlanningContext).where(
        PlanningContext.user_id == owner,
        PlanningContext.query_start <= horizon.start_at,
        PlanningContext.query_end >= horizon.end_at,
        PlanningContext.sync_state == "valid",
        or_(PlanningContext.expires_at.is_(None), PlanningContext.expires_at > datetime_cls().now(UTC)),
    )
    if inline is not None:
        query = query.where(
            PlanningContext.source_draft_id == draft_service.resolve_draft_uuid(draft.draft_id),
            PlanningContext.source_summary_revision == draft.summary_revision,
            PlanningContext.availability_id.is_(None),
        )
    else:
        assert legacy is not None
        query = query.where(
            PlanningContext.availability_id == _uuid(legacy.availability_id),
            PlanningContext.availability_revision == legacy.revision,
            PlanningContext.source_draft_id.is_(None),
        )
    if context_ref is not None:
        query = query.where(
            PlanningContext.id == _uuid(context_ref.context_id),
            PlanningContext.revision == context_ref.revision,
        )
    ctx_stmt = query.order_by(PlanningContext.created_at.desc(), PlanningContext.id.desc()).limit(1)
    if not read_only:
        ctx_stmt = ctx_stmt.with_for_update()
    row = await db.scalar(ctx_stmt)
    if row is None:
        # Context ngắn/hết hạn vẫn có thể chứa lịch bận đã khai báo. Không biến
        # việc thiếu coverage thành một lịch trống và ghi đè hiểu biết đó.
        known_query = select(PlanningContext).where(
            PlanningContext.user_id == owner,
            PlanningContext.query_start < horizon.end_at,
            PlanningContext.query_end > horizon.start_at,
        )
        if inline is not None:
            known_query = known_query.where(
                PlanningContext.source_draft_id == draft_service.resolve_draft_uuid(draft.draft_id)
            )
        else:
            assert legacy is not None
            known_query = known_query.where(
                PlanningContext.availability_id == _uuid(legacy.availability_id)
            )
        known = (await db.scalars(known_query)).all()
        if any(
            c.busy_intervals or c.manual_busy_intervals or c.selected_calendar_sources
            for c in known
        ):
            raise _error(
                "CALENDAR_CONTEXT_UNAVAILABLE",
                "Đã có lịch bận nhưng ngữ cảnh chưa đủ phạm vi hoặc đã hết hạn. Hãy cập nhật lịch bận trước khi xếp lại.",
                action="create_planning_context",
            )
        # Kết nối user đã chủ động ngắt không còn là nguồn lịch → được xếp theo giờ
        # rảnh nhập tay. Kết nối lỗi/thu hồi (needs_reconnect) vẫn chặn cho tới khi
        # user xác nhận loại nguồn (excluded_sources) qua planning-context.
        configured = (
            await db.scalars(
                select(CalendarConnection).where(
                    CalendarConnection.user_id == owner,
                    CalendarConnection.connection_state != "disconnected",
                )
            )
        ).all()
        if (
            context_ref is not None
            or not create_manual
            or any(c.connection_state == "connected" and c.read_calendar_ids for c in configured)
        ):
            raise _error(
                "CALENDAR_CONTEXT_UNAVAILABLE",
                "Cần ngữ cảnh đúng nguồn và còn hiệu lực; Google thật chưa được tích hợp.",
                action="create_planning_context",
            )
        context = CalendarContext(
            context_id=str(uuid4()),
            revision=1,
            availability_ref=ref if inline is None else None,
            source_draft_id=draft.draft_id if inline is not None else None,
            source_summary_revision=draft.summary_revision if inline is not None else None,
            availability_snapshot=inline,
            query_start_end=horizon,
            fetched_at=datetime_cls().now(UTC),
            sync_state="valid",
            coverage_state="manual_only",
        )
        db.add(_context_row(user_id, context))
        await db.commit()
    else:
        context = _context_schema(
            row, source_draft_id=draft.draft_id if inline is not None else None
        )
    if inline is not None and context.availability_snapshot != inline:
        raise _error("SOURCE_CHANGED", "Bản chụp giờ rảnh không khớp Draft.")
    if context.coverage_state not in {"complete", "manual_fallback", "manual_only"}:
        raise _error(
            "CALENDAR_CONTEXT_UNAVAILABLE",
            "Ngữ cảnh chưa đủ nguồn.",
            action="create_planning_context",
        )
    selected = {(x.connection_id, x.google_calendar_id) for x in context.selected_calendar_sources}
    excluded = {(x.connection_id, x.google_calendar_id) for x in context.excluded_sources}
    errors = {(x.connection_id, x.google_calendar_id) for x in context.calendar_errors}
    if (
        not excluded.issubset(selected)
        or errors - excluded
        or (excluded and context.coverage_state != "manual_fallback")
        or (
            ((selected - excluded) or (context.selected_calendar_ids and not excluded))
            and context.coverage_state not in {"complete", "manual_fallback"}
        )
    ):
        # Không coi một nguồn Google chưa đọc trọn là không bận. Nguồn đã đọc
        # thành công (coverage complete) thì khoảng bận của nó được trừ khỏi giờ
        # rảnh trong compute_effective_free_intervals.
        raise _error(
            "CALENDAR_CONTEXT_UNAVAILABLE",
            "Nguồn Google chưa được kiểm; cần xem lại phạm vi nguồn.",
            action="create_planning_context",
        )
    fixed = (
        await db.scalars(
            select(SessionRow).where(
                SessionRow.user_id == owner,
                SessionRow.status.notin_(("cancelled", "skipped")),
            )
        )
    ).all()
    proactive_event_ids = frozenset(
        str(eid).strip()
        for eid in (
            await db.scalars(
                select(CalendarEventLink.google_event_id).where(
                    CalendarEventLink.user_id == owner,
                    CalendarEventLink.google_event_id.is_not(None),
                )
            )
        ).all()
        if isinstance(eid, str) and eid.strip()
    )
    return PlanningSources(
        availability,
        preferences,
        context,
        SourceRevisions(
            availability=legacy.revision if legacy is not None else None,
            preferences=preferences.effective_revision,
            schedule=await _schedule_revision(db, owner),
            calendar_context=CalendarContextRef(
                context_id=context.context_id, revision=context.revision
            ),
        ),
        [_session_schema(item) for item in fixed],
        proactive_event_ids=proactive_event_ids,
    )

"""Quy đổi các phiên đã thực hiện về hệ số đệm của lịch hiện tại."""

from decimal import Decimal
from math import ceil
from typing import Any
from uuid import UUID

from sqlalchemy import select

from app.models.execution import SessionRun
from app.models.session import Session as SessionRow
from app.services.planning.durations import calculate_buffered_work


def latest_closed_run_snapshot(owner: UUID):
    return (
        select(SessionRun.settings_snapshot)
        .where(
            SessionRun.user_id == owner,
            SessionRun.session_id == SessionRow.id,
            SessionRun.run_state.in_(("closed", "ended")),
        )
        .order_by(SessionRun.started_at.desc(), SessionRun.id.desc())
        .limit(1)
        .correlate(SessionRow)
        .scalar_subquery()
    )


def buffered_historical_work(work: int, snapshot: Any, current_buffer: float) -> Decimal:
    old_buffer = snapshot.get("_step_buffer_multiplier") if isinstance(snapshot, dict) else None
    if isinstance(old_buffer, (int, float)) and not isinstance(old_buffer, bool) and 1 <= old_buffer <= 2:
        return Decimal(work) * Decimal(str(current_buffer)) / Decimal(str(old_buffer))
    return Decimal(work)


def unscheduled_step_work(
    estimated_base: int,
    remaining_base: int,
    buffer: float,
    scheduled_work: int,
    historical_work: Decimal,
) -> int:
    target = calculate_buffered_work(remaining_base, buffer)
    # Phần đã trừ khỏi ước lượng gốc không được ghi công thêm từ lịch sử.
    deducted_work = Decimal(max(estimated_base - remaining_base, 0)) * Decimal(str(buffer))
    credited_work = max(Decimal(0), historical_work - deducted_work)
    return max(0, ceil(target - scheduled_work - credited_work))

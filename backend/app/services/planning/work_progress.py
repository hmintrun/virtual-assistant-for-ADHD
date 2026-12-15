"""Quy đổi các phiên đã thực hiện về hệ số đệm của lịch hiện tại."""

from datetime import datetime
from decimal import Decimal
from math import ceil
from typing import Any
from uuid import UUID

from sqlalchemy import and_, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.models.execution import SessionRun
from app.models.planning import ScheduleVersion
from app.models.schedule_proposal import RescheduleProposal
from app.models.session import Session as SessionRow
from app.services.planning.durations import buffered_work_budget, round_up_to_minute_seconds


def latest_closed_run_id(owner: UUID):
    return (
        select(SessionRun.id)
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


async def manual_budget_reset_times(
    db: AsyncSession, owner: UUID, step_ids: set[UUID],
) -> dict[UUID, datetime]:
    """Khôi phục mốc tính lại ngân sách từ các lần duyệt hủy phiên thủ công."""
    if not step_ids:
        return {}
    cancelled = await db.execute(
        select(
            SessionRow.id, SessionRow.step_id, ScheduleVersion.approved_at,
            RescheduleProposal.proposed_changes,
        )
        .join(ScheduleVersion, and_(
            ScheduleVersion.user_id == owner,
            ScheduleVersion.version_number == SessionRow.schedule_revision,
        ))
        .join(RescheduleProposal, and_(
            RescheduleProposal.user_id == owner,
            RescheduleProposal.status == "approved",
            RescheduleProposal.base_schedule_revision == ScheduleVersion.base_version,
        ))
        .where(
            SessionRow.user_id == owner, SessionRow.step_id.in_(step_ids),
            SessionRow.status == "cancelled",
        )
        .order_by(ScheduleVersion.version_number.desc())
    )
    resets: dict[UUID, datetime] = {}
    for session_id, step_id, approved_at, changes in cancelled:
        if step_id in resets:
            continue
        if (
            any(
                action.get("session_id") == str(session_id)
                and action.get("reason") == "user_manual_cancel"
                for action in changes.get("sessions_to_cancel", ())
            )
            and not any(
                action.get("after", {}).get("step_id") == str(step_id)
                for action in changes.get("sessions_to_add", ())
            )
            and not any(
                action.get("step_id") == str(step_id)
                for action in changes.get("steps_to_skip", ())
            )
        ):
            resets[step_id] = approved_at
    return resets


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
    *,
    manual_budget_reset: bool = False,
    pace_multiplier: float = 1.0,
) -> int:
    # Phiên cũ có thể đã đủ đến từng giây. Chỉ làm tròn phần thực sự còn thiếu.
    target = buffered_work_budget(remaining_base, buffer, pace_multiplier=pace_multiplier)
    # Phần đã trừ khỏi ước lượng gốc không được ghi công thêm từ lịch sử.
    deducted_base = 0 if manual_budget_reset else max(estimated_base - remaining_base, 0)
    deducted_work = Decimal(deducted_base) * Decimal(str(pace_multiplier)) * Decimal(str(buffer))
    credited_work = max(Decimal(0), historical_work - deducted_work)
    return round_up_to_minute_seconds(max(0, ceil(target - scheduled_work - credited_work)))

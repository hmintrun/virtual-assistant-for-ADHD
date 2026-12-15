"""Chẩn đoán UF6. Tách thiếu giây làm việc khỏi điều kiện cần một khe liên tục."""

from collections import defaultdict
from dataclasses import dataclass
from datetime import datetime
from zoneinfo import ZoneInfo

from app.schemas.reschedule import ProposalBlockingDetail
from app.services.planning.availability import _merge_intervals
from app.services.planning.scheduling import _split_intervals_by_local_day

type Intervals = list[tuple[datetime, datetime]]


@dataclass
class BlockedWork:
    detail: ProposalBlockingDetail
    work_seconds: int
    windows: Intervals


def available_seconds(intervals: Intervals) -> int:
    return int(sum((end - start).total_seconds() for start, end in _merge_intervals(intervals)))


def shortage_seconds(blocked: list[BlockedWork]) -> int:
    """Cận dưới theo từng phiên, từng task và hợp các khe dùng chung.

    Các phiên bị chặn chưa chiếm chỗ trong lịch. Cộng kết quả trừ theo từng
    phiên sẽ đếm lại cùng khoảng rảnh, còn cộng các cận dưới sẽ đếm trùng thiếu hụt.
    """
    by_task: dict[str | None, list[BlockedWork]] = defaultdict(list)
    individual = 0
    for item in blocked:
        by_task[item.detail.task_id].append(item)
        individual += max(0, item.work_seconds - available_seconds(item.windows))

    def deficit(items: list[BlockedWork]) -> int:
        seconds = sum(item.work_seconds for item in items)
        return max(0, seconds - available_seconds([iv for item in items for iv in item.windows]))

    return max(individual, sum(deficit(group) for group in by_task.values()), deficit(blocked))


def count_suggestion_days(windows: Intervals, earliest: datetime, local_tz: ZoneInfo) -> int:
    """Chỉ đếm ngày có giờ khai báo trong phạm vi yêu cầu, kể cả lịch rời ngày."""
    clipped = [(max(start, earliest), end) for start, end in windows if end > earliest]
    return len(
        {
            start.astimezone(local_tz).date()
            for start, _ in _split_intervals_by_local_day(clipped, local_tz)
        }
    )

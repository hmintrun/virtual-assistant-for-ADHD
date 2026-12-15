"""Module durations: Hiện thực hóa bài toán [A05] - Buffer Time và [A08] - Tạo cấu trúc Sessions.

Đảm nhận:
- Nhân hệ số đệm dự phòng cá nhân hóa k_buffer đúng 1 lần vào thời lượng làm việc chính (A05).
- Bảo toàn ước lượng gốc estimated_base_seconds của Step (A05).
- Phân rã thời gian làm chính thành chuỗi các quãng work/rest xen kẽ vừa sức tập trung (A08).
- Không cộng micro-task hay khoảng cách 15 phút giữa các phiên vào duration_seconds của phiên (A08).
"""

from __future__ import annotations

import math
from datetime import datetime, timedelta
from decimal import Decimal

from app.schemas.common import SessionSegment
from app.schemas.planning import CandidateStep
from app.schemas.settings import UserPreference


def round_up_to_minute_seconds(seconds: int) -> int:
    """Làm tròn lên theo bội số 60 giây (phút chẵn)."""
    if seconds <= 0:
        return 0
    return ((seconds + 59) // 60) * 60


def round_up_to_minute_dt(dt: datetime) -> datetime:
    """Làm tròn mốc thời gian lên phút tròn kế tiếp khi có giây hoặc microsecond > 0."""
    if dt.second == 0 and dt.microsecond == 0:
        return dt
    return dt.replace(second=0, microsecond=0) + timedelta(minutes=1)


def buffered_work_budget(
    estimated_base_seconds: int, buffer_multiplier: float, *, pace_multiplier: float = 1.0
) -> Decimal:
    """Khối lượng FB22 trước khi làm tròn. Lịch sử phải được trừ trên cùng đơn vị này."""
    if estimated_base_seconds <= 0:
        raise ValueError("estimated_base_seconds phải là số nguyên dương (> 0).")
    if buffer_multiplier <= 0:
        raise ValueError("buffer_multiplier phải là số dương (> 0).")
    if pace_multiplier <= 0:
        raise ValueError("pace_multiplier phải là số dương (> 0).")

    return Decimal(estimated_base_seconds) * Decimal(str(pace_multiplier)) * Decimal(str(buffer_multiplier))


def calculate_buffered_work(
    estimated_base_seconds: int,
    buffer_multiplier: float,
    *,
    pace_multiplier: float = 1.0,
) -> int:
    """Làm tròn lên một lần khi xếp việc mới, giữ nguyên ước lượng gốc."""
    target = buffered_work_budget(
        estimated_base_seconds, buffer_multiplier, pace_multiplier=pace_multiplier
    )
    return round_up_to_minute_seconds(math.ceil(target))


def build_session_segments(
    buffered_work_seconds: int,
    work_interval_seconds: int,
    rest_interval_seconds: int,
) -> tuple[list[SessionSegment], int, int, int]:
    """Phân rã thời lượng làm chính thành chuỗi quãng work/rest xen kẽ (A08).

    Quy tắc:
    - Mỗi quãng làm việc chính tối đa work_interval_seconds.
    - Giữa 2 quãng làm việc chính chèn 1 quãng nghỉ nội bộ rest_interval_seconds (nếu > 0).
    - Quãng cuối cùng luôn là quãng làm việc (không có quãng nghỉ dư thừa ở cuối phiên).
    - Mọi quãng đều có duration_seconds > 0.

    Args:
        buffered_work_seconds: Tổng thời gian làm chính đã tính buffer (giây).
        work_interval_seconds: Độ dài tối đa của 1 quãng làm chính (giây, ví dụ 1500s = 25p).
        rest_interval_seconds: Độ dài quãng nghỉ nội bộ giữa giờ (giây, ví dụ 300s = 5p).

    Returns:
        tuple (segments, total_work_seconds, total_rest_seconds, total_duration_seconds)
    """
    if buffered_work_seconds <= 0:
        raise ValueError("buffered_work_seconds phải > 0.")
    if work_interval_seconds <= 0:
        raise ValueError("work_interval_seconds phải > 0.")
    if rest_interval_seconds < 0:
        raise ValueError("rest_interval_seconds không được âm (>= 0).")

    segments: list[SessionSegment] = []
    rem_work = buffered_work_seconds
    order_idx = 0
    total_work = 0
    total_rest = 0

    while rem_work > 0:
        chunk_work = min(rem_work, work_interval_seconds)
        segments.append(
            SessionSegment(
                order_index=order_idx,
                kind="work",
                duration_seconds=chunk_work,
            )
        )
        total_work += chunk_work
        rem_work -= chunk_work
        order_idx += 1

        if rem_work > 0 and rest_interval_seconds > 0:
            segments.append(
                SessionSegment(
                    order_index=order_idx,
                    kind="rest",
                    duration_seconds=rest_interval_seconds,
                )
            )
            total_rest += rest_interval_seconds
            order_idx += 1

    total_duration = total_work + total_rest
    return segments, total_work, total_rest, total_duration


def prepare_step_durations(
    step: CandidateStep,
    pref: UserPreference,
    *,
    pace_multiplier: float | None = None,
) -> tuple[int, list[SessionSegment], int, int, int]:
    """Tính toán toàn bộ thông số thời lượng cho một Step (A05 + A08 + FB22).

    Bảo toàn Step.estimated_base_seconds gốc và nhân c_pace(g) * k_buffer đúng 1 lần.

    Args:
        step: CandidateStep cần tính.
        pref: UserPreference chứa cấu hình effective.
        pace_multiplier: Hệ số tốc độ cần dùng nếu muốn thay giá trị đã lưu của Step.

    Returns:
        tuple (buffered_work_seconds, segments, total_work, total_rest, duration_seconds)
    """
    if step.remaining_base_seconds == 0:
        return 0, [], 0, 0, 0
    buffered_work = calculate_buffered_work(
        step.remaining_base_seconds,
        step.buffer_multiplier if step.buffer_multiplier > 0 else pref.buffer_multiplier,
        pace_multiplier=step.pace_multiplier if pace_multiplier is None else pace_multiplier,
    )
    segments, total_work, total_rest, duration = build_session_segments(
        buffered_work_seconds=buffered_work,
        work_interval_seconds=pref.work_interval_seconds,
        rest_interval_seconds=pref.rest_interval_seconds,
    )
    return buffered_work, segments, total_work, total_rest, duration


def fit_session_to_slot(
    remaining_work_seconds: int,
    slot_seconds: int,
    work_interval_seconds: int,
    rest_interval_seconds: int,
) -> tuple[list[SessionSegment], int, int, int]:
    """Tìm lượng work lớn nhất vừa khe; nghỉ chỉ chèn giữa hai quãng work.

    Với cấu hình theo phút, chỉ dùng số phút trọn vẹn trong cả khe rảnh
    và hạn mức công việc của ngày. Cấu hình vi mô vẫn dùng độ chính xác giây.
    """
    if work_interval_seconds <= 0 or rest_interval_seconds < 0:
        raise ValueError("Cấu hình work/rest không hợp lệ.")
    if remaining_work_seconds < 0 or slot_seconds < 0:
        raise ValueError("Khối lượng và sức chứa không được âm.")

    unit = 60 if work_interval_seconds >= 60 and rest_interval_seconds % 60 == 0 else 1
    lower, upper = 0, min(remaining_work_seconds, slot_seconds) // unit
    while lower < upper:
        mid = (lower + upper + 1) // 2
        work = mid * unit
        rest = ((work - 1) // work_interval_seconds) * rest_interval_seconds
        if work + rest <= slot_seconds:
            lower = mid
        else:
            upper = mid - 1
    lower *= unit
    if lower == 0:
        return [], 0, 0, 0
    segments, work, rest, duration = build_session_segments(
        lower, work_interval_seconds, rest_interval_seconds
    )
    if (
        work < remaining_work_seconds
        and len(segments) > 1
        and segments[-1].kind == "work"
        and segments[-1].duration_seconds < min(120, work_interval_seconds)
    ):
        trimmed = (work // work_interval_seconds) * work_interval_seconds
        trimmed = (trimmed // unit) * unit
        return build_session_segments(trimmed, work_interval_seconds, rest_interval_seconds)
    return segments, work, rest, duration

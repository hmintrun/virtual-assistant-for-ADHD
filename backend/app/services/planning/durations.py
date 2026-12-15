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


def calculate_buffered_work(
    estimated_base_seconds: int,
    buffer_multiplier: float,
    *,
    pace_multiplier: float = 1.0,
) -> int:
    """Tính thời lượng làm việc chính sau khi nhân hệ số tốc độ nhóm & dự phòng (A05 + FB22).

    Công thức: làm tròn lên theo từng giây với `c_pace(g) * k_buffer`, sau đó làm tròn lên
    bội số 60 giây để thời lượng và mốc phiên luôn chẵn phút.

    Args:
        estimated_base_seconds: Ước lượng làm việc chính gốc (giây) > 0.
        buffer_multiplier: Hệ số đệm k > 0 (lấy từ cấu hình effective).
        pace_multiplier: Hệ số tốc độ cá nhân hóa theo nhóm nhận thức c_pace(g) > 0 (mặc định 1.0).

    Returns:
        Thời lượng làm việc chính sau điều chỉnh tốc độ & buffer (giây, bội số 60).
    """
    if estimated_base_seconds <= 0:
        raise ValueError("estimated_base_seconds phải là số nguyên dương (> 0).")
    if buffer_multiplier <= 0:
        raise ValueError("buffer_multiplier phải là số dương (> 0).")
    if pace_multiplier <= 0:
        raise ValueError("pace_multiplier phải là số dương (> 0).")

    if pace_multiplier == 1.0:
        raw_seconds = int(math.ceil(estimated_base_seconds * buffer_multiplier))
    else:
        raw_seconds = math.ceil(
            Decimal(estimated_base_seconds)
            * Decimal(str(pace_multiplier))
            * Decimal(str(buffer_multiplier))
        )
    return round_up_to_minute_seconds(raw_seconds)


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

    Khi work/rest tương thích đơn vị phút (`work_interval_seconds >= 60` và
    `rest_interval_seconds % 60 == 0`), ưu tiên binary search theo từng bội số
    60 giây để mọi phiên và phần dư chưa xếp đều chẵn phút; giữ fallback 1 giây
    cho cấu hình vi mô `< 60s` hoặc khoảng nghỉ lẻ giây.
    """
    if work_interval_seconds <= 0 or rest_interval_seconds < 0:
        raise ValueError("Cấu hình work/rest không hợp lệ.")
    if remaining_work_seconds < 0 or slot_seconds < 0:
        raise ValueError("Khối lượng và sức chứa không được âm.")

    full_rest = (
        ((remaining_work_seconds - 1) // work_interval_seconds) * rest_interval_seconds
        if remaining_work_seconds > 0
        else 0
    )
    can_take_full = remaining_work_seconds + full_rest <= slot_seconds
    use_minute_steps = (
        work_interval_seconds >= 60
        and rest_interval_seconds % 60 == 0
        and remaining_work_seconds >= 60
        and slot_seconds >= 60
        and (remaining_work_seconds % 60 == 0 or not can_take_full)
    )

    if use_minute_steps:
        lower_u, upper_u = 0, min(remaining_work_seconds, slot_seconds) // 60
        while lower_u < upper_u:
            mid = (lower_u + upper_u + 1) // 2
            work = mid * 60
            rest = ((work - 1) // work_interval_seconds) * rest_interval_seconds
            if work + rest <= slot_seconds:
                lower_u = mid
            else:
                upper_u = mid - 1
        lower = lower_u * 60
    else:
        lower, upper = 0, min(remaining_work_seconds, slot_seconds)
        while lower < upper:
            work = (lower + upper + 1) // 2
            rest = ((work - 1) // work_interval_seconds) * rest_interval_seconds
            if work + rest <= slot_seconds:
                lower = work
            else:
                upper = work - 1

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
        if use_minute_steps and trimmed % 60 != 0:
            trimmed = (trimmed // 60) * 60
        return build_session_segments(trimmed, work_interval_seconds, rest_interval_seconds)
    return segments, work, rest, duration

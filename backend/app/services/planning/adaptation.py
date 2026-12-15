"""A20 + FB22: gợi ý hệ số đệm và tách hệ số tốc độ cá nhân c_pace(g) khỏi k_buffer.

Caller truyền mẫu cùng user, cùng phạm vi và ước lượng gốc, theo thứ tự hoàn tất
cũ đến mới. Không tự áp cài đặt làm mất quyền chủ động của user; không gọi DB/AI.
"""

from __future__ import annotations

import re
import statistics
from dataclasses import dataclass
from datetime import UTC, datetime
from decimal import ROUND_HALF_UP, Decimal
from typing import Any

COGNITIVE_GROUPS: tuple[str, ...] = (
    "analytical",
    "writing_synthesis",
    "creative_open",
    "routine",
    "general",
)

_GROUP_EXACT_TOKENS: dict[str, tuple[str, ...]] = {
    "analytical": (
        "analytical",
        "high_focus",
        "high",
        "coding",
        "math",
        "debug",
        "analysis",
        "proof",
    ),
    "writing_synthesis": (
        "writing_synthesis",
        "writing",
        "synthesis",
        "report",
        "essay",
        "docs",
        "summary",
    ),
    "creative_open": (
        "creative_open",
        "creative",
        "design",
        "brainstorm",
        "research",
        "open",
        "architecture",
    ),
    "routine": (
        "routine",
        "low",
        "light",
        "admin",
        "review",
        "flashcards",
        "chore",
        "setup",
    ),
    "general": ("general", "medium", "standard", "mixed"),
}

_GROUP_KEYWORDS: tuple[tuple[str, tuple[str, ...]], ...] = (
    (
        "analytical",
        (
            "code",
            "coding",
            "debug",
            "lập trình",
            "toán",
            "giải tích",
            "thuật toán",
            "chứng minh",
            "phân tích dữ liệu",
            "test",
            "refactor",
        ),
    ),
    (
        "writing_synthesis",
        (
            "viết",
            "báo cáo",
            "tổng hợp",
            "tóm tắt",
            "luận văn",
            "tài liệu",
            "essay",
            "report",
            "draft",
            "doc",
        ),
    ),
    (
        "creative_open",
        (
            "thiết kế",
            "ý tưởng",
            "phác thảo",
            "nghiên cứu",
            "khám phá",
            "brainstorm",
            "design",
            "prototype",
            "architecture",
        ),
    ),
    (
        "routine",
        (
            "dọn",
            "nộp",
            "sắp xếp",
            "hành chính",
            "kiểm tra nhanh",
            "flashcard",
            "ôn lặp",
            "checklist",
            "email",
            "clean",
        ),
    ),
)


_GROUP_BY_KEYWORD = {keyword: group for group, keywords in _GROUP_KEYWORDS for keyword in keywords}
_GROUP_KEYWORD_PATTERN = re.compile(
    r"(?<!\w)(?:" + "|".join(
        re.escape(keyword) for keyword in sorted(_GROUP_BY_KEYWORD, key=len, reverse=True)
    ) + r")(?!\w)"
)


@dataclass(frozen=True)
class _CleanStepSample:
    step_id: str
    base: Decimal
    actual: Decimal
    source: str
    group: str
    forgotten_timer: bool


def classify_cognitive_group(
    cognitive_load: str | None = None,
    *,
    step_title: str | None = None,
    step_type: str | None = None,
) -> str:
    """Phân loại Step vào nhóm nhận thức chuẩn hóa cho c_pace(g)."""
    for raw in (step_type, cognitive_load):
        if isinstance(raw, str) and raw.strip():
            norm = raw.strip().lower().replace("-", "_").replace(" ", "_")
            for group, tokens in _GROUP_EXACT_TOKENS.items():
                if norm in tokens:
                    return group

    combined_text = " ".join(
        part.strip().lower()
        for part in (step_type, cognitive_load, step_title)
        if isinstance(part, str) and part.strip()
    )
    match = _GROUP_KEYWORD_PATTERN.search(combined_text)
    return _GROUP_BY_KEYWORD[match.group()] if match else "general"


def _finite_number(value: Any, name: str) -> Decimal:
    if isinstance(value, bool) or not isinstance(value, (int, float, Decimal)):
        raise ValueError(f"{name} phải là số hữu hạn")
    number = Decimal(str(value))
    if not number.is_finite():
        raise ValueError(f"{name} phải là số hữu hạn")
    return number


def _round_and_clamp_decimal(
    value: Decimal,
    *,
    increment: Decimal,
    lower: Decimal,
    upper: Decimal,
) -> Decimal:
    rounded = (value / increment).to_integral_value(rounding=ROUND_HALF_UP) * increment
    return min(upper, max(lower, rounded))


def _extract_clean_step_samples(step_samples: list[dict[str, Any]]) -> list[_CleanStepSample]:
    """Lọc/loại trùng mẫu Step hoàn tất sạch theo đúng quy tắc A20."""
    valid: dict[str, tuple[Decimal, Decimal, str, _CleanStepSample]] = {}
    conflicting_ids: set[str] = set()
    for sample in step_samples:
        if not isinstance(sample, dict):
            continue
        step_id = sample.get("step_id")
        if not isinstance(step_id, str) or not step_id.strip():
            continue
        step_id = step_id.strip()
        if step_id in conflicting_ids or sample.get("status") != "completed":
            continue
        if sample.get("scope_modified") is not False:
            continue
        source = sample.get("actual_source")
        if source not in ("timer_proxy", "self_report"):
            continue
        try:
            base = _finite_number(sample.get("estimated_base_seconds"), "estimated_base_seconds")
            actual = _finite_number(sample.get("actual_work_seconds"), "actual_work_seconds")
        except ValueError:
            continue
        if base <= 0 or actual <= 0:
            continue

        explicit_group = sample.get("cognitive_group")
        if isinstance(explicit_group, str) and explicit_group.strip() in COGNITIVE_GROUPS:
            group = explicit_group.strip()
        else:
            group = classify_cognitive_group(
                sample.get("cognitive_load")
                if isinstance(sample.get("cognitive_load"), str)
                else None,
                step_title=(
                    sample.get("step_title")
                    if isinstance(sample.get("step_title"), str)
                    else (sample.get("title") if isinstance(sample.get("title"), str) else None)
                ),
                step_type=(
                    sample.get("step_type") if isinstance(sample.get("step_type"), str) else None
                ),
            )
        forgotten = bool(sample.get("forgotten_timer", False))
        identity_key = (base, actual, str(source))
        clean_obj = _CleanStepSample(
            step_id=step_id,
            base=base,
            actual=actual,
            source=str(source),
            group=group,
            forgotten_timer=forgotten,
        )
        if step_id in valid and valid[step_id][:3] != identity_key:
            valid.pop(step_id)
            conflicting_ids.add(step_id)
        elif step_id not in valid:
            valid[step_id] = (*identity_key, clean_obj)

    return [entry[3] for entry in valid.values()]


def _check_cooldown_elapsed(
    *,
    last_suggestion_at: datetime | None,
    current_time: datetime | None,
    cooldown_seconds: int,
) -> bool:
    """Trả False nếu đang trong cooldown; ném ValueError khi thiếu/sai múi giờ."""
    for name, stamp in (("last_suggestion_at", last_suggestion_at), ("current_time", current_time)):
        if stamp is not None and (not isinstance(stamp, datetime) or stamp.utcoffset() is None):
            raise ValueError(f"{name} phải có múi giờ")
    if cooldown_seconds > 0 and last_suggestion_at is not None:
        if current_time is None:
            raise ValueError("Cần current_time để kiểm cooldown")
        elapsed = (
            current_time.astimezone(UTC) - last_suggestion_at.astimezone(UTC)
        ).total_seconds()
        if elapsed < 0:
            raise ValueError("last_suggestion_at không được nằm sau current_time")
        if elapsed < cooldown_seconds:
            return False
    return True


def evaluate_buffer_adaptation(
    step_samples: list[dict[str, Any]],
    current_buffer_multiplier: float,
    min_sample_count: int = 7,
    policy_min: float = 1.0,
    policy_max: float = 2.0,
    delta_threshold: float = 0.2,
    existing_suggestion_id: str | None = None,
    *,
    sliding_window_steps: int = 10,
    step_increment: float = 0.05,
    last_suggestion_at: datetime | None = None,
    current_time: datetime | None = None,
    cooldown_seconds: int = 7 * 24 * 3600,
    policy_revision: str = "v2_step_median_checked_inputs",
) -> dict[str, Any] | None:
    """Trả gợi ý pending hoặc None; cấu hình sai gây ValueError, mẫu bẩn bị loại.

    Một Step trùng cùng số liệu/nguồn chỉ tính một lần ở vị trí đầu. Nếu cùng ID
    có số liệu/nguồn hợp lệ bất nhất, loại cả nhóm để caller đối soát revision.
    Mẫu thiếu scope_modified=False hoặc nguồn timer_proxy/self_report bị loại.
    Backend chịu tổng hợp actual làm chính và bảo đảm cùng phạm vi/đúng user.

    Cửa sổ áp dụng sau lọc/loại trùng. Làm tròn gần nhất theo step_increment,
    đúng nửa bước làm tròn lên; sau đó kẹp miền policy. delta_threshold là độ
    lệch tuyệt đối của k, không phải tỷ lệ phần trăm. Không gợi ý khi k không đổi.

    Nếu bật cooldown và có lần gợi ý trước, caller phải truyền current_time.
    Mọi mốc truyền vào phải có múi giờ; hàm không tự lấy đồng hồ hệ thống.
    Giữ thứ tự các tham số positional cũ; các tùy chọn mới chỉ nhận keyword.
    """
    for name, value, minimum in (
        ("min_sample_count", min_sample_count, 1),
        ("sliding_window_steps", sliding_window_steps, 1),
        ("cooldown_seconds", cooldown_seconds, 0),
    ):
        if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
            raise ValueError(f"{name} phải là số nguyên >= {minimum}")
    if min_sample_count > sliding_window_steps:
        raise ValueError("Cửa sổ mẫu phải >= min_sample_count")
    current = _finite_number(current_buffer_multiplier, "current_buffer_multiplier")
    lower = _finite_number(policy_min, "policy_min")
    upper = _finite_number(policy_max, "policy_max")
    threshold = _finite_number(delta_threshold, "delta_threshold")
    increment = _finite_number(step_increment, "step_increment")
    if current < 1 or lower < 1 or upper < lower:
        raise ValueError("Hệ số hiện hành và policy_min phải >= 1; policy_max >= policy_min")
    if threshold < 0 or increment <= 0:
        raise ValueError("delta_threshold phải >= 0 và step_increment phải > 0")
    if not isinstance(policy_revision, str) or not policy_revision.strip():
        raise ValueError("Cần policy_revision không rỗng")
    if not _check_cooldown_elapsed(
        last_suggestion_at=last_suggestion_at,
        current_time=current_time,
        cooldown_seconds=cooldown_seconds,
    ):
        return None

    clean_samples = _extract_clean_step_samples(step_samples)
    selected = clean_samples[-sliding_window_steps:]
    if len(selected) < min_sample_count:
        return None
    median_ratio = statistics.median(s.actual / s.base for s in selected)
    suggested = _round_and_clamp_decimal(
        median_ratio, increment=increment, lower=lower, upper=upper
    )
    if suggested == current or abs(suggested - current) <= threshold:
        return None
    direction = "tăng" if suggested > current else "giảm"
    return {
        "kind": "buffer_multiplier",
        "current_value": float(current),
        "suggested_value": float(suggested),
        "sample_count": len(selected),
        "sample_refs": [s.step_id for s in selected],
        "reason": (
            f"Dữ liệu của {len(selected)} Step hoàn tất có tỷ số actual/estimate trung vị "
            f"{median_ratio:.3f}. Gợi ý {direction} hệ số từ {current:.3f} thành "
            f"{suggested:.3f}; bạn có thể xem và quyết định áp dụng."
        ),
        "policy_revision": policy_revision.strip(),
        "model_revision": None,
        "status": "pending",
        "supersedes_suggestion_id": existing_suggestion_id,
    }


def _compute_eb_group_pace(
    group_samples: list[_CleanStepSample],
    *,
    prior_pace: Decimal,
    shrinkage_k: Decimal,
    winsor_low: Decimal,
    winsor_high: Decimal,
    increment: Decimal,
    pace_min: Decimal,
    pace_max: Decimal,
) -> tuple[Decimal, float, list[str]]:
    """Tính c_pace(g) theo Empirical Bayes shrinkage + Winsorized median."""
    n_g = Decimal(len(group_samples))
    if n_g == 0:
        return min(pace_max, max(pace_min, Decimal("1.0"))), 0.0, []
    winsor_ratios: list[Decimal] = []
    winsorized_refs: list[str] = []
    for sample in group_samples:
        ratio = sample.actual / sample.base
        clamped = min(winsor_high, max(winsor_low, ratio))
        if clamped != ratio:
            winsorized_refs.append(sample.step_id)
        winsor_ratios.append(clamped)
    center = statistics.median(winsor_ratios)
    weight = n_g / (n_g + shrinkage_k)
    shrunk = weight * center + (Decimal("1") - weight) * prior_pace
    rounded = _round_and_clamp_decimal(shrunk, increment=increment, lower=pace_min, upper=pace_max)
    return rounded, float(round(weight, 4)), winsorized_refs


def apply_estimation_buffer(basis: dict[str, Any], buffer: float) -> dict[str, Any]:
    return {
        **basis,
        "buffer_multiplier": buffer,
        "combined_effective_multiplier": float(
            Decimal(str(basis["pace_multiplier"])) * Decimal(str(buffer))
        ),
    }


def evaluate_pace_and_buffer(
    step_samples: list[dict[str, Any]],
    current_buffer_multiplier: float,
    *,
    target_cognitive_group: str | None = None,
    min_sample_count: int = 7,
    policy_min: float = 1.0,
    policy_max: float = 2.0,
    delta_threshold: float = 0.2,
    existing_suggestion_id: str | None = None,
    sliding_window_steps: int = 10,
    step_increment: float = 0.05,
    pace_min: float = 0.75,
    pace_max: float = 1.50,
    shrinkage_k: float = 5.0,
    winsor_low: float = 0.65,
    winsor_high: float = 1.85,
    outlier_ratio_cutoff: float = 2.50,
    last_suggestion_at: datetime | None = None,
    current_time: datetime | None = None,
    cooldown_seconds: int = 7 * 24 * 3600,
    policy_revision: str = "v3_pace_buffer_separated_eb",
) -> dict[str, Any]:
    """Tách c_pace(g) (Empirical Bayes + Winsorized) khỏi k_buffer residual và trả estimation_basis (W3C COGA).

    Chống 4 rủi ro thiết kế:
    1) Không nhân đôi (double-counting): k_buffer chỉ đánh giá trên phần dư sau khi đã chia c_pace(g).
    2) Nhóm chưa có mẫu dùng 1.0; nhóm có mẫu co về prior trung tính hoặc toàn cục.
    3) Nhiễu ước lượng AI & quên tắt timer: loại ngoại lai > outlier_ratio_cutoff / forgotten_timer=True và Winsorize.
    4) Minh bạch nhận thức W3C COGA: giữ 100% quyền k_user, trả estimation_basis giải thích rõ ràng, không đổ lỗi.
    """
    for name, value, minimum in (
        ("min_sample_count", min_sample_count, 1),
        ("sliding_window_steps", sliding_window_steps, 1),
        ("cooldown_seconds", cooldown_seconds, 0),
    ):
        if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
            raise ValueError(f"{name} phải là số nguyên >= {minimum}")
    if min_sample_count > sliding_window_steps:
        raise ValueError("Cửa sổ mẫu phải >= min_sample_count")

    current_buf = _finite_number(current_buffer_multiplier, "current_buffer_multiplier")
    buf_min = _finite_number(policy_min, "policy_min")
    buf_max = _finite_number(policy_max, "policy_max")
    threshold = _finite_number(delta_threshold, "delta_threshold")
    increment = _finite_number(step_increment, "step_increment")
    p_min = _finite_number(pace_min, "pace_min")
    p_max = _finite_number(pace_max, "pace_max")
    k_shrink = _finite_number(shrinkage_k, "shrinkage_k")
    w_low = _finite_number(winsor_low, "winsor_low")
    w_high = _finite_number(winsor_high, "winsor_high")
    out_cut = _finite_number(outlier_ratio_cutoff, "outlier_ratio_cutoff")

    if current_buf < 1 or buf_min < 1 or buf_max < buf_min:
        raise ValueError("buffer hiện hành và policy_min phải >= 1; policy_max >= policy_min")
    if p_min <= 0 or p_max < p_min or k_shrink < 0:
        raise ValueError("Khoảng pace và shrinkage_k không hợp lệ")
    if w_low <= 0 or w_high < w_low or out_cut < w_high:
        raise ValueError("Ngưỡng winsorize/outlier không hợp lệ")
    if threshold < 0 or increment <= 0:
        raise ValueError("delta_threshold phải >= 0 và step_increment phải > 0")
    if not isinstance(policy_revision, str) or not policy_revision.strip():
        raise ValueError("Cần policy_revision không rỗng")

    cooldown_ok = _check_cooldown_elapsed(
        last_suggestion_at=last_suggestion_at,
        current_time=current_time,
        cooldown_seconds=cooldown_seconds,
    )

    clean_all = _extract_clean_step_samples(step_samples)
    excluded_outlier_refs: list[str] = []
    non_outlier_samples: list[_CleanStepSample] = []
    for sample in clean_all:
        ratio = sample.actual / sample.base
        if sample.forgotten_timer or ratio > out_cut:
            excluded_outlier_refs.append(sample.step_id)
        else:
            non_outlier_samples.append(sample)

    target_group = (
        target_cognitive_group.strip()
        if isinstance(target_cognitive_group, str) and target_cognitive_group.strip() in COGNITIVE_GROUPS
        else (non_outlier_samples[-1].group if non_outlier_samples else "general")
    )

    global_window = non_outlier_samples[-sliding_window_steps:]
    global_pace, _, global_winsorized = _compute_eb_group_pace(
        global_window,
        prior_pace=Decimal("1.0"),
        shrinkage_k=k_shrink,
        winsor_low=w_low,
        winsor_high=w_high,
        increment=increment,
        pace_min=p_min,
        pace_max=p_max,
    )
    # Chỉ truyền prior toàn cục nếu đủ >= 5 mẫu sạch; nếu quá ít mẫu, prior giữ 1.0 trung tính
    prior_for_groups = global_pace if len(non_outlier_samples) >= 5 else Decimal("1.0")

    pace_by_group: dict[str, float] = {}
    group_weights: dict[str, float] = {}
    group_counts: dict[str, int] = {}
    all_winsorized_refs: set[str] = set(global_winsorized)
    for grp in COGNITIVE_GROUPS:
        grp_window = [s for s in non_outlier_samples if s.group == grp][-sliding_window_steps:]
        grp_pace, grp_w, grp_wins = _compute_eb_group_pace(
            grp_window,
            prior_pace=prior_for_groups,
            shrinkage_k=k_shrink,
            winsor_low=w_low,
            winsor_high=w_high,
            increment=increment,
            pace_min=p_min,
            pace_max=p_max,
        )
        pace_by_group[grp] = float(grp_pace)
        group_weights[grp] = grp_w
        group_counts[grp] = len(grp_window)
        all_winsorized_refs.update(grp_wins)

    eff_pace = Decimal(str(pace_by_group[target_group]))

    # Phần dư sau khi đã tách tốc độ c_pace(g): r_res = actual / (base * c_pace(g_i)) -> chống nhân đôi!
    residual_ratios = [
        min(
            w_high,
            max(
                w_low,
                s.actual / (s.base * Decimal(str(pace_by_group.get(s.group, 1.0)))),
            ),
        )
        for s in global_window
    ]
    if len(global_window) >= min_sample_count:
        # P75 giữ biên cho các lượt chậm sau khi trung vị đã được dùng để ước lượng pace.
        residual_p75 = (
            statistics.quantiles(residual_ratios, n=4, method="inclusive")[2]
            if len(residual_ratios) > 1 else residual_ratios[0]
        )
        recommended_buf = _round_and_clamp_decimal(
            residual_p75, increment=increment, lower=buf_min, upper=buf_max
        )
    else:
        residual_p75 = Decimal("1.0")
        recommended_buf = current_buf

    buffer_suggestion: dict[str, Any] | None = None
    if (
        cooldown_ok
        and len(global_window) >= min_sample_count
        and recommended_buf != current_buf
        and abs(recommended_buf - current_buf) > threshold
    ):
        direction = "tăng" if recommended_buf > current_buf else "giảm"
        buffer_suggestion = {
            "kind": "buffer_multiplier",
            "current_value": float(current_buf),
            "suggested_value": float(recommended_buf),
            "sample_count": len(global_window),
            "sample_refs": [s.step_id for s in global_window],
            "reason": (
                f"Dựa trên {len(global_window)} bước đã làm, bạn có thể {direction} thời gian dự phòng. "
                "Chỉ khi bạn đồng ý thì cài đặt mới thay đổi."
            ),
            "policy_revision": policy_revision.strip(),
            "model_revision": None,
            "status": "pending",
            "supersedes_suggestion_id": existing_suggestion_id,
        }

    basis_by_group: dict[str, dict[str, Any]] = {}
    for group, pace in pace_by_group.items():
        count = group_counts[group]
        history_summary = (
            f"Ước lượng dựa trên {count} bước tương tự bạn đã làm."
            if count
            else "Chưa có bước tương tự nên dùng ước lượng ban đầu."
        )
        basis_by_group[group] = {
            "cognitive_group": group,
            "pace_multiplier": pace,
            "buffer_multiplier": float(current_buf),
            "combined_effective_multiplier": float(Decimal(str(pace)) * current_buf),
            "sample_count": count,
            "global_sample_count": len(non_outlier_samples),
            "shrinkage_weight": group_weights[group],
            "prior_pace": float(prior_for_groups) if count else 1.0,
            "winsorized_count": len(all_winsorized_refs),
            "outlier_excluded_count": len(excluded_outlier_refs),
            "formula": "ceil(estimated_base_seconds * c_pace(g) * k_buffer)",
            "user_override_respected": True,
            "plain_language_summary": f"{history_summary} Lịch dùng mức dự phòng trong cài đặt của bạn.",
        }

    return {
        "target_cognitive_group": target_group,
        "pace_multiplier": float(eff_pace),
        "pace_by_group": pace_by_group,
        "current_buffer_multiplier": float(current_buf),
        "recommended_buffer_multiplier": float(recommended_buf),
        "buffer_suggestion": buffer_suggestion,
        "estimation_basis": basis_by_group[target_group],
        "estimation_basis_by_group": basis_by_group,
        "residual_p75": float(residual_p75),
        "winsorized_sample_refs": sorted(all_winsorized_refs),
        "excluded_outlier_refs": excluded_outlier_refs,
        "policy_revision": policy_revision.strip(),
    }

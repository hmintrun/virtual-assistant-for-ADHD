"""Kiểm thử & mô phỏng so sánh cho Issue #99: Tách hệ số tốc độ cá nhân c_pace(g) khỏi k_buffer (FB22)."""

from __future__ import annotations

import math
import random
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest

from app.schemas.planning import CandidateStep
from app.schemas.settings import UserPreference
from app.services.planning.adaptation import (
    COGNITIVE_GROUPS,
    classify_cognitive_group,
    evaluate_buffer_adaptation,
    evaluate_pace_and_buffer,
)
from app.services.planning.durations import calculate_buffered_work, prepare_step_durations
from app.services.scheduler_engine import (
    evaluate_buffer_adaptation as se_eval_buffer,
)
from app.services.scheduler_engine import (
    evaluate_pace_and_buffer as se_eval_pace_buffer,
)


def _make_sample(
    idx: int,
    *,
    base_secs: int,
    actual_secs: int,
    group: str | None = None,
    cognitive_load: str | None = None,
    step_title: str | None = None,
    status: str = "completed",
    scope_modified: bool = False,
    actual_source: str = "timer_proxy",
    forgotten_timer: bool = False,
) -> dict[str, Any]:
    sample: dict[str, Any] = {
        "step_id": f"step_{idx}",
        "estimated_base_seconds": base_secs,
        "actual_work_seconds": actual_secs,
        "status": status,
        "scope_modified": scope_modified,
        "actual_source": actual_source,
    }
    if group is not None:
        sample["cognitive_group"] = group
    if cognitive_load is not None:
        sample["cognitive_load"] = cognitive_load
    if step_title is not None:
        sample["step_title"] = step_title
    if forgotten_timer:
        sample["forgotten_timer"] = True
    return sample


def run_heterogeneous_simulation(
    seed: int = 20261210,
    n_steps: int = 180,
    *,
    pace_profile: dict[str, float] | None = None,
    accept: bool = True,
) -> dict[str, Any]:
    """Mô phỏng 180 Step trên nhiều nhóm nhận thức + ~6% outlier quên tắt timer để so sánh Old A20 vs FB22."""
    rng = random.Random(seed)
    true_pace_by_group = pace_profile or {
        "analytical": 1.40,
        "writing_synthesis": 1.15,
        "routine": 0.75,
    }
    groups = tuple(true_pace_by_group.keys())
    history: list[dict[str, Any]] = []

    raw_base_abs_errors: list[float] = []
    pace_point_abs_errors: list[float] = []
    old_abs_errors: list[float] = []
    new_abs_errors: list[float] = []
    old_overruns = 0
    new_overruns = 0
    old_suggestions = 0
    new_suggestions = 0
    # Giả sử user cài khởi điểm thận trọng k_buffer = 1.35 và chấp nhận gợi ý A20 hợp lệ sau cooldown
    old_k = 1.35
    new_k = 1.35
    last_old_sug: datetime | None = None
    last_new_sug: datetime | None = None
    now0 = datetime(2026, 12, 1, 8, 0, tzinfo=UTC)
    cooldown = (7 if accept else 14) * 24 * 3600

    for i in range(n_steps):
        grp = groups[i % len(groups)]
        base = rng.choice([1200, 1500, 1800, 2400])
        is_outlier = i % 17 == 16
        if is_outlier:
            recorded_actual = int(round(base * 3.2))
            true_actual = int(round(base * true_pace_by_group[grp]))
        else:
            noise = rng.uniform(0.92, 1.08)
            true_actual = max(60, int(round(base * true_pace_by_group[grp] * noise)))
            recorded_actual = true_actual

        cur_t = now0 + timedelta(days=i // 3, hours=(i % 3) * 2)

        old_planned = calculate_buffered_work(base, old_k)
        eval_new = evaluate_pace_and_buffer(
            history,
            new_k,
            target_cognitive_group=grp,
            last_suggestion_at=last_new_sug,
            current_time=cur_t,
            cooldown_seconds=cooldown,
        )
        new_pace = eval_new["pace_multiplier"]
        new_planned = calculate_buffered_work(base, new_k, pace_multiplier=new_pace)

        if not is_outlier:
            raw_base_abs_errors.append(abs(base - true_actual) / base)
            pace_point_abs_errors.append(abs(base * new_pace - true_actual) / base)
            old_abs_errors.append(abs(old_planned - true_actual) / base)
            new_abs_errors.append(abs(new_planned - true_actual) / base)
            if true_actual > old_planned:
                old_overruns += 1
            if true_actual > new_planned:
                new_overruns += 1

        history.append(
            _make_sample(
                i,
                base_secs=base,
                actual_secs=recorded_actual,
                group=grp,
            )
        )

        old_sug = evaluate_buffer_adaptation(
            history,
            old_k,
            last_suggestion_at=last_old_sug,
            current_time=cur_t,
            cooldown_seconds=cooldown,
        )
        if old_sug is not None:
            old_suggestions += 1
            if accept:
                old_k = float(old_sug["suggested_value"])
            last_old_sug = cur_t

        post_new = evaluate_pace_and_buffer(
            history,
            new_k,
            target_cognitive_group=grp,
            last_suggestion_at=last_new_sug,
            current_time=cur_t,
            cooldown_seconds=cooldown,
        )
        if post_new["buffer_suggestion"] is not None:
            new_suggestions += 1
            if accept:
                new_k = float(post_new["buffer_suggestion"]["suggested_value"])
            last_new_sug = cur_t

    clean_n = len(old_abs_errors)
    return {
        "clean_eval_count": clean_n,
        "raw_base_mae_ratio": round(sum(raw_base_abs_errors) / clean_n, 4),
        "pace_point_mae_ratio": round(sum(pace_point_abs_errors) / clean_n, 4),
        "old_mae_ratio": round(sum(old_abs_errors) / clean_n, 4),
        "new_mae_ratio": round(sum(new_abs_errors) / clean_n, 4),
        "old_overrun_rate": round(old_overruns / clean_n, 4),
        "new_overrun_rate": round(new_overruns / clean_n, 4),
        "old_suggestions": old_suggestions,
        "new_suggestions": new_suggestions,
        "final_old_k": old_k,
        "final_new_k": new_k,
        "final_pace_by_group": evaluate_pace_and_buffer(history, new_k)["pace_by_group"],
    }


def test_exports_and_backward_compatibility_legacy_pace_one() -> None:
    """calculate_buffered_work & prepare_step_durations giữ nguyên 100% hành vi cũ khi pace_multiplier=1.0."""
    assert se_eval_buffer is evaluate_buffer_adaptation
    assert se_eval_pace_buffer is evaluate_pace_and_buffer
    assert calculate_buffered_work(1500, 1.2) == 1800
    assert calculate_buffered_work(1500, 1.2, pace_multiplier=1.0) == 1800
    assert calculate_buffered_work(1500, 1.2, pace_multiplier=1.25) == math.ceil(1500 * 1.25 * 1.2)

    step = CandidateStep(
        client_step_key="s1",
        order_index=0,
        title="Đọc tài liệu",
        expected_output="Xong tóm tắt",
        estimated_base_seconds=1200,
        remaining_base_seconds=1200,
        buffer_multiplier=1.2,
        estimate_source="ai",
        status="pending",
    )
    pref = UserPreference(
        revision=1,
        effective_revision=1,
        work_interval_seconds=1500,
        rest_interval_seconds=300,
        micro_task_seconds=120,
        reminder_offsets=[900, 300],
        buffer_multiplier=1.2,
        reminder_style="gentle",
    )
    buf_legacy, _, _, _, _ = prepare_step_durations(step, pref)
    buf_p1, _, _, _, _ = prepare_step_durations(step, pref, pace_multiplier=1.0)
    buf_fast, _, _, _, _ = prepare_step_durations(step, pref, pace_multiplier=1.25)
    assert buf_legacy == buf_p1 == 1440
    assert buf_fast == 1800


def test_cognitive_group_classification() -> None:
    """Phân loại chính xác 5 nhóm nhận thức chuẩn hóa từ cognitive_load và tên Step tiếng Việt/Anh."""
    assert set(COGNITIVE_GROUPS) == {
        "analytical",
        "writing_synthesis",
        "creative_open",
        "routine",
        "general",
    }
    assert classify_cognitive_group("high_focus") == "analytical"
    assert classify_cognitive_group(None, step_title="Debug API đồng bộ") == "analytical"
    assert classify_cognitive_group(None, step_title="Viết báo cáo tuần") == "writing_synthesis"
    assert classify_cognitive_group(None, step_title="Thiết kế wireframe") == "creative_open"
    assert classify_cognitive_group("low", step_title="Dọn inbox") == "routine"
    assert classify_cognitive_group(None, step_title="Công việc tổng quát") == "general"
    assert classify_cognitive_group(step_title="Contest registration") == "general"
    assert classify_cognitive_group(step_title="Gọi doctor") == "general"
    assert classify_cognitive_group(step_title="Viết báo cáo kiểm thử (test)") == "writing_synthesis"
    assert classify_cognitive_group(step_title="Viết báo cáo", step_type="analysis") == "analytical"


def test_cold_start_shrinkage_progresses_smoothly_0_3_7_15_and_filters_dirty() -> None:
    """Co cụm Empirical Bayes giảm nhiễu khởi đầu lạnh tại 0 / 3 / 7 / 15 mẫu và lọc mẫu bẩn."""
    dirty_samples = [
        _make_sample(901, base_secs=1000, actual_secs=5000, group="analytical", scope_modified=True),
        _make_sample(902, base_secs=1000, actual_secs=5000, group="analytical", status="skipped"),
        _make_sample(903, base_secs=1000, actual_secs=5000, group="analytical", actual_source="system"),
        _make_sample(904, base_secs=1000, actual_secs=-50, group="analytical"),
    ]

    # n = 0 (+ mẫu bẩn -> vẫn 0 mẫu sạch) -> fallback 1.0, shrinkage_weight=0.0
    res0 = evaluate_pace_and_buffer(dirty_samples, 1.2, target_cognitive_group="analytical")
    assert res0["pace_multiplier"] == 1.0
    assert res0["estimation_basis"]["sample_count"] == 0
    assert res0["estimation_basis"]["shrinkage_weight"] == 0.0
    assert res0["buffer_suggestion"] is None

    # n = 3 (tỷ số 1.40x, k_shrink=5 -> w=3/8=0.375 -> ~ 1.15)
    s3 = dirty_samples + [
        _make_sample(i, base_secs=1000, actual_secs=1400, group="analytical") for i in range(3)
    ]
    res3 = evaluate_pace_and_buffer(s3, 1.2, target_cognitive_group="analytical")
    assert res3["estimation_basis"]["sample_count"] == 3
    assert 1.10 <= res3["pace_multiplier"] <= 1.20

    # n = 7 -> trọng số 7/12 = 0.5833 -> tiến gần 1.30
    s7 = [_make_sample(i, base_secs=1000, actual_secs=1400, group="analytical") for i in range(7)]
    res7 = evaluate_pace_and_buffer(s7, 1.2, target_cognitive_group="analytical")
    assert res7["estimation_basis"]["sample_count"] == 7
    assert res7["pace_multiplier"] >= res3["pace_multiplier"]

    # n = 15 (lấy cửa sổ 10 mẫu gần nhất -> n_w=10, w=10/15=0.6667) -> hội tụ cao hơn n=3
    s15 = [_make_sample(i, base_secs=1000, actual_secs=1400, group="analytical") for i in range(15)]
    res15 = evaluate_pace_and_buffer(s15, 1.2, target_cognitive_group="analytical")
    assert res15["estimation_basis"]["sample_count"] == 10
    assert res15["pace_multiplier"] >= res7["pace_multiplier"]


def test_group_without_samples_keeps_neutral_pace_despite_global_history() -> None:
    samples = [
        _make_sample(i, base_secs=1000, actual_secs=1500, group="analytical")
        for i in range(5)
    ]
    result = evaluate_pace_and_buffer(samples, 1.35, target_cognitive_group="routine")
    assert result["pace_multiplier"] == 1.0
    assert result["pace_by_group"]["analytical"] > 1.0
    assert result["estimation_basis"]["sample_count"] == 0
    assert result["estimation_basis"]["prior_pace"] == 1.0


def test_residual_buffer_accounts_for_slow_tail_without_overriding_user_value() -> None:
    durations = [1000] * 6 + [1400, 1500, 1600, 1700]
    samples = [
        _make_sample(i, base_secs=1000, actual_secs=actual, group="analytical")
        for i, actual in enumerate(durations)
    ]
    result = evaluate_pace_and_buffer(samples, 1.20, target_cognitive_group="analytical")
    assert result["pace_multiplier"] == 1.0
    assert result["recommended_buffer_multiplier"] == 1.5
    assert result["buffer_suggestion"]["suggested_value"] == 1.5
    assert result["estimation_basis"]["buffer_multiplier"] == 1.2


def test_forgotten_timer_and_llm_outlier_winsorizing_and_no_double_counting() -> None:
    """Quên tắt timer (5.0x / forgotten_timer=True) không làm phình c_pace; k_buffer không nhân đôi c_pace."""
    # 8 mẫu analytical ổn định ở 1.25x + 2 mẫu quên tắt timer (5.0x và flag forgotten_timer)
    samples = [
        _make_sample(i, base_secs=1200, actual_secs=1500, group="analytical") for i in range(8)
    ]
    samples.append(_make_sample(100, base_secs=1200, actual_secs=6000, group="analytical"))
    samples.append(
        _make_sample(
            101,
            base_secs=1200,
            actual_secs=2100,
            group="analytical",
            forgotten_timer=True,
        )
    )

    res = evaluate_pace_and_buffer(samples, 1.2, target_cognitive_group="analytical")
    # Outlier > 2.5x và forgotten_timer=True bị loại khỏi tâm tính toán
    assert set(res["excluded_outlier_refs"]) == {"step_100", "step_101"}
    assert res["estimation_basis"]["outlier_excluded_count"] == 2
    assert 1.15 <= res["pace_multiplier"] <= 1.30
    # Do c_pace đã gánh phần tốc độ ~1.20-1.25, phần dư ~1.0 nên recommended_buffer giữ nguyên quanh 1.0..1.1,
    # KHÔNG tạo gợi ý tăng k_buffer lên 1.5+ (tránh double-counting c_pace * k_buffer)
    assert res["recommended_buffer_multiplier"] <= 1.15
    assert res["buffer_suggestion"] is None


def test_group_switching_and_w3c_coga_estimation_basis_transparency() -> None:
    """Chuyển nhóm nhận thức dùng đúng c_pace(g) độc lập và estimation_basis tuân thủ W3C COGA."""
    samples = [
        _make_sample(i, base_secs=1000, actual_secs=1400, group="analytical") for i in range(10)
    ] + [
        _make_sample(100 + i, base_secs=1000, actual_secs=800, group="routine") for i in range(10)
    ]

    res_ana = evaluate_pace_and_buffer(samples, 1.2, target_cognitive_group="analytical")
    res_rou = evaluate_pace_and_buffer(samples, 1.2, target_cognitive_group="routine")

    assert res_ana["pace_multiplier"] > 1.10
    assert res_rou["pace_multiplier"] < 1.00
    assert res_ana["current_buffer_multiplier"] == 1.2
    assert res_rou["current_buffer_multiplier"] == 1.2

    basis = res_ana["estimation_basis"]
    assert basis["cognitive_group"] == "analytical"
    assert basis["formula"] == "ceil(estimated_base_seconds * c_pace(g) * k_buffer)"
    assert basis["user_override_respected"] is True
    assert basis["combined_effective_multiplier"] == pytest.approx(
        round(res_ana["pace_multiplier"] * 1.2, 4)
    )
    assert "mức dự phòng trong cài đặt của bạn" in basis["plain_language_summary"]
    assert "c_pace" not in basis["plain_language_summary"]


def test_empirical_simulation_separating_pace_improves_mae_over_coupled_buffer() -> None:
    """Kiểm chứng bằng mô phỏng thực nghiệm: tách c_pace(g) giảm MAE điểm, MAE kế hoạch và tỷ lệ lố giờ."""
    metrics = run_heterogeneous_simulation()
    assert metrics["clean_eval_count"] > 150
    assert metrics["pace_point_mae_ratio"] < metrics["raw_base_mae_ratio"]
    assert metrics["new_mae_ratio"] < metrics["old_mae_ratio"]
    assert metrics["new_overrun_rate"] <= metrics["old_overrun_rate"]
    # c_pace(analytical) phải cao hơn c_pace(routine) theo đúng tốc độ thực tế của user
    paces = metrics["final_pace_by_group"]
    assert paces["analytical"] > paces["writing_synthesis"] > paces["routine"]


BENCHMARK_PROFILES = {
    "mixed": {"analytical": 1.40, "writing_synthesis": 1.15, "routine": 0.75},
    "mostly_slow": {"analytical": 1.65, "writing_synthesis": 1.30, "routine": 1.00},
    "mostly_fast": {"analytical": 1.15, "writing_synthesis": 0.90, "routine": 0.70},
    "similar_pace": {"analytical": 1.10, "writing_synthesis": 1.05, "routine": 1.00},
}


def test_multiple_profile_benchmark(capsys):
    results = []
    for name, profile in BENCHMARK_PROFILES.items():
        accepted = run_heterogeneous_simulation(pace_profile=profile)
        rejected = run_heterogeneous_simulation(pace_profile=profile, accept=False)
        with capsys.disabled():
            print(name, accepted, "rejected", rejected["old_suggestions"], rejected["new_suggestions"])
        assert rejected["final_old_k"] == rejected["final_new_k"] == 1.35
        assert rejected["new_suggestions"] <= math.ceil(60 / 14)
        results.append(accepted)
    assert sum(row["new_mae_ratio"] for row in results) < sum(
        row["old_mae_ratio"] for row in results
    )
    assert sum(row["new_overrun_rate"] for row in results) < sum(
        row["old_overrun_rate"] for row in results
    )

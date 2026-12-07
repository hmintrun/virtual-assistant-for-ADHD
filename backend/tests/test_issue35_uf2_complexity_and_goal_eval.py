"""Kiểm thử & đánh giá Issue #35: Phân loại độ phức tạp UF2, hiệu chỉnh việc đơn giản & bám sát `goal`."""

from __future__ import annotations

import json
import re
from datetime import UTC, datetime, timedelta
from typing import Any
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient

from app.api.deps import get_db
from app.core.config import Settings
from app.core.database import make_engine, session_factory
from app.models import Base
from app.schemas.task import LLMStrictStepPromptItem, LLMStrictTaskDecompositionPayload
from app.services.ai.prompts import UF2_DECOMPOSITION_SYSTEM_PROMPT
from app.services.ai_service import AIService, ai_service
from app.services.planning.complexity import (
    calibrate_decomposition_for_complexity,
    classify_task_complexity,
)


def _offline_ai_service() -> AIService:
    return AIService(
        app_settings=Settings(
            _env_file=None,
            GEMINI_API_KEY="",
            GROQ_API_KEY="",
            GOOGLE_CREDENTIALS_PATH="",
        )
    )


@pytest.mark.parametrize(
    ("title", "scope", "days", "expected_tier"),
    [
        # 5+ tác vụ EASY điển hình (kể cả deadline dài >14 ngày vẫn phải là easy)
        ("Gửi email xin thực tập cho giảng viên", None, 30, "easy"),
        ("Điền form đăng ký học phần kỳ mới", "1 biểu mẫu trực tuyến", 7, "easy"),
        ("Đóng học phí học kỳ", "Thanh toán qua cổng ngân hàng", 10, "easy"),
        ("Đặt lịch khám răng tổng quát", None, 21, "easy"),
        ("Cập nhật CV xin việc", "1 trang A4", 14, "easy"),
        ("Đọc 1 bài báo ngắn về FastAPI", "Khoảng 30 phút", 5, "easy"),
        # 5+ tác vụ MEDIUM điển hình
        ("Viết tóm tắt nội dung họp nhóm", "Khoảng 3 trang ghi chú", 7, "medium"),
        ("Chuẩn bị slide báo cáo tiến độ tuần", "8 slide", 7, "medium"),
        ("Hoàn thành 6 bài tập cơ sở dữ liệu", "6 bài SQL", 7, "medium"),
        ("Dựng trang landing giới thiệu sản phẩm", "Giao diện + responsive 3 phần", 10, "medium"),
        ("Làm bài lab mạng máy tính", "4 phần thực hành Wireshark", 7, "medium"),
        # 5+ tác vụ HARD điển hình
        ("Hoàn thành khóa luận tốt nghiệp", "40 trang gồm 4 chương", 30, "hard"),
        ("Xây dựng đồ án ứng dụng quản lý lịch ADHD", "Backend + Mobile full-stack", 21, "hard"),
        ("Nghiên cứu khoa học đề tài NLP tiếng Việt", "Thử nghiệm 3 mô hình", 28, "hard"),
        ("Viết luận văn thạc sĩ phần thực nghiệm", "3 chương phân tích số liệu", 14, "hard"),
        ("Triển khai hệ thống CI/CD và giám sát sản xuất", "Dự kiến 4 giờ thiết lập", 10, "hard"),
        # 7 tiêu đề cũ BẮT BUỘC giữ tương thích ngược là medium
        ("Dọn dẹp phòng làm việc", None, 14, "medium"),
        ("Dọn dẹp và sắp xếp tài liệu học", None, 14, "medium"),
        ("Nộp bài tập tuần 3", None, 14, "medium"),
        ("Ôn thi", None, 14, "medium"),
        ("Bài tập tuần", "5 bài tập", 14, "medium"),
        ("Nghiên cứu thuật toán đồ thị", "3 bài tập BFS và DFS", 7, "medium"),
        ("Viết báo cáo môn học", "Bản nháp gồm 5 trang", 14, "medium"),
    ],
)
def test_issue35_complexity_classification_matrix(
    title: str, scope: str | None, days: int, expected_tier: str
) -> None:
    profile = classify_task_complexity(task_title=title, scope=scope, total_project_days=days)
    assert profile.tier == expected_tier
    if expected_tier == "easy":
        assert profile.min_steps == 1
        assert profile.max_steps == 2
        assert profile.inflation_ceiling_minutes == 45
    else:
        assert profile.inflation_ceiling_minutes is None


@pytest.mark.parametrize(
    "title",
    [
        "Gửi email xin xác nhận lịch thực tập",
        "Điền form đăng ký thi chứng chỉ tiếng Anh",
        "Đóng học phí trực tuyến học kỳ mới",
        "Cập nhật CV ứng tuyển vị trí thực tập sinh",
    ],
)
def test_issue35_easy_fallback_30_days_stays_concise(title: str) -> None:
    service = _offline_ai_service()
    res = service._fallback_decompose_task(
        title,
        user_focus_duration=25,
        goal="Hoàn tất thủ tục đúng hạn cho kỳ thực tập",
        planning_horizon_days=14,
        total_project_days=30,
    )
    assert len(res.steps) == 2
    assert res.unexpanded_scope is None
    total_min = sum(step.estimated_minutes for step in res.steps)
    assert 15 <= total_min <= 45
    assert "Hoàn tất thủ tục đúng hạn cho kỳ thực tập" in (res.steps[-1].expected_output or "")


@pytest.mark.asyncio
async def test_issue35_calibrates_inflated_llm_output_for_easy_task_including_10_steps() -> None:
    service = _offline_ai_service()
    profile = classify_task_complexity(
        task_title="Gửi email xác nhận lịch họp mentor",
        scope=None,
        total_project_days=30,
    )
    assert profile.tier == "easy"

    # Giả lập LLM thổi phồng thành 10 bước (10 * 25 = 250 phút) cho việc gửi email
    inflated_steps = [
        LLMStrictStepPromptItem(
            order_index=i,
            title=f"Bước chuẩn bị và rà soát phần {i}",
            expected_output=f"Hoàn thành phần {i} của email",
            estimated_minutes=25,
            micro_task_prompt=f"Mở cửa sổ soạn thảo thực hiện bước {i}",
            cognitive_load="light" if i == 1 else "heavy",
        )
        for i in range(1, 11)
    ]
    inflated_payload = LLMStrictTaskDecompositionPayload(
        task_title="Gửi email xác nhận lịch họp mentor",
        unexpanded_scope="Phần theo dõi phản hồi sau 14 ngày",
        requires_clarification=False,
        clarification_question=None,
        steps=inflated_steps,
        reasoning="Phương án chi tiết theo từng giai đoạn.",
    )

    captured: dict[str, Any] = {}

    async def fake_execute(**kwargs: Any):
        captured.update(kwargs)
        return inflated_payload, "tier_1_gemini"

    with patch.object(service, "_execute_hedged_structured", side_effect=fake_execute):
        result = await service.decompose_task(
            task_title="Gửi email xác nhận lịch họp mentor",
            goal="Chốt được khung giờ họp tuần này với mentor",
            user_focus_duration=25,
            planning_horizon_days=14,
            total_project_days=30,
            total_free_hours=20.0,
        )

    assert captured["force_minimal_thinking"] is True
    payload_sent = json.loads(captured["user_prompt"])
    assert payload_sent["goal"] == "Chốt được khung giờ họp tuần này với mentor"
    assert payload_sent["complexity_tier"] == "easy"
    assert payload_sent["recommended_step_range"] == [1, 2]
    assert payload_sent["recommended_total_minutes_range"] == [15, 45]

    assert 1 <= len(result.steps) <= 2
    assert [s.order_index for s in result.steps] == list(range(1, len(result.steps) + 1))
    assert all(s.estimated_minutes >= 5 for s in result.steps)
    assert 15 <= sum(s.estimated_minutes for s in result.steps) <= 45
    assert result.steps[0].cognitive_load == "light"
    assert result.unexpanded_scope is None
    assert "Chốt được khung giờ họp tuần này với mentor" in (result.steps[-1].expected_output or "")


@pytest.mark.asyncio
async def test_issue35_never_cuts_medium_or_hard_workload_to_fake_feasibility() -> None:
    service = _offline_ai_service()

    for title, scope, minutes_list in (
        ("Viết báo cáo môn học", "Bản nháp gồm 5 trang", [60, 120, 60]),
        ("Hoàn thành khóa luận tốt nghiệp", "40 trang gồm 4 chương", [120, 180, 120, 60]),
    ):
        payload = LLMStrictTaskDecompositionPayload(
            task_title=title,
            unexpanded_scope=None,
            requires_clarification=False,
            clarification_question=None,
            steps=[
                LLMStrictStepPromptItem(
                    order_index=idx + 1,
                    title=f"Thực hiện chặng {idx + 1} cho {title}",
                    expected_output=f"Hoàn tất đầu ra chặng {idx + 1}",
                    estimated_minutes=mins,
                    micro_task_prompt=f"Mở tài liệu và viết dòng đầu chặng {idx + 1}",
                    cognitive_load="light" if idx == 0 else "medium",
                )
                for idx, mins in enumerate(minutes_list)
            ],
            reasoning="Giữ đúng khối lượng thực tế.",
        )
        with patch.object(service, "_execute_hedged_structured", return_value=(payload, "tier_1_gemini")):
            res = await service.decompose_task(
                task_title=title,
                scope=scope,
                total_project_days=7,
                total_free_hours=0.5,
            )
        assert [s.estimated_minutes for s in res.steps] == minutes_list
        assert len(res.steps) == len(minutes_list)


def test_issue35_calibration_preserves_user_step_proposal() -> None:
    service = _offline_ai_service()
    res = service._fallback_decompose_task(
        "Gửi email xin thực tập",
        user_step_proposal="1. Soạn nội dung (30 phút); 2. Đính kèm CV (30 phút); 3. Kiểm tra lại (30 phút)",
    )
    profile = classify_task_complexity(task_title="Gửi email xin thực tập")
    calibrated = calibrate_decomposition_for_complexity(
        res,
        profile=profile,
        user_step_proposal="1. Soạn nội dung (30 phút); 2. Đính kèm CV (30 phút); 3. Kiểm tra lại (30 phút)",
    )
    assert len(calibrated.steps) == 3
    assert sum(s.estimated_minutes for s in calibrated.steps) == 90


@pytest.mark.asyncio
async def test_issue35_api_candidates_passes_goal_separately_in_both_tfree_branches(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    from app.main import app

    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)

    async def override_db():
        async with factory() as db:
            yield db

    captured_prompts: list[dict[str, Any]] = []

    async def fake_execute(**kwargs: Any):
        captured_prompts.append(json.loads(kwargs["user_prompt"]))
        payload = LLMStrictTaskDecompositionPayload(
            task_title="Gửi email cảm ơn thầy hướng dẫn",
            requires_clarification=False,
            steps=[
                LLMStrictStepPromptItem(
                    order_index=1,
                    title="Mở hộp thư và soạn nội dung email cảm ơn",
                    expected_output="Bản nháp email hoàn chỉnh",
                    estimated_minutes=60,
                    micro_task_prompt="Mở Gmail và tạo thư nháp mới",
                    cognitive_load="light",
                ),
                LLMStrictStepPromptItem(
                    order_index=2,
                    title="Kiểm tra file đính kèm và bấm gửi",
                    expected_output="Email đã gửi đi",
                    estimated_minutes=60,
                    micro_task_prompt="Đọc lại tiêu đề email",
                    cognitive_load="medium",
                ),
            ],
            reasoning="Chia gọn 2 bước.",
        )
        return payload, "tier_1_gemini"

    monkeypatch.setattr(ai_service, "_execute_hedged_structured", fake_execute)
    app.dependency_overrides[get_db] = override_db

    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            start_day = datetime.now(UTC).replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=2)
            deadline_day = start_day + timedelta(days=7)

            # Nhánh 1: total_free_seconds > 0 -> gọi decompose_task và giữ easy dù goal nhắc "khóa luận"
            summary_free = {
                "title": "Gửi email cảm ơn thầy hướng dẫn",
                "description": "Gửi một email ngắn cảm ơn thầy hướng dẫn",
                "scope": "1 email ngắn",
                "goal": "Kịp nộp hồ sơ sau bảo vệ khóa luận",
                "extra_requirements": [],
                "time_constraint": {
                    "kind": "deadline",
                    "start_at": start_day.isoformat(),
                    "deadline_at": deadline_day.isoformat(),
                    "input_timezone": "UTC",
                },
                "availability": {
                    "timezone": "UTC",
                    "weekly_rules": [
                        {"weekday": wd, "start_local": "09:00", "end_local": "12:00"}
                        for wd in range(1, 8)
                    ],
                    "date_overrides": [],
                },
            }
            r_d1 = await client.post(
                "/api/v1/drafts",
                headers={"Idempotency-Key": "i35-d1"},
                json={"client_draft_id": "i35-c1", "input_source": "text", "summary": summary_free},
            )
            assert r_d1.status_code == 201, r_d1.text
            d1_id = r_d1.json()["data"]["draft_id"]
            rev1 = r_d1.json()["data"]["summary_revision"]
            r_c1 = await client.post(
                f"/api/v1/drafts/{d1_id}/confirm-summary",
                headers={"Idempotency-Key": "i35-cf1"},
                json={"expected_summary_revision": rev1},
            )
            assert r_c1.status_code == 200, r_c1.text
            loaded1 = await client.get(f"/api/v1/drafts/{d1_id}")
            assert loaded1.status_code == 200, loaded1.text
            d1_data = loaded1.json()["data"]
            r_cand1 = await client.post(
                f"/api/v1/drafts/{d1_id}/candidates",
                headers={"Idempotency-Key": "i35-cand1"},
                json={
                    "source_summary_revision": d1_data["summary_revision"],
                    "source_planning_input_revision": d1_data["planning_input_revision"],
                },
            )
            assert r_cand1.status_code == 201, r_cand1.text
            cand1 = r_cand1.json()["data"]
            assert len(captured_prompts) == 1
            assert captured_prompts[0]["goal"] == "Kịp nộp hồ sơ sau bảo vệ khóa luận"
            assert captured_prompts[0]["complexity_tier"] == "easy"
            assert len(cand1["steps"]) <= 2
            total_base_min = sum(s["estimated_base_seconds"] for s in cand1["steps"]) // 60
            assert 15 <= total_base_min <= 45
            assert "Kịp nộp hồ sơ sau bảo vệ khóa luận" in cand1["steps"][-1]["expected_output"]

            # Nhánh 2: total_free_seconds == 0 (lịch bận che kín) -> gọi _fallback_decompose_task vẫn truyền goal
            target_start = start_day.replace(hour=9, minute=0)
            summary_zero = {
                **summary_free,
                "time_constraint": {
                    "kind": "deadline",
                    "start_at": target_start.isoformat(),
                    "deadline_at": (target_start + timedelta(hours=2)).isoformat(),
                    "input_timezone": "UTC",
                },
                "availability": {
                    "timezone": "UTC",
                    "weekly_rules": [
                        {
                            "weekday": target_start.isoweekday(),
                            "start_local": "09:00",
                            "end_local": "10:00",
                        }
                    ],
                    "date_overrides": [],
                },
            }
            r_d2 = await client.post(
                "/api/v1/drafts",
                headers={"Idempotency-Key": "i35-d2"},
                json={"client_draft_id": "i35-c2", "input_source": "text", "summary": summary_zero},
            )
            assert r_d2.status_code == 201, r_d2.text
            d2_id = r_d2.json()["data"]["draft_id"]
            rev2 = r_d2.json()["data"]["summary_revision"]
            r_c2 = await client.post(
                f"/api/v1/drafts/{d2_id}/confirm-summary",
                headers={"Idempotency-Key": "i35-cf2"},
                json={"expected_summary_revision": rev2},
            )
            assert r_c2.status_code == 200, r_c2.text
            r_ctx = await client.post(
                "/api/v1/planning-contexts",
                headers={"Idempotency-Key": "i35-ctx"},
                json={
                    "source_draft_id": d2_id,
                    "expected_summary_revision": rev2,
                    "from": (target_start - timedelta(hours=1)).isoformat(),
                    "to": (target_start + timedelta(days=1)).isoformat(),
                    "manual_busy_intervals": [
                        {
                            "client_interval_id": "block-all",
                            "start_at": target_start.isoformat(),
                            "end_at": (target_start + timedelta(hours=2)).isoformat(),
                        }
                    ],
                },
            )
            assert r_ctx.status_code == 201, r_ctx.text
            loaded2 = await client.get(f"/api/v1/drafts/{d2_id}")
            assert loaded2.status_code == 200, loaded2.text
            d2_data = loaded2.json()["data"]
            r_cand2 = await client.post(
                f"/api/v1/drafts/{d2_id}/candidates",
                headers={"Idempotency-Key": "i35-cand2"},
                json={
                    "source_summary_revision": d2_data["summary_revision"],
                    "source_planning_input_revision": d2_data["planning_input_revision"],
                },
            )
            assert r_cand2.status_code == 201, r_cand2.text
            cand2 = r_cand2.json()["data"]
            assert len(cand2["steps"]) == 2
            assert len(captured_prompts) == 1
            assert "Kịp nộp hồ sơ sau bảo vệ khóa luận" in cand2["steps"][-1]["expected_output"]
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


def test_issue35_prompt_budget_and_tokens() -> None:
    assert len(UF2_DECOMPOSITION_SYSTEM_PROMPT) <= 3400
    assert not re.search(r"\[(?:P|S)\d+\]", UF2_DECOMPOSITION_SYSTEM_PROMPT)
    for token in ("complexity_tier", "goal", "total_free_hours", "expected_output"):
        assert token in UF2_DECOMPOSITION_SYSTEM_PROMPT

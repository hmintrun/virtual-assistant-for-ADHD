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

            # Nhánh 2: lịch bận che kín; UF2 vẫn gửi goal trong lần phân rã đầu tiên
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
            assert len(captured_prompts) == 2
            assert captured_prompts[-1]["goal"] == captured_prompts[0]["goal"]
            assert cand2["sessions"] == []
            assert "Kịp nộp hồ sơ sau bảo vệ khóa luận" in cand2["steps"][-1]["expected_output"]
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


def test_issue35_prompt_budget_and_tokens() -> None:
    assert len(UF2_DECOMPOSITION_SYSTEM_PROMPT) <= 3400
    assert not re.search(r"\[(?:P|S)\d+\]", UF2_DECOMPOSITION_SYSTEM_PROMPT)
    assert "total_free_hours" not in UF2_DECOMPOSITION_SYSTEM_PROMPT
    for token in ("complexity_tier", "goal", "expected_output"):
        assert token in UF2_DECOMPOSITION_SYSTEM_PROMPT


@pytest.mark.parametrize(
    ("title", "scope", "expected_tier"),
    [
        ("Gửi email xin thực tập", "Soạn email, đính kèm PDF đã ký rồi gửi trước 17h", "easy"),
        ("Gửi email xác nhận", "Hoàn tất gửi thư trước 17 giờ hôm nay", "easy"),
        ("Đặt lịch hẹn", "Gọi điện xác nhận lúc 9 giờ sáng", "easy"),
        ("Thanh toán học phí", "Chuyển khoản xong hạn 18h30", "easy"),
        ("Điền form đăng ký", "Nộp trong khung từ 8h đến 10h, 9 giờ 30 phút kiểm tra", "easy"),
        ("Mua vật dụng", "Mua xong khoảng 17h chiều nay", "easy"),
        # Wave 1 adversarial clock/availability/non-duration traps
        ("Gửi email cho khách", "Tối nay rảnh được 3 giờ trước 22h", "easy"),
        ("Gửi email xác nhận", "Tối nay rảnh 3 tiếng", "easy"),
        ("Đọc 1 bài báo ngắn", "Luyện đọc tiếng Anh và chuẩn bị sau tiếng chuông, cần sau giờ họp", "easy"),
        ("Gửi email hợp đồng", "Dự kiến 14h nộp và cần 15h có mặt", "easy"),
        ("Gửi email thông báo", "Gửi trong 9h-10h sáng trước giờ nghỉ", "easy"),
        ("Gửi email xác nhận", "Cần 2h - 4h để họp và gửi email", "easy"),
        ("Gửi email xác nhận", "Cần 2h đến 4h để họp và gửi email", "easy"),
        ("Gửi email xác nhận", "Dự kiến 3h đến 5h chiều gửi email", "easy"),
        ("Gửi email xác nhận", "Cần 3h tới 5h chiều gửi email", "easy"),
        ("Gửi email xác nhận", "Cần 3h30 nộp email", "easy"),
        ("Gửi email xác nhận", "Dự kiến 3h30 chiều gửi email", "easy"),
        ("Gửi email xác nhận", "Làm trong 9h30 sáng", "easy"),
        ("Gửi email xác nhận", "Trong 8h30 - 10h30 họp xong gửi", "easy"),
        ("Gửi email xác nhận", "Dự kiến 9 giờ 30 phút sáng gửi", "easy"),
        ("Gửi email xác nhận", "Cần 2 giờ 30 phút họp", "easy"),
        ("Gửi email xác nhận", "Từ 8h30p - 9h30p", "easy"),
        ("Gửi email xác nhận", "8.5h - 10.5h", "easy"),
        ("Gửi email xác nhận", "Hạn chót 9h30p", "easy"),
        ("Gửi email xác nhận", "Deadline là 9h30p", "easy"),
        ("Gửi email xác nhận", "Rảnh được 180 phút tối nay để gửi email xác nhận", "easy"),
        ("Gửi email xác nhận", "Rảnh thêm 180 phút tối nay để gửi email", "easy"),
        ("Gửi email xác nhận", "Rảnh 1 đến 3 tiếng tối nay để gửi email", "easy"),
        ("Gửi email xác nhận", "Hạn chót là 9h30p", "easy"),
        ("Gửi email xác nhận", "Hạn là 9h30p", "easy"),
        ("Gửi email xác nhận", "Deadline: 9h30p", "easy"),
        ("Gửi email xác nhận", "Hạn chót: 9h30p", "easy"),
        ("Gửi email xác nhận", "Rảnh khoảng 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh thêm 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh được 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh từ 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh từ 180 phút", "easy"),
        ("Gửi email xác nhận", "Rảnh hai đến bốn tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh 1.5 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh khoảng 1.5 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh thêm 1.5 tiếng đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh 1,5 tiếng", "easy"),
        ("Gửi email xác nhận", "Trống 1.5 tiếng chiều nay", "easy"),
        ("Gửi email xác nhận", "Rảnh được từ 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh thêm từ 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh khoảng từ 1 đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh từ 1 tiếng rưỡi đến 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Rảnh 1 giờ 30 phút đến 3 giờ đồng hồ", "easy"),
        ("Gửi email xác nhận", "Rảnh tối nay 3 tiếng", "easy"),
        ("Gửi email xác nhận", "Hạn nộp bài là 9h30p", "easy"),
        ("Gửi email xác nhận", "Deadline nộp bài: 9h30p", "easy"),
        ("Gửi email xác nhận", "Chậm nhất 9h30p", "easy"),
        ("Gửi email xác nhận", "Hạn chót ngày mai 9h30p", "easy"),
        ("Gửi email xác nhận", "Từ 8 giờ 30 - 9h30p", "easy"),
        ("Gửi email xác nhận", "Cần hai giờ đến bốn giờ để họp", "easy"),
        ("Gửi email xác nhận", "Cần hai giờ đến bốn rưỡi để họp", "easy"),
        ("Gửi email xác nhận", "Cần hai giờ đến bẩy giờ để họp", "easy"),
        ("Gửi email xác nhận", "Làm trong 2 giờ khuya", "easy"),
        ("Gửi email xác nhận", "hạn dự kiến 9 giờ", "easy"),
        ("Gửi email xác nhận", "deadline dự kiến 10h", "easy"),
        ("Gửi email xác nhận", "hạn ước tính 9 giờ rưỡi", "easy"),
        ("Gửi email xác nhận", "trước dự kiến 9 giờ", "easy"),
        ("Gửi email xác nhận", "mốc 9h30p", "easy"),
        ("Gửi email xác nhận", "mốc dự kiến 9h30p", "easy"),
        ("Gửi email xác nhận", "mốc dự kiến 9 giờ rưỡi", "easy"),
        ("Gửi email xác nhận", "mốc dự kiến 9 giờ 30 phút", "easy"),
        ("Gửi email xác nhận", "hạn chậm nhất dự kiến 9h30p", "easy"),
        ("Gửi email xác nhận", "dự kiến 9 giờ", "easy"),
        ("Gửi email xác nhận", "ước tính 10 giờ", "easy"),
        ("Gửi email xác nhận", "cần 9 giờ", "easy"),
        ("Gửi email xác nhận", "9h30p có mặt", "easy"),
        ("Gửi email xác nhận", "Rảnh 2 tiếng gọi điện", "easy"),
        ("Gửi email xác nhận", "Trước 9 giờ hơn 20 phút", "easy"),
        ("Điền form khảo sát", "Điền xong trước 9 giờ kém 20 phút", "easy"),
        ("Viết báo cáo tiến độ tuần", "Nộp trước 9 giờ kém 20 phút", "medium"),
        # Valid durations (including 1.5h / trong khoảng 2h / 1h45p / mất 3 giờ 30 phút họp với nhóm)
        ("Gửi email tổng hợp", "Mất trong 2 giờ để thu thập dữ liệu rồi gửi", "medium"),
        ("Gửi email tổng hợp", "mất 3 giờ 30 phút họp với nhóm", "hard"),
        ("Gửi email tổng hợp", "tốn 2 giờ gửi báo cáo", "medium"),
        ("Gửi email tổng hợp", "dành 2 giờ 30 phút nộp bài", "medium"),
        ("Gửi email tổng hợp", "kéo dài 3 giờ họp tổng kết", "hard"),
        ("Gửi email tổng hợp", "tổng cộng 6 giờ hoàn thiện bài", "hard"),
        ("Gửi email tổng hợp", "khoảng 1h45p họp với nhóm", "medium"),
        ("Gửi email tổng hợp", "Cần 2 tiếng gọi điện tư vấn", "medium"),
        ("Gửi email tổng hợp", "Làm trong 1h45p", "medium"),
        ("Gửi email tổng hợp", "Cần 2 giờ rưỡi để soạn", "medium"),
        ("Gửi email tổng hợp", "Bước 1 - 1h30p chuẩn bị dữ liệu", "medium"),
        ("Gửi email tổng hợp", "Tổng hợp - 1h30p chỉnh sửa chi tiết", "medium"),
        ("Gửi email tổng hợp", "Tiếng Anh - 1.5h rà soát lại", "medium"),
        ("Gửi email tổng hợp", "Lập trình - 1h30p hoàn thiện script", "medium"),
        ("Gửi email tổng hợp", "Sửa bug - 1h30p kiểm tra lại", "medium"),
        ("Gửi email tổng hợp", "Hạn 15/12, làm 1h30p", "medium"),
        ("Gửi email tổng hợp", "Rảnh tối nay, làm trong 2 tiếng", "medium"),
        ("Gửi email tổng hợp", "Làm trong 2h đến tối", "medium"),
        ("Gửi email rà soát", "Dự kiến trong khoảng 1.5h rà soát lại dữ liệu", "medium"),
        ("Cập nhật slide trình bày", "Khoảng 1.5h chỉnh sửa slide", "medium"),
        ("Cập nhật CV ứng tuyển", "Khoảng 1h45p chỉnh sửa chi tiết", "medium"),
        ("Viết báo cáo nhanh", "Kéo dài trong 3 giờ 30 phút liên tục", "hard"),
        ("Cập nhật CV ứng tuyển", "Dành 2 tiếng rưỡi chỉnh sửa kỹ", "medium"),
    ],
)
def test_issue35_clock_deadlines_never_trigger_hard_inflation(
    title: str, scope: str, expected_tier: str
) -> None:
    profile = classify_task_complexity(task_title=title, scope=scope, total_project_days=7)
    assert profile.tier == expected_tier


def test_wave2_uf1_and_draft_sanitization_duration_guards() -> None:
    from app.services.ai.sanitization import (
        _extract_explicit_duration_minutes as ai_extract_duration,
    )
    from app.services.draft.sanitization import (
        _extract_explicit_duration_minutes as draft_extract_duration,
    )

    for clock_or_non_dur in (
        "Nộp trước 9 giờ kém 20 phút",
        "Hẹn lúc 9 giờ hơn 20 phút",
        "Luyện đọc 3 tiếng Anh mỗi ngày",
        "Nghe 2.5 tiếng Nhật cơ bản",
    ):
        assert ai_extract_duration(clock_or_non_dur) is None
        assert draft_extract_duration(clock_or_non_dur) is None

    assert ai_extract_duration("Dành 2 tiếng rưỡi chỉnh sửa") == 150
    assert draft_extract_duration("Dành 2 tiếng rưỡi chỉnh sửa") == 150
    assert ai_extract_duration("Trong 2 giờ 30 phút làm bài") == 150
    assert draft_extract_duration("Trong 2 giờ 30 phút làm bài") == 150
    assert ai_extract_duration("Trong vòng 2 giờ:00") is None
    assert draft_extract_duration("Trong vòng 2 giờ:00") is None

    from app.utils.vietnamese_itn import normalize_vietnamese_transcript

    for valid_tieng in (
        "Rảnh 2 tiếng gọi điện",
        "Rảnh hai tiếng gọi điện",
        "Rảnh 2 tiếng nói chuyện",
        "Rảnh 2 tiếng hát karaoke",
    ):
        assert ai_extract_duration(valid_tieng) == 120
        assert draft_extract_duration(valid_tieng) == 120
        assert "120 phút" in normalize_vietnamese_transcript(valid_tieng).lower()

    assert "tiếng anh" in normalize_vietnamese_transcript("Luyện đọc 3 tiếng Anh").lower()
    assert "tiếng động" in normalize_vietnamese_transcript("Nghe 2 tiếng động lớn").lower()


@pytest.mark.asyncio
async def test_issue35_preserves_middle_step_when_calibrating_via_api(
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

    async def fake_execute(**kwargs: Any):
        _ = kwargs
        payload = LLMStrictTaskDecompositionPayload(
            task_title="Gửi email kèm PDF đã ký",
            requires_clarification=False,
            steps=[
                LLMStrictStepPromptItem(
                    order_index=1,
                    title="Soạn nội dung email",
                    expected_output="Bản nháp nội dung email rõ ràng",
                    estimated_minutes=15,
                    micro_task_prompt="Mở Gmail và tạo thư nháp mới",
                    cognitive_load="light",
                ),
                LLMStrictStepPromptItem(
                    order_index=2,
                    title="Đính kèm PDF đã ký",
                    expected_output="File PDF đã ký được đính kèm đúng vào thư",
                    estimated_minutes=20,
                    micro_task_prompt="Chọn tệp PDF đã ký từ thư mục Tài liệu",
                    cognitive_load="medium",
                ),
                LLMStrictStepPromptItem(
                    order_index=3,
                    title="Kiểm tra người nhận và bấm gửi",
                    expected_output="Email kèm tệp đã được gửi đi thành công",
                    estimated_minutes=15,
                    micro_task_prompt="Rà lại địa chỉ email người nhận",
                    cognitive_load="light",
                ),
            ],
            reasoning="Chia 3 bước tuần tự.",
        )
        return payload, "tier_1_gemini"

    monkeypatch.setattr(ai_service, "_execute_hedged_structured", fake_execute)
    app.dependency_overrides[get_db] = override_db

    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            start_day = datetime.now(UTC).replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=2)
            deadline_day = start_day + timedelta(days=5)
            r_d = await client.post(
                "/api/v1/drafts",
                headers={"Idempotency-Key": "i35-mid-draft"},
                json={
                    "client_draft_id": "i35-mid-c1",
                    "input_source": "text",
                    "summary": {
                        "title": "Gửi email kèm PDF đã ký",
                        "description": "Soạn email, đính kèm PDF đã ký rồi gửi",
                        "scope": "Soạn email, đính kèm PDF đã ký rồi gửi trước 17h",
                        "goal": "Hoàn tất gửi bộ hồ sơ ký số đúng hạn",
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
                    },
                },
            )
            assert r_d.status_code == 201, r_d.text
            draft_id = r_d.json()["data"]["draft_id"]
            rev = r_d.json()["data"]["summary_revision"]
            r_cf = await client.post(
                f"/api/v1/drafts/{draft_id}/confirm-summary",
                headers={"Idempotency-Key": "i35-mid-cf"},
                json={"expected_summary_revision": rev},
            )
            assert r_cf.status_code == 200, r_cf.text
            loaded = (await client.get(f"/api/v1/drafts/{draft_id}")).json()["data"]
            r_cand = await client.post(
                f"/api/v1/drafts/{draft_id}/candidates",
                headers={"Idempotency-Key": "i35-mid-cand"},
                json={
                    "source_summary_revision": loaded["summary_revision"],
                    "source_planning_input_revision": loaded["planning_input_revision"],
                },
            )
            assert r_cand.status_code == 201, r_cand.text
            cand = r_cand.json()["data"]
            assert len(cand["steps"]) == 2
            combined_text = " ".join(
                f"{s['title']} {s['expected_output']}" for s in cand["steps"]
            ).lower()
            assert "đính kèm pdf đã ký" in combined_text
            assert "đã được gửi đi" in combined_text
            assert "hoàn tất gửi bộ hồ sơ ký số đúng hạn" in cand["steps"][-1]["expected_output"].lower()
            assert cand["unexpanded_scope"] is None
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


def test_issue35_calibration_spills_overflow_middle_deliverables_to_unexpanded_scope() -> None:
    profile = classify_task_complexity(task_title="Gửi email xác nhận kèm phụ lục")
    assert profile.tier == "easy"
    steps = [
        LLMStrictStepPromptItem(
            order_index=1,
            title="Soạn thư nháp",
            expected_output="Thư nháp hoàn chỉnh",
            estimated_minutes=15,
            micro_task_prompt="Mở Gmail",
            cognitive_load="light",
        ),
        LLMStrictStepPromptItem(
            order_index=2,
            title="Kiểm tra chữ ký số A",
            expected_output=("Xác minh đầy đủ chứng thư số " + ("chi tiết A " * 40))[:470],
            estimated_minutes=15,
            micro_task_prompt="Mở PDF A",
            cognitive_load="medium",
        ),
        LLMStrictStepPromptItem(
            order_index=3,
            title="Đối chiếu phụ lục B bắt buộc",
            expected_output="Bản đối chiếu phụ lục B không sai số",
            estimated_minutes=15,
            micro_task_prompt="Mở phụ lục B",
            cognitive_load="medium",
        ),
        LLMStrictStepPromptItem(
            order_index=4,
            title="Gửi email chính thức",
            expected_output="Email cuối cùng đã gửi",
            estimated_minutes=15,
            micro_task_prompt="Bấm Send",
            cognitive_load="light",
        ),
    ]
    payload = LLMStrictTaskDecompositionPayload(
        task_title="Gửi email xác nhận kèm phụ lục",
        requires_clarification=False,
        steps=steps,
        reasoning="4 bước chi tiết.",
    )
    from app.schemas.task import TaskDecompositionResult

    res = calibrate_decomposition_for_complexity(
        TaskDecompositionResult(**payload.model_dump(), generation_tier="tier_1_gemini"),
        profile=profile,
        goal="Đảm bảo bộ hồ sơ hợp lệ",
    )
    assert len(res.steps) == 2
    assert "Email cuối cùng đã gửi" in (res.steps[-1].expected_output or "")
    assert "Đảm bảo bộ hồ sơ hợp lệ" in (res.steps[-1].expected_output or "")
    assert res.unexpanded_scope is not None
    assert "Đối chiếu phụ lục B bắt buộc" in res.unexpanded_scope


@pytest.mark.asyncio
async def test_issue35_overflow_unexpanded_scope_persists_via_candidates_api(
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

    async def fake_execute(**kwargs: Any):
        _ = kwargs
        payload = LLMStrictTaskDecompositionPayload(
            task_title="Gửi email xác nhận hồ sơ dài",
            requires_clarification=False,
            steps=[
                LLMStrictStepPromptItem(
                    order_index=1,
                    title="Soạn thư nháp",
                    expected_output="Thư nháp hoàn chỉnh",
                    estimated_minutes=15,
                    micro_task_prompt="Mở Gmail",
                    cognitive_load="light",
                ),
                LLMStrictStepPromptItem(
                    order_index=2,
                    title="Kiểm tra chứng thư A",
                    expected_output=("Xác minh chứng thư A " + ("đạt chuẩn " * 40))[:470],
                    estimated_minutes=15,
                    micro_task_prompt="Mở PDF A",
                    cognitive_load="medium",
                ),
                LLMStrictStepPromptItem(
                    order_index=3,
                    title="Đính kèm bảng kê C bắt buộc",
                    expected_output="Bảng kê C đã đính kèm đủ",
                    estimated_minutes=15,
                    micro_task_prompt="Mở bảng kê C",
                    cognitive_load="medium",
                ),
                LLMStrictStepPromptItem(
                    order_index=4,
                    title="Bấm gửi email",
                    expected_output="Email cuối cùng đã gửi xong",
                    estimated_minutes=15,
                    micro_task_prompt="Bấm Send",
                    cognitive_load="light",
                ),
            ],
            reasoning="4 bước chi tiết.",
        )
        return payload, "tier_1_gemini"

    monkeypatch.setattr(ai_service, "_execute_hedged_structured", fake_execute)
    app.dependency_overrides[get_db] = override_db

    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            start_day = datetime.now(UTC).replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=2)
            deadline_day = start_day + timedelta(days=5)
            r_d = await client.post(
                "/api/v1/drafts",
                headers={"Idempotency-Key": "i35-ovf-d"},
                json={
                    "client_draft_id": "i35-ovf-c",
                    "input_source": "text",
                    "summary": {
                        "title": "Gửi email xác nhận hồ sơ dài",
                        "description": "Gửi email kèm chứng thư và bảng kê trước 17h",
                        "scope": "1 email trước 17h",
                        "goal": "Nộp đủ chứng thư hợp lệ",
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
                    },
                },
            )
            assert r_d.status_code == 201, r_d.text
            draft_id = r_d.json()["data"]["draft_id"]
            rev = r_d.json()["data"]["summary_revision"]
            await client.post(
                f"/api/v1/drafts/{draft_id}/confirm-summary",
                headers={"Idempotency-Key": "i35-ovf-cf"},
                json={"expected_summary_revision": rev},
            )
            loaded = (await client.get(f"/api/v1/drafts/{draft_id}")).json()["data"]
            r_cand = await client.post(
                f"/api/v1/drafts/{draft_id}/candidates",
                headers={"Idempotency-Key": "i35-ovf-cand"},
                json={
                    "source_summary_revision": loaded["summary_revision"],
                    "source_planning_input_revision": loaded["planning_input_revision"],
                },
            )
            assert r_cand.status_code == 201, r_cand.text
            cand = r_cand.json()["data"]
            assert len(cand["steps"]) == 2
            assert cand["unexpanded_scope"] is not None
            assert "Đính kèm bảng kê C bắt buộc" in cand["unexpanded_scope"]
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()


@pytest.mark.asyncio
async def test_issue35_lossless_calibration_keeps_original_steps_when_unexpanded_would_truncate(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """PR #41 follow-up P2: 4 đầu ra dài > 1000 ký tự vượt unexpanded_scope -> giữ nguyên kế hoạch gốc, không cắt mất."""
    from app.main import app
    from app.schemas.task import StepPromptItem, TaskDecompositionResult
    from app.services.planning.complexity import calibrate_decomposition_for_complexity

    long_middle_steps = [
        LLMStrictStepPromptItem(
            order_index=1,
            title="Mở hồ sơ gốc",
            expected_output="Xác nhận thông tin mở đầu",
            estimated_minutes=10,
            micro_task_prompt="Mở thư mục hồ sơ.",
            cognitive_load="light",
        ),
        LLMStrictStepPromptItem(
            order_index=2,
            title="Hạng mục A",
            expected_output=("a" * 440) + " REQ_OUT_A",
            estimated_minutes=10,
            micro_task_prompt="Xử lý mục A.",
            cognitive_load="medium",
        ),
        LLMStrictStepPromptItem(
            order_index=3,
            title="Hạng mục B",
            expected_output=("b" * 440) + " REQ_OUT_B",
            estimated_minutes=10,
            micro_task_prompt="Xử lý mục B.",
            cognitive_load="medium",
        ),
        LLMStrictStepPromptItem(
            order_index=4,
            title="Hạng mục C",
            expected_output=("c" * 440) + " REQ_OUT_C",
            estimated_minutes=10,
            micro_task_prompt="Xử lý mục C.",
            cognitive_load="medium",
        ),
        LLMStrictStepPromptItem(
            order_index=5,
            title="Hạng mục D",
            expected_output=("d" * 440) + " REQ_OUT_D",
            estimated_minutes=10,
            micro_task_prompt="Xử lý mục D.",
            cognitive_load="medium",
        ),
        LLMStrictStepPromptItem(
            order_index=6,
            title="Gửi email hoàn tất",
            expected_output="Email xác nhận đã gửi đúng người nhận",
            estimated_minutes=10,
            micro_task_prompt="Bấm gửi email.",
            cognitive_load="light",
        ),
    ]

    direct_input = TaskDecompositionResult(
        task_title="Gửi email xác nhận 4 phụ lục",
        unexpanded_scope="Phần lưu trữ biên nhận sau khi nộp",
        requires_clarification=False,
        clarification_question=None,
        steps=[StepPromptItem.model_validate(s.model_dump()) for s in long_middle_steps],
        reasoning="Kế hoạch đủ 6 bước chi tiết.",
    )
    direct_out = calibrate_decomposition_for_complexity(
        direct_input,
        profile=classify_task_complexity(
            task_title="Gửi email xác nhận 4 phụ lục",
            scope="Gửi email",
            total_project_days=7,
        ),
        goal="Nộp đủ 4 phụ lục hợp lệ",
    )
    assert len(direct_out.steps) == 6
    joined_direct = " ".join((s.expected_output or "") for s in direct_out.steps)
    for tok in ("REQ_OUT_A", "REQ_OUT_B", "REQ_OUT_C", "REQ_OUT_D"):
        assert tok in joined_direct

    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    sf = session_factory(engine)

    async def override_db():
        async with sf() as session:
            yield session

    llm_payload = LLMStrictTaskDecompositionPayload(
        task_title="Gửi email xác nhận 4 phụ lục",
        unexpanded_scope=None,
        requires_clarification=False,
        clarification_question=None,
        steps=long_middle_steps,
        reasoning="Kế hoạch gốc bảo toàn đủ 4 phụ lục dài.",
    )

    async def fake_execute(**kwargs: Any):
        _ = kwargs
        return llm_payload, "tier_1_gemini"

    monkeypatch.setattr(ai_service, "_execute_hedged_structured", fake_execute)
    app.dependency_overrides[get_db] = override_db

    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            start_day = datetime.now(UTC).replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=2)
            deadline_day = start_day + timedelta(days=5)
            r_d = await client.post(
                "/api/v1/drafts",
                headers={"Idempotency-Key": "i35-loss-d"},
                json={
                    "client_draft_id": "i35-loss-c",
                    "input_source": "text",
                    "summary": {
                        "title": "Gửi email xác nhận 4 phụ lục",
                        "description": "Gửi email kèm 4 phụ lục trước 17h",
                        "scope": "1 email trước 17h",
                        "goal": "Nộp đủ 4 phụ lục hợp lệ",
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
                    },
                },
            )
            assert r_d.status_code == 201, r_d.text
            draft_id = r_d.json()["data"]["draft_id"]
            rev = r_d.json()["data"]["summary_revision"]
            await client.post(
                f"/api/v1/drafts/{draft_id}/confirm-summary",
                headers={"Idempotency-Key": "i35-loss-cf"},
                json={"expected_summary_revision": rev},
            )
            loaded = (await client.get(f"/api/v1/drafts/{draft_id}")).json()["data"]
            r_cand = await client.post(
                f"/api/v1/drafts/{draft_id}/candidates",
                headers={"Idempotency-Key": "i35-loss-cand"},
                json={
                    "source_summary_revision": loaded["summary_revision"],
                    "source_planning_input_revision": loaded["planning_input_revision"],
                },
            )
            assert r_cand.status_code == 201, r_cand.text
            cand = r_cand.json()["data"]
            assert len(cand["steps"]) == 6
            joined_api = " ".join((s.get("expected_output") or "") for s in cand["steps"])
            for tok in ("REQ_OUT_A", "REQ_OUT_B", "REQ_OUT_C", "REQ_OUT_D"):
                assert tok in joined_api
    finally:
        app.dependency_overrides.clear()
        await engine.dispose()

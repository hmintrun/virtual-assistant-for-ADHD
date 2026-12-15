"""Issue #90: giải thích ước lượng gốc và bảo toàn lý do khi review Candidate UF2."""

from datetime import datetime, timedelta
from unittest.mock import AsyncMock
from uuid import UUID

import pytest
from sqlalchemy import select

from app.models.planning import PlanCandidate as CandidateRow
from app.models.settings import Availability
from app.services import plan_service
from app.services.ai.sanitization import sanitize_uf2_estimation_rationale
from app.services.ai_service import AIService
from app.services.planning.durations import calculate_buffered_work
from tests.test_local_planning_regressions import (
    env as env,
)
from tests.test_local_planning_regressions import (
    generate,
    headers,
    ready,
)
from tests.test_local_planning_regressions import (
    payload as payload,
)

REPORT_RATIONALE = (
    "Cần đối chiếu kết quả với bảng số liệu trước khi diễn giải vào báo cáo 10 trang."
)
SLIDE_RATIONALE = "Cần rút ý chính và cân đối biểu đồ để bộ 15 slide dễ theo dõi."
REHEARSAL_RATIONALE = "Cần tập thử các chỗ chuyển ý để lời trình bày liền mạch."
REPORT_STEPS = (
    ("Viết báo cáo", "Bản nháp báo cáo 10 trang", 90, REPORT_RATIONALE),
    ("Làm slide", "Bộ 15 slide có biểu đồ tóm tắt", 60, SLIDE_RATIONALE),
    ("Luyện thuyết trình", "Lời trình bày liền mạch khi chuyển ý", 45, REHEARSAL_RATIONALE),
)


def mock_decomposition(monkeypatch, service, steps):
    async def provider(**kwargs):
        if kwargs["flow_name"] != "UF2":
            raise ConnectionError("Chỉ kiểm tra kết quả phân rã UF2.")
        data = dict(
            task_title="Đồ án",
            reasoning="Các bước theo đầu ra công việc.",
            steps=[
                dict(
                    order_index=index,
                    title=title,
                    expected_output=output,
                    estimated_minutes=minutes,
                    micro_task_prompt="Mở tài liệu đầu vào.",
                    estimation_rationale=rationale,
                )
                for index, (title, output, minutes, rationale) in enumerate(steps, start=1)
            ],
        )
        return kwargs["schema_cls"].model_validate(data), "tier_1_gemini"

    monkeypatch.setattr(service, "_execute_hedged_structured", provider)


@pytest.mark.asyncio
async def test_mixed_explicit_units_preserve_specific_grounded_rationales(monkeypatch):
    service = AIService()
    mock_decomposition(monkeypatch, service, REPORT_STEPS)
    output = await service.decompose_task(
        task_title="Báo cáo đồ án, slide và luyện thuyết trình",
        scope="Viết báo cáo 10 trang, làm mười lăm slide và luyện thuyết trình",
    )
    assert [(step.estimated_minutes, step.estimation_rationale) for step in output.steps] == [
        (90, REPORT_RATIONALE),
        (60, SLIDE_RATIONALE),
        (45, REHEARSAL_RATIONALE),
    ]
    assert all(step.complexity_tier == "hard" for step in output.steps)


@pytest.mark.asyncio
async def test_implicit_scope_cannot_inherit_counts_from_ai_step_output(monkeypatch):
    service = AIService()
    mock_decomposition(
        monkeypatch,
        service,
        (
            (
                "Thiết kế kiến trúc",
                "Tài liệu ranh giới 4 module backend",
                60,
                "Cần so sánh 4 module và ghi lại ranh giới trong tài liệu.",
            ),
            (
                "Triển khai xác thực",
                "Luồng đăng nhập kiểm tra được bằng 12 ca thử",
                45,
                "Cần chạy mười hai ca thử để xác định luồng đăng nhập ổn định.",
            ),
        ),
    )
    result = await service.decompose_task(
        task_title="Thiết kế kiến trúc backend và triển khai API xác thực cho đồ án tốt nghiệp",
    )
    reasons = [step.estimation_rationale for step in result.steps]
    assert all(reason and 0 < len(reason) <= 160 for reason in reasons)
    architecture, auth = reasons
    assert architecture and "ranh giới" in architecture and "4" not in architecture
    assert (
        auth and "luồng đăng nhập" in auth.lower() and "12" not in auth and "mười hai" not in auth
    )


@pytest.mark.parametrize(
    "invalid",
    [
        None,
        "Dành 60 phút để viết phần mở đầu.",
        "Cần nhiều thời gian vì bước này khó.",
        "Cần làm kỹ và tập trung để viết phần mở đầu.",
        "Review the research and check the background sources for the opening draft.",
        "Cần đối chiếu nguồn tài liệu và chốt bối cảnh nghiên cứu trong 45 phút.",
        "Dùng 90p để đối chiếu nguồn và bổ sung bối cảnh nghiên cứu.",
        "Cần đối chiếu nguồn và làm rõ bối cảnh nghiên cứu trong một tiếng rưỡi.",
        "Cần đối chiếu nguồn và làm rõ bối cảnh nghiên cứu trong 45–60 phút.",
        "Bản mở đầu cần 60 phút gồm 20% thời gian đệm để rà nguồn tài liệu.",
        "Cần đối chiếu 15 trang tài liệu trước khi chốt bối cảnh nghiên cứu.",
        "Cần kiểm tra 300 mẫu trước khi chốt bối cảnh nghiên cứu.",
        "Cần đọc hai trăm bài báo trước khi chốt bối cảnh nghiên cứu.",
        "Cần đối chiếu nguồn để làm rõ bối cảnh nghiên cứu. Sau đó bổ sung trích dẫn.",
        "Cần đối chiếu nguồn để làm rõ bối cảnh nghiên cứu " + "và ghi nguồn " * 16,
    ],
)
def test_invalid_model_rationale_is_replaced_without_mid_word_truncation(invalid):
    rationale = sanitize_uf2_estimation_rationale(
        invalid,
        title="Viết phần mở đầu",
        expected_output="Bản thảo mở đầu có bối cảnh nghiên cứu và trích dẫn nguồn",
        estimated_base_seconds=3600,
        grounding=("Báo cáo 10 trang và 15 slide",),
    )
    assert rationale == (
        "Ước lượng theo công chọn ý, viết và đọc lại nội dung cho đầu ra "
        "“Bản thảo mở đầu có bối cảnh nghiên cứu và trích dẫn nguồn”."
    )
    assert len(rationale) <= 160


def test_exact_total_and_scope_amount_can_coexist_in_rationale():
    reason = "Cần 1h15 để đối chiếu số liệu và diễn giải kết quả vào báo cáo 10 trang."
    assert (
        sanitize_uf2_estimation_rationale(
            reason,
            title="Viết báo cáo",
            expected_output="Bản báo cáo 10 trang có bảng kết quả",
            estimated_base_seconds=4500,
            grounding=("Viết báo cáo mười trang",),
        )
        == reason
    )


def test_repair_does_not_copy_deliverable_duration_as_work_estimate():
    reason = sanitize_uf2_estimation_rationale(
        "Cần dựng video 10 phút và rà phụ đề trước khi xuất bản.",
        title="Dựng video",
        expected_output="Video hướng dẫn 10 phút có phụ đề",
        estimated_base_seconds=3600,
        grounding=("Dựng video hướng dẫn 10 phút",),
    )
    assert "video hướng dẫn có phụ đề" in reason.lower()
    assert "10 phút" not in reason


def test_vietnamese_non_numeric_words_do_not_trigger_quantity_repair():
    rationale = "Cần rà báo giá vật tư và đối chiếu dự toán với hạn mức năm tài chính."
    assert (
        sanitize_uf2_estimation_rationale(
            rationale,
            title="Lập bảng dự toán",
            expected_output="Bảng dự toán vật tư theo hạn mức",
            estimated_base_seconds=3600,
        )
        == rationale
    )


def test_rationale_cannot_add_unrequested_promotions():
    reason = sanitize_uf2_estimation_rationale(
        "Cần diễn đạt lời kêu gọi hành động và thông tin ưu đãi trong email.",
        title="Soạn thư quảng bá",
        expected_output="Bản thảo email giới thiệu sản phẩm và ưu đãi",
        estimated_base_seconds=2700,
        grounding=("Viết thư giới thiệu sản phẩm cà phê rang",),
    )
    assert "thư quảng bá" in reason
    assert "ưu đãi" not in reason


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("title", "tier", "minutes"),
    [
        ("Gửi email xác nhận", "easy", [12, 25]),
        ("Chuẩn bị triển lãm ảnh", "medium", [25, 25, 25]),
        ("Thiết kế kiến trúc cho đồ án tốt nghiệp", "hard", [25, 25, 25]),
    ],
)
async def test_python_fallback_explains_actual_estimate_basis(monkeypatch, title, tier, minutes):
    service = AIService()

    async def unavailable(**kwargs):
        raise ConnectionError("Không gọi provider trong kiểm thử fallback.")

    monkeypatch.setattr(service, "_execute_hedged_structured", unavailable)
    result = await service.decompose_task(task_title=title)
    assert result.generation_tier == "tier_3_rule_based"
    assert [step.estimated_minutes for step in result.steps] == minutes
    assert {step.complexity_tier for step in result.steps} == {tier}
    reasons = [step.estimation_rationale for step in result.steps]
    assert len(set(reasons)) == len(minutes)
    assert all(reason and len(reason) <= 160 and "đệm" not in reason for reason in reasons)


@pytest.mark.asyncio
async def test_easy_calibration_rebuilds_rationale_after_estimate_changes(monkeypatch):
    service = AIService()
    mock_decomposition(
        monkeypatch,
        service,
        (
            (
                "Gửi email xác nhận",
                "Email đã gửi và có thông tin xác nhận",
                90,
                "Cần 90 phút để đối chiếu thông tin và soạn email xác nhận.",
            ),
        ),
    )
    result = await service.decompose_task(task_title="Gửi email xác nhận")
    step = result.steps[0]
    assert step.complexity_tier == "easy"
    assert step.estimated_minutes == 45
    assert step.estimation_rationale and "90" not in step.estimation_rationale
    assert "thông tin xác nhận" in step.estimation_rationale


def assert_buffer_fields(candidate):
    for step in candidate["steps"]:
        base = step["estimated_base_seconds"]
        assert step["buffer_multiplier"] == 1.2
        assert step["buffered_work_seconds"] == calculate_buffered_work(base, 1.2)
        assert step["buffer_extra_seconds"] == calculate_buffered_work(base, 1.2) - calculate_buffered_work(base, 1.0)
        assert step["estimation_rationale"]


async def draft_with_report(env, payload, monkeypatch, *, deadline_hours):
    summary = payload["summary"]
    summary.update(
        title="Viết báo cáo đồ án và chuẩn bị thuyết trình",
        description="Tổng hợp kết quả dự án",
        scope="Báo cáo 10 trang, 15 slide và luyện thuyết trình",
    )
    start = datetime.fromisoformat(summary["time_constraint"]["start_at"])
    summary["time_constraint"]["deadline_at"] = (
        start + timedelta(hours=deadline_hours)
    ).isoformat()
    async with env["db"].begin() as db:
        availability = Availability(
            user_id=env["owner"],
            source="user_confirmed",
            confirmed_at=start,
            **summary.pop("availability"),
        )
        db.add(availability)
        await db.flush()
        summary["availability_ref"] = {
            "availability_id": str(availability.id),
            "revision": availability.revision,
        }
    mock_decomposition(monkeypatch, plan_service.ai_service, REPORT_STEPS)
    return await ready(env, payload), start


@pytest.mark.asyncio
@pytest.mark.parametrize("deadline_hours", [9, 1])
async def test_manual_patch_and_reschedule_preserve_other_reasons(
    env, payload, monkeypatch, deadline_hours
):
    draft, start = await draft_with_report(env, payload, monkeypatch, deadline_hours=deadline_hours)
    original = await generate(env, draft)
    assert_buffer_fields(original)
    assert original["feasibility"]["fully_scheduled"] is (deadline_hours == 9)
    if deadline_hours == 1:
        assert original["feasibility"]["unscheduled_step_keys"]

    client = env["client"]
    url = f"/api/v1/candidates/{original['candidate_id']}"
    patch_body = {
        "expected_review_revision": original["review_revision"],
        "edits": {
            "steps": [
                {
                    "client_step_key": original["steps"][0]["client_step_key"],
                    "estimated_base_seconds": 4200,
                }
            ]
        },
    }
    response = await client.patch(url, headers=headers(), json=patch_body)
    assert response.status_code == 200, response.text
    edited = response.json()["data"]
    expected_reasons = ["Thời lượng do bạn chỉnh sửa.", SLIDE_RATIONALE, REHEARSAL_RATIONALE]
    assert [step["estimation_rationale"] for step in edited["steps"]] == expected_reasons
    assert edited["steps"][0]["estimated_base_seconds"] == 4200
    assert edited["steps"][0]["buffer_extra_seconds"] == 840
    assert_buffer_fields(edited)

    if deadline_hours == 9:
        response = await client.post(
            f"/api/v1/drafts/{draft['draft_id']}/candidates",
            headers=headers(),
            json={
                "source_summary_revision": draft["summary_revision"],
                "source_planning_input_revision": draft["planning_input_revision"],
                "reuse_candidate_id": edited["candidate_id"],
            },
        )
        assert response.status_code == 201, response.text
    else:
        response = await client.post(
            f"{url}/apply-deadline",
            headers=headers(),
            json={
                "expected_review_revision": edited["review_revision"],
                "deadline_at": (start + timedelta(hours=7)).isoformat(),
            },
        )
        assert response.status_code == 200, response.text

    rescheduled = response.json()["data"]
    assert rescheduled["feasibility"]["fully_scheduled"]
    assert [step["estimation_rationale"] for step in rescheduled["steps"]] == expected_reasons
    assert_buffer_fields(rescheduled)


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "extra_changes",
    [{}, {"title": "Chuẩn bị nghiệm thu", "estimated_base_seconds": 5400}],
    ids=["output-only", "title-and-output-with-unchanged-estimate"],
)
async def test_patch_output_refreshes_rationale_without_rescheduling(
    env, payload, monkeypatch, extra_changes
):
    draft, _ = await draft_with_report(env, payload, monkeypatch, deadline_hours=9)
    original = await generate(env, draft)
    original_step = original["steps"][0]
    assert original_step["expected_output"] == "Bản nháp báo cáo 10 trang"
    assert original_step["estimation_rationale"] == REPORT_RATIONALE
    assert original_step["estimated_base_seconds"] == 5400
    assert original_step["buffered_work_seconds"] == 6480
    assert original_step["buffer_extra_seconds"] == 1080
    assert original["sessions"]

    client = env["client"]
    url = f"/api/v1/candidates/{original['candidate_id']}"
    provider = AsyncMock(side_effect=AssertionError("PATCH nội dung không được gọi LLM"))
    with monkeypatch.context() as patch:
        patch.setattr(plan_service.ai_service, "_execute_hedged_structured", provider)
        response = await client.patch(
            url,
            headers=headers(),
            json={
                "expected_review_revision": original["review_revision"],
                "edits": {
                    "steps": [
                        {
                            "client_step_key": original_step["client_step_key"],
                            "expected_output": "Bảng kiểm nghiệm thu",
                            **extra_changes,
                        }
                    ]
                },
            },
        )
    assert response.status_code == 200, response.text
    assert provider.call_count == 0
    updated = response.json()["data"]
    updated_step = updated["steps"][0]
    rationale = updated_step["estimation_rationale"]
    assert "Bảng kiểm nghiệm thu" in rationale
    assert "10 trang" not in rationale
    assert updated_step == {
        **original_step,
        **extra_changes,
        "expected_output": "Bảng kiểm nghiệm thu",
        "estimation_rationale": rationale,
    }
    assert updated["steps"][1:] == original["steps"][1:]
    assert updated["sessions"] == original["sessions"]

    reused = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates",
        headers=headers(),
        json={
            "source_summary_revision": draft["summary_revision"],
            "source_planning_input_revision": draft["planning_input_revision"],
            "reuse_candidate_id": updated["candidate_id"],
        },
    )
    assert reused.status_code == 201, reused.text
    assert reused.json()["data"]["steps"] == updated["steps"]

    undone = await client.post(
        f"{url}/undo",
        headers=headers(),
        json={"expected_review_revision": updated["review_revision"]},
    )
    assert undone.status_code == 200, undone.text
    assert undone.json()["data"]["steps"] == original["steps"]
    assert undone.json()["data"]["sessions"] == original["sessions"]


@pytest.mark.asyncio
async def test_patch_output_keeps_user_estimate_reason(env, payload):
    draft = await ready(env, payload)
    client = env["client"]
    created = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/candidates",
        headers=headers(),
        json={
            "source_summary_revision": draft["summary_revision"],
            "source_planning_input_revision": draft["planning_input_revision"],
            "manual_steps": [
                {
                    "order_index": 0,
                    "title": "Viết báo cáo",
                    "expected_output": "Bản nháp báo cáo 10 trang",
                    "estimated_base_seconds": 5400,
                }
            ],
        },
    )
    assert created.status_code == 201, created.text
    original = created.json()["data"]
    step = original["steps"][0]
    assert step["estimate_source"] == "user_confirmed"
    assert step["estimation_rationale"] == "Thời lượng do bạn tự ước lượng."
    assert original["sessions"]

    new_output = "Bảng kiểm nghiệm thu"
    response = await client.patch(
        f"/api/v1/candidates/{original['candidate_id']}",
        headers=headers(),
        json={
            "expected_review_revision": original["review_revision"],
            "edits": {
                "steps": [
                    {"client_step_key": step["client_step_key"], "expected_output": new_output}
                ],
            },
        },
    )
    assert response.status_code == 200, response.text
    updated = response.json()["data"]
    assert updated["steps"] == [{**step, "expected_output": new_output}]
    assert updated["sessions"] == original["sessions"]


@pytest.mark.asyncio
async def test_patch_output_and_duration_keeps_manual_estimate_reason(env, payload, monkeypatch):
    draft, _ = await draft_with_report(env, payload, monkeypatch, deadline_hours=9)
    original = await generate(env, draft)
    client = env["client"]
    url = f"/api/v1/candidates/{original['candidate_id']}"
    key = original["steps"][0]["client_step_key"]
    response = await client.patch(
        url,
        headers=headers(),
        json={
            "expected_review_revision": original["review_revision"],
            "edits": {
                "steps": [
                    {
                        "client_step_key": key,
                        "expected_output": "Bảng kiểm nghiệm thu",
                        "estimated_base_seconds": 4200,
                    }
                ]
            },
        },
    )
    assert response.status_code == 200, response.text
    updated = response.json()["data"]
    step = updated["steps"][0]
    assert step["expected_output"] == "Bảng kiểm nghiệm thu"
    assert step["estimated_base_seconds"] == step["remaining_base_seconds"] == 4200
    assert step["estimate_source"] == "user_confirmed"
    assert step["estimation_rationale"] == "Thời lượng do bạn chỉnh sửa."
    assert_buffer_fields(updated)

    response = await client.patch(
        url,
        headers=headers(),
        json={
            "expected_review_revision": updated["review_revision"],
            "edits": {
                "steps": [{"client_step_key": key, "expected_output": "Biên bản nghiệm thu"}]
            },
        },
    )
    assert response.status_code == 200, response.text
    revised = response.json()["data"]
    assert revised["steps"][0] == {**step, "expected_output": "Biên bản nghiệm thu"}
    assert revised["sessions"] == updated["sessions"]


@pytest.mark.asyncio
async def test_patch_title_rechecks_rationale_against_new_title(env, payload, monkeypatch):
    draft, _ = await draft_with_report(env, payload, monkeypatch, deadline_hours=9)
    original = await generate(env, draft)
    old_step = original["steps"][0]
    provider = AsyncMock(side_effect=AssertionError("PATCH tiêu đề không được gọi LLM"))
    monkeypatch.setattr(plan_service.ai_service, "_execute_hedged_structured", provider)
    response = await env["client"].patch(
        f"/api/v1/candidates/{original['candidate_id']}",
        headers=headers(),
        json={
            "expected_review_revision": original["review_revision"],
            "edits": {
                "steps": [
                    {
                        "client_step_key": old_step["client_step_key"],
                        "title": REPORT_RATIONALE,
                    }
                ]
            },
        },
    )
    assert response.status_code == 200, response.text
    assert provider.call_count == 0
    updated = response.json()["data"]
    rationale = updated["steps"][0]["estimation_rationale"]
    assert rationale != REPORT_RATIONALE
    assert old_step["expected_output"] in rationale
    assert updated["steps"][0] == {
        **old_step,
        "title": REPORT_RATIONALE,
        "estimation_rationale": rationale,
    }
    assert updated["steps"][1:] == original["steps"][1:]
    assert updated["sessions"] == original["sessions"]


@pytest.mark.asyncio
async def test_nl_add_split_and_merge_explain_actual_new_step_estimates(env, payload, monkeypatch):
    draft, _ = await draft_with_report(env, payload, monkeypatch, deadline_hours=9)
    original = await generate(env, draft)
    report_key, slides_key, rehearsal_key = [step["client_step_key"] for step in original["steps"]]
    good_add = "Cần đối chiếu bảng số liệu và thêm chú thích để người đọc hiểu biểu đồ."
    bad_split = "Cần tóm tắt 8 đề thi trong 35 phút."
    bad_merge = "Cần 45 phút để kiểm tra câu chuyển ý và cập nhật kịch bản."

    def new_step(title, output, minutes, rationale):
        return dict(
            title=title,
            expected_output=output,
            estimated_minutes=minutes,
            micro_task_prompt="Mở tài liệu đầu vào.",
            estimation_rationale=rationale,
        )

    async def provider(**kwargs):
        if kwargs["flow_name"] != "UF2_Candidate_Adjust":
            raise ConnectionError("Chỉ kiểm tra chỉnh Candidate.")
        approved = kwargs["schema_cls"].model_validate(
            dict(
                requires_clarification=False,
                clarification_question=None,
                requires_draft_update=False,
                unsupported_changes=[],
                assistant_note="Đề xuất cập nhật để bạn xem lại.",
                add_steps=[
                    new_step("Soát chú thích", "Biểu đồ có chú thích số liệu", 30, good_add)
                ],
                merge_steps=[
                    dict(
                        source_step_keys=[slides_key, rehearsal_key],
                        title="Soạn kịch bản trình bày",
                        expected_output="Bộ slide và lời chuyển ý kiểm tra được khi tập thử",
                        estimation_rationale=bad_merge,
                    )
                ],
                split_steps=[
                    dict(
                        source_step_key=report_key,
                        new_steps=[
                            new_step(
                                "Viết phần kết quả", "Bản thảo có diễn giải số liệu", 60, bad_split
                            ),
                            new_step("Soát nguồn", "Danh sách nguồn đã đối chiếu", 30, None),
                        ],
                    )
                ],
            )
        )
        return approved, "tier_1_gemini"

    monkeypatch.setattr(plan_service.ai_service, "_execute_hedged_structured", provider)
    response = await env["client"].patch(
        f"/api/v1/candidates/{original['candidate_id']}",
        headers=headers(),
        json={
            "expected_review_revision": original["review_revision"],
            "user_instruction": "Tách báo cáo thành kết quả và soát nguồn, gộp slide với luyện nói, thêm soát chú thích.",
        },
    )
    assert response.status_code == 200, response.text
    candidate = response.json()["data"]
    steps = {step["title"]: step for step in candidate["steps"]}
    assert len(steps) == 4
    assert steps["Soát chú thích"]["estimation_rationale"] == good_add
    assert steps["Soạn kịch bản trình bày"]["estimated_base_seconds"] == 105 * 60
    assert "45" not in steps["Soạn kịch bản trình bày"]["estimation_rationale"]
    assert "lời chuyển ý" in steps["Soạn kịch bản trình bày"]["estimation_rationale"]
    assert "8" not in steps["Viết phần kết quả"]["estimation_rationale"]
    assert "diễn giải số liệu" in steps["Viết phần kết quả"]["estimation_rationale"]
    assert "Danh sách nguồn" in steps["Soát nguồn"]["estimation_rationale"]
    assert_buffer_fields(candidate)

    nl_step = steps["Soát chú thích"]
    response = await env["client"].patch(
        f"/api/v1/candidates/{candidate['candidate_id']}",
        headers=headers(),
        json={
            "expected_review_revision": candidate["review_revision"],
            "edits": {"steps": [{
                "client_step_key": nl_step["client_step_key"],
                "expected_output": "Bảng kiểm nghiệm thu",
            }]},
        },
    )
    assert response.status_code == 200, response.text
    edited = response.json()["data"]
    edited_step = next(s for s in edited["steps"] if s["client_step_key"] == nl_step["client_step_key"])
    assert "Bảng kiểm nghiệm thu" in edited_step["estimation_rationale"]
    assert edited_step["estimation_rationale"] != good_add
    assert edited_step["estimated_base_seconds"] == nl_step["estimated_base_seconds"]
    assert edited["sessions"] == candidate["sessions"]


@pytest.mark.asyncio
async def test_legacy_snapshot_missing_fields_only_repairs_missing_values(
    env, payload, monkeypatch
):
    draft, _ = await draft_with_report(env, payload, monkeypatch, deadline_hours=9)
    candidate = await generate(env, draft)
    async with env["db"].begin() as db:
        row = await db.scalar(
            select(CandidateRow).where(CandidateRow.id == UUID(candidate["candidate_id"]))
        )
        steps = [dict(step) for step in row.steps]
        for field in ("estimation_rationale", "buffered_work_seconds", "buffer_extra_seconds"):
            steps[0].pop(field)
        row.steps = steps

    response = await env["client"].get(f"/api/v1/candidates/{candidate['candidate_id']}")
    assert response.status_code == 200, response.text
    restored = response.json()["data"]
    assert "báo cáo" in restored["steps"][0]["estimation_rationale"]
    assert restored["steps"][1:] == candidate["steps"][1:]
    assert_buffer_fields(restored)

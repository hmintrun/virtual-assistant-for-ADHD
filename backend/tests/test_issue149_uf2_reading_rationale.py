"""Hồi quy #149 cho số lượng phần con và lý do ước lượng đọc sách UF2."""

import pytest

from app.services.ai.sanitization import sanitize_uf2_estimation_rationale
from app.services.ai_service import AIService

BOOK = "Đọc sách 50 trang"
WHY = "Cần đọc kỹ 10 trang để nắm mạch lập luận và nhận ra ý chính."


def sanitize(reason, title, output, scope=BOOK):
    return sanitize_uf2_estimation_rationale(
        reason,
        title=title,
        expected_output=output,
        estimated_base_seconds=900,
        grounding=(scope,),
    )


@pytest.mark.asyncio
async def test_five_reading_steps_preserve_model_reasons_and_counts(monkeypatch):
    service = AIService()
    steps = [
        {
            "order_index": index,
            "title": f"Đọc từ trang {end - 9} đến trang {end}",
            "expected_output": f"Hoàn thành đọc 10 trang {position}",
            "estimated_minutes": 15,
            "micro_task_prompt": "Mở sách ở trang bắt đầu.",
            "estimation_rationale": WHY,
        }
        for index, (end, position) in enumerate(
            zip(range(10, 51, 10), ["đầu", "tiếp theo", "giữa", "kế tiếp", "cuối"], strict=True),
            start=1,
        )
    ]

    async def provider(**kwargs):
        raw = kwargs["schema_cls"].model_validate(
            {"task_title": BOOK, "reasoning": "Chia đều để giữ mạch đọc.", "steps": steps}
        )
        return raw, "tier_1_gemini"

    monkeypatch.setattr(service, "_execute_hedged_structured", provider)
    result = await service.decompose_task(task_title=BOOK, total_project_days=1)
    assert [step.estimation_rationale for step in result.steps] == [WHY] * 5
    for step in result.steps:
        repaired = sanitize(None, step.title, step.expected_output)
        assert step.expected_output in repaired
        assert "đọc hiểu" in repaired and len(repaired) <= 160


@pytest.mark.parametrize(
    ("scope", "title", "output", "reason"),
    [
        (BOOK, "Đọc tiếp 10 trang", "Đọc xong đoạn tiếp theo", WHY),
        (BOOK, "Đọc đoạn tiếp theo", "Đọc xong mười trang giữa sách", WHY),
        (BOOK, "Đọc trang 11–20", "Đã đọc và hiểu đoạn văn", WHY),
        (
            BOOK,
            "Đọc trang 31–40",
            "Hoàn thành đọc hiểu nội dung từ trang 31 đến trang 40",
            "Đọc hiểu 10 trang tiếp theo để tiếp cận phần kết.",
        ),
        ("Đọc trang 11 tới trang 40", "Đọc trang 31-40", "Hiểu đoạn đọc cuối", WHY),
        (BOOK, "Đọc trang 11–20", "Đọc xong 10 trang", WHY.replace("10 trang", "trang 11 đến 20")),
        (BOOK, "Đọc trang 21–23", "Đọc xong đoạn văn", WHY.replace("10", "3")),
        (BOOK, "Đọc trang 50–50", "Đọc xong đoạn văn", WHY.replace("10", "1")),
        (
            "Làm 20 slides",
            "Soạn 5 slide đầu",
            "Có bố cục phần mở đầu",
            "Cần chọn ví dụ và cân đối bố cục cho 5 slide đầu.",
        ),
    ],
)
def test_child_amount_matches_evidence(scope, title, output, reason):
    assert sanitize(reason, title, output, scope) == reason


@pytest.mark.parametrize(
    ("scope", "title", "amount"),
    [
        (BOOK, "Đọc trang 11–20", "11 trang"),
        (BOOK, "Đọc trang 11–20", "trang 21–30"),
        (BOOK, "Đọc trang 41–51", "11 trang"),
        (BOOK, "Đọc trang 20–11", "10 trang"),
        (BOOK, "Đọc trang 0–9", "10 trang"),
        ("Đọc trang 11–40", "Đọc trang 1–10", "10 trang"),
        (BOOK, "Đọc 5 trang", "10 trang"),
        (BOOK, "Đọc phần đầu", "51 trang"),
        (BOOK, "Đọc phần đầu", "0 trang"),
        (BOOK, "Đọc phần đầu", "10 slide"),
        (BOOK, "Đọc phần đầu", "10 phút"),
        ("Đọc sách", "Đọc 10 trang", "10 trang"),
        ("Đọc sách trong 50 phút", "Đọc sách", "10 trang"),
    ],
)
def test_invalid_output_cannot_authorize_its_own_number(scope, title, amount):
    reason = WHY.replace("10 trang", amount)
    repaired = sanitize(reason, title, f"Đã đọc xong {amount} đầu", scope)
    assert repaired != reason
    assert amount not in repaired
    assert "đọc xong trang đầu" not in repaired.lower()


@pytest.mark.parametrize(
    ("action", "basis"),
    [
        ("Đọc", "đọc hiểu"),
        ("Ghi chú", "đánh dấu"),
        ("Gạch chân", "đánh dấu"),
        ("Tóm tắt", "diễn đạt ngắn gọn"),
    ],
)
def test_fallback_keeps_valid_page_range_and_uses_reading_work(action, basis):
    output = f"{action} các ý chính từ trang 11 đến trang 20"
    reason = sanitize(None, "Đọc trang 11–20", output)
    assert basis in reason
    assert output in reason
    assert len(reason) <= 160

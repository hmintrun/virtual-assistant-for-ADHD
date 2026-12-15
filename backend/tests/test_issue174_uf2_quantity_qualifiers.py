"""#174 — không để lại cụm chỉ giới hạn thiếu số trong lý do ước lượng UF2."""

import pytest

from app.services.ai.sanitization import sanitize_uf2_estimation_rationale
from app.services.ai_service import AIService
from tests.test_issue90_uf2_rationale import mock_decomposition

SCOPE = "Ôn 3 chương đầu môn Giải tích"
TITLE = "Giải bài tập mẫu Chương 1"
OUTPUT = "Hoàn thành tối thiểu 5 bài tập tính giới hạn cơ bản."
REASON = "Thực hành giải 5 bài tập tính giới hạn để nắm chắc phương pháp."


def explain(output, *, title=TITLE, scope=SCOPE, reason=None):
    return sanitize_uf2_estimation_rationale(
        reason,
        title=title,
        expected_output=output,
        estimated_base_seconds=2700,
        grounding=(scope,),
    )


async def test_uf2_replay_original_gemini_step(monkeypatch):
    service = AIService()
    mock_decomposition(monkeypatch, service, [(TITLE, OUTPUT, 45, REASON)])
    result = await service.decompose_task(
        task_title=SCOPE, scope=SCOPE, total_project_days=1, total_free_hours=3
    )
    assert result.generation_tier == "tier_1_gemini"
    (step,) = result.steps
    assert step.title == TITLE and step.expected_output == OUTPUT
    assert step.estimated_minutes == 45
    assert TITLE in step.estimation_rationale
    assert "tối thiểu" not in step.estimation_rationale and "5" not in step.estimation_rationale


@pytest.mark.parametrize(
    "amount",
    [
        "tối thiểu 5",
        "ÍT NHẤT năm",
        "tối đa 12",
        "nhiều nhất mười hai",
        "không quá 3",
        "không dưới 8",
        "ít hơn 6",
        "nhiều hơn 7",
        "tối thiểu là 5",
        "tối   thiểu   5",
        "tối thiểu 5–7",
    ],
)
def test_invalid_limit_uses_grounded_title(amount):
    result = explain(f"Hoàn thành {amount} bài tập tính giới hạn.")
    assert result.endswith(f"“{TITLE}”.")
    assert 0 < len(result) <= 160


def test_both_excerpts_unsafe():
    result = explain(OUTPUT, title="Hoàn thành ít nhất năm bài tập")
    assert "tối thiểu" not in result and "ít nhất" not in result
    assert result.endswith("ở mức đủ dùng.") and len(result) <= 160


@pytest.mark.parametrize("amount", ["tối thiểu 5", "ít nhất năm", "tối đa 5"])
def test_grounded_count_preserved(amount):
    output = f"Hoàn thành {amount} bài tập tính giới hạn"
    result = explain(output, scope="Ôn chương 1 và giải 5 bài tập tính giới hạn")
    assert output in result


def test_preserve_original_grounded_reason():
    assert explain(OUTPUT, scope="Giải tối thiểu 5 bài tập giới hạn", reason=REASON) == REASON


def test_qualified_duration_does_not_leave_incomplete_phrase():
    result = explain("Video minh họa dài tối thiểu 5 phút.", title="Dựng video minh họa")
    assert result.endswith("“Dựng video minh họa”.")


def test_recheck_otherwise_valid_excerpt_with_second_unsupported_count():
    result = explain(
        "Đọc 10 trang và giải ít nhất 5 bài tập.", title="Đọc trang 1–10", scope="Đọc 50 trang"
    )
    assert "Đọc trang 1–10" in result and "ít nhất" not in result


def test_ordinary_unsupported_count_keeps_context():
    result = explain(
        "Tài liệu mô tả ranh giới 4 module backend.",
        title="Thiết kế kiến trúc",
        scope="Thiết kế phần mềm",
    )
    assert "ranh giới" in result and "4" not in result

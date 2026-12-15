"""UF2 #160 — đối chiếu số chương trong lý do với phạm vi và bước hiện tại."""

from datetime import datetime

import pytest

from app.models.settings import Availability
from app.services import plan_service
from app.services.ai.sanitization import sanitize_uf2_estimation_rationale
from tests.test_issue90_uf2_rationale import mock_decomposition
from tests.test_local_planning_regressions import env as env
from tests.test_local_planning_regressions import generate, ready
from tests.test_local_planning_regressions import payload as payload

SCOPE = "Ôn 3 chương đầu môn Giải tích"
SLIDES = "Các slide chi tiết cho chương 2 và chương 3"
TITLE = "Hoàn thành nội dung chương hai và ba"


def explain(title, output, *, scope=SCOPE, reason=None):
    return sanitize_uf2_estimation_rationale(
        reason, title=title, expected_output=output, estimated_base_seconds=900, grounding=(scope,)
    )


@pytest.mark.parametrize(
    "label",
    [
        "1",
        "2",
        "3",
        "một",
        "hai",
        "ba",
        "2 và 3",
        "hai và ba",
        "2 và chương 3",
        "hai và chương ba",
        "2–3",
        "2 đến chương 3",
        "1, 2 và 3",
    ],
)
def test_chapter_excerpt_preserves_labels(label):
    output = f"Tổng hợp công thức trong chương {label}"
    result = explain(f"Ôn tập chương {label}", output + ".")
    assert output in result and len(result) <= 160


def test_equivalent_labels_in_grounded_model_reason():
    reason = "Cần đối chiếu công thức chương 2 và 3 trước khi trình bày trên slide."
    assert explain(TITLE, SLIDES, scope="Báo cáo ba chương", reason=reason) == reason


@pytest.mark.parametrize(
    ("scope", "label"),
    [
        ("Ôn chương 4 và 6", "4 và 6"),
        ("Báo cáo ba chương", "hai và ba"),
        ("Ôn mười hai chương", "mười hai"),
    ],
)
def test_explicit_list_or_count_in_scope(scope, label):
    output = f"Bảng công thức chương {label}"
    assert output in explain("Ôn tập Giải tích", output, scope=scope)


@pytest.mark.parametrize(
    ("scope", "label"),
    [
        (SCOPE, "4"),
        (SCOPE, "bốn"),
        (SCOPE, "2 và 5"),
        (SCOPE, "0"),
        (SCOPE, "3–9"),
        ("Đọc 50 trang", "2"),
        ("Ôn chương 4 và 6", "5"),
        ("Ôn tài liệu", "3"),
    ],
)
def test_unknown_chapter_uses_intact_title(scope, label):
    title = "Ôn tập công thức Giải tích"
    result = explain(title, f"Tổng hợp công thức chương {label}", scope=scope)
    assert title in result and "chương" not in result


def test_conflicting_output_cannot_add_a_chapter():
    result = explain("Ôn chương 2", "Tóm tắt chương 3")
    assert "Ôn chương 2" in result and "chương 3" not in result


def test_no_safe_excerpt_leaves_a_complete_sentence():
    result = explain("Ôn chương 7", "Tóm tắt chương 7")
    assert "chương" not in result and result.endswith(".") and len(result) <= 160


@pytest.mark.parametrize("bad", ["chương 4", "chương 1", "30 phút", "3 trang", "mã 2"])
def test_chapter_label_does_not_allow_other_numbers(bad):
    reason = f"Cần đối chiếu công thức {bad} trước khi trình bày trên slide."
    result = explain(TITLE, SLIDES, reason=reason)
    assert reason != result and SLIDES in result


def test_page_control():
    output = "Đọc xong 10 trang tiếp theo"
    assert output in explain("Đọc sách", output, scope="Đọc sách 50 trang")


async def test_candidate_api_preserves_chapter_labels(env, payload, monkeypatch):
    summary = payload["summary"]
    payload["raw_input"] = "Làm slide báo cáo hai chương, à không, ba chương."
    summary.update(
        title="Làm slide báo cáo ba chương",
        description="Soạn nội dung và trình bày các chương trên slide",
        scope="Báo cáo ba chương",
        extra_requirements=[],
    )
    async with env["db"].begin() as db:
        availability = Availability(
            user_id=env["owner"],
            source="user_confirmed",
            confirmed_at=datetime.fromisoformat(summary["time_constraint"]["start_at"]),
            **summary.pop("availability"),
        )
        db.add(availability)
        await db.flush()
        summary["availability_ref"] = {
            "availability_id": str(availability.id),
            "revision": availability.revision,
        }
    mock_decomposition(
        monkeypatch,
        plan_service.ai_service,
        [
            ("Soạn nội dung chương một", "Các slide cho chương 1", 25, ""),
            (TITLE, SLIDES, 35, ""),
            ("Kiểm tra bố cục", "Bộ slide hoàn chỉnh", 20, ""),
        ],
    )
    candidate = await generate(env, await ready(env, payload))
    response = await env["client"].get(f"/api/v1/candidates/{candidate['candidate_id']}")
    assert response.status_code == 200
    assert response.json()["data"]["steps"] == candidate["steps"]
    step = candidate["steps"][1]
    assert step["title"] == TITLE
    assert SLIDES in step["estimation_rationale"]
    assert step["estimated_base_seconds"] == 2100 and step["buffered_work_seconds"] == 2520


def test_incomplete_model_phrase_uses_grounded_title():
    broken = "Các slide chi tiết cho chương và chương"
    result = explain(TITLE, broken, reason="Cần trình bày các slide chi tiết cho chương và chương.")
    assert TITLE in result and "chương và chương" not in result


def test_joined_page_count_is_not_a_chapter():
    output = "Bảng công thức chương 2 và 10 trang ghi chú"
    assert output in explain("Ôn chương hai", output, scope="Ôn 3 chương và 50 trang ghi chú")

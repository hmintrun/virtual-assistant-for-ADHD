"""Hồi quy #83 qua structured output, guardrail và phản hồi Analyze Draft."""

from datetime import datetime
from unittest.mock import AsyncMock
from uuid import uuid4
from zoneinfo import ZoneInfo

import pytest

from app.core.database import make_engine, session_factory
from app.models import Base, User
from app.schemas.common import ClarificationIssue
from app.schemas.draft import CreateDraftRequest, DraftAnalyzeRequest, UpdateDraftRequest
from app.schemas.task import LLMTaskExtractionPayload, TaskExtractionResult
from app.services import ai_service as ai_module
from app.services import draft_service
from app.services.ai.prompts import (
    UF1_AUDIO_NATIVE_SYSTEM_PROMPT,
    UF1_EXTRACTION_SYSTEM_PROMPT,
    UF1_FALLBACK_QUESTIONS,
)
from app.services.ai_service import AIService

TZ = ZoneInfo("Asia/Ho_Chi_Minh")
NOW = datetime(2026, 12, 10, 9, tzinfo=TZ)
DEADLINE = "2026-12-11T18:00:00+07:00"


class FrozenDatetime(datetime):
    @classmethod
    def now(cls, tz=None):
        return NOW.astimezone(tz) if tz else NOW.replace(tzinfo=None)


def issue(code, field, question):
    return ClarificationIssue(
        code=code, field_path=field, message=question, question=question, blocking=True
    )


def extraction(**changes):
    return LLMTaskExtractionPayload(
        **{"title": "Soạn slide", "content": "Soạn slide", "summary": "Soạn slide", **changes}
    )


def window(day=11):
    return {
        "kind": "specific_date", "date": f"2026-12-{day}",
        "raw_phrase": f"14:00–16:00 ngày {day}/12", "start_local": "14:00", "end_local": "16:00",
    }


def time_constraint():
    return {
        "kind": "deadline",
        "start_at": NOW.isoformat(),
        "deadline_at": DEADLINE,
        "input_timezone": TZ.key,
    }


@pytest.fixture
async def analyze(monkeypatch):
    monkeypatch.setattr(ai_module, "datetime", FrozenDatetime)
    monkeypatch.setattr(draft_service, "datetime", FrozenDatetime)
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    async def run(text, payload, *, manual_edit=None):
        service = AIService()
        provider = AsyncMock(return_value=(payload, "tier_1_gemini"))
        monkeypatch.setattr(service, "_execute_hedged_structured", provider)
        monkeypatch.setattr(draft_service, "ai_service", service)
        async with session_factory(engine)() as db:
            uid = uuid4()
            db.add(User(id=uid, email=f"{uid}@example.com", display_name="UF1", is_active=True))
            await db.commit()
            draft = await draft_service.create_draft(
                user_id=str(uid), idempotency_key="create",
                payload=CreateDraftRequest(client_draft_id="issue83", input_source="text", raw_input=text),
                db=db,
            )
            result = await draft_service.analyze_draft(
                user_id=str(uid), draft_id=draft.draft_id, idempotency_key="analyze",
                payload=DraftAnalyzeRequest(
                    raw_input=text, expected_summary_revision=draft.summary_revision,
                    expected_planning_input_revision=draft.planning_input_revision,
                ),
                db=db,
            )
            provider.assert_awaited_once()
            if manual_edit is None:
                return result.summary
            edited = await draft_service.patch_draft(
                user_id=str(uid), draft_id=result.draft_id, idempotency_key="manual-edit",
                payload=UpdateDraftRequest(
                    expected_summary_revision=result.summary_revision,
                    expected_planning_input_revision=result.planning_input_revision,
                    changes={"summary": manual_edit},
                ),
                db=db,
            )
            return result.summary, edited.summary

    try:
        yield run
    finally:
        await engine.dispose()


async def test_vague_request_gathers_three_distinct_questions_in_one_round(analyze):
    summary = await analyze(
        "Mình muốn soạn slide.",
        extraction(clarification_questions=[
            "Bạn có thể rảnh khung giờ nào để làm việc này?",
            "Hạn chót bạn cần nộp là lúc nào?",
            "Kết quả mong muốn của bạn là gì?",
        ]),
    )
    questions = [i.question for i in summary.clarification_issues]
    assert set(questions) == {
        UF1_FALLBACK_QUESTIONS["scope"], UF1_FALLBACK_QUESTIONS["availability"],
        UF1_FALLBACK_QUESTIONS["time_constraint"],
    }
    assert len(questions) == 3
    assert max(map(len, questions)) <= 120
    assert summary.description == "Soạn slide"
    assert (summary.scope, summary.availability, summary.time_constraint) == (None, None, None)
    assert not summary.can_plan


async def test_only_deadline_missing_does_not_reask_known_fields(analyze):
    summary = await analyze(
        "Soạn 8 slide, rảnh 14:00–16:00 ngày 11/12.",
        extraction(
            scope="8 slide", structured_free_windows=[window()],
            clarification_issues=[
                issue("MISSING_SCOPE", "summary.scope", "Phạm vi công việc là gì?"),
                issue("MISSING_CONTENT", "content", "Bạn muốn làm việc gì?"),
            ],
            clarification_questions=["Bạn rảnh vào khung giờ nào?", "Hạn chót là lúc nào?"],
        ),
    )
    assert len(summary.clarification_issues) == 1
    assert summary.clarification_issues[0].question == UF1_FALLBACK_QUESTIONS["time_constraint"]
    assert summary.availability is not None
    assert summary.scope == "8 slide"
    assert summary.time_constraint is None


async def test_after_deadline_dedupes_model_and_python_conflict(analyze):
    summary = await analyze(
        "Soạn 8 slide, chỉ rảnh 14:00–16:00 ngày 12/12, hạn 18:00 ngày 11/12.",
        extraction(
            scope="8 slide", time_constraint=time_constraint(), structured_free_windows=[window(12)],
            has_conflict=True,
            clarification_issues=[
                issue("DEADLINE_BEFORE_START", "deadline", "Giờ rảnh sau hạn chót, bạn muốn đổi mốc nào?"),
                issue("MISSING_AVAILABILITY", "free_time_slots", "Bạn rảnh lúc nào?"),
            ],
            clarification_questions=["Hạn chót trước giờ rảnh. Bạn dời hạn hay đổi giờ rảnh?"],
        ),
    )
    assert [i.code for i in summary.clarification_issues] == ["AVAILABILITY_OUTSIDE_TIME_CONSTRAINT"]
    assert summary.availability is not None
    assert summary.time_constraint is not None
    assert not summary.can_plan


async def test_calendar_conflict_keeps_specific_issue_and_independent_scope(analyze):
    summary = await analyze(
        "Soạn slide, rảnh 14:00–16:00 ngày 11/12, hạn 18:00 ngày 11/12.",
        extraction(
            time_constraint=time_constraint(), structured_free_windows=[window()], has_conflict=True,
            clarification_issues=[
                issue("calendar_conflict", "availability", "Giờ rảnh trùng lịch bận. Bạn muốn đổi sang lúc nào?"),
            ],
            clarification_questions=["Khung giờ đó trùng lịch. Bạn có giờ rảnh khác không?"],
        ),
    )
    assert {i.code for i in summary.clarification_issues} == {"MISSING_SCOPE", "AI_CALENDAR_CONFLICT"}
    assert len(summary.clarification_issues) == 2


@pytest.mark.parametrize(
    ("pivot", "code", "question", "has_conflict"),
    [
        ("à nhầm", "AMBIGUOUS_TIME", "Sáng thứ Sáu bạn rảnh từ mấy giờ?", False),
        ("thôi đổi", "AMBIGUOUS_TIME", "Sáng thứ Sáu bạn rảnh từ mấy giờ?", False),
        ("à nhầm", "CALENDAR_CONFLICT", "Sáng thứ Sáu trùng lịch. Bạn rảnh lúc nào?", True),
    ],
)
async def test_self_correction_drops_abandoned_clarification(
    analyze, pivot, code, question, has_conflict
):
    summary = await analyze(
        f"Soạn 8 slide, rảnh sáng thứ Sáu, {pivot}, rảnh 14:00–16:00 ngày 12/12.",
        extraction(
            scope="8 slide", structured_free_windows=[window(12)], abandoned_phrases=["rảnh sáng thứ Sáu"],
            has_conflict=has_conflict,
            clarification_issues=[issue(code, "free_time_slots", question)],
            clarification_questions=["Bạn rảnh sáng thứ Sáu từ mấy giờ đến mấy giờ?"],
        ),
    )
    assert len(summary.clarification_issues) == 1
    assert summary.clarification_issues[0].code == "MISSING_TIME_CONSTRAINT"
    assert summary.availability.date_overrides[0].date.isoformat() == "2026-12-12"


async def test_merged_fields_keep_real_question_and_dedup_unstructured_echo(analyze):
    summary = await analyze(
        "Soạn 8 slide để nộp, chưa chốt định dạng, rảnh 14:00–16:00 ngày 11/12.",
        extraction(
            scope="8 slide", structured_free_windows=[window()],
            clarification_issues=[
                issue("FORMAT_AMBIGUOUS", "scope", "Bạn nộp PDF hay PowerPoint?"),
                issue("AMBIGUOUS_FORMAT", "description", "BẠN NỘP PDF HAY POWERPOINT ?"),
            ],
            clarification_questions=["  Bạn nộp PDF hay PowerPoint ?  ", "Hạn chót là khi nào?"],
        ),
    )
    assert [i.question for i in summary.clarification_issues] == [
        UF1_FALLBACK_QUESTIONS["time_constraint"], "Bạn nộp PDF hay PowerPoint?",
    ]


async def test_start_question_does_not_hide_missing_deadline(analyze):
    summary = await analyze(
        "Soạn 8 slide, rảnh 14:00–16:00 ngày 11/12. Mình chưa chốt lúc bắt đầu.",
        extraction(
            scope="8 slide", structured_free_windows=[window()],
            clarification_issues=[
                issue("MISSING_START_TIME", "time_constraint.start_at", "Bạn bắt đầu được từ khi nào?"),
            ],
        ),
    )
    assert {i.code for i in summary.clarification_issues} == {
        "AI_MISSING_START_TIME", "MISSING_TIME_CONSTRAINT",
    }
    assert not summary.can_plan


async def test_manual_availability_edit_clears_deduplicated_question(analyze):
    before, after = await analyze(
        "Soạn 8 slide, hạn 18:00 ngày 11/12.",
        extraction(
            scope="8 slide", time_constraint=time_constraint(),
            clarification_issues=[
                issue("MISSING_FREE_TIME", "availability", "Bạn rảnh khung giờ nào?"),
            ],
            clarification_questions=["Bạn dự định dành khung giờ cụ thể nào để soạn slide?"],
        ),
        manual_edit={
            "availability": {
                "timezone": TZ.key,
                "date_overrides": [
                    {"date": "2026-12-11", "intervals": [{"start_local": "14:00", "end_local": "16:00"}]},
                ],
            },
        },
    )
    assert [i.code for i in before.clarification_issues] == ["AI_MISSING_FREE_TIME"]
    assert after.clarification_issues == []
    assert after.can_plan


async def test_explicit_start_after_deadline_requires_correction(analyze):
    summary = await analyze(
        "Soạn 8 slide, bắt đầu 19:00 ngày 11/12, rảnh 14:00–16:00 ngày 11/12, hạn 18:00 ngày 11/12.",
        extraction(
            scope="8 slide", time_constraint=time_constraint(), structured_free_windows=[window()],
            is_complete=True,
        ),
    )
    assert [i.code for i in summary.clarification_issues] == ["AI_INVALID_TIME_ORDER"]
    assert not summary.can_plan


def test_normalized_payload_dedup_and_text_audio_fallback_parity():
    output = TaskExtractionResult(
        **extraction(
            clarification_issues=[issue("MISSING_SCOPE", "scope", "Bạn muốn đạt kết quả gì?")],
            clarification_questions=[
                " BẠN MUỐN ĐẠT KẾT QUẢ GÌ ? ", "Hạn chót là khi nào?", " hạn chót là khi nào ? ",
            ],
        ).model_dump()
    )
    assert output.clarification_questions == ["Hạn chót là khi nào?"]

    for prompt in (UF1_EXTRACTION_SYSTEM_PROMPT, UF1_AUDIO_NATIVE_SYSTEM_PROMPT):
        assert "Mỗi điểm có đúng một câu hỏi" in prompt
        assert "có dấu tiếng Việt" in prompt
        assert "tối đa 120 ký tự" in prompt
        assert '“à nhầm”, “thôi đổi”' in prompt
    fallback = AIService()._fallback_extract_task("Mình muốn soạn slide.", reference_now=NOW)
    assert fallback.clarification_questions == [
        UF1_FALLBACK_QUESTIONS[field] for field in ("scope", "availability", "time_constraint")
    ]
    assert not fallback.is_complete


@pytest.mark.parametrize(
    ("raw_input", "question", "expected_question", "expected_message"),
    [
        (
            "Viết báo cáo thực tập dài 5 trang.",
            "Ban ranh vao khung gio nao de viet bao cao?",
            UF1_FALLBACK_QUESTIONS["availability"],
            "Chưa có khung giờ rảnh.",
        ),
        (
            "Viết báo cáo thực tập dài 5 trang.",
            "Bạn rảnh lúc nào để viết báo cáo?",
            "Bạn rảnh lúc nào để viết báo cáo?",
            "Chưa có khung giờ rảnh.",
        ),
        (
            "Viet bao cao thuc tap dai 5 trang.",
            "Ban ranh vao khung gio nao de viet bao cao?",
            "Ban ranh vao khung gio nao de viet bao cao?",
            "Chua co gio ranh.",
        ),
    ],
)
def test_guardrails_localize_missing_field_copy_for_accented_input(
    raw_input, question, expected_question, expected_message
):
    missing = ClarificationIssue(
        code="MISSING_AVAILABILITY",
        field_path="availability",
        message="Chua co gio ranh.",
        question=question,
        blocking=True,
    )
    result = AIService._enforce_uf1_temporal_guardrails(
        TaskExtractionResult(
            title="Viết báo cáo thực tập",
            content=raw_input,
            scope="5 trang",
            summary=raw_input,
            clarification_issues=[missing],
            clarification_questions=[question],
        ),
        current_dt=NOW,
        timezone=TZ.key,
        user_input=raw_input,
    )
    assert result.clarification_issues == [
        missing.model_copy(update={"question": expected_question, "message": expected_message})
    ]
    assert result.clarification_questions == [UF1_FALLBACK_QUESTIONS["time_constraint"]]

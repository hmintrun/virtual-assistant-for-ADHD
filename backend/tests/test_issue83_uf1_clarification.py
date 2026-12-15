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

    async def run(text, payload, *, followups=(), initial_summary=None, manual_edit=None):
        service = AIService()
        replies = [payload, *(reply for _, reply in followups)]
        provider = AsyncMock(side_effect=[(reply, "tier_1_gemini") for reply in replies])
        monkeypatch.setattr(service, "_execute_hedged_structured", provider)
        monkeypatch.setattr(draft_service, "ai_service", service)
        async with session_factory(engine)() as db:
            uid = uuid4()
            db.add(User(id=uid, email=f"{uid}@example.com", display_name="UF1", is_active=True))
            await db.commit()
            draft = await draft_service.create_draft(
                user_id=str(uid), idempotency_key="create",
                payload=CreateDraftRequest(
                    client_draft_id="issue83", input_source="text", raw_input=text,
                    summary=initial_summary,
                ),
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
            summaries = [result.summary]
            for index, (message, _) in enumerate(followups):
                result = await draft_service.analyze_draft(
                    user_id=str(uid), draft_id=draft.draft_id, idempotency_key=f"followup-{index}",
                    payload=DraftAnalyzeRequest(
                        message=message, expected_summary_revision=result.summary_revision,
                        expected_planning_input_revision=result.planning_input_revision,
                    ),
                    db=db,
                )
                summaries.append(result.summary)
            assert provider.await_count == len(replies)
            if manual_edit is None:
                return summaries if followups else result.summary
            edited = await draft_service.patch_draft(
                user_id=str(uid), draft_id=result.draft_id, idempotency_key="manual-edit",
                payload=UpdateDraftRequest(
                    expected_summary_revision=result.summary_revision,
                    expected_planning_input_revision=result.planning_input_revision,
                    changes={"summary": manual_edit},
                ),
                db=db,
            )
            summaries.append(edited.summary)
            return summaries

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


_FRIDAY_REQUEST = "Soạn 8 slide, rảnh 14:00–16:00 thứ Sáu, hạn 18:00 ngày 14/12."
_MONDAY_DEADLINE = "2026-12-14T18:00:00+07:00"
_SUNDAY_QUESTION = "Tối Chủ Nhật, bạn rảnh từ mấy giờ đến mấy giờ?"


def _friday_draft():
    return extraction(
        scope="8 slide",
        time_constraint={**time_constraint(), "deadline_at": _MONDAY_DEADLINE},
        structured_free_windows=[{
            "kind": "weekly_rule", "weekday": 5, "raw_phrase": "thứ Sáu 14:00–16:00",
            "start_local": "14:00", "end_local": "16:00",
        }],
        is_complete=True,
    )


def _sunday_clarification(question=_SUNDAY_QUESTION, *, windows=()):
    return extraction(
        scope="8 slide",
        structured_free_windows=list(windows),
        clarification_issues=[issue("MISSING_AVAILABILITY", "availability", question)],
        clarification_questions=[question],
    )


def _assert_pending_sunday(before, after, question=_SUNDAY_QUESTION):
    assert before.can_plan
    assert before.availability is not None
    assert [w.weekday for w in before.availability.weekly_rules] == [5]
    assert after.availability == before.availability
    assert not after.can_plan
    assert [(i.code, i.field_path, i.question, i.blocking) for i in after.clarification_issues] == [
        ("AI_AVAILABILITY_INCOMPLETE", "availability", question, True),
    ]


@pytest.mark.parametrize(
    ("question", "protected", "structured", "echo_previous_window"),
    [
        (_SUNDAY_QUESTION, False, True, False),
        ("Bạn rảnh từ mấy giờ đến mấy giờ?", False, True, False),
        (_SUNDAY_QUESTION, True, True, False),
        ("Bạn rảnh vào lúc nào?", False, False, False),
        ("Bạn rảnh vào lúc nào?", False, False, True),
    ],
)
async def test_available_draft_keeps_followup_question_until_sunday_hours_are_given(
    analyze, question, protected, structured, echo_previous_window,
):
    sunday = {
        "kind": "weekly_rule", "weekday": 7, "raw_phrase": "Chủ Nhật từ 19:00 đến 21:00",
        "start_local": "19:00", "end_local": "21:00",
    }
    followup = (
        _sunday_clarification(question)
        if structured
        else extraction(
            scope="8 slide",
            structured_free_windows=_friday_draft().structured_free_windows
            if echo_previous_window else [],
            clarification_questions=[question],
        )
    )
    before, pending, resolved = await analyze(
        _FRIDAY_REQUEST,
        _friday_draft(),
        initial_summary={
            "availability": {
                "timezone": TZ.key,
                "weekly_rules": [{"weekday": 5, "start_local": "14:00", "end_local": "16:00"}],
            },
        } if protected else None,
        followups=[
            ("Thêm khung tối Chủ Nhật", followup),
            (sunday["raw_phrase"], extraction(scope="8 slide", structured_free_windows=[sunday])),
        ],
    )
    _assert_pending_sunday(before, pending, question)
    assert resolved.can_plan
    assert resolved.clarification_issues == []
    assert [(w.weekday, w.start_local.isoformat(), w.end_local.isoformat())
            for w in resolved.availability.weekly_rules] == [
        (5, "14:00:00", "16:00:00"),
        (7, "19:00:00", "21:00:00"),
    ]


async def test_ambiguous_sunday_window_keeps_one_specific_question_and_can_keep_friday(analyze):
    ambiguous_sunday = {
        "kind": "weekly_rule", "weekday": 7, "raw_phrase": "tối Chủ Nhật", "is_ambiguous": True,
    }
    before, pending, kept = await analyze(
        _FRIDAY_REQUEST,
        _friday_draft(),
        followups=[
            ("Thêm khung tối Chủ Nhật", _sunday_clarification(windows=[ambiguous_sunday])),
            ("Giữ giờ rảnh hiện tại", _sunday_clarification(windows=[ambiguous_sunday])),
        ],
    )
    _assert_pending_sunday(before, pending)
    assert kept.can_plan
    assert kept.clarification_issues == []
    assert kept.availability == before.availability


@pytest.mark.parametrize("structured_second", [True, False])
async def test_independent_availability_questions_survive_one_incomplete_window(
    analyze, structured_second,
):
    second_question = (
        "Thứ Bảy, bạn rảnh từ mấy giờ đến mấy giờ?"
        if structured_second else "Sáng mốt bạn rảnh vào lúc nào?"
    )
    questions = [_SUNDAY_QUESTION, second_question]
    structured_questions = questions if structured_second else questions[:1]
    second_slot = "thứ Bảy" if structured_second else "sáng mốt"
    before, pending = await analyze(
        _FRIDAY_REQUEST,
        _friday_draft(),
        followups=[(f"Thêm khung tối Chủ Nhật và {second_slot}", extraction(
            scope="8 slide",
            structured_free_windows=[{
                "kind": "weekly_rule", "weekday": 7, "raw_phrase": "tối Chủ Nhật",
                "is_ambiguous": True,
            }],
            clarification_issues=[
                issue("MISSING_AVAILABILITY", "availability", question)
                for question in structured_questions
            ],
            clarification_questions=questions,
        ))],
    )
    assert before.can_plan
    assert pending.availability == before.availability
    assert not pending.can_plan
    assert [(i.code, i.field_path, i.question, i.blocking) for i in pending.clarification_issues] == [
        ("AI_AVAILABILITY_INCOMPLETE", "availability", question, True) for question in questions
    ]


async def test_pending_sunday_survives_echoed_friday_and_unrelated_followup(analyze):
    friday = _friday_draft()
    before, pending, unrelated = await analyze(
        _FRIDAY_REQUEST,
        friday,
        followups=[
            ("Thêm khung tối Chủ Nhật", _sunday_clarification(windows=friday.structured_free_windows)),
            ("Cảm ơn nhé", friday),
        ],
    )
    _assert_pending_sunday(before, pending)
    _assert_pending_sunday(before, unrelated)


@pytest.mark.parametrize(
    ("message", "new_fields"),
    [
        ("Đổi hạn chót sang 22:00 ngày 14/12.", {
            "time_constraint": {**time_constraint(), "deadline_at": "2026-12-14T22:00:00+07:00"},
        }),
        ("Đổi phạm vi thành 10 slide cho buổi Chủ Nhật.", {"scope": "10 slide"}),
    ],
)
async def test_non_availability_edit_ignores_generic_missing_availability(analyze, message, new_fields):
    before, after = await analyze(
        _FRIDAY_REQUEST,
        _friday_draft(),
        followups=[(message, extraction(
            **{"scope": "8 slide", **new_fields},
            clarification_issues=[issue(
                "MISSING_AVAILABILITY", "availability", "Bạn rảnh từ mấy giờ đến mấy giờ?",
            )],
        ))],
    )
    assert before.can_plan
    assert after.can_plan
    assert after.availability == before.availability
    assert after.clarification_issues == []
    for field, value in new_fields.items():
        if field == "time_constraint":
            assert after.time_constraint.deadline_at.isoformat() == value["deadline_at"]
        else:
            assert getattr(after, field) == value


async def test_corrected_deadline_keeps_known_availability_without_noisy_question(analyze):
    summary = await analyze(
        "Viết báo cáo 3 trang, hạn thứ Sáu, thôi đổi hạn thành 20:00 ngày 13/12, rảnh 14:00–16:00 ngày 12/12.",
        extraction(
            title="Viết báo cáo", content="Viết báo cáo 3 trang", scope="3 trang",
            time_constraint={**time_constraint(), "deadline_at": "2026-12-13T20:00:00+07:00"},
            structured_free_windows=[window(12)],
            abandoned_phrases=["hạn thứ Sáu"],
            clarification_issues=[issue(
                "AVAILABILITY_MISSING", "availability",
                "Bạn có thể rảnh vào những khung giờ nào khác để làm công việc này?",
            )],
        ),
    )
    assert summary.can_plan
    assert summary.clarification_issues == []
    assert summary.availability.date_overrides[0].date.isoformat() == "2026-12-12"
    assert summary.time_constraint.deadline_at.isoformat() == "2026-12-13T20:00:00+07:00"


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

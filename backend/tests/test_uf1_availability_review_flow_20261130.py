"""Bộ kiểm thử 12 ca cho luồng review giờ rảnh UF1, siết I2 followup và chống tràn date_range xuyên đêm."""

from __future__ import annotations

import json
from datetime import date, datetime, time
from typing import Any, Literal
from uuid import uuid4
from zoneinfo import ZoneInfo

import httpx
import pytest
import pytest_asyncio
from fastapi import FastAPI, Request

import app.services.ai_service as ai_service_module
import app.services.draft_service as draft_service_module
import app.services.plan_service as plan_service_module
from app.api.deps import get_current_user, get_db
from app.api.v1.router import api_router
from app.core.config import Settings
from app.core.database import make_engine, session_factory
from app.core.errors import register_exception_handlers
from app.models import Base, User, UserPreference
from app.schemas.availability import DateOverride, DraftAvailability, LocalInterval, WeeklyRule
from app.schemas.common import ClarificationIssue
from app.schemas.draft import PlanningDraft, TaskSummary
from app.schemas.task import (
    ExtractedFreeWindowSchema,
    ExtractedTimeConstraint,
    LLMTaskExtractionPayload,
    TaskExtractionResult,
)
from app.schemas.user import CurrentUser
from app.services.ai_service import (
    UF1_AUDIO_NATIVE_SYSTEM_PROMPT,
    UF1_EXTRACTION_SYSTEM_PROMPT,
    AIService,
    ai_service,
)
from app.services.draft_service import (
    _UF1_KEEP_CURRENT_RE,
    _availability_proposal,
    _format_availability_for_review,
    _user_accepts_review_proposal,
)

VN_TZ = ZoneInfo("Asia/Ho_Chi_Minh")
# Thứ Hai 2026-11-30 08:00+07:00 để cả 09:00-11:00, tối 30/11 và sáng 01/12 đều nằm trong tương lai tất định.
FROZEN_NOW = datetime(2026, 11, 30, 8, 0, tzinfo=VN_TZ)
TASK_START = FROZEN_NOW
TASK_DEADLINE = datetime(2026, 12, 1, 23, 59, tzinfo=VN_TZ)


class _FrozenDatetime(datetime):
    @classmethod
    def now(cls, tz: Any = None) -> Any:  # type: ignore[override]
        if tz is None:
            return FROZEN_NOW.replace(tzinfo=None)
        return FROZEN_NOW.astimezone(tz)


def _mock_ai_service() -> AIService:
    return AIService(
        app_settings=Settings(
            _env_file=None,
            GEMINI_API_KEY="AIzaSyMockTestKey",
            GROQ_API_KEY="gsk_MockTestKey",
            GOOGLE_CREDENTIALS_PATH="",
        )
    )


def _tc_default() -> ExtractedTimeConstraint:
    return ExtractedTimeConstraint(
        kind="deadline",
        start_at=TASK_START,
        deadline_at=TASK_DEADLINE,
        input_timezone="Asia/Ho_Chi_Minh",
    )


def _headers(key: str | None = None) -> dict[str, str]:
    return {"Idempotency-Key": key or uuid4().hex}


@pytest_asyncio.fixture
async def api_env(tmp_path, monkeypatch: pytest.MonkeyPatch):
    engine = make_engine(f"sqlite+aiosqlite:///{(tmp_path / 'uf1_avail_review.sqlite3').as_posix()}")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)
    owner = uuid4()
    async with factory() as db:
        db.add(User(id=owner, email="uf1review@example.test", display_name="Owner"))
        await db.flush()
        db.add(
            UserPreference(
                user_id=owner,
                work_interval_seconds=1500,
                rest_interval_seconds=300,
                buffer_multiplier=1.2,
                effective_revision=1,
                micro_task_seconds=120,
                reminder_offsets=[900],
                reminder_style="gentle",
            )
        )
        await db.commit()

    monkeypatch.setattr(draft_service_module, "datetime", _FrozenDatetime)
    monkeypatch.setattr(ai_service_module, "datetime", _FrozenDatetime)
    monkeypatch.setattr(plan_service_module, "datetime", _FrozenDatetime)

    application = FastAPI()
    register_exception_handlers(application)
    application.include_router(api_router)

    async def db_override():
        async with factory() as db:
            yield db

    async def user_override(_request: Request):
        return CurrentUser(user_id=str(owner))

    application.dependency_overrides[get_db] = db_override
    application.dependency_overrides[get_current_user] = user_override
    try:
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=application), base_url="http://uf1review.test"
        ) as client:
            yield {"client": client, "db": factory, "owner": owner}
    finally:
        await engine.dispose()


async def _create_protected_draft(
    client: httpx.AsyncClient,
    *,
    avail_date: str = "2026-11-30",
    start_local: str = "09:00",
    end_local: str = "11:00",
) -> dict[str, Any]:
    res = await client.post(
        "/api/v1/drafts",
        headers=_headers(),
        json={
            "client_draft_id": uuid4().hex,
            "input_source": "text",
            "raw_input": "Viết báo cáo tiến độ tuần, hạn 01/12/2026 23:59",
            "summary": {
                "title": "Viết báo cáo tiến độ",
                "description": "Tổng hợp tiến độ tuần và biểu đồ",
                "scope": "4 trang báo cáo",
                "time_constraint": {
                    "kind": "deadline",
                    "start_at": TASK_START.isoformat(),
                    "deadline_at": TASK_DEADLINE.isoformat(),
                    "input_timezone": "Asia/Ho_Chi_Minh",
                },
                "availability": {
                    "timezone": "Asia/Ho_Chi_Minh",
                    "weekly_rules": [],
                    "date_overrides": [
                        {
                            "date": avail_date,
                            "intervals": [{"start_local": start_local, "end_local": end_local}],
                        }
                    ],
                },
            },
        },
    )
    assert res.status_code == 201, res.text
    return res.json()["data"]


async def _analyze(
    client: httpx.AsyncClient,
    draft: dict[str, Any],
    message: str,
) -> dict[str, Any]:
    res = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/analyze",
        headers=_headers(),
        json={
            "expected_summary_revision": draft["summary_revision"],
            "expected_planning_input_revision": draft["planning_input_revision"],
            "message": message,
        },
    )
    assert res.status_code == 200, res.text
    return res.json()["data"]


def _set_ai_sequence(
    monkeypatch: pytest.MonkeyPatch,
    payloads: list[LLMTaskExtractionPayload],
    *,
    fallback_for_non_uf1: bool = False,
) -> None:
    queue = list(payloads)

    async def _fake_hedged(**kwargs: Any) -> tuple[Any, str]:
        if fallback_for_non_uf1 and not queue:
            raise ConnectionError("Fallback to deterministic planner in test")
        assert queue, "Hết payload mock cho _execute_hedged_structured"
        return queue.pop(0), "tier_1_gemini"

    monkeypatch.setattr(ai_service, "_execute_hedged_structured", _fake_hedged)


# ==============================================================================
# TC-01 .. TC-03: I2 Evidence Grounding Guardrails (AIService)
# ==============================================================================


def test_tc01_i2_blocks_hallucinated_hours_in_followup_and_date_range() -> None:
    """TC-01: Bỏ bypass prev_has_clock_slots và cô lập bằng chứng followup khi user không nêu chữ số giờ."""
    svc = _mock_ai_service()
    prev = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        free_time_slots=["21:00–23:00", "08:00–09:00"],
        structured_free_windows=[],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        summary="Bản nháp cũ có free_time_slots.",
    )
    hallucinated = TaskExtractionResult(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        free_time_slots=["tối nay và sáng mai"],
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="date_range",
                date_from="2026-11-30",
                date_to="2026-12-01",
                start_local="21:00",
                end_local="09:00",
                raw_phrase="tối nay và sáng mai",
            )
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="AI tự bịa 21:00-09:00.",
    )
    out = svc._enforce_uf1_temporal_guardrails(
        hallucinated,
        current_dt=FROZEN_NOW,
        user_input="Viết báo cáo, hạn 01/12/2026 23:59, trước đó rảnh 21h-23h\ntui rảnh tối nay và sáng mai",
        previous_draft=prev,
        followup_message="tui rảnh tối nay và sáng mai",
    )
    assert out.is_complete is False
    assert len(out.structured_free_windows) == 1
    w = out.structured_free_windows[0]
    assert w.is_ambiguous is True
    assert w.start_local is None
    assert w.end_local is None
    assert w.clarification_hint is not None
    assert "từ mấy giờ đến mấy giờ" in w.clarification_hint.lower()
    assert out.clarification_questions


def test_tc02_i2_blocks_cross_anchor_mixing_on_turn1() -> None:
    """TC-02: Chặn ghép chéo giờ bắt đầu của anchor 1 với giờ kết thúc của anchor 2."""
    svc = _mock_ai_service()
    inp = "Viết báo cáo 4 trang, tối nay 21:00-22:00 và sáng mai 08:00-09:00, hạn 01/12/2026 23:59"
    res = TaskExtractionResult(
        title="Viết báo cáo",
        content=inp,
        scope="4 trang",
        free_time_slots=["khoảng thời gian rảnh"],
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="date_range",
                date_from="2026-11-30",
                date_to="2026-12-01",
                start_local="21:00",
                end_local="09:00",
                raw_phrase="khoảng thời gian rảnh",
            )
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="AI ghép chéo 21:00 từ tối nay và 09:00 từ sáng mai.",
    )
    out = svc._enforce_uf1_temporal_guardrails(
        res,
        current_dt=FROZEN_NOW,
        user_input=inp,
    )
    assert out.is_complete is False
    w = out.structured_free_windows[0]
    assert w.is_ambiguous is True
    assert w.start_local is None
    assert w.end_local is None


def test_tc03_i2_followup_allows_explicit_clock_same_time_and_default() -> None:
    """TC-03: Kiểm soát dương tính cho followup có giờ tường minh, cụm kế thừa giờ cũ, và lịch mặc định."""
    svc = _mock_ai_service()
    prev = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:00",
                end_local="23:00",
                raw_phrase="tối nay 21:00-23:00",
            )
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        summary="Đã có tối nay 21:00-23:00.",
    )

    # 3a. Followup có giờ đồng hồ tường minh trên 2 ngày
    explicit_res = TaskExtractionResult(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:50",
                end_local="23:55",
                raw_phrase="tối nay 21:50-23:55",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local="06:00",
                end_local="08:30",
                raw_phrase="sáng mai 06:00-08:30",
            ),
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="OK",
    )
    out_explicit = svc._enforce_uf1_temporal_guardrails(
        explicit_res,
        current_dt=FROZEN_NOW,
        user_input="tối nay 21:50-23:55 và sáng mai 06:00-08:30",
        previous_draft=prev,
        followup_message="tối nay 21:50-23:55 và sáng mai 06:00-08:30",
    )
    assert out_explicit.is_complete is True
    assert all(not w.is_ambiguous for w in out_explicit.structured_free_windows)

    # 3b. Followup dùng cụm kế thừa "cũng giờ đó"
    inherit_res = TaskExtractionResult(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local="21:00",
                end_local="23:00",
                raw_phrase="ngày mai cũng giờ đó",
            )
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="OK",
    )
    out_inherit = svc._enforce_uf1_temporal_guardrails(
        inherit_res,
        current_dt=FROZEN_NOW,
        user_input="ngày mai cũng giờ đó",
        previous_draft=prev,
        followup_message="ngày mai cũng giờ đó",
    )
    assert out_inherit.is_complete is True
    assert out_inherit.structured_free_windows[0].is_ambiguous is False

    # 3c. Followup dùng lịch mặc định
    default_res = TaskExtractionResult(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="daily",
                start_local="19:30",
                end_local="21:30",
                raw_phrase="lịch mặc định",
            )
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="OK",
    )
    out_default = svc._enforce_uf1_temporal_guardrails(
        default_res,
        current_dt=FROZEN_NOW,
        user_input="dùng lịch mặc định của mình nhé",
        previous_draft=prev,
        followup_message="dùng lịch mặc định của mình nhé",
    )
    assert out_default.is_complete is True
    assert out_default.structured_free_windows[0].is_ambiguous is False


# ==============================================================================
# TC-04 .. TC-05: Lớp 3 _availability_proposal Chống Tràn date_range Xuyên Đêm
# ==============================================================================


@pytest.mark.parametrize("op", ["add", "replace_day"])
def test_tc04_layer3_overnight_date_range_2days_does_not_spill_to_day3(
    op: Literal["add", "replace_day"],
) -> None:
    """TC-04: date_range 2 ngày liên tiếp (30/11..01/12) với 21:00-09:00 KHÔNG được tràn sang 02/12."""
    draft = PlanningDraft(
        draft_id="d-tc04",
        client_draft_id="c-tc04",
        stage="collecting",
        raw_input="test",
        input_source="text",
        summary=TaskSummary(title="Test", can_plan=False),
        summary_revision=1,
        planning_input_revision=1,
    )
    extracted = LLMTaskExtractionPayload(
        title="Test",
        content="Test",
        scope="2 trang",
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="date_range",
                date_from="2026-11-30",
                date_to="2026-12-01",
                start_local="21:00",
                end_local="09:00",
                op=op,
                raw_phrase="tối 30/11 đến sáng 01/12",
            )
        ],
        summary="OK",
    )
    proposed, state = _availability_proposal(extracted, draft, None, "Asia/Ho_Chi_Minh")
    assert state is not None
    _, unresolved = state
    assert unresolved == []
    by_date = {
        ov.date.isoformat(): [(iv.start_local.strftime("%H:%M"), iv.end_local.strftime("%H:%M")) for iv in ov.intervals]
        for ov in proposed.date_overrides
    }
    assert by_date == {
        "2026-11-30": [("21:00", "23:59")],
        "2026-12-01": [("00:00", "09:00")],
    }
    assert "2026-12-02" not in by_date


def test_tc05_layer3_overnight_date_range_3days_clamped_and_specific_date_preserved() -> None:
    """TC-05: date_range >= 3 ngày chặn tràn sau range_end; specific_date xuyên đêm vẫn tách qua hôm sau."""
    draft = PlanningDraft(
        draft_id="d-tc05",
        client_draft_id="c-tc05",
        stage="collecting",
        raw_input="test",
        input_source="text",
        summary=TaskSummary(title="Test", can_plan=False),
        summary_revision=1,
        planning_input_revision=1,
    )
    extracted_3d = LLMTaskExtractionPayload(
        title="Test",
        content="Test",
        scope="2 trang",
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="date_range",
                date_from="2026-11-30",
                date_to="2026-12-02",
                start_local="22:00",
                end_local="06:00",
                op="replace_day",
                raw_phrase="đêm 30/11 đến 02/12",
            )
        ],
        summary="OK",
    )
    proposed_3d, _ = _availability_proposal(extracted_3d, draft, None, "Asia/Ho_Chi_Minh")
    by_date_3d = {
        ov.date.isoformat(): [(iv.start_local.strftime("%H:%M"), iv.end_local.strftime("%H:%M")) for iv in ov.intervals]
        for ov in proposed_3d.date_overrides
    }
    assert by_date_3d == {
        "2026-11-30": [("22:00", "23:59")],
        "2026-12-01": [("00:00", "06:00"), ("22:00", "23:59")],
        "2026-12-02": [("00:00", "06:00"), ("22:00", "23:59")],
    }
    assert "2026-12-03" not in by_date_3d

    # specific_date xuyên đêm vẫn tách sang ngày hôm sau như test_ctx_09
    extracted_sd = LLMTaskExtractionPayload(
        title="Test",
        content="Test",
        scope="2 trang",
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="22:00",
                end_local="01:00",
                raw_phrase="tối 30/11 22h đến 1h sáng",
            )
        ],
        summary="OK",
    )
    proposed_sd, _ = _availability_proposal(extracted_sd, draft, None, "Asia/Ho_Chi_Minh")
    by_date_sd = {
        ov.date.isoformat(): [(iv.start_local.strftime("%H:%M"), iv.end_local.strftime("%H:%M")) for iv in ov.intervals]
        for ov in proposed_sd.date_overrides
    }
    assert by_date_sd == {
        "2026-11-30": [("22:00", "23:59")],
        "2026-12-01": [("00:00", "01:00")],
    }


# ==============================================================================
# TC-06 .. TC-11: Review State Machine trong DraftService (API + DB)
# ==============================================================================


def test_tc06_format_availability_for_review_and_unit_labels() -> None:
    """TC-06 (phần format): Chuẩn T2..CN / DD/MM và chỉ gắn timezone khi khác reference_tz."""
    avail = DraftAvailability(
        timezone="Asia/Ho_Chi_Minh",
        weekly_rules=[
            WeeklyRule(weekday=1, start_local=time(19, 0), end_local=time(21, 0)),
            WeeklyRule(weekday=7, start_local=time(9, 0), end_local=time(11, 0)),
        ],
        date_overrides=[
            DateOverride(
                date=date(2026, 11, 30),
                intervals=[LocalInterval(start_local=time(21, 0), end_local=time(23, 55))],
            ),
            DateOverride(
                date=date(2026, 12, 1),
                intervals=[LocalInterval(start_local=time(6, 0), end_local=time(8, 30))],
            ),
        ],
    )
    same_tz = _format_availability_for_review(avail, reference_tz="Asia/Ho_Chi_Minh")
    assert same_tz == "T2 19:00–21:00; CN 09:00–11:00; 30/11: 21:00–23:55; 01/12: 06:00–08:30"
    assert "Thứ ISO" not in same_tz
    assert "Asia/Ho_Chi_Minh" not in same_tz

    diff_tz = _format_availability_for_review(avail, reference_tz="Asia/Tokyo")
    assert diff_tz.endswith(" (Asia/Ho_Chi_Minh)")


@pytest.mark.asyncio
async def test_tc06_api_review_question_uses_clean_ddmm_format(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """TC-06 (API): Câu hỏi AI_AVAILABILITY_REVIEW_REQUIRED hiển thị DD/MM sạch và bỏ TZ trùng."""
    client = api_env["client"]
    draft = await _create_protected_draft(client)
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="replace",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-11-30",
                        start_local="21:00",
                        end_local="23:55",
                        raw_phrase="tối nay 21:00-23:55",
                    ),
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="06:00",
                        end_local="08:30",
                        raw_phrase="sáng mai 06:00-08:30",
                    ),
                ],
                is_complete=True,
                summary="Đề xuất đổi giờ rảnh.",
            )
        ],
    )
    d1 = await _analyze(
        client,
        draft,
        "Đổi giờ rảnh sang tối nay 21:00-23:55 và sáng mai 06:00-08:30",
    )
    assert d1["summary"]["can_plan"] is False
    issues = [
        i
        for i in d1["summary"]["clarification_issues"]
        if i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
    ]
    assert len(issues) == 1
    q = issues[0]["question"]
    assert "30/11: 21:00–23:55; 01/12: 06:00–08:30" in q
    assert "Thứ ISO" not in q
    assert "(Asia/Ho_Chi_Minh)" not in q


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "keep_phrase",
    ["giữ giờ cũ", "giữ hiện tại", "giữ cái cũ", "để nguyên", "để như cũ"],
)
async def test_tc07_availability_review_keep_old_variants_and_no_false_positive(
    api_env, monkeypatch: pytest.MonkeyPatch, keep_phrase: str
) -> None:
    """TC-07: Các biến thể giữ giờ cũ dọn AI_AVAILABILITY_REVIEW_REQUIRED; không khớp nhầm 'giữ trích dẫn'."""
    assert _UF1_KEEP_CURRENT_RE.search("Thêm ghi chú giữ trích dẫn") is None

    client = api_env["client"]
    draft = await _create_protected_draft(client)
    t1_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="19:00",
                end_local="21:00",
                raw_phrase="tối nay 19:00-21:00",
            )
        ],
        is_complete=True,
        summary="Đề xuất 19:00-21:00.",
    )
    t2_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Giữ giờ cũ.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_payload])

    d1 = await _analyze(client, draft, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    assert any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d1["summary"]["clarification_issues"]
    )

    d2 = await _analyze(client, d1, keep_phrase)
    assert d2["summary"]["can_plan"] is True
    assert not any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d2["summary"]["clarification_issues"]
    )
    ov = d2["summary"]["availability"]["date_overrides"][0]
    assert ov["date"] == "2026-11-30"
    assert ov["intervals"][0]["start_local"][:5] == "09:00"
    assert ov["intervals"][0]["end_local"][:5] == "11:00"


@pytest.mark.asyncio
async def test_tc08_availability_review_accept_proposal_even_when_llm_returns_empty(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """TC-08: User nói 'đồng ý dùng đề xuất' -> áp dụng availability_proposal dù LLM trả windows rỗng."""
    client = api_env["client"]
    draft = await _create_protected_draft(client)
    t1_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="19:00",
                end_local="21:00",
                raw_phrase="tối nay 19:00-21:00",
            )
        ],
        is_complete=True,
        summary="Đề xuất 19:00-21:00.",
    )
    # Turn 2: LLM trả structured_free_windows=[] khi user nhắn ngắn "đồng ý dùng đề xuất"
    t2_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Đồng ý áp dụng giờ mới.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_payload])

    d1 = await _analyze(client, draft, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    assert d1["summary"]["can_plan"] is False

    d2 = await _analyze(client, d1, "đồng ý dùng đề xuất")
    assert d2["summary"]["can_plan"] is True
    assert not any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d2["summary"]["clarification_issues"]
    )
    ov = d2["summary"]["availability"]["date_overrides"][0]
    assert ov["date"] == "2026-11-30"
    assert ov["intervals"][0]["start_local"][:5] == "19:00"
    assert ov["intervals"][0]["end_local"][:5] == "21:00"
    assert d2["summary"]["field_sources"]["availability"]["source"] == "user_confirmed"


@pytest.mark.asyncio
async def test_tc09_availability_review_new_explicit_windows_and_e2e_candidates_feasible(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """TC-09: Nhập thẳng 2 khung giờ rõ ràng để giải quyết review -> confirm-summary -> candidates feasible."""
    client = api_env["client"]
    draft = await _create_protected_draft(client)
    t1_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="19:00",
                end_local="21:00",
                raw_phrase="tối nay 19:00-21:00",
            )
        ],
        is_complete=True,
        summary="Đề xuất 19:00-21:00.",
    )
    t2_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:50",
                end_local="23:55",
                raw_phrase="tối nay 21:50-23:55",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local="06:00",
                end_local="08:30",
                raw_phrase="sáng mai 06:00-08:30",
            ),
        ],
        is_complete=True,
        summary="Đã cập nhật tối nay 21:50-23:55 và sáng mai 06:00-08:30.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_payload], fallback_for_non_uf1=True)

    d1 = await _analyze(client, draft, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    assert d1["summary"]["can_plan"] is False

    # Nhập thẳng 2 khung giờ rõ ràng (không cần nói lại chữ "đổi")
    d2 = await _analyze(client, d1, "tối nay 21:50-23:55 và sáng mai 06:00-08:30")
    assert d2["summary"]["can_plan"] is True
    assert not any(i["blocking"] for i in d2["summary"]["clarification_issues"])
    assert d2["summary"]["field_sources"]["availability"]["source"] == "user_confirmed"
    overrides = {
        ov["date"]: [(iv["start_local"][:5], iv["end_local"][:5]) for iv in ov["intervals"]]
        for ov in d2["summary"]["availability"]["date_overrides"]
    }
    assert overrides == {
        "2026-11-30": [("21:50", "23:55")],
        "2026-12-01": [("06:00", "08:30")],
    }

    confirm_res = await client.post(
        f"/api/v1/drafts/{d2['draft_id']}/confirm-summary",
        headers=_headers(),
        json={"expected_summary_revision": d2["summary_revision"]},
    )
    assert confirm_res.status_code == 200, confirm_res.text

    cand_res = await client.post(
        f"/api/v1/drafts/{d2['draft_id']}/candidates",
        headers=_headers(),
        json={
            "source_summary_revision": d2["summary_revision"],
            "source_planning_input_revision": d2["planning_input_revision"],
        },
    )
    assert cand_res.status_code == 201, cand_res.text
    cand = cand_res.json()["data"]
    assert cand["feasibility"]["status"] == "feasible"
    assert cand["feasibility"]["fully_scheduled"] is True


@pytest.mark.asyncio
async def test_tc10_availability_review_unrelated_message_keeps_blocker(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """TC-10: Nhắn câu không liên quan trong lúc chờ duyệt review phải giữ nguyên AI_AVAILABILITY_REVIEW_REQUIRED."""
    client = api_env["client"]
    draft = await _create_protected_draft(client)
    t1_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="19:00",
                end_local="21:00",
                raw_phrase="tối nay 19:00-21:00",
            )
        ],
        is_complete=True,
        summary="Đề xuất 19:00-21:00.",
    )
    t2_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        extra_requirements=["Giữ trích dẫn"],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Thêm ghi chú giữ trích dẫn.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_payload])

    d1 = await _analyze(client, draft, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    assert any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d1["summary"]["clarification_issues"]
    )

    d2 = await _analyze(client, d1, "Thêm ghi chú giữ trích dẫn")
    assert d2["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d2["summary"]["clarification_issues"]
    )
    ov = d2["summary"]["availability"]["date_overrides"][0]
    assert ov["intervals"][0]["start_local"][:5] == "09:00"


@pytest.mark.asyncio
@pytest.mark.parametrize("resolution", ["explicit_hours", "keep_old"])
async def test_tc11_protected_availability_transitions_to_incomplete_then_resolves_or_keeps_old(
    api_env, monkeypatch: pytest.MonkeyPatch, resolution: str
) -> None:
    """TC-11: Protected availability gặp khung giờ mơ hồ (bị I2 ép ambiguous) phải chuyển sang AI_AVAILABILITY_INCOMPLETE rồi mới xử lý tiếp."""
    client = api_env["client"]
    draft = await _create_protected_draft(client)
    # Turn 1: User đổi giờ rảnh nhưng không ghi số giờ -> LLM bịa date_range 21:00-09:00 -> I2 ép ambiguous
    t1_hallucinated = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="date_range",
                date_from="2026-11-30",
                date_to="2026-12-01",
                start_local="21:00",
                end_local="09:00",
                raw_phrase="tối nay và sáng mai",
            )
        ],
        is_complete=True,
        summary="AI bịa 21:00-09:00.",
    )
    if resolution == "explicit_hours":
        t2_payload = LLMTaskExtractionPayload(
            title="Viết báo cáo tiến độ",
            content="Tổng hợp tiến độ tuần và biểu đồ",
            scope="4 trang báo cáo",
            time_constraint=_tc_default(),
            deadline=TASK_DEADLINE,
            availability_update_mode="merge",
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-11-30",
                    start_local="21:50",
                    end_local="23:55",
                    raw_phrase="tối nay 21:50-23:55",
                ),
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-01",
                    start_local="06:00",
                    end_local="08:30",
                    raw_phrase="sáng mai 06:00-08:30",
                ),
            ],
            is_complete=True,
            summary="Đã bổ sung đủ 2 khung giờ.",
        )
        t2_msg = "tối nay 21:50-23:55 và sáng mai 06:00-08:30"
    else:
        t2_payload = LLMTaskExtractionPayload(
            title="Viết báo cáo tiến độ",
            content="Tổng hợp tiến độ tuần và biểu đồ",
            scope="4 trang báo cáo",
            time_constraint=_tc_default(),
            deadline=TASK_DEADLINE,
            structured_free_windows=[],
            is_complete=True,
            summary="Giữ giờ cũ.",
        )
        t2_msg = "giữ giờ cũ"

    _set_ai_sequence(monkeypatch, [t1_hallucinated, t2_payload])

    d1 = await _analyze(client, draft, "Đổi giờ rảnh, tui rảnh tối nay và sáng mai")
    assert d1["summary"]["can_plan"] is False
    codes1 = {i["code"] for i in d1["summary"]["clarification_issues"]}
    assert "AI_AVAILABILITY_INCOMPLETE" in codes1
    assert "AI_AVAILABILITY_REVIEW_REQUIRED" not in codes1
    # Giờ cũ vẫn được giữ nguyên trong lúc chờ làm rõ
    assert d1["summary"]["availability"]["date_overrides"][0]["intervals"][0]["start_local"][:5] == "09:00"

    d2 = await _analyze(client, d1, t2_msg)
    assert d2["summary"]["can_plan"] is True
    assert not any(i["blocking"] for i in d2["summary"]["clarification_issues"])
    overrides2 = {
        ov["date"]: [(iv["start_local"][:5], iv["end_local"][:5]) for iv in ov["intervals"]]
        for ov in d2["summary"]["availability"]["date_overrides"]
    }
    if resolution == "explicit_hours":
        assert overrides2 == {
            "2026-11-30": [("21:50", "23:55")],
            "2026-12-01": [("06:00", "08:30")],
        }
        assert d2["summary"]["field_sources"]["availability"]["source"] == "user_confirmed"
    else:
        assert overrides2 == {"2026-11-30": [("09:00", "11:00")]}


# ==============================================================================
# TC-12: Kiểm tra Prompt Budget & Quy tắc Cụm Đa Buổi
# ==============================================================================


def test_tc12_uf1_prompts_include_multi_period_rule_and_stay_under_budget() -> None:
    """TC-12: Cả 2 prompt UF1 đều có quy tắc tách cụm đa buổi thiếu giờ và vẫn nằm dưới ngân sách 8,000 ký tự."""
    for prompt in (UF1_EXTRACTION_SYSTEM_PROMPT, UF1_AUDIO_NATIVE_SYSTEM_PROMPT):
        assert "specific_date" in prompt
        assert "date_range" in prompt
        assert "tối nay và sáng mai" in prompt

    compact_schema = json.dumps(
        LLMTaskExtractionPayload.model_json_schema(),
        ensure_ascii=False,
        separators=(",", ":"),
    )
    compact_anchor = json.dumps(
        AIService._build_relative_calendar_anchor(FROZEN_NOW),
        ensure_ascii=False,
        separators=(",", ":"),
    )
    total_chars = len(UF1_EXTRACTION_SYSTEM_PROMPT) + len(compact_schema) + len(compact_anchor)
    assert total_chars < 8000, f"Prompt+schema+anchor budget exceeded: {total_chars}"


# ==============================================================================
# P0 / P1 / P2 Reviewer Findings Verification
# ==============================================================================


@pytest.mark.asyncio
async def test_p0_prev_concrete_cannot_leak_to_new_date_or_date_range_in_followup(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """P0: Cặp giờ cũ ở 30/11 (21:00-23:55) KHÔNG được hợp thức hóa giờ copy sang 01/12 hoặc date_range mới."""
    svc = _mock_ai_service()
    prev = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:00",
                end_local="23:55",
                raw_phrase="tối 30/11 21:00-23:55",
            )
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        summary="Đã có 30/11 21:00-23:55.",
    )
    # Trường hợp 1: LLM tự copy 21:00-23:55 sang ngày mới 2026-12-01
    copied_day = TaskExtractionResult(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:00",
                end_local="23:55",
                raw_phrase="tối nay",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local="21:00",
                end_local="23:55",
                raw_phrase="sáng mai",
            ),
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="Copy giờ cũ sang sáng mai.",
    )
    out_copied = svc._enforce_uf1_temporal_guardrails(
        copied_day,
        current_dt=FROZEN_NOW,
        user_input="tui rảnh tối nay và sáng mai",
        previous_draft=prev,
        followup_message="tui rảnh tối nay và sáng mai",
    )
    assert out_copied.is_complete is False
    assert out_copied.structured_free_windows[1].is_ambiguous is True
    assert out_copied.structured_free_windows[1].start_local is None
    assert out_copied.structured_free_windows[1].end_local is None

    # Trường hợp 2 (qua API): LLM gộp thành date_range(30/11..01/12, 21:00-23:55) -> phải ra AI_AVAILABILITY_INCOMPLETE
    client = api_env["client"]
    draft = await _create_protected_draft(
        client, avail_date="2026-11-30", start_local="21:00", end_local="23:55"
    )
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="replace",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="date_range",
                        date_from="2026-11-30",
                        date_to="2026-12-01",
                        start_local="21:00",
                        end_local="23:55",
                        raw_phrase="tối nay và sáng mai",
                    )
                ],
                is_complete=True,
                summary="Gộp date_range với giờ cũ.",
            )
        ],
    )
    d1 = await _analyze(client, draft, "Đổi giờ rảnh, tui rảnh tối nay và sáng mai")
    assert d1["summary"]["can_plan"] is False
    codes = {i["code"] for i in d1["summary"]["clarification_issues"]}
    assert "AI_AVAILABILITY_INCOMPLETE" in codes
    assert "AI_AVAILABILITY_REVIEW_REQUIRED" not in codes


def test_p1_coord_connector_does_not_ground_hallucinated_clock_hours() -> None:
    """P1: 'tối nay 21:00-22:00 và sáng mai' chỉ kế thừa 21:00-22:00; giờ bịa 08:00-09:00 trên 'sáng mai' phải bị chặn."""
    svc = _mock_ai_service()
    inp = "Viết báo cáo 4 trang, tối nay 21:00-22:00 và sáng mai, hạn 01/12/2026 23:59"
    res = TaskExtractionResult(
        title="Viết báo cáo",
        content=inp,
        scope="4 trang",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:00",
                end_local="22:00",
                raw_phrase="tối nay 21:00-22:00",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local="08:00",
                end_local="09:00",
                raw_phrase="sáng mai",
            ),
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="Bịa 08:00-09:00 cho sáng mai.",
    )
    out = svc._enforce_uf1_temporal_guardrails(res, current_dt=FROZEN_NOW, user_input=inp)
    assert out.is_complete is False
    assert out.structured_free_windows[0].is_ambiguous is False
    w2 = out.structured_free_windows[1]
    assert w2.is_ambiguous is True
    assert w2.start_local is None
    assert w2.end_local is None


@pytest.mark.asyncio
async def test_p1_accept_proposal_with_edit_cue_and_negated_or_unrelated_phrases(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """P1: 'đồng ý đổi giờ rảnh' (dù LLM trả unresolved) vẫn nạp proposal; câu phủ định/ngoài lề giữ nguyên blocker."""
    client = api_env["client"]
    t1_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="19:00",
                end_local="21:00",
                raw_phrase="tối nay 19:00-21:00",
            )
        ],
        is_complete=True,
        summary="Đề xuất 19:00-21:00.",
    )

    # 1. Các câu phủ định / ngoài lề không được chấp nhận đề xuất mới
    assert _user_accepts_review_proposal("đừng sửa theo đề xuất", target_field="availability") is False
    for reject_msg in (
        "không muốn đồng ý",
        "đừng áp dụng đề xuất",
        "áp dụng chuẩn APA cho phần trích dẫn",
    ):
        draft_r = await _create_protected_draft(client)
        t2_reject = LLMTaskExtractionPayload(
            title="Viết báo cáo tiến độ",
            content="Tổng hợp tiến độ tuần và biểu đồ",
            scope="4 trang báo cáo",
            time_constraint=_tc_default(),
            deadline=TASK_DEADLINE,
            structured_free_windows=[],
            is_complete=True,
            summary="Không chấp nhận.",
        )
        _set_ai_sequence(monkeypatch, [t1_payload, t2_reject])
        d1_r = await _analyze(client, draft_r, "Đổi giờ rảnh sang tối nay 19:00-21:00")
        d2_r = await _analyze(client, d1_r, reject_msg)
        assert d2_r["summary"]["can_plan"] is False, f"Sai khi mở khóa với: {reject_msg}"
        assert any(
            i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
            for i in d2_r["summary"]["clarification_issues"]
        )
        assert d2_r["summary"]["availability"]["date_overrides"][0]["intervals"][0]["start_local"][:5] == "09:00"

    # "đừng sửa theo đề xuất" -> giữ giờ cũ (09:00-11:00), tuyệt đối không nạp 19:00-21:00
    draft_stop = await _create_protected_draft(client)
    t2_stop = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Giữ giờ cũ.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_stop])
    d1_stop = await _analyze(client, draft_stop, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    d2_stop = await _analyze(client, d1_stop, "đừng sửa theo đề xuất")
    assert d2_stop["summary"]["can_plan"] is True
    assert d2_stop["summary"]["availability"]["date_overrides"][0]["intervals"][0]["start_local"][:5] == "09:00"

    # 2. "đồng ý đổi giờ rảnh" (chứa edit cue nhưng không có giờ mới) vẫn nạp proposal kể cả khi LLM trả unresolved
    draft_a = await _create_protected_draft(client)
    t2_unresolved = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local=None,
                end_local=None,
                is_ambiguous=True,
                raw_phrase="đổi giờ rảnh",
            )
        ],
        is_complete=False,
        summary="LLM trả nhầm unresolved.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_unresolved])
    d1_a = await _analyze(client, draft_a, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    d2_a = await _analyze(client, d1_a, "đồng ý đổi giờ rảnh")
    assert d2_a["summary"]["can_plan"] is True
    assert not any(i["blocking"] for i in d2_a["summary"]["clarification_issues"])
    assert d2_a["summary"]["availability"]["date_overrides"][0]["intervals"][0]["start_local"][:5] == "19:00"
    assert d2_a["summary"]["field_sources"]["availability"]["source"] == "user_confirmed"


@pytest.mark.asyncio
async def test_p2_reenter_old_hours_closes_availability_review(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """P2: Nhập lại chính xác giờ cũ khi đang mở AI_AVAILABILITY_REVIEW_REQUIRED sẽ đóng luôn blocker."""
    client = api_env["client"]
    draft = await _create_protected_draft(
        client, avail_date="2026-11-30", start_local="21:00", end_local="23:55"
    )
    t1_payload = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="19:00",
                end_local="21:00",
                raw_phrase="tối nay 19:00-21:00",
            )
        ],
        is_complete=True,
        summary="Đề xuất 19:00-21:00.",
    )
    t2_reenter_old = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local="21:00",
                end_local="23:55",
                raw_phrase="tối nay 21:00-23:55",
            )
        ],
        is_complete=True,
        summary="Giữ lại 21:00-23:55.",
    )
    _set_ai_sequence(monkeypatch, [t1_payload, t2_reenter_old])

    d1 = await _analyze(client, draft, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    assert d1["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d1["summary"]["clarification_issues"]
    )

    d2 = await _analyze(client, d1, "tối nay 21:00-23:55")
    assert d2["summary"]["can_plan"] is True
    assert not any(
        i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
        for i in d2["summary"]["clarification_issues"]
    )
    assert d2["summary"]["field_sources"]["availability"]["source"] == "user_confirmed"


@pytest.mark.asyncio
async def test_p2_time_and_field_review_accept_new_value_and_unrelated(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """P2: Nhất quán cho AI_TIME_REVIEW_REQUIRED & AI_FIELD_REVIEW_REQUIRED (ngoài lề giữ blocker; đồng ý/giá trị mới đóng blocker)."""
    client = api_env["client"]
    proposed_dl = datetime(2026, 12, 2, 22, 0, tzinfo=VN_TZ)
    explicit_dl = datetime(2026, 12, 3, 22, 0, tzinfo=VN_TZ)

    # 1. AI_TIME_REVIEW_REQUIRED: ngoài lề giữ blocker -> "đồng ý" nạp time_constraint_proposal
    draft_t = await _create_protected_draft(client)
    t1_tc = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=ExtractedTimeConstraint(
            kind="deadline",
            start_at=TASK_START,
            deadline_at=proposed_dl,
            input_timezone="Asia/Ho_Chi_Minh",
        ),
        deadline=proposed_dl,
        structured_free_windows=[],
        is_complete=True,
        summary="Đề xuất hạn 02/12.",
    )
    t2_tc_unrelated = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        extra_requirements=["Giữ trích dẫn"],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Thêm ghi chú.",
    )
    t3_tc_accept = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Đồng ý hạn mới.",
    )
    _set_ai_sequence(monkeypatch, [t1_tc, t2_tc_unrelated, t3_tc_accept])

    dt1 = await _analyze(client, draft_t, "Đổi hạn chót sang 22:00 ngày 02/12/2026")
    assert dt1["summary"]["can_plan"] is False
    assert any(i["code"] == "AI_TIME_REVIEW_REQUIRED" for i in dt1["summary"]["clarification_issues"])

    dt2 = await _analyze(client, dt1, "Thêm ghi chú giữ trích dẫn")
    assert dt2["summary"]["can_plan"] is False
    assert any(i["code"] == "AI_TIME_REVIEW_REQUIRED" for i in dt2["summary"]["clarification_issues"])

    dt3 = await _analyze(client, dt2, "đồng ý")
    assert dt3["summary"]["can_plan"] is True
    assert not any(i["blocking"] for i in dt3["summary"]["clarification_issues"])
    assert datetime.fromisoformat(dt3["summary"]["time_constraint"]["deadline_at"]) == proposed_dl

    # 2. AI_TIME_REVIEW_REQUIRED: nhập giá trị mới cụ thể -> đóng blocker ngay với user_confirmed
    draft_t2 = await _create_protected_draft(client)
    t2_tc_new = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=ExtractedTimeConstraint(
            kind="deadline",
            start_at=TASK_START,
            deadline_at=explicit_dl,
            input_timezone="Asia/Ho_Chi_Minh",
        ),
        deadline=explicit_dl,
        structured_free_windows=[],
        is_complete=True,
        summary="Cập nhật hạn 03/12.",
    )
    _set_ai_sequence(monkeypatch, [t1_tc, t2_tc_new])
    dn1 = await _analyze(client, draft_t2, "Đổi hạn chót sang 22:00 ngày 02/12/2026")
    dn2 = await _analyze(client, dn1, "22:00 ngày 03/12/2026")
    assert dn2["summary"]["can_plan"] is True
    assert datetime.fromisoformat(dn2["summary"]["time_constraint"]["deadline_at"]) == explicit_dl
    assert dn2["summary"]["field_sources"]["time_constraint"]["source"] == "user_confirmed"

    # 3. AI_FIELD_REVIEW_REQUIRED(scope): ngoài lề giữ blocker -> nhập "6 trang" đóng blocker
    draft_f = await _create_protected_draft(client)
    f1_scope = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="12 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Đề xuất 12 trang.",
    )
    f2_unrelated = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="12 trang báo cáo",
        extra_requirements=["Giữ trích dẫn"],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Thêm ghi chú.",
    )
    f3_new_scope = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="6 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Chốt 6 trang.",
    )
    _set_ai_sequence(monkeypatch, [f1_scope, f2_unrelated, f3_new_scope])

    df1 = await _analyze(client, draft_f, "Đổi phạm vi sang 12 trang nhé")
    assert df1["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_FIELD_REVIEW_REQUIRED" and i["field_path"] == "scope"
        for i in df1["summary"]["clarification_issues"]
    )

    df2 = await _analyze(client, df1, "Thêm ghi chú giữ trích dẫn")
    assert df2["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_FIELD_REVIEW_REQUIRED" and i["field_path"] == "scope"
        for i in df2["summary"]["clarification_issues"]
    )

    df3 = await _analyze(client, df2, "6 trang")
    assert df3["summary"]["can_plan"] is True
    assert df3["summary"]["scope"] == "6 trang báo cáo"
    assert df3["summary"]["field_sources"]["scope"]["source"] == "user_confirmed"

    # 4. AI_FIELD_REVIEW_REQUIRED(title): "đồng ý" ưu tiên nạp field_proposals["title"] ("Quản lý hợp đồng")
    # ngay cả khi LLM Turn 2 trả chuỗi khác có chứa token "đồng" ("Hợp đồng khác").
    draft_title = await _create_protected_draft(client)
    t1_title = LLMTaskExtractionPayload(
        title="Quản lý hợp đồng",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Đề xuất tiêu đề Quản lý hợp đồng.",
    )
    t2_title_accept = LLMTaskExtractionPayload(
        title="Hợp đồng khác",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        structured_free_windows=[],
        is_complete=True,
        summary="Đồng ý đề xuất.",
    )
    _set_ai_sequence(monkeypatch, [t1_title, t2_title_accept])
    dtl1 = await _analyze(client, draft_title, "Đổi tiêu đề sang Quản lý hợp đồng")
    assert any(
        i["code"] == "AI_FIELD_REVIEW_REQUIRED" and i["field_path"] == "title"
        for i in dtl1["summary"]["clarification_issues"]
    )
    dtl2 = await _analyze(client, dtl1, "đồng ý")
    assert dtl2["summary"]["can_plan"] is True
    assert dtl2["summary"]["title"] == "Quản lý hợp đồng"
    assert dtl2["summary"]["field_sources"]["title"]["source"] == "user_confirmed"


@pytest.mark.asyncio
async def test_live_scenario1b_keep_original_clears_echoed_incomplete_question_and_issue(
    api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Live Smoke 1B: LLM thật lặp lại câu hỏi/issue AI_AVAILABILITY_INCOMPLETE ở lượt 'giữ nguyên' vẫn phải can_plan=True và giữ 21:00–23:55."""
    client = api_env["client"]
    draft = await _create_protected_draft(
        client, avail_date="2026-11-30", start_local="21:00", end_local="23:55"
    )
    t1_ambiguous = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="replace",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-11-30",
                start_local=None,
                end_local=None,
                is_ambiguous=True,
                raw_phrase="tui rảnh tối nay",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local=None,
                end_local=None,
                is_ambiguous=True,
                raw_phrase="sáng mai",
            ),
        ],
        is_complete=False,
        summary="Cần làm rõ giờ.",
    )
    # Turn 2: Mô phỏng Gemini thật vẫn lặp lại câu hỏi & issue cũ khi user nhắn "giữ nguyên"
    echoed_q = "Bạn làm rõ ngày và giờ bắt đầu–kết thúc cho: tui rảnh tối nay; sáng mai"
    t2_echoed_keep = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần và biểu đồ",
        scope="4 trang báo cáo",
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        availability_update_mode="merge",
        structured_free_windows=[],
        is_complete=False,
        summary="Giữ nguyên giờ cũ.",
        clarification_questions=[echoed_q],
        clarification_issues=[
            {
                "code": "AI_AVAILABILITY_INCOMPLETE",
                "field_path": "availability",
                "message": "Một số khung giờ rảnh chưa đủ ngày/giờ hợp lệ.",
                "question": echoed_q,
                "blocking": True,
            }
        ],
    )
    _set_ai_sequence(monkeypatch, [t1_ambiguous, t2_echoed_keep])

    d1 = await _analyze(client, draft, "tui rảnh tối nay và sáng mai")
    assert d1["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_AVAILABILITY_INCOMPLETE"
        for i in d1["summary"]["clarification_issues"]
    )

    d2 = await _analyze(client, d1, "giữ nguyên")
    assert d2["summary"]["can_plan"] is True
    assert d2["summary"]["clarification_issues"] == []
    ov = d2["summary"]["availability"]["date_overrides"][0]
    assert ov["date"] == "2026-11-30"
    assert ov["intervals"][0]["start_local"][:5] == "21:00"
    assert ov["intervals"][0]["end_local"][:5] == "23:55"

    # Kiểm tra confirm-summary thành công 200 OK sau "giữ nguyên"
    confirm_res = await client.post(
        f"/api/v1/drafts/{d2['draft_id']}/confirm-summary",
        headers=_headers(),
        json={"expected_summary_revision": d2["summary_revision"]},
    )
    assert confirm_res.status_code == 200, confirm_res.text

    # Kiểm tra câu hỏi AI_AVAILABILITY_REVIEW_REQUIRED không có khoảng trắng thừa ở cuối khi field_review_notes rỗng
    draft_trim = await _create_protected_draft(client)
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="replace",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-11-30",
                        start_local="19:00",
                        end_local="21:00",
                        raw_phrase="tối nay 19:00-21:00",
                    )
                ],
                is_complete=True,
                summary="Đề xuất 19:00-21:00.",
            )
        ],
    )
    d_trim = await _analyze(client, draft_trim, "Đổi giờ rảnh sang tối nay 19:00-21:00")
    rev_q = next(
        i["question"]
        for i in d_trim["summary"]["clarification_issues"]
        if i["code"] == "AI_AVAILABILITY_REVIEW_REQUIRED"
    )
    assert rev_q == rev_q.rstrip()


# ==============================================================================
# Regression: EXT-06, EXT-01, EXT-02, EXT-05 (Real-LLM Adversarial Findings)
# ==============================================================================


@pytest.mark.asyncio
async def test_ext06_availability_proposal_preserved_across_negated_and_unrelated_turns(
    api_env: dict[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """EXT-06: Đề xuất availability_proposal không bị xóa khi user từ chối/nhắn ngoài lề trước lúc đồng ý."""
    client: httpx.AsyncClient = api_env["client"]
    draft = await _create_protected_draft(
        client, avail_date="2026-12-01", start_local="21:00", end_local="23:55"
    )
    _set_ai_sequence(
        monkeypatch,
        [
            # Turn 1: đề xuất giờ mới 19:00-21:00 -> AI_AVAILABILITY_REVIEW_REQUIRED
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="replace",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="19:00",
                        end_local="21:00",
                        op="replace_day",
                        raw_phrase="đổi giờ rảnh sang tối mai 19:00-21:00",
                    )
                ],
                is_complete=True,
                summary="Đề xuất 19:00-21:00.",
            ),
            # Turn 2: "không muốn đồng ý" -> AI giữ khung cũ 21:00-23:55; availability_proposal PHẢI còn nguyên
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="merge",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="21:00",
                        end_local="23:55",
                        raw_phrase="2026-12-01: 21:00–23:55",
                    )
                ],
                is_complete=False,
                summary="Giữ blocker review.",
            ),
            # Turn 3: thêm yêu cầu ngoài lề "áp dụng chuẩn APA cho phần trích dẫn" -> blocker vẫn còn nguyên
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                extra_requirements=["áp dụng chuẩn APA cho phần trích dẫn"],
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="merge",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="21:00",
                        end_local="23:55",
                        raw_phrase="2026-12-01: 21:00–23:55",
                    )
                ],
                is_complete=False,
                summary="Thêm yêu cầu APA.",
            ),
            # Turn 4: "đồng ý dùng giờ mới" -> LLM đôi khi trả ambiguous nhưng state machine nạp proposal cũ
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                availability_update_mode="replace",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        raw_phrase="01/12: 19:00–21:00",
                        is_ambiguous=True,
                    )
                ],
                is_complete=False,
                summary="Chốt đề xuất giờ mới.",
            ),
        ],
    )

    d1 = await _analyze(client, draft, "đổi giờ rảnh sang tối mai 19:00-21:00")
    assert d1["summary"]["can_plan"] is False
    assert [i["code"] for i in d1["summary"]["clarification_issues"]] == [
        "AI_AVAILABILITY_REVIEW_REQUIRED"
    ]

    d2 = await _analyze(client, d1, "không muốn đồng ý")
    assert d2["summary"]["can_plan"] is False
    assert [i["code"] for i in d2["summary"]["clarification_issues"]] == [
        "AI_AVAILABILITY_REVIEW_REQUIRED"
    ]

    d3 = await _analyze(client, d2, "áp dụng chuẩn APA cho phần trích dẫn")
    assert d3["summary"]["can_plan"] is False
    assert [i["code"] for i in d3["summary"]["clarification_issues"]] == [
        "AI_AVAILABILITY_REVIEW_REQUIRED"
    ]

    d4 = await _analyze(client, d3, "đồng ý dùng giờ mới")
    assert d4["summary"]["can_plan"] is True
    assert d4["summary"]["clarification_issues"] == []
    ivs = d4["summary"]["availability"]["date_overrides"][0]["intervals"]
    assert ivs == [{"start_local": "19:00:00", "end_local": "21:00:00"}]


@pytest.mark.asyncio
async def test_ext01_ambiguous_time_on_free_windows_deduped_and_cleared_on_keep(
    api_env: dict[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """EXT-01: AI_AMBIGUOUS_TIME trên structured_free_windows được gộp và xóa khi user 'giữ nguyên'; issue deadline giữ nguyên."""
    client: httpx.AsyncClient = api_env["client"]
    draft = await _create_protected_draft(
        client, avail_date="2026-12-01", start_local="21:00", end_local="23:55"
    )
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        raw_phrase="tối mai",
                        is_ambiguous=True,
                    ),
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-02",
                        raw_phrase="sáng mốt",
                        is_ambiguous=True,
                    ),
                ],
                clarification_issues=[
                    ClarificationIssue(
                        code="AMBIGUOUS_TIME",
                        field_path="structured_free_windows",
                        message="Thời gian rảnh vào tối mai và sáng mốt chưa có giờ cụ thể.",
                        question="Bạn có thể cho mình biết cụ thể từ mấy giờ đến mấy giờ vào tối mai và sáng mốt bạn rảnh không?",
                        blocking=True,
                    )
                ],
                is_complete=False,
                summary="Cần làm rõ tối mai và sáng mốt.",
            ),
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="21:00",
                        end_local="23:55",
                        raw_phrase="2026-12-01: 21:00–23:55",
                    )
                ],
                clarification_issues=[
                    ClarificationIssue(
                        code="AMBIGUOUS_TIME",
                        field_path="structured_free_windows",
                        message="Thời gian rảnh vào tối mai và sáng mốt chưa có giờ cụ thể.",
                        question="Bạn có thể cho mình biết cụ thể từ mấy giờ đến mấy giờ vào tối mai và sáng mốt bạn rảnh không?",
                        blocking=True,
                    )
                ],
                is_complete=False,
                summary="Echo AMBIGUOUS_TIME khi giữ nguyên.",
            ),
        ],
    )

    d1 = await _analyze(client, draft, "tui rảnh tối mai và sáng mốt")
    assert d1["summary"]["can_plan"] is False
    assert [i["code"] for i in d1["summary"]["clarification_issues"]] == [
        "AI_AVAILABILITY_INCOMPLETE"
    ]

    d2 = await _analyze(client, d1, "giữ nguyên")
    assert d2["summary"]["can_plan"] is True
    assert d2["summary"]["clarification_issues"] == []
    confirm_res = await client.post(
        f"/api/v1/drafts/{d2['draft_id']}/confirm-summary",
        headers=_headers(),
        json={"expected_summary_revision": d2["summary_revision"]},
    )
    assert confirm_res.status_code == 200, confirm_res.text

    # Đảm bảo issue AI_AMBIGUOUS_TIME gắn trên time_constraint KHÔNG bị xóa nhầm
    assert (
        draft_service_module._is_availability_clarification_issue(
            ClarificationIssue(
                code="AI_AMBIGUOUS_TIME",
                field_path="time_constraint",
                message="Mốc hạn chót cần xác nhận rõ AM/PM.",
                question="Hạn chót là 9 giờ sáng hay 9 giờ tối?",
                blocking=True,
            )
        )
        is False
    )
    tc_pending_res = await client.post(
        "/api/v1/drafts",
        headers=_headers(),
        json={
            "client_draft_id": uuid4().hex,
            "input_source": "text",
            "raw_input": "Viết báo cáo tiến độ tuần",
            "summary": {
                "title": "Viết báo cáo tiến độ",
                "description": "Tổng hợp tiến độ tuần và biểu đồ",
                "scope": "4 trang báo cáo",
                "availability": {
                    "timezone": "Asia/Ho_Chi_Minh",
                    "weekly_rules": [],
                    "date_overrides": [
                        {
                            "date": "2026-12-01",
                            "intervals": [{"start_local": "21:00", "end_local": "23:55"}],
                        }
                    ],
                },
            },
        },
    )
    assert tc_pending_res.status_code == 201, tc_pending_res.text
    draft_tc = tc_pending_res.json()["data"]
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần và biểu đồ",
                scope="4 trang báo cáo",
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="21:00",
                        end_local="23:55",
                        raw_phrase="2026-12-01: 21:00–23:55",
                    )
                ],
                clarification_issues=[
                    ClarificationIssue(
                        code="AMBIGUOUS_TIME",
                        field_path="time_constraint",
                        message="Mốc hạn chót cần xác nhận rõ AM/PM.",
                        question="Hạn chót là 9 giờ sáng hay 9 giờ tối?",
                        blocking=True,
                    )
                ],
                is_complete=False,
                summary="Cần rõ hạn chót.",
            )
        ],
    )
    d_tc = await _analyze(client, draft_tc, "lưu ý hạn chót lúc 9 giờ")
    assert d_tc["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_AMBIGUOUS_TIME" and i["field_path"] == "time_constraint"
        for i in d_tc["summary"]["clarification_issues"]
    )


def test_ext02_prevents_deictic_date_shift_across_anchors_and_abandoned_filter() -> None:
    """EXT-02: Cửa sổ carryover 'tối mai 20:00-22:00' không bị đẩy sang d2 khi followup là 'sáng mốt 06:00-08:30'."""
    svc = _mock_ai_service()
    prev = LLMTaskExtractionPayload(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-01",
                start_local="20:00",
                end_local="22:00",
                op="replace_day",
                raw_phrase="tối mai 20:00-22:00",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-02",
                op="add",
                raw_phrase="sáng mốt",
                is_ambiguous=True,
            ),
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        summary="Turn 1 giữ tối mai 20:00-22:00.",
    )
    # Mô phỏng trường hợp xấu nhất của EXT-02: LLM đánh dấu nhầm date='2026-12-02' cho 'tối mai 20:00-22:00'
    # đồng thời đưa 'tối mai 20h-22h' vào abandoned_phrases khiến anchor tương ứng bị lọc khỏi anchors.
    bad_result = TaskExtractionResult(
        title="Viết báo cáo tiến độ",
        content="Tổng hợp tiến độ tuần",
        scope="4 trang báo cáo",
        abandoned_phrases=["đổi giờ rảnh sang tối mai 20h-22h"],
        structured_free_windows=[
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-02",
                start_local="20:00",
                end_local="22:00",
                op="replace_day",
                raw_phrase="tối mai 20:00-22:00",
            ),
            ExtractedFreeWindowSchema(
                kind="specific_date",
                date="2026-12-02",
                start_local="06:00",
                end_local="08:30",
                op="add",
                raw_phrase="sáng mốt 06:00-08:30",
            ),
        ],
        time_constraint=_tc_default(),
        deadline=TASK_DEADLINE,
        is_complete=True,
        summary="Đã đủ 2 khung giờ.",
    )
    out = svc._enforce_uf1_temporal_guardrails(
        bad_result,
        current_dt=FROZEN_NOW,
        user_input="Viết báo cáo 4 trang, hạn 02/12 12:00\nđổi giờ rảnh sang tối mai 20h-22h và sáng mốt\nsáng mốt 06:00-08:30",
        previous_draft=prev,
        followup_message="sáng mốt 06:00-08:30",
    )
    dates_by_phrase = {w.raw_phrase: w.date for w in out.structured_free_windows}
    assert dates_by_phrase["tối mai 20:00-22:00"] == "2026-12-01"
    assert dates_by_phrase["sáng mốt 06:00-08:30"] == "2026-12-02"


@pytest.mark.asyncio
async def test_ext05_filters_redundant_quantity_with_format_while_keeping_pure_format_question(
    api_env: dict[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """EXT-05: Lọc câu hỏi thừa 'mấy bài và định dạng' khi đã có '2 bài tập', nhưng giữ câu hỏi thuần định dạng PDF/Word."""
    client: httpx.AsyncClient = api_env["client"]
    draft1 = await _create_protected_draft(
        client, avail_date="2026-12-01", start_local="08:00", end_local="11:30"
    )
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Làm 2 bài tập",
                content="Hoàn thành 2 bài tập được giao",
                scope="2 bài tập",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="08:00",
                        end_local="11:30",
                        raw_phrase="ngày mai 08:00-11:30",
                    )
                ],
                clarification_questions=[
                    "Bạn ơi, mình cần làm mấy bài và định dạng cụ thể ra sao (ví dụ: 2 bài tập viết, 2 bài trắc nghiệm...) để mình chuẩn bị kỹ hơn nhé?"
                ],
                is_complete=False,
                summary="Cần hỏi thêm phạm vi.",
            ),
        ],
    )
    res1 = await _analyze(client, draft1, "Làm 2 bài tập")
    assert res1["summary"]["can_plan"] is True
    assert res1["summary"]["clarification_issues"] == []

    # Câu hỏi thuần định dạng KHÔNG nhắc số lượng thừa ("Bạn cần nộp định dạng PDF hay Word?") vẫn phải được giữ
    draft2 = await _create_protected_draft(
        client, avail_date="2026-12-01", start_local="08:00", end_local="11:30"
    )
    _set_ai_sequence(
        monkeypatch,
        [
            LLMTaskExtractionPayload(
                title="Viết báo cáo tiến độ",
                content="Tổng hợp tiến độ tuần",
                scope="4 trang báo cáo",
                time_constraint=_tc_default(),
                deadline=TASK_DEADLINE,
                structured_free_windows=[
                    ExtractedFreeWindowSchema(
                        kind="specific_date",
                        date="2026-12-01",
                        start_local="08:00",
                        end_local="11:30",
                        raw_phrase="2026-12-01: 08:00–11:30",
                    )
                ],
                clarification_questions=["Bạn cần nộp định dạng PDF hay Word?"],
                is_complete=False,
                summary="Hỏi định dạng nộp bài.",
            ),
        ],
    )
    res2 = await _analyze(client, draft2, "bổ sung yêu cầu định dạng")
    assert res2["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_CLARIFICATION" and i["question"] == "Bạn cần nộp định dạng PDF hay Word?"
        for i in res2["summary"]["clarification_issues"]
    )


@pytest.mark.asyncio
async def test_ca_d_to_ca_c_re_echoed_proposal_under_negated_unrelated_followup_preserves_review_and_accepts(
    api_env: dict[str, Any], monkeypatch: pytest.MonkeyPatch
) -> None:
    """Ca D->C: Turn 2 phủ định/ngoài lề dù LLM lặp lại giờ lượt 1 bị I2 đánh ambiguity vẫn phải giữ nguyên AI_AVAILABILITY_REVIEW_REQUIRED + availability_proposal để Turn 3 chốt được."""
    client: httpx.AsyncClient = api_env["client"]
    deadline_0412 = datetime(2026, 12, 4, 12, 0, tzinfo=VN_TZ)
    tc_0412 = ExtractedTimeConstraint(
        kind="deadline",
        start_at=TASK_START,
        deadline_at=deadline_0412,
        input_timezone="Asia/Ho_Chi_Minh",
    )
    created = await client.post(
        "/api/v1/drafts",
        headers=_headers(),
        json={
            "client_draft_id": uuid4().hex,
            "input_source": "text",
            "raw_input": "Làm slide thuyết trình",
            "summary": {
                "title": "Làm slide thuyết trình",
                "description": "Chuẩn bị slide thuyết trình",
                "scope": "5 slide tóm tắt",
                "time_constraint": {
                    "kind": "deadline",
                    "start_at": TASK_START.isoformat(),
                    "deadline_at": deadline_0412.isoformat(),
                    "input_timezone": "Asia/Ho_Chi_Minh",
                },
                "availability": {
                    "timezone": "Asia/Ho_Chi_Minh",
                    "weekly_rules": [],
                    "date_overrides": [
                        {
                            "date": "2026-12-02",
                            "intervals": [{"start_local": "18:00", "end_local": "21:00"}],
                        }
                    ],
                },
            },
        },
    )
    assert created.status_code == 201, created.text
    draft = created.json()["data"]

    async def _real_guardrail_hedged(**kwargs: Any) -> tuple[Any, str]:
        return _queue.pop(0), "tier_1_gemini"

    _queue = [
        # Turn 1: đề xuất 03/12 06:00-08:30 -> AI_AVAILABILITY_REVIEW_REQUIRED
        LLMTaskExtractionPayload(
            title="Làm slide thuyết trình",
            content="Chuẩn bị slide thuyết trình",
            scope="5 slide tóm tắt",
            time_constraint=tc_0412,
            deadline=deadline_0412,
            availability_update_mode="replace",
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-03",
                    start_local="06:00",
                    end_local="08:30",
                    op="replace_day",
                    raw_phrase="đổi giờ rảnh sang 03/12 06:00-08:30",
                )
            ],
            is_complete=True,
            summary="Đề xuất đổi sang 03/12 06:00-08:30.",
        ),
        # Turn 2: Ca D phủ định + yêu cầu ngoài lề -> LLM lặp lại đúng 03/12 06:00-08:30 (không nằm trong followup -> I2 đánh ambiguous)
        LLMTaskExtractionPayload(
            title="Làm slide thuyết trình",
            content="Chuẩn bị slide thuyết trình",
            scope="5 slide tóm tắt",
            extra_requirements=["Áp dụng chuẩn APA cho phần trích dẫn"],
            time_constraint=tc_0412,
            deadline=deadline_0412,
            availability_update_mode="replace",
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-03",
                    start_local="06:00",
                    end_local="08:30",
                    op="replace_day",
                    raw_phrase="đổi giờ rảnh sang 03/12 06:00-08:30",
                )
            ],
            is_complete=False,
            summary="Giữ đề xuất giờ cũ.",
        ),
        # Turn 3: Ca C đồng ý sửa theo đề xuất -> LLM trả ambiguous nhưng proposal vẫn còn để chốt
        LLMTaskExtractionPayload(
            title="Làm slide thuyết trình",
            content="Chuẩn bị slide thuyết trình",
            scope="5 slide tóm tắt",
            extra_requirements=["Áp dụng chuẩn APA cho phần trích dẫn"],
            time_constraint=tc_0412,
            deadline=deadline_0412,
            availability_update_mode="replace",
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-03",
                    raw_phrase="03/12: 06:00–08:30",
                    is_ambiguous=True,
                )
            ],
            is_complete=False,
            summary="Chốt theo đề xuất.",
        ),
    ]
    monkeypatch.setattr(ai_service, "_execute_hedged_structured", _real_guardrail_hedged)

    d1 = await _analyze(
        client, draft, "5 slide tóm tắt, hạn 12:00 ngày 04/12, đổi giờ rảnh sang 03/12 06:00-08:30"
    )
    assert d1["summary"]["can_plan"] is False
    assert [i["code"] for i in d1["summary"]["clarification_issues"]] == [
        "AI_AVAILABILITY_REVIEW_REQUIRED"
    ]

    d2 = await _analyze(client, d1, "không muốn đồng ý, áp dụng chuẩn APA cho phần trích dẫn")
    assert d2["summary"]["can_plan"] is False
    assert [i["code"] for i in d2["summary"]["clarification_issues"]] == [
        "AI_AVAILABILITY_REVIEW_REQUIRED"
    ]
    assert "Áp dụng chuẩn APA cho phần trích dẫn" in d2["summary"]["extra_requirements"]
    assert d2["summary"]["availability"]["date_overrides"][0]["date"] == "2026-12-02"
    assert d2["summary"]["availability"]["date_overrides"][0]["intervals"] == [
        {"start_local": "18:00:00", "end_local": "21:00:00"}
    ]

    d3 = await _analyze(client, d2, "đồng ý sửa theo đề xuất")
    assert d3["summary"]["can_plan"] is True
    assert d3["summary"]["clarification_issues"] == []
    assert d3["summary"]["availability"]["date_overrides"] == [
        {
            "date": "2026-12-03",
            "intervals": [{"start_local": "06:00:00", "end_local": "08:30:00"}],
        }
    ]

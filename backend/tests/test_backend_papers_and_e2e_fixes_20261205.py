"""Bộ kiểm thử 22 ca hồi quy cho đợt nâng cấp Backend theo 20 bài báo ADHD-I (UF2), vá lỗi E2E Vsmart Joy 4 (BP-01..BP-08), bản vá PR của đồng đội và kiểm toán PR."""

from __future__ import annotations

import json
import re
from datetime import datetime, timedelta
from typing import Any
from unittest.mock import AsyncMock, patch
from uuid import UUID, uuid4
from zoneinfo import ZoneInfo

import httpx
import pytest
import pytest_asyncio
from fastapi import FastAPI, Request
from sqlalchemy.ext.asyncio import AsyncSession

import app.services.ai_service as ai_service_module
import app.services.draft_service as draft_service_module
import app.services.plan_service as plan_service_module
from app.api.deps import get_current_user, get_db
from app.api.v1.router import api_router
from app.core.config import Settings
from app.core.database import make_engine, session_factory
from app.core.errors import register_exception_handlers
from app.models import Base, User, UserPreference
from app.models.calendar import CalendarConnection, PlanningContext
from app.models.planning import PlanningDraft
from app.models.planning import ScheduleVersion as ScheduleVersionRow
from app.models.session import Session as SessionRow
from app.models.settings import AdaptationSuggestion
from app.models.settings import Availability as AvailabilityRow
from app.models.step import Step as StepRow
from app.models.task import Task as TaskRow
from app.schemas.availability import DateOverride, DraftAvailability, LocalInterval
from app.schemas.common import ClarificationIssue, TimeConstraint
from app.schemas.draft import TaskSummary
from app.schemas.reschedule import ProposalFeasibilityData as FeasibilityData
from app.schemas.schedule import RescheduleEmpatheticResult
from app.schemas.task import (
    ExtractedFreeWindowSchema,
    ExtractedTimeConstraint,
    LLMTaskExtractionPayload,
    SplitSessionInputItem,
    TaskExtractionResult,
)
from app.schemas.user import CurrentUser
from app.services import reschedule_service, settings_service
from app.services.ai_service import (
    UF1_AUDIO_NATIVE_SYSTEM_PROMPT,
    UF1_EXTRACTION_SYSTEM_PROMPT,
    UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT,
    UF2_DECOMPOSITION_SYSTEM_PROMPT,
    UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT,
    AIService,
)

VN_TZ = ZoneInfo("Asia/Ho_Chi_Minh")
FROZEN_NOW = datetime(2026, 11, 30, 8, 0, tzinfo=VN_TZ)
TASK_START = FROZEN_NOW
TASK_DEADLINE = datetime(2026, 12, 1, 23, 59, tzinfo=VN_TZ)


class _FrozenDatetime(datetime):
    @classmethod
    def now(cls, tz: Any = None) -> Any:  # type: ignore[override]
        if tz is None:
            return FROZEN_NOW.replace(tzinfo=None)
        return FROZEN_NOW.astimezone(tz)


def _headers(key: str | None = None) -> dict[str, str]:
    return {"Idempotency-Key": key or uuid4().hex}


def _mock_ai() -> AIService:
    return AIService(
        app_settings=Settings(
            _env_file=None,
            GEMINI_API_KEY="AIzaSyMockTestKey",
            GROQ_API_KEY="gsk_MockTestKey",
            GOOGLE_CREDENTIALS_PATH="",
        )
    )


def _inline_avail(date_str: str = "2026-12-01") -> dict[str, Any]:
    return {
        "timezone": "Asia/Ho_Chi_Minh",
        "weekly_rules": [],
        "date_overrides": [
            {
                "date": date_str,
                "intervals": [{"start_local": "09:00", "end_local": "11:00"}],
            }
        ],
    }


@pytest_asyncio.fixture
async def iso_api_env(tmp_path, monkeypatch: pytest.MonkeyPatch):
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'bp_upgrades.sqlite3').as_posix()}"
    )
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)
    owner = uuid4()
    avail_id = uuid4()
    async with factory() as db:
        db.add(User(id=owner, email="bp_qa@example.test", display_name="BP QA"))
        await db.flush()
        db.add(
            UserPreference(
                user_id=owner,
                effective_revision=1,
                work_interval_seconds=1500,
                rest_interval_seconds=300,
                buffer_multiplier=1.2,
                micro_task_seconds=120,
                reminder_offsets=[900, 600, 300],
                reminder_style="gentle",
                created_at=FROZEN_NOW,
                updated_at=FROZEN_NOW,
            )
        )
        db.add(
            AvailabilityRow(
                id=avail_id,
                user_id=owner,
                revision=1,
                timezone="Asia/Ho_Chi_Minh",
                weekly_rules=[
                    {"weekday": wd, "start_local": "09:00", "end_local": "18:00"}
                    for wd in range(1, 8)
                ],
                date_overrides=[],
                task_limits=[],
                source="manual_input",
                confirmed_at=FROZEN_NOW,
                created_at=FROZEN_NOW,
                updated_at=FROZEN_NOW,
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
            transport=httpx.ASGITransport(app=application), base_url="http://bp-test.local"
        ) as client:
            yield {"client": client, "sf": factory, "owner": owner, "avail_id": avail_id}
    finally:
        await engine.dispose()


# ==============================================================================
# Batch B1 (BP-01 .. BP-03): BUG-02 Canonical Field Paths & UF1 Prompt Budget
# ==============================================================================


@pytest.mark.asyncio
async def test_bp01_analyze_draft_canonicalizes_free_time_slots_and_dedupes_availability_question(
    iso_api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """BP-01: Gemini trả field_path='free_time_slots' phải chuẩn hóa thành 'availability' và không lặp 2 câu hỏi giờ rảnh."""
    client: httpx.AsyncClient = iso_api_env["client"]
    svc = _mock_ai()

    async def fake_extract(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Ôn tập bài tập mạng máy tính",
            title="Ôn tập bài tập mạng máy tính",
            content="Ôn tập bài tập mạng máy tính",
            scope="Ôn tập bài tập mạng máy tính",
            structured_free_windows=[],
            free_time_slots=[],
            time_constraint=ExtractedTimeConstraint(
                kind="deadline",
                start_at=TASK_START,
                deadline_at=TASK_DEADLINE,
                input_timezone="Asia/Ho_Chi_Minh",
            ),
            clarification_issues=[
                ClarificationIssue(
                    code="AI_MISSING_AVAILABILITY",
                    field_path="free_time_slots",
                    message="Thiếu khung giờ rảnh.",
                    question="Bạn có khung giờ rảnh cụ thể nào để ôn tập không?",
                    blocking=True,
                )
            ],
            clarification_questions=["Bạn có khung giờ rảnh cụ thể nào để ôn tập không?"],
            is_complete=False,
            generation_tier="tier_1_gemini",
        )

    monkeypatch.setattr(svc, "extract_task_intent", fake_extract)
    monkeypatch.setattr(draft_service_module, "ai_service", svc)

    created = await client.post(
        "/api/v1/drafts",
        headers=_headers(),
        json={
            "client_draft_id": uuid4().hex,
            "input_source": "text",
            "raw_input": "Ôn tập bài tập mạng máy tính",
        },
    )
    assert created.status_code == 201
    draft_id = created.json()["data"]["draft_id"]

    res = await client.post(
        f"/api/v1/drafts/{draft_id}/analyze",
        headers=_headers(),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "raw_input": "Ôn tập bài tập mạng máy tính hạn ngày mai 18h",
        },
    )
    assert res.status_code == 200, res.text
    summary = res.json()["data"]["summary"]
    assert summary["can_plan"] is False
    issues = summary["clarification_issues"]
    assert all(i["field_path"] != "free_time_slots" for i in issues)
    avail_issues = [i for i in issues if i["field_path"] == "availability"]
    assert len(avail_issues) == 1
    assert not any(i["code"] == "AVAILABILITY_REQUIRED" for i in issues)


@pytest.mark.asyncio
async def test_bp01_analyze_draft_legacy_carryover_canonicalizes_active_keys_and_resolves(
    iso_api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """BP-01: Legacy DB draft mang issue field_path='free_time_slots' qua /analyze bổ sung scope phải chuẩn hóa carry-over issue thành 'availability' mà không nhân đôi AVAILABILITY_REQUIRED."""
    client: httpx.AsyncClient = iso_api_env["client"]
    sf = iso_api_env["sf"]
    owner: UUID = iso_api_env["owner"]
    draft_id = uuid4()

    legacy_summary = TaskSummary(
        title="Ôn tập mạng máy tính",
        description="Ôn tập mạng máy tính",
        scope=None,
        time_constraint=TimeConstraint(
            kind="deadline",
            start_at=TASK_START,
            deadline_at=TASK_DEADLINE,
            input_timezone="Asia/Ho_Chi_Minh",
        ),
        availability=None,
        clarification_issues=[
            ClarificationIssue(
                code="AI_MISSING_AVAILABILITY",
                field_path="free_time_slots",
                message="Thiếu giờ rảnh.",
                question="Bạn rảnh vào khung giờ nào?",
                blocking=True,
            ),
            ClarificationIssue(
                code="AI_MISSING_SCOPE",
                field_path="scope",
                message="Thiếu phạm vi.",
                question="Bạn cần ôn mấy chương?",
                blocking=True,
            ),
        ],
        can_plan=False,
    )
    async with sf() as db:
        db.add(
            PlanningDraft(
                id=draft_id,
                user_id=owner,
                client_draft_id=f"legacy_carry_{draft_id.hex[:8]}",
                stage="collecting",
                input_source="text",
                raw_input="Ôn tập mạng máy tính",
                summary=legacy_summary.model_dump(mode="json"),
                summary_revision=1,
                planning_input_revision=1,
            )
        )
        await db.commit()

    svc = _mock_ai()

    async def fake_extract_scope_only(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Ôn tập 3 chương trọng tâm môn Mạng máy tính",
            title="Ôn tập mạng máy tính",
            content="Ôn tập mạng máy tính",
            scope="3 chương trọng tâm",
            structured_free_windows=[],
            free_time_slots=[],
            time_constraint=ExtractedTimeConstraint(
                kind="deadline",
                start_at=TASK_START,
                deadline_at=TASK_DEADLINE,
                input_timezone="Asia/Ho_Chi_Minh",
            ),
            clarification_issues=[],
            clarification_questions=[],
            is_complete=False,
            generation_tier="tier_1_gemini",
        )

    monkeypatch.setattr(svc, "extract_task_intent", fake_extract_scope_only)
    monkeypatch.setattr(draft_service_module, "ai_service", svc)

    res = await client.post(
        f"/api/v1/drafts/{draft_id}/analyze",
        headers=_headers(),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "raw_input": "Ôn 3 chương trọng tâm",
        },
    )
    assert res.status_code == 200, res.text
    issues = res.json()["data"]["summary"]["clarification_issues"]
    assert all(i["field_path"] != "free_time_slots" for i in issues)
    avail_issues = [i for i in issues if i["field_path"] == "availability"]
    assert len(avail_issues) == 1


@pytest.mark.asyncio
async def test_bp01_goal_review_issue_preserved_and_not_cleared_by_description_patch(
    iso_api_env,
) -> None:
    """BP-01 (Negative guard): KHÔNG map 'goal' -> 'description'; patch description không được xóa issue của goal, chỉ patch goal mới xóa."""
    client: httpx.AsyncClient = iso_api_env["client"]
    sf = iso_api_env["sf"]
    owner: UUID = iso_api_env["owner"]
    draft_id = uuid4()

    summary_with_goal_review = TaskSummary(
        title="Viết báo cáo",
        description="Viết báo cáo thực tập",
        goal="Đạt điểm A đồ án",
        scope="10 trang báo cáo",
        time_constraint=TimeConstraint(
            kind="deadline",
            start_at=TASK_START,
            deadline_at=TASK_DEADLINE,
            input_timezone="Asia/Ho_Chi_Minh",
        ),
        availability=DraftAvailability(
            timezone="Asia/Ho_Chi_Minh",
            date_overrides=[
                DateOverride(
                    date=TASK_DEADLINE.date(),
                    intervals=[LocalInterval(start_local="09:00", end_local="11:00")],
                )
            ],
        ),
        clarification_issues=[
            ClarificationIssue(
                code="AI_FIELD_REVIEW_REQUIRED",
                field_path="goal",
                message="Xác nhận mục tiêu mới.",
                question="Bạn giữ mục tiêu 'Đạt điểm A đồ án' chứ?",
                blocking=True,
            )
        ],
        can_plan=False,
    )
    async with sf() as db:
        db.add(
            PlanningDraft(
                id=draft_id,
                user_id=owner,
                client_draft_id=f"goal_guard_{draft_id.hex[:8]}",
                stage="collecting",
                input_source="text",
                raw_input="Viết báo cáo 10 trang",
                summary=summary_with_goal_review.model_dump(mode="json"),
                summary_revision=1,
                planning_input_revision=1,
            )
        )
        await db.commit()

    # 1) Patch description -> issue của goal PHẢI còn nguyên, can_plan vẫn False
    p_desc = await client.patch(
        f"/api/v1/drafts/{draft_id}",
        headers=_headers(),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "changes": {"summary": {"description": "Viết báo cáo thực tập chi tiết"}},
        },
    )
    assert p_desc.status_code == 200, p_desc.text
    d1 = p_desc.json()["data"]["summary"]
    assert d1["can_plan"] is False
    assert any(i["field_path"] == "goal" for i in d1["clarification_issues"])

    # 2) Patch goal -> xóa sạch issue goal và mở khóa can_plan = True
    p_goal = await client.patch(
        f"/api/v1/drafts/{draft_id}",
        headers=_headers(),
        json={
            "expected_summary_revision": 2,
            "expected_planning_input_revision": 2,
            "changes": {"summary": {"goal": "Hoàn thành báo cáo đúng chuẩn"}},
        },
    )
    assert p_goal.status_code == 200, p_goal.text
    d2 = p_goal.json()["data"]["summary"]
    assert d2["can_plan"] is True
    assert d2["clarification_issues"] == []


@pytest.mark.asyncio
async def test_bp02_patch_draft_legacy_free_time_slots_clears_blocker_without_polluting_field_sources(
    iso_api_env,
) -> None:
    """BP-02 (BUG-02): Legacy draft có field_path='free_time_slots' khi PATCH summary.availability phải mở khóa can_plan=True và KHÔNG ghi rác 'free_time_slots' vào field_sources."""
    client: httpx.AsyncClient = iso_api_env["client"]
    sf = iso_api_env["sf"]
    owner: UUID = iso_api_env["owner"]
    draft_id = uuid4()

    legacy_summary = TaskSummary(
        title="On tap bai tap mang may tinh",
        description="On tap bai tap mang may tinh",
        scope="On tap bai tap mang may tinh",
        time_constraint=TimeConstraint(
            kind="deadline",
            start_at=TASK_START,
            deadline_at=TASK_DEADLINE,
            input_timezone="Asia/Ho_Chi_Minh",
        ),
        availability=None,
        clarification_issues=[
            ClarificationIssue(
                code="AI_MISSING_AVAILABILITY",
                field_path="free_time_slots",
                message="Bạn có khung giờ rảnh cụ thể nào để ôn tập không?",
                question="Bạn có khung giờ rảnh cụ thể nào để ôn tập không?",
                blocking=True,
            )
        ],
        can_plan=False,
    )
    async with sf() as db:
        db.add(
            PlanningDraft(
                id=draft_id,
                user_id=owner,
                client_draft_id=f"legacy_patch_{draft_id.hex[:8]}",
                stage="collecting",
                input_source="text",
                raw_input="On tap bai tap mang may tinh",
                summary=legacy_summary.model_dump(mode="json"),
                summary_revision=1,
                planning_input_revision=1,
            )
        )
        await db.commit()

    patched = await client.patch(
        f"/api/v1/drafts/{draft_id}",
        headers=_headers(),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "changes": {"summary": {"availability": _inline_avail()}},
        },
    )
    assert patched.status_code == 200, patched.text
    body = patched.json()["data"]
    assert body["stage"] == "summary_review"
    summary = body["summary"]
    assert summary["can_plan"] is True
    assert summary["clarification_issues"] == []
    assert "free_time_slots" not in summary["field_sources"]
    assert "availability" in summary["field_sources"]


@pytest.mark.asyncio
async def test_bp02_patch_draft_availability_ref_clears_availability_blocker(
    iso_api_env,
) -> None:
    """BP-02: PATCH summary.availability_ref cũng phải xóa blocker availability (kể cả legacy 'free_time_slots')."""
    client: httpx.AsyncClient = iso_api_env["client"]
    sf = iso_api_env["sf"]
    owner: UUID = iso_api_env["owner"]
    avail_id: UUID = iso_api_env["avail_id"]
    draft_id = uuid4()

    legacy_summary = TaskSummary(
        title="Làm bài tập Python",
        description="Làm 3 bài tập Python",
        scope="3 bài tập",
        time_constraint=TimeConstraint(
            kind="deadline",
            start_at=TASK_START,
            deadline_at=TASK_DEADLINE,
            input_timezone="Asia/Ho_Chi_Minh",
        ),
        availability=None,
        clarification_issues=[
            ClarificationIssue(
                code="AI_AMBIGUOUS_TIME",
                field_path="free_time_slots[0]",
                message="Mơ hồ giờ rảnh.",
                question="Cụ thể khung giờ rảnh là mấy giờ?",
                blocking=True,
            )
        ],
        can_plan=False,
    )
    async with sf() as db:
        db.add(
            PlanningDraft(
                id=draft_id,
                user_id=owner,
                client_draft_id=f"legacy_ref_{draft_id.hex[:8]}",
                stage="collecting",
                input_source="text",
                raw_input="Làm 3 bài tập Python",
                summary=legacy_summary.model_dump(mode="json"),
                summary_revision=1,
                planning_input_revision=1,
            )
        )
        await db.commit()

    patched = await client.patch(
        f"/api/v1/drafts/{draft_id}",
        headers=_headers(),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "changes": {
                "summary": {
                    "availability_ref": {"availability_id": str(avail_id), "revision": 1}
                }
            },
        },
    )
    assert patched.status_code == 200, patched.text
    summary = patched.json()["data"]["summary"]
    assert summary["can_plan"] is True
    assert summary["clarification_issues"] == []
    assert "free_time_slots" not in summary["field_sources"]
    assert "availability_ref" in summary["field_sources"]


def test_bp03_uf1_prompts_stay_under_7900_budget_with_all_guardrail_tokens() -> None:
    """BP-03: Kiểm soát chặt ngân sách <= 7,900/8,000, đủ 9 token cũ + 2 quy tắc mới từ mt@2a0795d."""
    for token in (
        "rãnh/đánh/đảnh/cảnh",
        "nam/mời",
        "specific_date",
        "date_range",
        "tối nay và sáng mai",
        "abandoned_phrases",
        "turn_intent",
        "tự đính chính",
        "à nhầm",
        "description|scope|availability|time_constraint",
        "ôn thi môn X",
        "bài tập vi tích phân",
    ):
        assert token in UF1_EXTRACTION_SYSTEM_PROMPT, f"Thiếu token UF1: {token}"

    for token in (
        "specific_date",
        "date_range",
        "tối nay và sáng mai",
        "description|scope|availability|time_constraint",
        "ôn thi môn X",
    ):
        assert token in UF1_AUDIO_NATIVE_SYSTEM_PROMPT, f"Thiếu token UF1 Audio: {token}"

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
    assert total_chars <= 7900, f"UF1 budget vượt mục tiêu an toàn: {total_chars}/7900"


# ==============================================================================
# Batch B2 (BP-04 .. BP-06): 20-Paper UF2 Prompts & Tier-3 Fallbacks
# ==============================================================================


def test_bp04_uf2_decomposition_prompt_contains_c2_paper_rules_without_citation_tag_leakage() -> None:
    """BP-04: UF2 Decomposition prompt chứa đủ chỉ dẫn hành vi C2, 6 token cũ, <= 3,400 chars, và 0 thẻ [P1]..[S8]."""
    assert len(UF2_DECOMPOSITION_SYSTEM_PROMPT) <= 3400
    assert not re.search(r"\[(?:P|S)\d+\]", UF2_DECOMPOSITION_SYSTEM_PROMPT)
    for token in (
        "total_free_hours",
        "extra_requirements",
        "expected_output",
        "order_index",
        "planning_horizon_days",
        "không tự cắt xén khối lượng",
        "Bật máy tính",
        "Lập kế hoạch chi tiết hơn",
        "đủ tốt / hoàn thành tối thiểu (baseline)",
        "CẤM từ rào đón",
        'ưu tiên Bước 1 là `"light"`',
        "hyperfocus",
    ):
        assert token.lower() in UF2_DECOMPOSITION_SYSTEM_PROMPT.lower(), f"Thiếu token UF2: {token}"


def test_bp04_uf2_candidate_adjustment_prompt_keeps_action_naming_and_existing_tokens() -> None:
    """BP-04: UF2 Candidate Adjustment giữ toàn bộ token cũ và đồng bộ quy tắc action-naming cho add/split steps."""
    for token in (
        "client_step_key",
        "estimated_minutes",
        "requires_draft_update=true",
        "requires_clarification=true",
        "step_edits",
        "add_steps",
        "delete_step_keys",
        "merge_steps",
        "split_steps",
        "không rào đón",
    ):
        assert token in UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT


def test_bp05_uf2_session_enrichment_prompt_contains_resumption_rules_and_stays_under_2200() -> None:
    """BP-05: UF2 Session Enrichment giữ Frame C <= 2,200 chars, đủ 7 token cũ + resumption cue, không lộ thẻ trích dẫn."""
    assert len(UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT) <= 2200
    assert not re.search(r"\[(?:P|S)\d+\]", UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT)
    for token in (
        "sessions",
        "client_session_key",
        "title",
        "session_goal",
        "expected_output",
        "micro_task_text",
        "session_index >= 2",
        "tín hiệu nối mạch",
        "đọc 3 dòng cuối phần trước",
        "CẤM từ rào đón",
    ):
        assert token in UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT


def test_bp06_fallback_decompose_user_proposal_sets_step1_light_momentum() -> None:
    """BP-06: Tier-3 _fallback_decompose_task khi có user_step_proposal đặt Bước 1 cognitive_load='light' tạo đà."""
    svc = _mock_ai()
    res = svc._fallback_decompose_task(
        "Viết báo cáo giữa kỳ",
        user_step_proposal="1. Đọc đề cương 25p; 2. Viết phần kiến trúc 50p; 3. Rà soát chính tả 25p",
    )
    assert res.generation_tier == "tier_3_rule_based"
    assert len(res.steps) == 3
    assert res.steps[0].cognitive_load == "light"
    assert res.steps[1].cognitive_load == "medium"


def test_bp06_fallback_enrich_split_sessions_255char_title_keeps_resumption_and_suffix() -> None:
    """BP-06: Với step_title dài 255 ký tự, _fallback_enrich_split_sessions giữ được cue đọc 3 dòng cuối + 'làm tiếp phần i/3' trong trần 300 chars."""
    svc = _mock_ai()
    long_title = ("Hoàn thiện báo cáo phân tích hệ thống quản lý lịch tập trung ADHD " * 6)[:255]
    items = [
        SplitSessionInputItem(
            client_session_key=f"session-step-1-{i}",
            client_step_key="step-1",
            step_title=long_title,
            step_expected_output="Hoàn thành bản nháp chương 2",
            step_micro_task_prompt="Mở file báo cáo mục 2.1.",
            session_index=i,
            total_sessions_in_step=3,
            work_minutes=25,
        )
        for i in range(1, 4)
    ]
    out = svc._fallback_enrich_split_sessions(items)
    for idx, sess in enumerate(out.sessions, start=1):
        assert 3 <= len(sess.micro_task_text) <= 300
        if idx >= 2:
            assert "3 dòng cuối" in sess.micro_task_text
            assert f"làm tiếp phần {idx}/3" in sess.micro_task_text


def test_bp06_plan_service_fallback_continuation_micro_255char_title_keeps_suffix() -> None:
    """BP-06: Gọi trực tiếp plan_service._fallback_continuation_micro với step_title 255 ký tự -> <= 300 chars & giữ hậu tố nối mạch."""
    long_title = ("Xây dựng module kiểm thử tích hợp end-to-end cho ProPlan VA " * 6)[:255]
    assert plan_service_module._fallback_continuation_micro(long_title, 1, 3) is None
    rendered = plan_service_module._fallback_continuation_micro(long_title, 2, 3)
    assert rendered is not None
    assert len(rendered) <= 300
    assert "3 dòng cuối" in rendered
    assert "làm tiếp phần 2/3" in rendered


# ==============================================================================
# Batch B3 (BP-07 .. BP-08): BUG-06 Truthful UF7->UF6 No-Diff Explanation
# ==============================================================================


async def _seed_uf7_nodiff_world(
    db: AsyncSession,
    *,
    session_duration_seconds: int = 720,
    segments: list[dict[str, Any]] | None = None,
) -> dict[str, UUID]:
    uid = uuid4()
    avail_id = uuid4()
    task_id = uuid4()
    step_id = uuid4()
    sess_id = uuid4()
    now = FROZEN_NOW
    s_start = now + timedelta(hours=3)
    s_end = s_start + timedelta(seconds=session_duration_seconds)

    db.add(User(id=uid, email=f"bp07_{uid.hex[:8]}@example.test", display_name="BP07 Tester"))
    await db.flush()
    db.add(
        UserPreference(
            user_id=uid,
            revision=1,
            effective_revision=1,
            work_interval_seconds=2400,  # 40 phút
            rest_interval_seconds=300,
            buffer_multiplier=1.2,
            micro_task_seconds=120,
            reminder_offsets=[900, 600, 300],
            reminder_style="gentle",
            created_at=now,
            updated_at=now,
        )
    )
    db.add(
        AvailabilityRow(
            id=avail_id,
            user_id=uid,
            revision=1,
            timezone="Asia/Ho_Chi_Minh",
            weekly_rules=[
                {"weekday": wd, "start_local": "08:00", "end_local": "22:00"}
                for wd in range(1, 8)
            ],
            date_overrides=[],
            task_limits=[],
            source="manual_input",
            confirmed_at=now,
            created_at=now,
            updated_at=now,
        )
    )
    await db.flush()
    db.add(
        CalendarConnection(
            id=uuid4(),
            user_id=uid,
            revision=1,
            provider="google",
            account_ref="bp07@example.test",
            read_calendar_ids=["primary"],
            write_calendar_id="proplan_focus",
            granted_scopes=["https://www.googleapis.com/auth/calendar"],
            connection_state="connected",
            credential_ref="enc_ref",
            last_successful_sync_at=now - timedelta(minutes=5),
        )
    )
    db.add(
        PlanningContext(
            id=uuid4(),
            user_id=uid,
            revision=1,
            availability_id=avail_id,
            availability_revision=1,
            selected_calendar_ids=["primary"],
            query_start=now - timedelta(days=1),
            query_end=now + timedelta(days=14),
            busy_intervals=[],
            fetched_at=now - timedelta(minutes=5),
            sync_state="ok",
            calendar_errors=[],
            event_snapshots=[],
            coverage_state="complete",
            manual_busy_intervals=[],
            excluded_sources=[],
            selected_calendar_sources=[],
        )
    )
    db.add(
        TaskRow(
            id=task_id,
            user_id=uid,
            revision=1,
            title="Đọc tóm tắt 3 trang",
            description="Đọc và tóm tắt chương ngắn",
            scope="3 trang",
            extra_requirements=[],
            time_constraint={
                "mode": "deadline",
                "at": (now + timedelta(days=3)).isoformat(),
                "timezone": "Asia/Ho_Chi_Minh",
            },
            importance=1,
            status="scheduled",
            decomposition_state="complete",
            availability={
                "timezone": "Asia/Ho_Chi_Minh",
                "weekly_rules": [
                    {"weekday": wd, "start_local": "08:00", "end_local": "22:00"}
                    for wd in range(1, 8)
                ],
                "date_overrides": [],
            },
        )
    )
    await db.flush()
    db.add(
        StepRow(
            id=step_id,
            user_id=uid,
            task_id=task_id,
            revision=1,
            order_index=0,
            title="Đọc và gạch ý 3 trang",
            expected_output="3 gạch đầu dòng tóm tắt",
            estimated_base_seconds=600,
            remaining_base_seconds=600,
            buffer_multiplier=1.2,
            estimate_source="ai",
            status="scheduled",
        )
    )
    await db.flush()
    seg_list = segments or [
        {"order_index": 0, "kind": "work", "duration_seconds": session_duration_seconds}
    ]
    db.add(
        SessionRow(
            id=sess_id,
            user_id=uid,
            step_id=step_id,
            revision=1,
            scheduled_start=s_start,
            scheduled_end=s_end,
            micro_task_text="Mở trang 1",
            micro_task_seconds=120,
            work_seconds=sum(int(s["duration_seconds"]) for s in seg_list if s["kind"] == "work"),
            rest_seconds=sum(int(s["duration_seconds"]) for s in seg_list if s["kind"] == "rest"),
            segments=seg_list,
            duration_seconds=session_duration_seconds,
            schedule_revision=1,
            status="scheduled",
            start_state="waiting",
            start_decision_due_at=s_start + timedelta(minutes=5),
        )
    )
    db.add(
        ScheduleVersionRow(
            user_id=uid,
            revision=1,
            version_number=1,
            base_version=0,
            approved_at=now - timedelta(minutes=30),
            affected_task_ids=[str(task_id)],
            min_inter_session_gap_seconds=900,
            alarm_sync_state="synced",
        )
    )
    await db.commit()
    return {"user_id": uid, "task_id": task_id, "step_id": step_id, "session_id": sess_id}


async def _make_uf7_client_env(monkeypatch: pytest.MonkeyPatch):
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or FROZEN_NOW)
    monkeypatch.setattr(settings_service, "_utc_now", lambda now=None: now or FROZEN_NOW)
    monkeypatch.setattr(
        reschedule_service,
        "ai_service",
        AIService(
            app_settings=Settings(
                _env_file=None,
                GEMINI_API_KEY="",
                GROQ_API_KEY="",
                GOOGLE_CREDENTIALS_PATH="",
            )
        ),
    )

    application = FastAPI()
    register_exception_handlers(application)
    application.include_router(api_router)
    holder: dict[str, UUID | None] = {"uid": None}

    async def db_override():
        async with sf() as db:
            yield db

    async def user_override(_request: Request):
        assert holder["uid"] is not None
        return CurrentUser(user_id=str(holder["uid"]))

    application.dependency_overrides[get_db] = db_override
    application.dependency_overrides[get_current_user] = user_override
    return engine, sf, application, holder


@pytest.mark.asyncio
async def test_bp07_bp08_settings_change_zero_diff_returns_truthful_copy_via_change_request(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """BP-07/BP-08: Đổi 40p->25p trên phiên 12p (0 diff) phải sinh explanation trung thực (không nói đã dời/tính lại phiên)."""
    engine, sf, application, holder = await _make_uf7_client_env(monkeypatch)
    try:
        async with sf() as db:
            ids = await _seed_uf7_nodiff_world(db, session_duration_seconds=720)
            holder["uid"] = ids["user_id"]

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=application), base_url="http://bp07.local"
        ) as client:
            ch_res = await client.post(
                "/api/v1/settings/change-requests",
                headers=_headers("bp07-zero-diff-1"),
                json={
                    "expected_preferences_revision": 1,
                    "changes": {"preferences": {"work_interval_seconds": 1500}},
                },
            )
            assert ch_res.status_code == 200, ch_res.text
            ch_data = ch_res.json()["data"]
            assert ch_data["application_state"] == "pending_review"
            prop_id = ch_data["pending_proposal_id"]
            assert prop_id is not None

            prop_res = await client.get(f"/api/v1/proposals/{prop_id}", headers=_headers())
            assert prop_res.status_code == 200, prop_res.text
            prop = prop_res.json()["data"]
            pc = prop["proposed_changes"]
            assert pc["sessions_to_move"] == []
            assert pc["sessions_to_add"] == []
            assert pc["sessions_to_cancel"] == []
            assert pc["steps_to_add"] == []
            assert "không cần" in prop["explanation"].lower()
            assert "đã tính lại phương án" not in prop["explanation"].lower()
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_bp07_bp08_rebuild_proposal_zero_diff_preserves_truthful_copy(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """BP-07/BP-08: rebuild_proposal với settings_change có 0 diff cũng phải giữ nguyên explanation trung thực."""
    engine, sf, application, holder = await _make_uf7_client_env(monkeypatch)
    try:
        async with sf() as db:
            ids = await _seed_uf7_nodiff_world(db, session_duration_seconds=720)
            holder["uid"] = ids["user_id"]

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=application), base_url="http://bp07-reb.local"
        ) as client:
            ch_res = await client.post(
                "/api/v1/settings/change-requests",
                headers=_headers("bp07-reb-init"),
                json={
                    "expected_preferences_revision": 1,
                    "changes": {"preferences": {"work_interval_seconds": 1500}},
                },
            )
            prop_id = ch_res.json()["data"]["pending_proposal_id"]

            reb_res = await client.post(
                f"/api/v1/proposals/{prop_id}/rebuild",
                headers=_headers("bp07-reb-call"),
                json={"expected_proposal_revision": 1},
            )
            assert reb_res.status_code == 201, reb_res.text
            reb = reb_res.json()["data"]
            assert reb["proposal_revision"] == 2
            assert "không cần" in reb["explanation"].lower()
            assert "đã tính lại phương án" not in reb["explanation"].lower()
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_bp07_bp08_settings_change_with_real_resegment_keeps_standard_setting_changed_copy(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """BP-07/BP-08: Khi đổi work_interval_seconds thực sự resegment phiên (>0 diff), giữ nguyên copy setting_changed chuẩn."""
    engine, sf, application, holder = await _make_uf7_client_env(monkeypatch)
    try:
        async with sf() as db:
            # Phiên 40p (2400s), step cũng cần >=2400s để tách thành 2 đoạn khi giảm work xuống 900s (15p)
            ids = await _seed_uf7_nodiff_world(
                db,
                session_duration_seconds=2400,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 2400}],
            )
            step = await db.get(StepRow, ids["step_id"])
            assert step is not None
            step.estimated_base_seconds = 2000
            step.remaining_base_seconds = 2000
            await db.commit()
            holder["uid"] = ids["user_id"]

        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=application), base_url="http://bp07-diff.local"
        ) as client:
            ch_res = await client.post(
                "/api/v1/settings/change-requests",
                headers=_headers("bp07-real-diff"),
                json={
                    "expected_preferences_revision": 1,
                    "changes": {"preferences": {"work_interval_seconds": 900}},
                },
            )
            assert ch_res.status_code == 200, ch_res.text
            prop_id = ch_res.json()["data"]["pending_proposal_id"]
            prop_res = await client.get(f"/api/v1/proposals/{prop_id}", headers=_headers())
            prop = prop_res.json()["data"]
            pc = prop["proposed_changes"]
            has_any_diff = bool(
                pc["sessions_to_move"]
                or pc["sessions_to_add"]
                or pc["sessions_to_cancel"]
                or pc["steps_to_add"]
            )
            assert has_any_diff is True
            assert "không cần dời phiên nào" not in prop["explanation"].lower()
            assert "không cần thay đổi giờ" not in prop["explanation"].lower()
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_bp07_bp08_existing_mock_signature_compatibility_for_generate_reschedule_empathy() -> None:
    """BP-07/BP-08: Khả năng tương thích 100% với monkeypatch 2-tham-số lên _generate_uf6_explanation_and_tier và signature cũ generate_reschedule_empathy."""
    feasibility = FeasibilityData(
        status="feasible",
        confirmable=True,
        deficit_seconds=0,
        blocking_reasons=[],
    )
    called_reasons: list[str] = []

    async def fake_empathy(
        *,
        trigger_reason: str,
        task_title: str | None = None,
        proposal_available: bool = False,
        deficit_minutes: int | None = None,
    ) -> RescheduleEmpatheticResult:
        del task_title, proposal_available, deficit_minutes
        called_reasons.append(trigger_reason)
        return RescheduleEmpatheticResult(
            empathetic_note="Mock note",
            encouragement_tip="Mock tip",
            generation_tier="tier_1_gemini",
        )

    with patch.object(reschedule_service.ai_service, "generate_reschedule_empathy", side_effect=fake_empathy):
        await reschedule_service._call_uf6_explanation_and_tier(
            "settings_change", feasibility, has_schedule_diff=False
        )
        await reschedule_service._call_uf6_explanation_and_tier(
            "settings_change", feasibility, has_schedule_diff=True
        )
    assert called_reasons == ["setting_changed_no_schedule_diff", "setting_changed"]

    async def two_arg_mock(trigger_reason: str, feas: FeasibilityData) -> tuple[str, str]:
        return (f"2-arg:{trigger_reason}:{feas.status}", "tier_3_rule_based")

    with patch.object(reschedule_service, "_generate_uf6_explanation_and_tier", two_arg_mock):
        out = await reschedule_service._call_uf6_explanation_and_tier(
            "settings_change", feasibility, has_schedule_diff=False
        )
    assert out == ("2-arg:settings_change:feasible", "tier_3_rule_based")


@pytest.mark.asyncio
async def test_pr_review_p1_uf1_deadline_warning_does_not_drop_blocking_deadline_at_conflict(
    iso_api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """PR Review [P1]: Cảnh báo không chặn ở `deadline` không được nuốt câu hỏi chặn ở `deadline_at` (và phải chặn confirm-summary bằng 422)."""
    client: httpx.AsyncClient = iso_api_env["client"]
    monkeypatch.setattr(draft_service_module, "datetime", _FrozenDatetime)

    async def fake_extract_conflict(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Ôn thi cuối kỳ 3 chương môn Mạng máy tính",
            title="Ôn thi cuối kỳ Mạng máy tính",
            content="Ôn thi cuối kỳ 3 chương trọng tâm môn Mạng máy tính",
            scope="3 chương trọng tâm",
            time_constraint=ExtractedTimeConstraint(
                kind="deadline",
                deadline_at=TASK_DEADLINE,
                start_at=TASK_START,
                input_timezone="Asia/Ho_Chi_Minh",
            ),
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-01",
                    start_local="09:00",
                    end_local="11:00",
                    raw_phrase="Sáng mai 09:00-11:00",
                )
            ],
            free_time_slots=["Sáng mai 09:00-11:00"],
            is_complete=False,
            has_conflict=True,
            clarification_questions=["Bạn muốn chốt hạn chót nào cho bài này?"],
            clarification_issues=[
                ClarificationIssue(
                    code="DEADLINE_WARNING",
                    field_path="deadline",
                    message="Mốc hạn khá sát.",
                    question="Mốc hạn hơi sát, bạn lưu ý nhé.",
                    blocking=False,
                ),
                ClarificationIssue(
                    code="DEADLINE_CONFLICT",
                    field_path="deadline_at",
                    message="Hạn chót đang xung đột giữa hai mốc thời gian.",
                    question="Bạn muốn chốt hạn chót nào cho bài này?",
                    blocking=True,
                ),
                ClarificationIssue(
                    code="DEADLINE_WARNING",
                    field_path="deadline_at",
                    message="Mốc hạn khá sát.",
                    question="Mốc hạn hơi sát, bạn lưu ý nhé.",
                    blocking=True,
                ),
            ],
            generation_tier="tier_1_gemini",
        )

    monkeypatch.setattr(draft_service_module.ai_service, "extract_task_intent", fake_extract_conflict)

    create_res = await client.post(
        "/api/v1/drafts",
        headers=_headers("p1-create"),
        json={
            "client_draft_id": f"p1_{uuid4().hex[:8]}",
            "input_source": "text",
            "raw_input": "Ôn thi cuối kỳ 3 chương, hạn ngày mai hoặc thứ 6, rảnh sáng mai 9h-11h",
        },
    )
    assert create_res.status_code == 201, create_res.text
    draft_id = create_res.json()["data"]["draft_id"]

    analyze_res = await client.post(
        f"/api/v1/drafts/{draft_id}/analyze",
        headers=_headers("p1-analyze"),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "raw_input": "Ôn thi cuối kỳ 3 chương, hạn ngày mai hoặc thứ 6, rảnh sáng mai 9h-11h",
        },
    )
    assert analyze_res.status_code == 200, analyze_res.text
    analyzed = analyze_res.json()["data"]
    summary = analyzed["summary"]
    assert summary["can_plan"] is False

    tc_issues = [i for i in summary["clarification_issues"] if i["field_path"] == "time_constraint"]
    blocking_tc_issues = [i for i in tc_issues if i["blocking"] is True]
    assert len(blocking_tc_issues) == 2
    assert any(i["code"] == "AI_DEADLINE_CONFLICT" for i in blocking_tc_issues)
    # Bản trùng bộ (AI_DEADLINE_WARNING, time_constraint, cùng question) được khử trùng và nâng blocking=True.
    warn_matches = [i for i in tc_issues if i["code"] == "AI_DEADLINE_WARNING"]
    assert len(warn_matches) == 1
    assert warn_matches[0]["blocking"] is True

    confirm_res = await client.post(
        f"/api/v1/drafts/{draft_id}/confirm-summary",
        headers=_headers("p1-confirm"),
        json={"expected_summary_revision": analyzed["summary_revision"]},
    )
    assert confirm_res.status_code == 422, confirm_res.text
    assert confirm_res.json()["error"]["code"] == "VALIDATION_ERROR"


@pytest.mark.asyncio
async def test_uf1_analyze_keeps_distinct_missing_start_and_deadline_questions(
    iso_api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    client: httpx.AsyncClient = iso_api_env["client"]
    raw_input = "Ôn tập 3 chương môn Mạng máy tính"
    questions = [
        "Bạn muốn bắt đầu ôn vào thời điểm nào?",
        "Hạn chót ôn xong cả 3 chương là khi nào?",
    ]

    async def fake_extract(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary=raw_input,
            title="Ôn tập Mạng máy tính",
            content=raw_input,
            scope="3 chương môn Mạng máy tính",
            free_time_slots=["Sáng mai 09:00-11:00"],
            clarification_questions=questions,
            clarification_issues=[
                ClarificationIssue(
                    code=code,
                    field_path=field_path,
                    message=question,
                    question=question,
                    blocking=True,
                )
                for code, field_path, question in zip(
                    ("TIME_START_AMBIGUOUS", "DEADLINE_MISSING"),
                    ("time_constraint.start_at", "deadline_at"),
                    questions,
                    strict=True,
                )
            ],
            is_complete=False,
            has_conflict=False,
        )

    monkeypatch.setattr(draft_service_module.ai_service, "extract_task_intent", fake_extract)
    created = await client.post(
        "/api/v1/drafts",
        headers=_headers(),
        json={"client_draft_id": uuid4().hex, "input_source": "text", "raw_input": raw_input},
    )
    assert created.status_code == 201, created.text
    draft_path = f"/api/v1/drafts/{created.json()['data']['draft_id']}"

    analyzed = await client.post(
        f"{draft_path}/analyze",
        headers=_headers(),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "raw_input": raw_input,
        },
    )
    assert analyzed.status_code == 200, analyzed.text
    data = analyzed.json()["data"]
    assert data["summary"]["can_plan"] is False
    assert [
        (issue["code"], issue["question"])
        for issue in data["summary"]["clarification_issues"]
        if issue["field_path"] == "time_constraint" and issue["blocking"]
    ] == [
        ("AI_TIME_START_AMBIGUOUS", questions[0]),
        ("AI_DEADLINE_MISSING", questions[1]),
    ]

    confirmed = await client.post(
        f"{draft_path}/confirm-summary",
        headers=_headers(),
        json={"expected_summary_revision": data["summary_revision"]},
    )
    assert confirmed.status_code == 422, confirmed.text


@pytest.mark.asyncio
async def test_pr_review_p2_uf7_phase_b_diff_change_uses_python_fallback_without_ai_call(
    tmp_path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """PR Review [P2]: Khi Phase B tính lại làm đổi has_schedule_diff (vd user start phiên lúc Phase A chờ AI), không gọi lại LLM dưới khóa ghi mà dùng fallback Python."""
    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'uf7_p2_lockfree.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or FROZEN_NOW)
    monkeypatch.setattr(settings_service, "_utc_now", lambda now=None: now or FROZEN_NOW)

    application = FastAPI()
    register_exception_handlers(application)
    application.include_router(api_router)
    holder: dict[str, UUID | None] = {"uid": None}

    async def db_override():
        async with sf() as db:
            yield db

    async def user_override(_request: Request):
        assert holder["uid"] is not None
        return CurrentUser(user_id=str(holder["uid"]))

    application.dependency_overrides[get_db] = db_override
    application.dependency_overrides[get_current_user] = user_override

    try:
        # Case 1: Gọi trực tiếp create_settings_change_proposal khi precomputed diff != actual diff -> không gọi LLM.
        async with sf() as db:
            ids_direct = await _seed_uf7_nodiff_world(db, session_duration_seconds=720)
            sess_direct = await db.get(SessionRow, ids_direct["session_id"])
            assert sess_direct is not None
            sess_direct.status = "in_progress"
            await db.commit()

            async def _forbid_llm(*_args, **_kwargs) -> RescheduleEmpatheticResult:
                raise AssertionError("Không được gọi LLM khi đã có precomputed_empathy ở Phase B")

            with patch.object(
                reschedule_service.ai_service,
                "generate_reschedule_empathy",
                side_effect=_forbid_llm,
            ):
                prop_direct = await reschedule_service.create_settings_change_proposal(
                    db,
                    owner=ids_direct["user_id"],
                    override_preferences={"work_interval_seconds": 1500},
                    now=FROZEN_NOW,
                    precomputed_empathy=("Phase A AI stale empathy", "tier_1_gemini"),
                    precomputed_has_schedule_diff=True,
                )
            await db.commit()
            assert prop_direct.generation_tier == "tier_3_rule_based"
            assert "không cần" in prop_direct.explanation.lower()
            assert "đã tính lại phương án" not in prop_direct.explanation.lower()

        # Case 2: Luồng HTTP đầy đủ Phase A -> Phase B: user có Task A (cần resegment 2400s -> 900s)
        # và Task B (phiên ngắn 720s <= 900s, 0 diff). Giữa lúc Phase A chờ AI empathy, Task A session được start
        # sang in_progress -> Phase B vẫn thấy Task B scheduled nhưng actual_has_schedule_diff giảm từ True xuống False.
        async with sf() as db:
            ids = await _seed_uf7_nodiff_world(
                db,
                session_duration_seconds=2400,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 2400}],
            )
            step = await db.get(StepRow, ids["step_id"])
            assert step is not None
            step.estimated_base_seconds = 2000
            step.remaining_base_seconds = 2000

            task_b_id = uuid4()
            step_b_id = uuid4()
            sess_b_id = uuid4()
            b_start = datetime(2026, 12, 1, 14, 0, tzinfo=VN_TZ)
            b_end = b_start + timedelta(seconds=720)
            db.add(
                TaskRow(
                    id=task_b_id,
                    user_id=ids["user_id"],
                    revision=1,
                    title="Đọc ghi chú ngắn 2 trang",
                    description="Đọc phần tóm tắt cuối chương",
                    scope="2 trang",
                    extra_requirements=[],
                    time_constraint={
                        "mode": "deadline",
                        "at": (FROZEN_NOW + timedelta(days=3)).isoformat(),
                        "timezone": "Asia/Ho_Chi_Minh",
                    },
                    importance=1,
                    status="scheduled",
                    decomposition_state="complete",
                    availability={
                        "timezone": "Asia/Ho_Chi_Minh",
                        "weekly_rules": [
                            {"weekday": wd, "start_local": "08:00", "end_local": "22:00"}
                            for wd in range(1, 8)
                        ],
                        "date_overrides": [],
                    },
                )
            )
            await db.flush()
            db.add(
                StepRow(
                    id=step_b_id,
                    user_id=ids["user_id"],
                    task_id=task_b_id,
                    revision=1,
                    order_index=0,
                    title="Đọc ghi chú ngắn",
                    expected_output="Nắm 2 trang ghi chú",
                    estimated_base_seconds=600,
                    remaining_base_seconds=600,
                    buffer_multiplier=1.2,
                    estimate_source="ai",
                    status="scheduled",
                )
            )
            await db.flush()
            db.add(
                SessionRow(
                    id=sess_b_id,
                    user_id=ids["user_id"],
                    step_id=step_b_id,
                    revision=1,
                    scheduled_start=b_start,
                    scheduled_end=b_end,
                    micro_task_text="Mở ghi chú",
                    micro_task_seconds=120,
                    work_seconds=720,
                    rest_seconds=0,
                    segments=[{"order_index": 0, "kind": "work", "duration_seconds": 720}],
                    duration_seconds=720,
                    schedule_revision=1,
                    status="scheduled",
                    start_state="waiting",
                    start_decision_due_at=b_start + timedelta(minutes=5),
                )
            )
            await db.commit()
            holder["uid"] = ids["user_id"]

        empathy_calls: list[bool] = []
        target_session_id = ids["session_id"]

        async def _phase_a_empathy_with_concurrent_start(
            feasibility: FeasibilityData,
            *,
            has_schedule_diff: bool = True,
        ) -> tuple[str, str]:
            empathy_calls.append(has_schedule_diff)
            async with sf() as bg_db:
                sess = await bg_db.get(SessionRow, target_session_id)
                assert sess is not None
                sess.status = "in_progress"
                sess.start_state = "started"
                await bg_db.commit()
            return ("Phase A AI setting_changed", "tier_1_gemini")

        async def _forbid_phase_b_ai(*_args, **_kwargs) -> tuple[str, str]:
            raise AssertionError("Phase B không được phép gọi lại LLM khi đang giữ khóa ghi DB")

        with (
            patch.object(
                reschedule_service,
                "generate_settings_change_empathy",
                side_effect=_phase_a_empathy_with_concurrent_start,
            ),
            patch.object(
                reschedule_service,
                "_call_uf6_explanation_and_tier",
                side_effect=_forbid_phase_b_ai,
            ),
        ):
            async with httpx.AsyncClient(
                transport=httpx.ASGITransport(app=application), base_url="http://p2-lockfree.local"
            ) as client:
                ch_res = await client.post(
                    "/api/v1/settings/change-requests",
                    headers=_headers("p2-concurrent-start"),
                    json={
                        "expected_preferences_revision": 1,
                        "changes": {"preferences": {"work_interval_seconds": 900}},
                    },
                )
                assert ch_res.status_code == 200, ch_res.text
                prop_id = ch_res.json()["data"]["pending_proposal_id"]
                assert prop_id is not None

                prop_res = await client.get(f"/api/v1/proposals/{prop_id}", headers=_headers())
                assert prop_res.status_code == 200, prop_res.text
                prop = prop_res.json()["data"]
                assert empathy_calls == [True]
                assert prop["generation_tier"] == "tier_3_rule_based"
                assert prop["proposed_changes"]["sessions_to_move"] == []
                assert prop["proposed_changes"]["sessions_to_add"] == []
                assert prop["proposed_changes"]["sessions_to_cancel"] == []
                assert "không cần" in prop["explanation"].lower()
    finally:
        await engine.dispose()



def test_bp01_deadline_alias_and_summary_prefixed_avail_canonicalization() -> None:
    """BP-01 P2: Bảo đảm `deadline` ưu tiên ánh xạ về `time_constraint` và `summary.free_time_slots` về `availability`."""
    deadline_issue = ClarificationIssue(
        code="AI_AMBIGUOUS_TIME",
        field_path="deadline",
        message="Mốc hạn chưa rõ",
        question="Bạn xác nhận khung giờ rảnh hoặc hạn chót nhé?",
        blocking=True,
    )
    assert (
        draft_service_module._canonical_uf1_issue_field_path(
            deadline_issue,
            code=deadline_issue.code,
        )
        == "time_constraint"
    )

    prefixed_avail_issue = ClarificationIssue(
        code="AI_CLARIFICATION",
        field_path="summary.free_time_slots",
        message="Thiếu giờ rảnh",
        question="Bạn rảnh lúc nào?",
        blocking=True,
    )
    assert (
        draft_service_module._canonical_uf1_issue_field_path(
            prefixed_avail_issue,
            code=prefixed_avail_issue.code,
        )
        == "availability"
    )


@pytest.mark.asyncio
async def test_pr_audit_p1_uf1_non_conflict_deadline_and_avail_warnings_preserve_blockers_and_carryover(
    iso_api_env, monkeypatch: pytest.MonkeyPatch
) -> None:
    """PR Audit [P1-1..P1-3, P2-1..P2-3]: Bảo toàn blocker khi has_conflict=False, carry-over Turn 2 Tier-3, nhánh free_time_slots, TIME_WINDOW canonicalization và dọn ai_context khi patch availability_ref."""
    client: httpx.AsyncClient = iso_api_env["client"]
    sf = iso_api_env["sf"]
    avail_id: UUID = iso_api_env["avail_id"]
    monkeypatch.setattr(draft_service_module, "datetime", _FrozenDatetime)

    # P2-2: field_path="time_constraint" trên AI_AMBIGUOUS_TIME_WINDOW không bị đẩy sang availability; Summary.* cắt không phân biệt hoa/thường.
    tw_issue = ClarificationIssue(
        code="AI_AMBIGUOUS_TIME_WINDOW",
        field_path="time_constraint",
        message="Khung giờ hoàn thành chưa rõ",
        question="Bạn xác nhận mốc bắt đầu và kết thúc nhé?",
        blocking=True,
    )
    assert draft_service_module._canonical_uf1_issue_field_path(tw_issue, code=tw_issue.code) == "time_constraint"
    assert (
        draft_service_module._canonical_uf1_issue_field_path(
            ClarificationIssue(
                code="AI_DEADLINE_WARNING",
                field_path="Summary.deadline",
                message="Cảnh báo",
                question="Kiểm tra hạn chót?",
                blocking=False,
            ),
            code="AI_DEADLINE_WARNING",
        )
        == "time_constraint"
    )

    # 1) P1-1 + P1-2: has_tc=True, has_conflict=False nhưng có DEADLINE_AMBIGUOUS(blocking=True) sau DEADLINE_WARNING(blocking=False);
    # sau đó Turn 2 user gửi tin ngoài lề trong khi AI fallback tier_3_rule_based -> vẫn giữ blocker & chặn 422!
    async def fake_non_conflict_deadline_blocker(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Viết báo cáo 4 trang môn Kỹ thuật phần mềm",
            title="Viết báo cáo KTPM",
            content="Viết báo cáo 4 trang phân tích yêu cầu",
            scope="4 trang",
            time_constraint=ExtractedTimeConstraint(
                kind="deadline",
                deadline_at=TASK_DEADLINE,
                start_at=TASK_START,
                input_timezone="Asia/Ho_Chi_Minh",
            ),
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-01",
                    start_local="09:00",
                    end_local="11:00",
                    raw_phrase="Sáng mai 09:00-11:00",
                )
            ],
            free_time_slots=["Sáng mai 09:00-11:00"],
            is_complete=False,
            has_conflict=False,
            clarification_questions=[],
            clarification_issues=[
                ClarificationIssue(
                    code="DEADLINE_WARNING",
                    field_path="deadline",
                    message="Mốc hạn khá sát.",
                    question="Mốc hạn hơi sát, bạn lưu ý nhé.",
                    blocking=False,
                ),
                ClarificationIssue(
                    code="DEADLINE_AMBIGUOUS",
                    field_path="deadline_at",
                    message="Hạn chót chưa rõ 18h hay cuối ngày.",
                    question="Bạn muốn chốt hạn chót là mấy giờ cụ thể?",
                    blocking=True,
                ),
            ],
            generation_tier="tier_1_gemini",
        )

    monkeypatch.setattr(
        draft_service_module.ai_service,
        "extract_task_intent",
        fake_non_conflict_deadline_blocker,
    )
    c1 = await client.post(
        "/api/v1/drafts",
        headers=_headers("audit-p1-create-1"),
        json={
            "client_draft_id": f"audit_p1_{uuid4().hex[:8]}",
            "input_source": "text",
            "raw_input": "Viết báo cáo 4 trang KTPM",
        },
    )
    assert c1.status_code == 201
    d1_id = c1.json()["data"]["draft_id"]

    a1 = await client.post(
        f"/api/v1/drafts/{d1_id}/analyze",
        headers=_headers("audit-p1-analyze-1"),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "raw_input": "Viết báo cáo 4 trang KTPM hạn ngày mai",
        },
    )
    assert a1.status_code == 200, a1.text
    a1_data = a1.json()["data"]
    assert a1_data["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_DEADLINE_AMBIGUOUS" and i["field_path"] == "time_constraint" and i["blocking"] is True
        for i in a1_data["summary"]["clarification_issues"]
    )
    conf1 = await client.post(
        f"/api/v1/drafts/{d1_id}/confirm-summary",
        headers=_headers("audit-p1-confirm-1"),
        json={"expected_summary_revision": a1_data["summary_revision"]},
    )
    assert conf1.status_code == 422

    # Turn 2: AI rớt tier_3_rule_based với message ngoài lề -> carry-over KHÔNG được tự xóa AI_DEADLINE_AMBIGUOUS
    async def fake_turn2_tier3_fallback(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Viết báo cáo 4 trang môn Kỹ thuật phần mềm dùng mẫu IEEE",
            extra_requirements=["dùng mẫu IEEE"],
            is_complete=False,
            has_conflict=False,
            clarification_questions=[],
            clarification_issues=[],
            generation_tier="tier_3_rule_based",
        )

    monkeypatch.setattr(draft_service_module.ai_service, "extract_task_intent", fake_turn2_tier3_fallback)
    a2 = await client.post(
        f"/api/v1/drafts/{d1_id}/analyze",
        headers=_headers("audit-p1-analyze-2"),
        json={
            "expected_summary_revision": a1_data["summary_revision"],
            "expected_planning_input_revision": a1_data["planning_input_revision"],
            "message": "thêm yêu cầu dùng mẫu IEEE",
        },
    )
    assert a2.status_code == 200, a2.text
    a2_data = a2.json()["data"]
    assert a2_data["summary"]["can_plan"] is False
    assert any(
        i["code"] == "AI_DEADLINE_AMBIGUOUS" and i["blocking"] is True
        for i in a2_data["summary"]["clarification_issues"]
    )
    conf2 = await client.post(
        f"/api/v1/drafts/{d1_id}/confirm-summary",
        headers=_headers("audit-p1-confirm-2"),
        json={"expected_summary_revision": a2_data["summary_revision"]},
    )
    assert conf2.status_code == 422

    # 2) P1-3 + P2-3: Warning trên free_time_slots không nuốt blocker trên availability;
    # đồng thời khi PATCH availability_ref thì ai_context["availability_windows"] được dọn sạch.
    async def fake_avail_warning_then_blocker(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Ôn tập 2 chương giải tích",
            title="Ôn tập giải tích",
            content="Ôn tập 2 chương giải tích",
            scope="2 chương",
            time_constraint=ExtractedTimeConstraint(
                kind="deadline",
                deadline_at=TASK_DEADLINE,
                start_at=TASK_START,
                input_timezone="Asia/Ho_Chi_Minh",
            ),
            structured_free_windows=[],
            free_time_slots=[],
            is_complete=False,
            has_conflict=False,
            clarification_questions=[],
            clarification_issues=[
                ClarificationIssue(
                    code="AVAILABILITY_WARNING",
                    field_path="free_time_slots",
                    message="Khung giờ hơi ít.",
                    question="Giờ rảnh hơi ít, bạn lưu ý nhé.",
                    blocking=False,
                ),
                ClarificationIssue(
                    code="AVAILABILITY_CONFLICT",
                    field_path="availability",
                    message="Khung giờ rảnh mâu thuẫn lịch bận.",
                    question="Bạn chốt lại khung giờ rảnh giúp mình nhé?",
                    blocking=True,
                ),
            ],
            generation_tier="tier_1_gemini",
        )

    c_av = await client.post(
        "/api/v1/drafts",
        headers=_headers("audit-p1-avail-create"),
        json={
            "client_draft_id": f"audit_av_{uuid4().hex[:8]}",
            "input_source": "text",
            "summary": {
                "title": "Ôn tập giải tích",
                "description": "Ôn tập 2 chương giải tích",
                "scope": "2 chương",
                "time_constraint": {
                    "kind": "deadline",
                    "start_at": TASK_START.isoformat(),
                    "deadline_at": TASK_DEADLINE.isoformat(),
                    "input_timezone": "Asia/Ho_Chi_Minh",
                },
                "availability": _inline_avail("2026-12-01"),
            },
        },
    )
    assert c_av.status_code == 201
    av_draft_id = c_av.json()["data"]["draft_id"]
    async with sf() as db:
        row = await db.get(PlanningDraft, draft_service_module.resolve_draft_uuid(av_draft_id))
        assert row is not None
        summary_blob = dict(row.summary or {})
        api_meta = dict(summary_blob.get("_api_meta") or {})
        api_meta["ai_context"] = {
            "availability_windows": [{"raw_phrase": "tối mai", "is_ambiguous": True}]
        }
        summary_blob["_api_meta"] = api_meta
        row.summary = summary_blob
        await db.commit()

    monkeypatch.setattr(
        draft_service_module.ai_service,
        "extract_task_intent",
        fake_avail_warning_then_blocker,
    )
    a_av = await client.post(
        f"/api/v1/drafts/{av_draft_id}/analyze",
        headers=_headers("audit-p1-avail-analyze"),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "message": "kiểm tra giúp mình",
        },
    )
    assert a_av.status_code == 200, a_av.text
    av_summary = a_av.json()["data"]["summary"]
    assert av_summary["can_plan"] is False
    assert any(
        i["code"] == "AI_AVAILABILITY_CONFLICT" and i["field_path"] == "availability" and i["blocking"] is True
        for i in av_summary["clarification_issues"]
    )

    p_ref = await client.patch(
        f"/api/v1/drafts/{av_draft_id}",
        headers=_headers("audit-p2-patch-ref"),
        json={
            "expected_summary_revision": a_av.json()["data"]["summary_revision"],
            "expected_planning_input_revision": a_av.json()["data"]["planning_input_revision"],
            "changes": {
                "summary": {
                    "availability_ref": {"availability_id": str(avail_id), "revision": 1},
                }
            },
        },
    )
    assert p_ref.status_code == 200, p_ref.text
    assert p_ref.json()["data"]["summary"]["can_plan"] is True
    async with sf() as db:
        row_after = await db.get(PlanningDraft, draft_service_module.resolve_draft_uuid(av_draft_id))
        assert row_after is not None
        saved_ctx = ((row_after.summary or {}).get("_api_meta") or {}).get("ai_context") or {}
        assert "availability_windows" not in saved_ctx

    # 3) P2-1: Thiếu time_constraint + AI trả warning không chặn ở deadline -> KHÔNG xóa TIME_CONSTRAINT_REQUIRED(blocking=True)
    async def fake_missing_tc_with_non_blocking_hint(*_args, **_kwargs) -> TaskExtractionResult:
        return TaskExtractionResult(
            summary="Làm slide 6 trang",
            title="Làm slide 6 trang",
            content="Làm slide 6 trang",
            scope="6 trang",
            time_constraint=None,
            structured_free_windows=[
                ExtractedFreeWindowSchema(
                    kind="specific_date",
                    date="2026-12-01",
                    start_local="09:00",
                    end_local="11:00",
                    raw_phrase="Sáng mai 09:00-11:00",
                )
            ],
            free_time_slots=["Sáng mai 09:00-11:00"],
            is_complete=False,
            has_conflict=False,
            clarification_questions=[],
            clarification_issues=[
                ClarificationIssue(
                    code="DEADLINE_HINT",
                    field_path="deadline",
                    message="Gợi ý chọn hạn sớm.",
                    question="Bạn có muốn đặt hạn sớm không?",
                    blocking=False,
                )
            ],
            generation_tier="tier_1_gemini",
        )

    c_hint = await client.post(
        "/api/v1/drafts",
        headers=_headers("audit-p2-hint-create"),
        json={
            "client_draft_id": f"audit_hint_{uuid4().hex[:8]}",
            "input_source": "text",
            "raw_input": "Làm slide 6 trang rảnh sáng mai 9h-11h",
        },
    )
    assert c_hint.status_code == 201
    hint_draft_id = c_hint.json()["data"]["draft_id"]
    monkeypatch.setattr(
        draft_service_module.ai_service,
        "extract_task_intent",
        fake_missing_tc_with_non_blocking_hint,
    )
    a_hint = await client.post(
        f"/api/v1/drafts/{hint_draft_id}/analyze",
        headers=_headers("audit-p2-hint-analyze"),
        json={
            "expected_summary_revision": 1,
            "expected_planning_input_revision": 1,
            "raw_input": "Làm slide 6 trang rảnh sáng mai 9h-11h",
        },
    )
    assert a_hint.status_code == 200, a_hint.text
    hint_issues = a_hint.json()["data"]["summary"]["clarification_issues"]
    assert a_hint.json()["data"]["summary"]["can_plan"] is False
    assert any(
        i["code"] in {"MISSING_TIME_CONSTRAINT", "TIME_CONSTRAINT_REQUIRED"} and i["blocking"] is True
        for i in hint_issues
    )


@pytest.mark.asyncio
async def test_pr_audit_p2_uf7_feasibility_mismatch_and_mock_compat_stay_lock_free(
    tmp_path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """PR Audit [P2-4, P2-5, P2-6]: Khi feasibility đổi giữa Phase A & Phase B (kể cả diff_matches=True), luồng respond_to_suggestion, và AsyncMock side_effect 2 tham số đều an toàn và không gọi LLM dưới khóa DB."""
    # P2-4: _reschedule_copy phòng thủ cho setting_changed_no_schedule_diff khi có deficit hoặc không có proposal
    deficit_notes, _ = AIService._reschedule_copy(
        "setting_changed_no_schedule_diff",
        True,
        deficit_minutes=30,
    )
    assert deficit_notes[0].startswith("Nhịp độ mới bạn vừa chỉnh cần thêm chút quỹ thời gian.")
    no_prop_notes, _ = AIService._reschedule_copy(
        "setting_changed_no_schedule_diff",
        False,
        deficit_minutes=None,
    )
    assert "cài đặt nhịp làm việc mới" in no_prop_notes[0].lower()

    # P2-5 AsyncMock(side_effect=two_arg_fn) không gây TypeError bất ngờ
    feas_ok = FeasibilityData(status="feasible", confirmable=True, deficit_seconds=0, blocking_reasons=[])

    async def two_arg_fn(reason: str, feas: FeasibilityData) -> tuple[str, str]:
        return (f"asyncmock-2arg:{reason}:{feas.status}", "tier_3_rule_based")

    mock_gen = AsyncMock(side_effect=two_arg_fn)
    with patch.object(reschedule_service, "_generate_uf6_explanation_and_tier", mock_gen):
        out_mock = await reschedule_service._call_uf6_explanation_and_tier(
            "settings_change", feas_ok, has_schedule_diff=False
        )
    assert out_mock == ("asyncmock-2arg:settings_change:feasible", "tier_3_rule_based")

    engine = make_engine(
        f"sqlite+aiosqlite:///{(tmp_path / 'uf7_p2_audit.sqlite3').as_posix()}"
    )
    sf = session_factory(engine)
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)

    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or FROZEN_NOW)
    monkeypatch.setattr(settings_service, "_utc_now", lambda now=None: now or FROZEN_NOW)

    application = FastAPI()
    register_exception_handlers(application)
    application.include_router(api_router)
    holder: dict[str, UUID | None] = {"uid": None}

    async def db_override():
        async with sf() as db:
            yield db

    async def user_override(_request: Request):
        assert holder["uid"] is not None
        return CurrentUser(user_id=str(holder["uid"]))

    application.dependency_overrides[get_db] = db_override
    application.dependency_overrides[get_current_user] = user_override

    try:
        # diff_matches=True (cùng False hoặc cùng True) nhưng feasibility_matches=False (deficit đổi 0 -> >0) -> dùng fallback Python, 0 gọi LLM.
        async with sf() as db:
            ids = await _seed_uf7_nodiff_world(
                db,
                session_duration_seconds=2400,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 2400}],
            )
            step = await db.get(StepRow, ids["step_id"])
            assert step is not None
            step.estimated_base_seconds = 2000
            step.remaining_base_seconds = 2000
            # Ép Task có availability rỗng để Phase B tính ra infeasible(deficit > 0) trong khi precomputed là feasible(deficit=0).
            task_row = await db.get(TaskRow, ids["task_id"])
            assert task_row is not None
            task_row.availability = {"timezone": "Asia/Ho_Chi_Minh", "weekly_rules": [], "date_overrides": []}
            await db.commit()

            async def _forbid_llm(*_args, **_kwargs) -> RescheduleEmpatheticResult:
                raise AssertionError("Không được gọi LLM khi feasibility đã lệch so với precomputed")

            with patch.object(
                reschedule_service.ai_service,
                "generate_reschedule_empathy",
                side_effect=_forbid_llm,
            ):
                prop_feas = await reschedule_service.create_settings_change_proposal(
                    db,
                    owner=ids["user_id"],
                    target_task_id=str(ids["task_id"]),
                    override_preferences={"work_interval_seconds": 900},
                    override_availability={
                        "timezone": "Asia/Ho_Chi_Minh",
                        "weekly_rules": [],
                        "date_overrides": [],
                    },
                    now=FROZEN_NOW,
                    precomputed_empathy=("Phase A AI feasible", "tier_1_gemini"),
                    precomputed_has_schedule_diff=True,
                    precomputed_feasibility=feas_ok,
                )
            await db.commit()
            assert prop_feas.feasibility.status == "infeasible"
            assert prop_feas.generation_tier == "tier_3_rule_based"
            assert "không thể thực thi" not in prop_feas.explanation.lower()

        # Luồng HTTP respond_to_suggestion Phase A -> đổi session sang in_progress -> Phase B không gọi LLM
        async with sf() as db:
            ids_sug = await _seed_uf7_nodiff_world(
                db,
                session_duration_seconds=2400,
                segments=[{"order_index": 0, "kind": "work", "duration_seconds": 2400}],
            )
            step_sug = await db.get(StepRow, ids_sug["step_id"])
            assert step_sug is not None
            step_sug.estimated_base_seconds = 2000
            step_sug.remaining_base_seconds = 2000

            task_b_id = uuid4()
            step_b_id = uuid4()
            sess_b_id = uuid4()
            b_start = datetime(2026, 12, 1, 14, 0, tzinfo=VN_TZ)
            b_end = b_start + timedelta(seconds=720)
            db.add(
                TaskRow(
                    id=task_b_id,
                    user_id=ids_sug["user_id"],
                    revision=1,
                    title="Ghi chú nhỏ B",
                    description="Ghi chú B",
                    scope="2 trang",
                    extra_requirements=[],
                    time_constraint={
                        "mode": "deadline",
                        "at": (FROZEN_NOW + timedelta(days=3)).isoformat(),
                        "timezone": "Asia/Ho_Chi_Minh",
                    },
                    importance=1,
                    status="scheduled",
                    decomposition_state="complete",
                    availability={
                        "timezone": "Asia/Ho_Chi_Minh",
                        "weekly_rules": [
                            {"weekday": wd, "start_local": "08:00", "end_local": "22:00"}
                            for wd in range(1, 8)
                        ],
                        "date_overrides": [],
                    },
                )
            )
            await db.flush()
            db.add(
                StepRow(
                    id=step_b_id,
                    user_id=ids_sug["user_id"],
                    task_id=task_b_id,
                    revision=1,
                    order_index=0,
                    title="Đọc B",
                    expected_output="2 trang B",
                    estimated_base_seconds=480,
                    remaining_base_seconds=480,
                    buffer_multiplier=1.2,
                    estimate_source="ai",
                    status="scheduled",
                )
            )
            await db.flush()
            db.add(
                SessionRow(
                    id=sess_b_id,
                    user_id=ids_sug["user_id"],
                    step_id=step_b_id,
                    revision=1,
                    scheduled_start=b_start,
                    scheduled_end=b_end,
                    micro_task_text="Mở B",
                    micro_task_seconds=120,
                    work_seconds=720,
                    rest_seconds=0,
                    segments=[{"order_index": 0, "kind": "work", "duration_seconds": 720}],
                    duration_seconds=720,
                    schedule_revision=1,
                    status="scheduled",
                    start_state="waiting",
                    start_decision_due_at=b_start + timedelta(minutes=5),
                )
            )
            sugg_id = uuid4()
            db.add(
                AdaptationSuggestion(
                    id=sugg_id,
                    user_id=ids_sug["user_id"],
                    revision=1,
                    kind="buffer_multiplier",
                    sample_count=7,
                    current_value=1.2,
                    suggested_value=1.5,
                    reason="Trung vị 7 Step gần nhất là 1.50.",
                    policy_revision="v2_step_median_checked_inputs",
                    sample_refs=[f"step_{idx}" for idx in range(7)],
                    status="pending",
                )
            )
            await db.commit()
            holder["uid"] = ids_sug["user_id"]

        sug_session_id = ids_sug["session_id"]

        async def _phase_a_sug_empathy(
            feasibility: FeasibilityData,
            *,
            has_schedule_diff: bool = True,
        ) -> tuple[str, str]:
            del feasibility, has_schedule_diff
            async with sf() as bg_db:
                sess = await bg_db.get(SessionRow, sug_session_id)
                assert sess is not None
                sess.status = "in_progress"
                sess.start_state = "started"
                await bg_db.commit()
            return ("Phase A AI suggestion empathy", "tier_1_gemini")

        async def _forbid_phase_b_ai(*_args, **_kwargs) -> tuple[str, str]:
            raise AssertionError("respond_to_suggestion Phase B không được gọi lại LLM dưới khóa ghi")

        with (
            patch.object(
                reschedule_service,
                "generate_settings_change_empathy",
                side_effect=_phase_a_sug_empathy,
            ),
            patch.object(
                reschedule_service,
                "_call_uf6_explanation_and_tier",
                side_effect=_forbid_phase_b_ai,
            ),
        ):
            async with httpx.AsyncClient(
                transport=httpx.ASGITransport(app=application), base_url="http://p2-sugg.local"
            ) as client:
                resp = await client.post(
                    f"/api/v1/suggestions/{sugg_id}/response",
                    headers=_headers("p2-sugg-accept"),
                    json={
                        "expected_suggestion_revision": 1,
                        "expected_preference_revision": 1,
                        "action": "accept",
                    },
                )
                assert resp.status_code == 200, resp.text
                prop_id = resp.json()["data"]["pending_proposal_id"]
                assert prop_id is not None

                prop_res = await client.get(f"/api/v1/proposals/{prop_id}", headers=_headers())
                assert prop_res.status_code == 200, prop_res.text
                assert prop_res.json()["data"]["generation_tier"] == "tier_3_rule_based"
    finally:
        await engine.dispose()


"""UF1 #184: lấy giờ rảnh từ lời người dùng, không dùng hạn chót để lấp giờ thiếu."""

import pytest

from app.schemas.task import ExtractedFreeWindowSchema, LLMTaskExtractionPayload
from app.services.ai_service import ai_service
from app.services.draft.availability_starts import (
    complete_fallback_window,
    ground_availability_starts,
)
from app.utils.vietnamese_itn import normalize_vietnamese_transcript
from tests.test_uf1_e2e_pipeline import FROZEN_NOW
from tests.test_uf1_e2e_pipeline import uf1_e2e_env as uf1_e2e_env

RAW = "Ôn bài chương 5, hạn 23h59, mình rảnh từ 22h30"
DAY = FROZEN_NOW.date().isoformat()
TZ = "Asia/Ho_Chi_Minh"


def _ground(text, windows):
    return ground_availability_starts(
        normalize_vietnamese_transcript(text), windows, now=FROZEN_NOW, timezone=TZ
    )


def _slot(start="22:30", end="23:30", **kw):
    return ExtractedFreeWindowSchema(
        kind="specific_date",
        date=DAY,
        raw_phrase="Khung giờ do AI trả về",
        start_local=start,
        end_local=end,
        **kw,
    )


@pytest.mark.parametrize(
    "text,expected",
    [
        (RAW, "22:30"),
        ("Ôn 5 bài hạn 23h59 mình rảnh từ 22h30", "22:30"),
        ("Hôm nay rảnh từ 19:15, hạn lúc 22:00", "19:15"),
        ("Mình rảnh từ tám giờ tối.", "20:00"),
        ("Mình rảnh từ 21 giờ 30 phút", "21:30"),
        ("Tối nay rảnh từ 8h", "20:00"),
    ],
)
def test_start_survives_missing_extraction(text, expected):
    (w,) = _ground(text, [])
    assert w.is_ambiguous and w.start_local == expected
    assert w.end_local is None and w.duration_minutes is None
    assert expected in w.clarification_hint


@pytest.mark.parametrize(
    "text",
    [
        "Mình không rảnh từ 22h30",
        "Mình bận từ 22h30",
        "Nộp bài trước 22h30",
        "Rảnh từ 22h30 đến 23h30",
        "Mình rảnh từ 22:30-23:30",
        "Mình rảnh từ 22:30, đến 23:30",
        "Hôm nay rảnh từ 22h30 trong 60 phút",
        "Rảnh từ 22h30, à nhầm từ 23h",
    ],
)
def test_preserve_other_meanings_and_explicit_ends(text):
    slots = [_slot()]
    assert _ground(text, slots) == slots


def test_keep_other_slots_and_exclusions():
    other = _slot("15:00", "16:00")
    busy = _slot(op="exclude")
    bad = _slot(end=None, duration_minutes=60)
    assert bad.end_local == "23:30"
    old, excluded, fixed = _ground(RAW, [other, busy, bad])
    assert (old, excluded) == (other, busy)
    assert fixed.start_local == "22:30" and fixed.end_local is None
    assert fixed.duration_minutes is None and fixed.is_ambiguous
    assert bad.end_local == "23:30"


def test_followup_must_be_unambiguous():
    windows = [_slot(end=None), _slot("18:00", None)]
    for text in ["đến 23:15", "hạn đến 23:59"]:
        assert complete_fallback_window(text, windows, now=FROZEN_NOW, timezone=TZ) == windows
    assert (
        complete_fallback_window("đến 23:15 mai", windows[:1], now=FROZEN_NOW, timezone=TZ)
        == windows[:1]
    )


async def _analyze(client, raw, draft=None):
    if draft is None:
        result = await client.post(
            "/api/v1/drafts",
            headers={"Idempotency-Key": "create-open-window"},
            json={
                "client_draft_id": "open-window-184",
                "input_source": "text",
                "raw_input": raw,
                "summary": {"title": raw},
            },
        )
        assert result.status_code == 201, result.text
        draft = result.json()["data"]
        data = {"raw_input": raw}
    else:
        data = {"message": raw}
    revision = draft["summary_revision"]
    result = await client.post(
        f"/api/v1/drafts/{draft['draft_id']}/analyze",
        headers={"Idempotency-Key": f"open-window-{revision}"},
        json={
            **data,
            "expected_summary_revision": revision,
            "expected_planning_input_revision": draft["planning_input_revision"],
        },
    )
    assert result.status_code == 200, result.text
    return result.json()["data"]


def _offline(monkeypatch):
    monkeypatch.setattr(ai_service, "_get_gemini_client", lambda: None)
    monkeypatch.setattr(ai_service, "_get_groq_client", lambda: None)


@pytest.mark.parametrize("mode", ["drop", "end", "deadline", "duration", "offline"])
async def test_summary_uses_users_start_only(uf1_e2e_env, monkeypatch, mode):
    async def provider(**kwargs):
        windows = {
            "drop": [],
            "end": [_slot()],
            "deadline": [_slot(end="23:59")],
            "duration": [_slot(end=None, duration_minutes=60)],
        }[mode]
        return LLMTaskExtractionPayload(
            title="Ôn chương 5",
            content="Ôn bài chương 5",
            scope="1 chương",
            structured_free_windows=windows,
            is_complete=False,
            summary="Ôn bài",
        ), "tier_1_gemini"

    if mode == "offline":
        _offline(monkeypatch)
    else:
        monkeypatch.setattr(ai_service, "_execute_hedged_structured", provider)
    draft = await _analyze(uf1_e2e_env["client"], RAW)
    summary = draft["summary"]
    assert not summary["can_plan"] and not summary["availability"]
    questions = [
        i["question"]
        for i in summary["clarification_issues"]
        if i["field_path"] == "availability" and i["blocking"]
    ]
    assert any("22:30" in q and "đến mấy giờ" in q for q in questions)
    assert all("23:30" not in q and "23:59" not in q for q in questions)


@pytest.mark.parametrize(
    "text,answer,start,end",
    [
        (RAW, "đến 23h15 hôm nay", "22:30", "23:15"),
        ("Ôn 5 bài, hôm nay mình rảnh từ 19h15", "trong 30 phút", "19:15", "19:45"),
        ("Ôn 5 bài, hôm nay mình rảnh từ 19h trong 90 phút", None, "19:00", "20:30"),
        ("Ôn 5 bài, hôm nay mình rảnh từ 19h đến 20h", None, "19:00", "20:00"),
    ],
)
async def test_fallback_explicit_evidence(uf1_e2e_env, monkeypatch, text, answer, start, end):
    _offline(monkeypatch)
    client = uf1_e2e_env["client"]
    draft = await _analyze(client, text)
    if answer:
        draft = await _analyze(client, answer, draft)
    summary = draft["summary"]
    slot = summary["availability"]["date_overrides"][0]["intervals"][0]
    assert (slot["start_local"][:5], slot["end_local"][:5]) == (start, end)
    assert not any(
        i["code"] == "AI_AVAILABILITY_INCOMPLETE" for i in summary["clarification_issues"]
    )


@pytest.mark.parametrize("answer", ["đến 23h15", "trong 45 phút"])
async def test_fallback_asks_only_for_missing_day(uf1_e2e_env, monkeypatch, answer):
    _offline(monkeypatch)
    client = uf1_e2e_env["client"]
    draft = await _analyze(client, RAW)
    draft = await _analyze(client, answer, draft)
    summary = draft["summary"]
    questions = [
        i["question"] for i in summary["clarification_issues"]
        if i["field_path"] == "availability" and i["blocking"]
    ]
    assert not summary["can_plan"] and not summary["availability"]
    assert questions == ["Bạn rảnh từ 22:30 đến 23:15 vào ngày nào?"]
    draft = await _analyze(client, "hôm nay", draft)
    summary = draft["summary"]
    day = summary["availability"]["date_overrides"][0]
    assert day["date"] == DAY
    slot = day["intervals"][0]
    assert (slot["start_local"][:5], slot["end_local"][:5]) == ("22:30", "23:15")
    assert not any(i["field_path"] == "availability" for i in summary["clarification_issues"])

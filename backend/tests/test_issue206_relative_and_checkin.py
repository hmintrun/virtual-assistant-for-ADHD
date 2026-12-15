"""UF1/UF5: neo mốc tương đối vào thời điểm nhận yêu cầu và gợi ý tiến độ."""

from unittest.mock import AsyncMock

import pytest

from app.services.checkin_hint import checkin_hint
from app.services.draft.availability_starts import relative_availability
from app.services.voice_service import SttResult
from tests.test_issue184_availability_starts import _analyze, _offline
from tests.test_uf1_e2e_pipeline import FROZEN_NOW
from tests.test_uf1_e2e_pipeline import uf1_e2e_env as uf1_e2e_env


@pytest.mark.parametrize(
    "phrase",
    [
        "còn 10 phút nữa hết hạn",
        "mình không rảnh từ 10 phút nữa",
        "10 phút nữa mình chưa rảnh",
        "đọc 10 phút nữa",
        "tối nay rảnh từ 19:00 đến 20:00",
        "10 phút nữa",
        "mình rảnh từ 10 phút nữa hoặc sau 20 phút",
        "mình rảnh tối nay và rảnh sáng mai",
    ],
)
def test_do_not_invent_availability(phrase):
    assert relative_availability(phrase, now=FROZEN_NOW) is None


def test_midnight_and_short_answer():
    slot = relative_availability(
        "10 phút nữa", now=FROZEN_NOW.replace(hour=23, minute=55), answering_availability=True
    )
    assert slot.date == "2026-11-19" and slot.start_local == "00:05" and slot.end_local is None
    assert "19/11" in slot.clarification_hint


@pytest.mark.parametrize(
    "phrase,expected",
    [
        ("mình rảnh từ mười phút nữa", "09:10"),
        ("10 phút nữa mình rảnh", "09:10"),
        ("mình rảnh sau 30 phút", "09:30"),
        ("mình rảnh tối nay", "tối nay"),
    ],
)
async def test_ask_only_missing_hours(uf1_e2e_env, monkeypatch, phrase, expected):
    _offline(monkeypatch)
    client = uf1_e2e_env["client"]
    d = await _analyze(client, "Ôn bài chương 5, hạn 23h59, " + phrase)
    summary = d["summary"]
    assert not summary["availability"] and not summary["can_plan"]
    qs = [
        i["question"].lower()
        for i in summary["clarification_issues"]
        if i["field_path"] == "availability" and i["blocking"]
    ]
    assert len(qs) == 1 and expected in qs[0] and "ngày nào" not in qs[0]
    if expected != "tối nay":
        updated = await _analyze(client, "đến 10h", d)
        interval = updated["summary"]["availability"]["date_overrides"][0]["intervals"][0]
        assert interval["start_local"][:5] == expected and interval["end_local"][:5] == "10:00"


@pytest.mark.parametrize("detail", ["trong 30 phút", "đến 9h40"])
async def test_delay_is_not_duration(uf1_e2e_env, monkeypatch, detail):
    _offline(monkeypatch)
    d = await _analyze(
        uf1_e2e_env["client"], "Ôn bài chương 5, hạn 23h59, mình rảnh từ 10 phút nữa " + detail
    )
    interval = d["summary"]["availability"]["date_overrides"][0]["intervals"][0]
    assert interval["start_local"][:5] == "09:10" and interval["end_local"][:5] == "09:40"


@pytest.mark.parametrize(
    "text",
    [
        "mình chưa làm được một nửa",
        "còn nửa giờ",
        "làm được một nửa không?",
        "một nửa giờ",
        "mình làm được 50% hay 70%",
        "làm xong rồi",
    ],
)
def test_progress_rejects_ambiguous_speech(text):
    assert checkin_hint(text) is None


@pytest.mark.parametrize(
    "text",
    [
        "làm được một nửa",
        "Mình làm được một nửa rồi.",
        "Tôi hoàn thành 50%.",
        "mình còn một nửa",
        "Tôi hoàn thành 50 phần trăm",
        "một nửa",
    ],
)
@pytest.mark.parametrize(
    "purpose,low", [("uf5_checkin", False), ("uf5_checkin", True), ("uf1_input", False)]
)
async def test_transcription_returns_hint_only_for_clear_checkin(uf1_e2e_env, text, purpose, low):
    service = AsyncMock()
    service.transcribe.return_value = SttResult(
        text=text, provider="fake", latency_ms=1, low_confidence=low
    )
    uf1_e2e_env["set_voice_service"](service)
    for _ in range(2):
        r = await uf1_e2e_env["client"].post(
            "/api/v1/voice/transcriptions",
            headers={"Idempotency-Key": "hint-206"},
            data={"purpose": purpose, "device_id": "test"},
            files={"file": ("voice.wav", b"RIFF-test", "audio/wav")},
        )
        assert r.status_code == 200, r.text
        data = r.json()["data"]
        assert data["text"] == text
        hint = data.get("checkin_hint")
        if purpose == "uf5_checkin" and not low:
            assert hint["session_outcome"] == "partial"
            assert hint["completed_percent"] == hint["remaining_percent"] == 50
        else:
            assert hint is None
    service.transcribe.assert_awaited_once()


@pytest.mark.parametrize(
    "reply,detail,expected",
    [
        ("10 phút nữa", "đến 10h", ("09:10", "10:00")),
        ("tối nay", "từ 19h đến 21h", ("19:00", "21:00")),
    ],
)
async def test_short_replies(uf1_e2e_env, monkeypatch, reply, detail, expected):
    _offline(monkeypatch)
    client = uf1_e2e_env["client"]
    d = await _analyze(client, "Ôn 2 chương, hạn 23h59")
    d = await _analyze(client, reply, d)
    assert not d["summary"]["availability"]
    d = await _analyze(client, detail, d)
    slot = d["summary"]["availability"]["date_overrides"][0]["intervals"][0]
    assert (slot["start_local"][:5], slot["end_local"][:5]) == expected
    assert not any(i["field_path"] == "availability" for i in d["summary"]["clarification_issues"])

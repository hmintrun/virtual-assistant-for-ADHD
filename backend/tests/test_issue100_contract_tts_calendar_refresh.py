"""Tests for Issue #100: giới hạn runtime TTS & CalendarRefreshResponse."""

from __future__ import annotations

import json
from pathlib import Path
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from app.api.deps import get_current_user, get_db
from app.core.config import MAX_TTS_TEXT_CHARS, Settings, settings
from app.core.database import make_engine, session_factory
from app.core.security import resolve_dev_current_user
from app.main import app
from app.models.base import Base
from app.models.calendar import CalendarConnection
from app.models.planning import PlanningDraft as DraftRow
from app.models.session import Session as SessionModel
from app.models.step import Step as StepModel
from app.models.task import Task as TaskModel
from app.models.user import User
from app.schemas.calendar import CalendarRefreshResponse
from app.schemas.voice import TtsSynthesizeRequest
from app.services.calendar_service import _resolve_uuid
from app.services.credential_crypto import encrypt_credentials
from app.services.google_calendar_client import reset_fake_calendar_client
from app.services.voice_service import FakeTtsProvider, TtsService
from tests.test_gemini_tts_stream import _FakeModels, _response, _streamer

DOCS = Path(__file__).resolve().parents[2] / "docs/backend"


@pytest.fixture
async def client_db():
    reset_fake_calendar_client()
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)

    async def _get_db():
        async with factory() as db:
            yield db

    async def _get_user():
        return resolve_dev_current_user()

    app.dependency_overrides[get_db] = _get_db
    app.dependency_overrides[get_current_user] = _get_user
    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            yield client, factory
    finally:
        app.dependency_overrides.pop(get_db, None)
        app.dependency_overrides.pop(get_current_user, None)
        await engine.dispose()
        reset_fake_calendar_client()


def test_tts_request_schema_matches_configurable_ceiling():
    assert Settings.model_fields["VOICE_TTS_MAX_CHARS"].default == 600
    field_info = TtsSynthesizeRequest.model_fields["text"]
    max_len_meta = next(
        (m.max_length for m in field_info.metadata if hasattr(m, "max_length")),
        None,
    )
    config_max = next(m.le for m in Settings.model_fields["VOICE_TTS_MAX_CHARS"].metadata if hasattr(m, "le"))
    assert max_len_meta == config_max == MAX_TTS_TEXT_CHARS


def test_openapi_snapshot_describes_tts_limit_and_calendar_refresh_dto():
    spec = json.loads((DOCS / "openapi.json").read_text(encoding="utf-8"))
    tts_text = spec["components"]["schemas"]["TtsSynthesizeRequest"]["properties"]["text"]
    assert tts_text["maxLength"] == MAX_TTS_TEXT_CHARS
    assert "VOICE_TTS_MAX_CHARS" in tts_text["description"]
    assert tts_text["minLength"] == 1

    cal_schema = spec["components"]["schemas"]["CalendarRefreshResponse"]
    props = cal_schema["properties"]
    assert props["status"]["type"] == "string"
    for count_field in (
        "links_enqueued",
        "jobs_processed",
        "links_checked",
        "links_deleted_externally",
        "links_diverged",
    ):
        assert props[count_field]["type"] == "integer"
        assert props[count_field]["minimum"] == 0

    for path in (
        "/api/v1/calendar/connections/{connection_id}/refresh",
        "/api/v1/calendar/connections/{connection_id}/sync-now",
    ):
        resp_ref = spec["paths"][path]["post"]["responses"]["200"]["content"]["application/json"]["schema"]["$ref"]
        env_name = resp_ref.rsplit("/", 1)[-1]
        data_ref = spec["components"]["schemas"][env_name]["properties"]["data"]["$ref"]
        assert data_ref.endswith("/CalendarRefreshResponse")


@pytest.mark.parametrize("endpoint", ["tts", "tts/stream"])
@pytest.mark.parametrize(
    ("limit", "length", "expected_status", "error_code"),
    [
        (600, 599, 200, None),
        (600, 600, 200, None),
        (600, 601, 422, "TTS_TEXT_TOO_LONG"),
        (1000, 800, 200, None),
        (400, 401, 422, "TTS_TEXT_TOO_LONG"),
        (2000, 2000, 200, None),
        (2000, 2001, 422, "VALIDATION_ERROR"),
    ],
)
async def test_tts_endpoint_boundary_lengths(client_db, endpoint, limit, length, expected_status, error_code):
    client, _ = client_db
    fake_tts = TtsService(FakeTtsProvider(), max_chars=limit)
    fake_streamer = _streamer(_FakeModels([_response(b"\x00\x00")]), max_chars=limit)
    with (
        patch("app.api.v1.voice.get_tts_service", return_value=fake_tts),
        patch("app.api.v1.voice.get_gemini_tts_streamer", return_value=fake_streamer),
    ):
        resp = await client.post(f"/api/v1/voice/{endpoint}", json={"text": "Ă" * length})
    assert resp.status_code == expected_status, resp.text
    if error_code:
        assert resp.json()["error"]["code"] == error_code
    elif endpoint == "tts":
        assert resp.json()["data"]["provider"] == "fake"
    else:
        assert resp.content == b"\x00\x00"


@pytest.mark.parametrize(
    ("length", "status", "code"),
    [(400, 503, "TTS_UNAVAILABLE"), (401, 422, "TTS_TEXT_TOO_LONG")],
)
async def test_tts_stream_validates_configured_length_with_provider_disabled(
    client_db, monkeypatch, length, status, code,
):
    client, _ = client_db
    monkeypatch.setattr(settings, "VOICE_TTS_MAX_CHARS", 400)
    with patch("app.api.v1.voice.get_gemini_tts_streamer", return_value=None):
        response = await client.post("/api/v1/voice/tts/stream", json={"text": "Ă" * length})
    assert response.status_code == status
    assert response.json()["error"]["code"] == code


async def test_calendar_refresh_and_sync_now_return_integer_dto(client_db):
    from datetime import UTC, datetime, timedelta
    from uuid import uuid4

    client, factory = client_db
    user = resolve_dev_current_user()
    uid = _resolve_uuid(user.user_id)
    now = datetime.now(UTC)

    async with factory() as db:
        db.add(User(id=uid, email=user.email, display_name=user.display_name, is_active=True))
        await db.flush()
        conn_id = uuid4()
        conn = CalendarConnection(
            id=conn_id,
            user_id=uid,
            provider="google",
            account_ref="test-google@example.com",
            granted_scopes=["https://www.googleapis.com/auth/calendar"],
            connection_state="connected",
            read_calendar_ids=["primary"],
            write_calendar_id="primary",
            credential_ref=encrypt_credentials(
                {
                    "access_token": "fake-access",
                    "refresh_token": "fake-refresh",
                    "expires_in": 3600,
                    "stored_at": now.isoformat(),
                    "user_id": str(uid),
                    "connection_id": str(conn_id),
                }
            ),
            revision=1,
        )
        db.add(conn)
        draft = DraftRow(
            id=uuid4(),
            user_id=uid,
            client_draft_id="d-issue-100",
            raw_input="Test calendar refresh",
            input_source="text",
            stage="confirmed",
            summary={"title": "Test"},
            summary_revision=1,
            planning_input_revision=1,
            summary_confirmed_revision=1,
        )
        db.add(draft)
        await db.flush()
        task = TaskModel(
            id=uuid4(),
            user_id=uid,
            source_draft_id=draft.id,
            title="Task Issue 100",
            scope="Backfill check",
            time_constraint={
                "kind": "deadline",
                "start_at": now.isoformat(),
                "deadline_at": (now + timedelta(days=2)).isoformat(),
                "finish_by_at": None,
                "input_timezone": "Asia/Ho_Chi_Minh",
            },
            status="scheduled",
            importance=3,
            decomposition_state="ready",
        )
        db.add(task)
        await db.flush()
        step = StepModel(
            id=uuid4(),
            user_id=uid,
            task_id=task.id,
            order_index=0,
            title="Step 1",
            expected_output="Done",
            estimated_base_seconds=1500,
            remaining_base_seconds=1500,
            buffer_multiplier=1.0,
            estimate_source="user",
            status="scheduled",
        )
        db.add(step)
        await db.flush()
        sess = SessionModel(
            id=uuid4(),
            user_id=uid,
            step_id=step.id,
            scheduled_start=now + timedelta(hours=2),
            scheduled_end=now + timedelta(hours=2, minutes=25),
            title="Session Issue 100",
            work_seconds=1500,
            rest_seconds=0,
            segments=[{"kind": "work", "duration_seconds": 1500}],
            duration_seconds=1500,
            schedule_revision=1,
            status="scheduled",
            start_state="waiting",
        )
        db.add(sess)
        await db.commit()
        conn_id = conn.id

    r1 = await client.post(f"/api/v1/calendar/connections/{conn_id}/refresh", json={})
    assert r1.status_code == 200, r1.text
    d1 = r1.json()["data"]
    CalendarRefreshResponse.model_validate(d1)
    assert d1["status"] == "refreshed"
    assert isinstance(d1["links_enqueued"], int) and d1["links_enqueued"] > 0
    for key in (
        "links_enqueued",
        "jobs_processed",
        "links_checked",
        "links_deleted_externally",
        "links_diverged",
    ):
        assert type(d1[key]) is int

    r2 = await client.post(f"/api/v1/calendar/connections/{conn_id}/sync-now", json={})
    assert r2.status_code == 200, r2.text
    d2 = r2.json()["data"]
    CalendarRefreshResponse.model_validate(d2)
    for key in (
        "links_enqueued",
        "jobs_processed",
        "links_checked",
        "links_deleted_externally",
        "links_diverged",
    ):
        assert type(d2[key]) is int

    async with factory() as db:
        conns = (await db.scalars(select(CalendarConnection))).all()
        assert len(conns) == 1

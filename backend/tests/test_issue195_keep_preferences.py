from datetime import datetime
from uuid import UUID

import pytest
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from app.api.deps import get_current_user
from app.core.database import get_db
from app.main import app
from app.models.execution import SessionRun
from app.models.planning import ScheduleVersion
from app.models.session import Session
from app.models.settings import SettingChangeRequest
from app.services import reschedule_service, settings_service
from tests.test_w312_w317_uf7_settings_suggestions import (
    TZ_VN,
    _auth_headers,
    _make_client_env,
    _seed_future_task_and_session,
    _seed_user_with_prefs,
)


@pytest.mark.parametrize("mode", ["save", "discard", "stale", "wrong_revision", "active"])
async def test_keep_schedule_preferences(monkeypatch, mode):
    engine, sf = await _make_client_env()
    fixed = datetime(2026, 11, 2, 10, 30, tzinfo=TZ_VN)
    monkeypatch.setattr(reschedule_service, "_current_utc_now", lambda now=None: now or fixed)
    monkeypatch.setattr(settings_service, "_utc_now", lambda now=None: now or fixed)

    async def snapshot():
        async with sf() as db:
            sessions = (await db.scalars(select(Session).where(Session.user_id == owner))).all()
            versions = (await db.scalars(select(ScheduleVersion.id))).all()
            running = await db.get(SessionRun, ids["run_id"])
            return (
                [(s.id, s.scheduled_start, s.scheduled_end, s.work_seconds, s.rest_seconds,
                  s.schedule_revision, s.status, s.segments) for s in sessions],
                versions,
                running.settings_snapshot if running else None,
            )

    try:
        async with sf() as db:
            owner = await _seed_user_with_prefs(db, buffer_multiplier=1.2, effective_revision=1)
            ids = await _seed_future_task_and_session(db, owner, with_active_run=mode == "active")
        before = await snapshot()
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test/api/v1/") as client:
            async def read_pref():
                return (await client.get("preferences", headers=_auth_headers(owner))).json()["data"]
            old = await read_pref()
            prefs = dict(work_interval_seconds=1800, rest_interval_seconds=420,
                         reminder_style="firm", reminder_offsets=[600, 300])
            created = await client.post(
                "settings/change-requests", headers=_auth_headers(owner, "new-preferences-195"),
                json={"expected_preferences_revision": 1, "changes": {"preferences": prefs}},
            )
            assert created.status_code == 200, created.text
            data = created.json()["data"]
            assert data["pending_proposal_id"]
            url = f"proposals/{data['pending_proposal_id']}/reject"
            if mode == "stale":
                async with sf() as db:
                    change = await db.get(SettingChangeRequest, UUID(data["change_request_id"]))
                    change.requested_revision += 1
                    await db.commit()
            payload = {"expected_proposal_revision": 2 if mode == "wrong_revision" else 1}
            if mode != "discard":
                payload["save_preferences"] = True
            headers = _auth_headers(owner, "decide-schedule-195")
            saved = await client.post(url, headers=headers, json=payload)
            if mode in ("stale", "wrong_revision"):
                assert saved.status_code == 409, saved.text
                assert (await read_pref())["pending_proposal_id"] == data["pending_proposal_id"]
            else:
                assert saved.status_code == 200, saved.text
                expected = "unchanged" if mode == "discard" else "preferences_applied"
                assert saved.json()["data"]["requested_state"] == expected
                replay = await client.post(url, headers=headers, json=payload)
                assert replay.json()["data"] == saved.json()["data"]
                async with sf() as db:
                    change = await db.get(SettingChangeRequest, UUID(data["change_request_id"]))
                    assert change.application_state == ("cancelled" if mode == "discard" else "applied")
            current = await read_pref()
            for k, v in prefs.items():
                assert current[k] == (v if mode in ("save", "active") else old[k])
            if mode in ("save", "active"):
                assert current["effective_revision"] == 2
                assert current["pending_proposal_id"] is None
        assert await snapshot() == before
    finally:
        app.dependency_overrides.pop(get_db, None)
        app.dependency_overrides.pop(get_current_user, None)
        await engine.dispose()

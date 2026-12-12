"""#143. Nguồn gợi ý UF1 qua FastAPI với hai lịch đọc và hai lịch ghi."""

from __future__ import annotations

from datetime import datetime, timedelta
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit
from uuid import uuid4
from zoneinfo import ZoneInfo

from httpx import ASGITransport, AsyncClient

from app.api.deps import get_db
from app.core.database import make_engine, session_factory
from app.main import app
from app.models import Base
from app.services.draft.calendar_review import read_source_key
from app.services.google_calendar_client import (
    CalendarClientError,
    get_calendar_client,
    reset_fake_calendar_client,
)

LOCAL = ZoneInfo("Asia/Ho_Chi_Minh")


async def test_read_source_change_advisory():
    reset_fake_calendar_client()
    engine = make_engine("sqlite+aiosqlite:///:memory:")
    async with engine.begin() as conn:
        await conn.run_sync(Base.metadata.create_all)
    factory = session_factory(engine)

    async def local_db():
        async with factory() as db:
            yield db

    app.dependency_overrides[get_db] = local_db
    start = (datetime.now(LOCAL) + timedelta(days=2)).replace(
        hour=19, minute=0, second=0, microsecond=0
    )
    end = start + timedelta(hours=1)

    try:
        fake = get_calendar_client()
        read_a, read_b = [x["id"] for x in fake.mock_calendars[:2]]
        for writer in ("qa-write-a", "qa-write-b"):
            fake.mock_calendars.append(
                {"id": writer, "summary": writer, "primary": False, "accessRole": "writer"}
            )
        fake.mock_events[read_a] = []
        fake.mock_events[read_b] = [
            {
                "id": "qa-busy",
                "summary": "Giờ bận tổng hợp",
                "start": {"dateTime": start.isoformat()},
                "end": {"dateTime": end.isoformat()},
                "transparency": "opaque",
                "status": "confirmed",
            }
        ]
        transport = ASGITransport(app=app)
        async with AsyncClient(transport=transport, base_url="http://test/api/v1") as client:

            async def call(method, path, body=None, params=None):
                response = await client.request(
                    method, path, json=body, params=params, headers={"Idempotency-Key": uuid4().hex}
                )
                response.raise_for_status()
                return response.json()["data"]

            auth = await call("POST", "/calendar/authorizations", {"device_id": "qa-proof"})
            query = {
                k: v[0]
                for k, v in parse_qs(urlsplit(auth["auth_url"]).query).items()
                if k in {"state", "code"}
            }
            callback = await client.get("/calendar/oauth/callback", params=query)
            assert callback.status_code == 302
            conn = (await call("GET", "/calendar/connections"))[0]
            cid = conn["connection_id"]

            async def select(reader, writer):
                preview = await call(
                    "POST",
                    f"/calendar/connections/{cid}/configuration-previews",
                    {"read_calendar_ids": [reader], "write_calendar_id": writer},
                )
                await call(
                    "POST",
                    f"/calendar/configuration-previews/{preview['preview_id']}/confirm",
                    {"expected_preview_revision": preview["preview_revision"]},
                )

            async def suggestions():
                data = await call(
                    "GET",
                    f"/calendar/connections/{cid}/free-slot-suggestions",
                    params={"window_start": start.isoformat(), "window_end": end.isoformat()},
                )
                return data["slots"]

            await select(read_a, "qa-write-a")
            slots = await suggestions()
            assert len(slots) == 1
            draft = await call(
                "POST",
                "/drafts",
                {
                    "client_draft_id": uuid4().hex,
                    "input_source": "text",
                    "calendar_selections": [slots[0]["selection"]],
                    "raw_input": "Đọc một chương tài liệu QA",
                    "summary": {
                        "title": "QA – Đọc tài liệu",
                        "scope": "Đọc một chương",
                        "time_constraint": {
                            "kind": "deadline",
                            "start_at": start.isoformat(),
                            "deadline_at": end.isoformat(),
                            "input_timezone": LOCAL.key,
                        },
                        "availability": {
                            "timezone": LOCAL.key,
                            "date_overrides": [
                                {
                                    "date": start.date().isoformat(),
                                    "intervals": [
                                        {"start_local": "19:00", "end_local": "20:00"},
                                        {"start_local": "21:00", "end_local": "22:00"},
                                    ],
                                }
                            ],
                        },
                    },
                },
            )
            await select(read_a, "qa-write-b")
            path = f"/drafts/{draft['draft_id']}"
            selection = slots[0]["selection"]
            assert draft["calendar_selections"] == [selection]
            with patch.object(fake, "list_events", side_effect=AssertionError("write-only")):
                assert (await call("GET", path))["availability_reviews"] == []

            await select(read_b, "qa-write-b")
            assert await suggestions() == []
            with patch.object(fake, "list_events", wraps=fake.list_events) as fetch:
                updated = await call("GET", path)
                assert fetch.await_count == 1
            assert updated["summary_revision"] == draft["summary_revision"] == 1
            assert updated["planning_input_revision"] == draft["planning_input_revision"]
            assert updated["summary"] == draft["summary"]
            assert updated["availability_reviews"] == [
                {"selection": selection, "status": "conflict", "reason": "CALENDAR_BUSY"}
            ]

            # Giao một phần, chạm biên, sự kiện trong suốt, lỗi mạng.
            event = fake.mock_events[read_b][0]
            event["start"]["dateTime"] = (end - timedelta(minutes=1)).isoformat()
            assert (await call("GET", path))["availability_reviews"][0]["status"] == "conflict"
            event["transparency"] = "transparent"
            assert (await call("GET", path))["availability_reviews"][0]["status"] == "valid"
            event["transparency"] = "opaque"
            event["end"]["dateTime"] = (end + timedelta(minutes=5)).isoformat()
            event["start"]["dateTime"] = end.isoformat()
            assert (await call("GET", path))["availability_reviews"][0]["status"] == "valid"
            with patch.object(fake, "list_events", side_effect=CalendarClientError("offline")):
                unavailable = await call("GET", path)
                assert unavailable["availability_reviews"][0]["status"] == "unverified"
                assert unavailable["summary"] == draft["summary"]

            async def change_while_waiting(*args, **kwargs):
                await select(read_a, "qa-write-b")
                return [event]

            with patch.object(fake, "list_events", side_effect=change_while_waiting):
                stale = await call("GET", path)
                assert stale["availability_reviews"][0]["reason"] == "SOURCE_CHANGED"
            assert (await call("GET", path))["availability_reviews"] == []

            async def edit(changes, revision=1):
                return await client.patch(
                    path,
                    headers={"Idempotency-Key": uuid4().hex},
                    json={
                        "expected_summary_revision": revision,
                        "expected_planning_input_revision": revision,
                        "changes": changes,
                    },
                )

            availability = draft["summary"]["availability"]
            for invalid in (
                dict(selection, connection_id=str(uuid4())),
                dict(selection, end_at=(end + timedelta(minutes=1)).isoformat()),
            ):
                response = await edit(
                    {"summary": {"availability": availability}, "calendar_selections": [invalid]}
                )
                assert response.status_code == 422

            assert (await edit({"summary": {"title": "Đọc sách buổi tối"}})).status_code == 200
            assert (await call("GET", path))["calendar_selections"] == [selection]
            availability["date_overrides"][0]["intervals"][0]["start_local"] = "19:15"
            assert (await edit({"summary": {"availability": availability}}, 2)).status_code == 200
            after = await call("GET", path)
            assert after["calendar_selections"] == [] and after["availability_reviews"] == []

            availability["date_overrides"][0]["intervals"][0]["start_local"] = "19:00"
            reselect = await edit(
                {"summary": {"availability": availability}, "calendar_selections": [selection]},
                revision=3,
            )
            assert reselect.status_code == 200, reselect.text
            assert (await call("GET", path))["calendar_selections"] == [selection]
            clear = await edit(
                {"summary": {"availability": availability}, "calendar_selections": []}, revision=4
            )
            assert clear.status_code == 200, clear.text
            assert not (await call("GET", path))["calendar_selections"]

            # Client cũ chỉ gửi giờ rảnh. API không tự gán nguồn cho giờ nhập tay.
            manual = await call(
                "POST",
                "/drafts",
                {
                    "client_draft_id": uuid4().hex,
                    "input_source": "text",
                    "raw_input": "Nháp nhập tay",
                    "summary": {"availability": availability},
                },
            )
            with patch.object(fake, "list_events", side_effect=AssertionError("manual")):
                old = await call("GET", f"/drafts/{manual['draft_id']}")
                assert not old["availability_reviews"]
    finally:
        app.dependency_overrides.pop(get_db, None)
        reset_fake_calendar_client()
        await engine.dispose()


def test_source_id_ignores_order_duplicates_and_primary_alias():
    conn_id = uuid4()
    assert read_source_key(conn_id, "reader", ["primary", "other"]) == read_source_key(
        conn_id, "reader", ["other", "reader", "other"]
    )
    assert read_source_key(conn_id, "reader", []) != read_source_key(conn_id, "reader", ["other"])

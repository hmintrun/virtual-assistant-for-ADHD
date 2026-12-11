"""Issue #95: Thought audio blob storage, download, transcribe, Zero-AI guard, and 30-day TTL."""

from __future__ import annotations

import hashlib
import time
from datetime import UTC, datetime, timedelta
from uuid import UUID, uuid4

import pytest
from httpx import AsyncClient
from sqlalchemy import event, func, select

from app.core.errors import AppError
from app.models import SessionRun, Thought, ThoughtAudioBlob, User
from app.models.thought import THOUGHT_AUDIO_MAX_BYTES
from app.services import maintenance_worker, thought_service
from app.services.voice_service import SttResult
from tests import test_w05_execution_checkin as baseline

w05_env = baseline.w05_env
w05_client = baseline.w05_client
_start_run = baseline._start_run


def _sample_wav(payload: bytes = b"\x01\x02\x03\x04" * 64) -> bytes:
    size = 36 + len(payload)
    return (
        b"RIFF"
        + size.to_bytes(4, "little")
        + b"WAVEfmt "
        + (16).to_bytes(4, "little")
        + (1).to_bytes(2, "little")
        + (1).to_bytes(2, "little")
        + (16000).to_bytes(4, "little")
        + (32000).to_bytes(4, "little")
        + (2).to_bytes(2, "little")
        + (16).to_bytes(2, "little")
        + b"data"
        + len(payload).to_bytes(4, "little")
        + payload
    )


def _sample_m4a(payload: bytes = b"\x00\x00\x00\x08mdat" + b"\xaa\xbb" * 64) -> bytes:
    return b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom" + payload


def _sample_aac(frame_body: bytes = b"\x55\x66" * 32) -> bytes:
    frame_len = 7 + len(frame_body)
    header = bytes(
        [
            0xFF,
            0xF1,
            0x50,
            0x80 | ((frame_len >> 11) & 0x03),
            (frame_len >> 3) & 0xFF,
            ((frame_len & 0x07) << 5) | 0x1F,
            0xFC,
        ]
    )
    return header + frame_body


class _RecordingSttService:
    def __init__(self, transcript: str = "Tối nay lúc 8 giờ rưỡi ôn lại chương 3") -> None:
        self.transcript = transcript
        self.calls: list[dict[str, object]] = []

    async def transcribe(self, audio_bytes: bytes, *, content_type: str, **kwargs):
        self.calls.append({"size": len(audio_bytes), "content_type": content_type, **kwargs})
        return SttResult(
            text=self.transcript,
            provider="fake_stt",
            latency_ms=42,
            low_confidence=False,
        )


async def _create_thought(
    client: AsyncClient,
    *,
    input_type: str = "audio",
    source_run_id: str | None = None,
    text_content: str | None = None,
) -> dict:
    res = await client.post(
        "/api/v1/thoughts",
        headers={"Idempotency-Key": str(uuid4())},
        json={
            "client_thought_id": str(uuid4()),
            "source_run_id": source_run_id,
            "input_type": input_type,
            "capture_state": "saved",
            "attempt_count": 1,
            "text_content": text_content,
        },
    )
    assert res.status_code == 201, res.text
    return res.json()["data"]


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("ext", "payload_fn", "expected_mime", "upload_mode"),
    [
        ("m4a", _sample_m4a, "audio/mp4", "raw"),
        ("aac", _sample_aac, "audio/aac", "multipart"),
        ("wav", _sample_wav, "audio/wav", "raw"),
    ],
)
async def test_upload_and_download_thought_audio_formats(
    w05_env,
    w05_client,
    ext: str,
    payload_fn,
    expected_mime: str,
    upload_mode: str,
):
    thought = await _create_thought(w05_client)
    tid = thought["thought_id"]
    raw_bytes = payload_fn()
    expected_sha = hashlib.sha256(raw_bytes).hexdigest()

    if upload_mode == "raw":
        up = await w05_client.put(
            f"/api/v1/thoughts/{tid}/audio",
            headers={"Idempotency-Key": str(uuid4()), "Content-Type": expected_mime},
            content=raw_bytes,
        )
    else:
        up = await w05_client.put(
            f"/api/v1/thoughts/{tid}/audio",
            headers={"Idempotency-Key": str(uuid4())},
            files={"file": (f"note.{ext}", raw_bytes, expected_mime)},
        )

    assert up.status_code == 200, up.text
    data = up.json()["data"]
    assert data["thought_id"] == tid
    assert data["content_type"] == expected_mime
    assert data["byte_size"] == len(raw_bytes)
    assert data["sha256"] == expected_sha
    assert data["audio_storage_ref"] == f"db://thought_audio_blobs/{tid}"
    assert data["retention_expires_at"] is not None

    dl = await w05_client.get(f"/api/v1/thoughts/{tid}/audio")
    assert dl.status_code == 200
    assert dl.headers["content-type"].startswith(expected_mime)
    assert dl.headers["etag"] == f'"{expected_sha}"'
    assert dl.content == raw_bytes
    assert hashlib.sha256(dl.content).hexdigest() == expected_sha


@pytest.mark.asyncio
async def test_transcribe_from_storage_and_convert_to_draft_including_no_source_run(
    w05_env, w05_client, monkeypatch
):
    stt = _RecordingSttService()
    monkeypatch.setattr(thought_service, "get_thought_voice_service", lambda: stt)

    # #92: source_run_id = None
    thought = await _create_thought(w05_client, source_run_id=None)
    tid = thought["thought_id"]
    wav_bytes = _sample_wav()

    up = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=wav_bytes,
    )
    assert up.status_code == 200

    tr = await w05_client.post(
        f"/api/v1/thoughts/{tid}/transcribe",
        headers={"Idempotency-Key": str(uuid4())},
    )
    assert tr.status_code == 200, tr.text
    tr_data = tr.json()["data"]
    assert tr_data["text"] == stt.transcript
    assert tr_data["input_source"] == "thought"
    assert len(stt.calls) == 1
    assert stt.calls[0]["content_type"] == "audio/wav"

    # Chain cleanly into convert-to-draft
    detail = await w05_client.get(f"/api/v1/thoughts/{tid}")
    assert detail.status_code == 200
    rev = detail.json()["data"]["thought_revision"]
    conv = await w05_client.post(
        f"/api/v1/thoughts/{tid}/draft",
        headers={"Idempotency-Key": str(uuid4())},
        json={
            "expected_thought_revision": rev,
            "text_content": tr_data["text"],
        },
    )
    assert conv.status_code == 201, conv.text
    assert conv.json()["data"]["linked_draft_id"] is not None
    assert conv.json()["data"]["draft"]["draft_id"] is not None


@pytest.mark.asyncio
async def test_transcribe_blocked_by_zero_ai_guard_while_session_running(
    w05_env, w05_client, monkeypatch
):
    stt = _RecordingSttService()
    monkeypatch.setattr(thought_service, "get_thought_voice_service", lambda: stt)

    thought = await _create_thought(w05_client, source_run_id=None)
    tid = thought["thought_id"]
    up = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=_sample_wav(),
    )
    assert up.status_code == 200

    async with w05_env["sessions"]() as db:
        now = datetime.now(UTC)
        db.add(
            SessionRun(
                user_id=w05_env["user_id"],
                session_id=w05_env["session_id"],
                device_id="android_pixel_8",
                run_state="running",
                started_at=now,
                settings_snapshot={},
            )
        )
        await db.commit()

    blocked = await w05_client.post(
        f"/api/v1/thoughts/{tid}/transcribe",
        headers={"Idempotency-Key": str(uuid4())},
    )
    assert blocked.status_code == 409
    assert blocked.json()["error"]["code"] == "SESSION_STILL_RUNNING"
    assert len(stt.calls) == 0


@pytest.mark.asyncio
async def test_other_user_cannot_upload_download_or_transcribe_audio(w05_env, w05_client, monkeypatch):
    stt = _RecordingSttService()
    monkeypatch.setattr(thought_service, "get_thought_voice_service", lambda: stt)

    thought = await _create_thought(w05_client)
    tid = thought["thought_id"]
    up = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=_sample_wav(),
    )
    assert up.status_code == 200

    async with w05_env["sessions"]() as db:
        other = User(
            email=f"other-{uuid4()}@example.com",
            display_name="Other User",
        )
        db.add(other)
        await db.commit()
        other_id = str(other.id)

    async with w05_env["sessions"]() as db:
        with pytest.raises(AppError) as err_put:
            await thought_service.upload_thought_audio(
                db,
                user_id=other_id,
                thought_id=tid,
                idempotency_key=str(uuid4()),
                data=_sample_wav(),
                declared_content_type="audio/wav",
            )
        assert err_put.value.status_code == 404

        with pytest.raises(AppError) as err_get:
            await thought_service.download_thought_audio(
                db, user_id=other_id, thought_id=tid
            )
        assert err_get.value.status_code == 404

        with pytest.raises(AppError) as err_tr:
            await thought_service.transcribe_thought_audio(
                db, user_id=other_id, thought_id=tid, idempotency_key=str(uuid4())
            )
        assert err_tr.value.status_code == 404
    assert len(stt.calls) == 0


@pytest.mark.asyncio
async def test_spoofed_mime_and_oversized_payload_rejected_early_and_streaming(w05_env, w05_client):
    thought = await _create_thought(w05_client)
    tid = thought["thought_id"]

    # E1: Spoofed MIME / fake magic bytes
    bad_magic = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/mp4"},
        content=b"not real audio payload",
    )
    assert bad_magic.status_code == 422
    assert bad_magic.json()["error"]["code"] == "UNSUPPORTED_AUDIO"

    bad_mime = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "text/plain"},
        content=_sample_wav(),
    )
    assert bad_mime.status_code == 422
    assert bad_mime.json()["error"]["code"] == "UNSUPPORTED_AUDIO"

    # 2 MB audio upload (> MAX_JSON_BODY_BYTES 1 MB, <= 10 MB) must pass BodySizeLimitMiddleware
    two_mb_wav = _sample_wav(b"\x22" * (2 * 1024 * 1024))
    ok_2mb = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=two_mb_wav,
    )
    assert ok_2mb.status_code == 200
    assert ok_2mb.json()["data"]["byte_size"] == len(two_mb_wav)

    # E2a: Early Content-Length check (> 10 MB)
    too_big_header = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={
            "Idempotency-Key": str(uuid4()),
            "Content-Type": "audio/wav",
            "Content-Length": str(THOUGHT_AUDIO_MAX_BYTES + 1),
        },
        content=b"small",
    )
    assert too_big_header.status_code == 413
    assert too_big_header.json()["error"]["code"] in {"AUDIO_TOO_LARGE", "PAYLOAD_TOO_LARGE"}

    # E2b: Streaming body exceeding 10 MB without Content-Length
    async def _gen_over_limit():
        yield _sample_wav(b"\x01" * (5 * 1024 * 1024))
        yield b"\x02" * (5 * 1024 * 1024 + 1024)

    stream_over = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=_gen_over_limit(),
    )
    assert stream_over.status_code == 413
    assert stream_over.json()["error"]["code"] in {"AUDIO_TOO_LARGE", "PAYLOAD_TOO_LARGE"}


@pytest.mark.asyncio
async def test_idempotent_upload_text_rejection_and_delete_cascade(w05_env, w05_client):
    # E7: text thought rejected
    txt_thought = await _create_thought(w05_client, input_type="text", text_content="Ghi chú chữ")
    r_txt = await w05_client.put(
        f"/api/v1/thoughts/{txt_thought['thought_id']}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=_sample_wav(),
    )
    assert r_txt.status_code == 422

    # E3: Idempotent upload & reused key conflict
    thought = await _create_thought(w05_client)
    tid = thought["thought_id"]
    wav_a = _sample_wav(b"\x11\x22" * 64)
    wav_b = _sample_wav(b"\x33\x44" * 64)
    key1 = str(uuid4())

    r1 = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": key1, "Content-Type": "audio/wav"},
        content=wav_a,
    )
    r2 = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": key1, "Content-Type": "audio/wav"},
        content=wav_a,
    )
    r3 = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=wav_a,
    )
    assert r1.status_code == 200
    assert r2.status_code == 200
    assert r3.status_code == 200
    assert r1.json()["data"]["sha256"] == r3.json()["data"]["sha256"]

    r_conflict = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": key1, "Content-Type": "audio/wav"},
        content=wav_b,
    )
    assert r_conflict.status_code == 409
    assert r_conflict.json()["error"]["code"] == "IDEMPOTENCY_KEY_REUSED"

    async with w05_env["sessions"]() as db:
        cnt = await db.scalar(
            select(func.count()).select_from(ThoughtAudioBlob).where(ThoughtAudioBlob.thought_id == UUID(tid))
        )
        assert cnt == 1

    # E4: DELETE removes blob simultaneously
    del_res = await w05_client.request(
        "DELETE",
        f"/api/v1/thoughts/{tid}",
        headers={"Idempotency-Key": str(uuid4())},
        json={"expected_thought_revision": r3.json()["data"]["thought_revision"]},
    )
    assert del_res.status_code == 200
    async with w05_env["sessions"]() as db:
        cnt_after = await db.scalar(
            select(func.count()).select_from(ThoughtAudioBlob).where(ThoughtAudioBlob.thought_id == UUID(tid))
        )
        assert cnt_after == 0


@pytest.mark.asyncio
async def test_ttl_cleanup_keeps_converted_thought_and_deletes_expired_blob(
    w05_env, w05_client, monkeypatch
):
    stt = _RecordingSttService("Việc đã chuyển hóa sang draft")
    monkeypatch.setattr(thought_service, "get_thought_voice_service", lambda: stt)

    thought = await _create_thought(w05_client)
    tid = thought["thought_id"]
    up = await w05_client.put(
        f"/api/v1/thoughts/{tid}/audio",
        headers={"Idempotency-Key": str(uuid4()), "Content-Type": "audio/wav"},
        content=_sample_wav(),
    )
    assert up.status_code == 200

    tr = await w05_client.post(
        f"/api/v1/thoughts/{tid}/transcribe",
        headers={"Idempotency-Key": str(uuid4())},
    )
    assert tr.status_code == 200

    detail_before = await w05_client.get(f"/api/v1/thoughts/{tid}")
    rev = detail_before.json()["data"]["thought_revision"]
    conv = await w05_client.post(
        f"/api/v1/thoughts/{tid}/draft",
        headers={"Idempotency-Key": str(uuid4())},
        json={
            "expected_thought_revision": rev,
            "text_content": tr.json()["data"]["text"],
        },
    )
    assert conv.status_code == 201

    # Fast-forward retention_expires_at > 30 days in past
    async with w05_env["sessions"]() as db:
        row = await db.get(Thought, UUID(tid))
        assert row is not None
        row.retention_expires_at = datetime.now(UTC) - timedelta(days=31)
        await db.commit()

        stats = await maintenance_worker.run_thought_audio_ttl_cleanup_sweep(db)
        assert stats.blobs_deleted == 1
        assert stats.thoughts_cleared == 1

    # Converted Thought remains intact; audio blob is gone
    detail = await w05_client.get(f"/api/v1/thoughts/{tid}")
    assert detail.status_code == 200
    d_data = detail.json()["data"]
    assert d_data["linked_draft_id"] is not None
    assert d_data["has_audio"] is False
    assert d_data["audio_storage_ref"] is None

    dl = await w05_client.get(f"/api/v1/thoughts/{tid}/audio")
    assert dl.status_code == 404
    assert dl.json()["error"]["code"] == "AUDIO_NOT_FOUND"


@pytest.mark.asyncio
async def test_list_and_detail_thoughts_never_select_bytea_column_and_stay_under_300ms(
    w05_env, w05_client
):
    large_blob = _sample_wav(b"\x7f" * (512 * 1024))
    sha = hashlib.sha256(large_blob).hexdigest()

    async with w05_env["sessions"]() as db:
        user_id = w05_env["user_id"]
        now = datetime.now(UTC)
        for _i in range(55):
            t = Thought(
                user_id=user_id,
                client_thought_id=str(uuid4()),
                input_type="audio",
                capture_state="saved",
                attempt_count=1,
                retention_expires_at=now + timedelta(days=30),
            )
            db.add(t)
            await db.flush()
            t.audio_storage_ref = f"db://thought_audio_blobs/{t.id}"
            db.add(
                ThoughtAudioBlob(
                    thought_id=t.id,
                    user_id=user_id,
                    content_type="audio/wav",
                    byte_size=len(large_blob),
                    sha256=sha,
                    data=large_blob,
                )
            )
        await db.commit()

    captured_sql: list[str] = []

    def _on_sql(_conn, _cursor, statement, _parameters, _context, _executemany):
        captured_sql.append(statement)

    sync_engine = w05_env["engine"].sync_engine
    event.listen(sync_engine, "before_cursor_execute", _on_sql)
    try:
        t0 = time.perf_counter()
        res = await w05_client.get("/api/v1/thoughts?limit=50")
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        assert res.status_code == 200
        items = res.json()["data"]["items"]
        assert len(items) == 50
        assert all(item["has_audio"] is True for item in items)
        assert elapsed_ms <= 300.0, f"GET /thoughts took {elapsed_ms:.2f} ms"

        first_id = items[0]["thought_id"]
        res_one = await w05_client.get(f"/api/v1/thoughts/{first_id}")
        assert res_one.status_code == 200
        assert res_one.json()["data"]["has_audio"] is True
    finally:
        event.remove(sync_engine, "before_cursor_execute", _on_sql)

    assert captured_sql
    for stmt in captured_sql:
        low = stmt.lower()
        assert "thought_audio_blobs.data" not in low, f"BYTEA leaked into metadata SQL: {stmt}"

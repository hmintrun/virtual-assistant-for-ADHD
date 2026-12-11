"""Dịch vụ lưu trữ nhị phân audio cho Thought UF4 (Interface ThoughtAudioStorage & PostgreSQL/SQLite)."""

from __future__ import annotations

import hashlib
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from functools import lru_cache
from typing import Protocol
from uuid import UUID

from sqlalchemy import delete, exists, or_, select, update
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.errors import AppError
from app.models.thought import THOUGHT_AUDIO_MAX_BYTES, Thought, ThoughtAudioBlob

THOUGHT_AUDIO_TTL_DAYS = 30

_ALLOWED_DECLARED_MIME_TYPES = {
    "audio/aac",
    "audio/m4a",
    "audio/mp4",
    "audio/mpeg4-generic",
    "audio/wav",
    "audio/wave",
    "audio/x-m4a",
    "audio/x-wav",
    "audio/vnd.wave",
    "application/octet-stream",
}


@dataclass(frozen=True)
class ThoughtAudioMetadata:
    """Siêu dữ liệu audio của Thought (tuyệt đối không chứa BYTEA `data`)."""

    thought_id: UUID
    content_type: str
    byte_size: int
    sha256: str


@dataclass(frozen=True)
class ThoughtAudioBlobData:
    """Dữ liệu nhị phân audio đầy đủ kèm metadata khi tải xuống hoặc phiên âm."""

    thought_id: UUID
    content_type: str
    byte_size: int
    sha256: str
    data: bytes


def _normalized_mime(raw: str | None) -> str | None:
    if not raw:
        return None
    cleaned = raw.split(";", 1)[0].strip().lower()
    return cleaned or None


def detect_and_validate_thought_audio(
    data: bytes,
    *,
    declared_content_type: str | None = None,
    filename: str | None = None,
) -> tuple[str, str]:
    """Xác thực dung lượng và magic bytes thật của file .m4a / .aac / .wav."""
    _ = filename
    if not data:
        raise AppError(
            status_code=422,
            code="EMPTY_AUDIO_FILE",
            message="File âm thanh không được rỗng.",
            next_action="record_again_or_type",
        )
    if len(data) > THOUGHT_AUDIO_MAX_BYTES:
        raise AppError(
            status_code=413,
            code="AUDIO_TOO_LARGE",
            message="File âm thanh vượt quá giới hạn 10 MB.",
            next_action="record_shorter_or_type",
        )

    mime = _normalized_mime(declared_content_type)
    if mime is not None and mime not in _ALLOWED_DECLARED_MIME_TYPES:
        raise AppError(
            status_code=422,
            code="UNSUPPORTED_AUDIO",
            message="Định dạng MIME không được hỗ trợ; chỉ nhận file .m4a, .aac hoặc .wav.",
            next_action="record_again_or_type",
        )

    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WAVE":
        return "audio/wav", ".wav"

    if len(data) >= 12 and data[4:8] == b"ftyp":
        return "audio/mp4", ".m4a"

    if (len(data) >= 4 and data[:4] == b"ADIF") or (
        len(data) >= 2 and data[0] == 0xFF and (data[1] & 0xF6) == 0xF0
    ):
        return "audio/aac", ".aac"

    raise AppError(
        status_code=422,
        code="UNSUPPORTED_AUDIO",
        message="Nội dung file không khớp định dạng âm thanh hợp lệ (.m4a, .aac, .wav).",
        next_action="record_again_or_type",
    )


def compute_audio_sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class ThoughtAudioStorage(Protocol):
    """Interface lưu trữ nhị phân audio Thought để dễ mở rộng sang Object Storage khi cần."""

    async def put_audio(
        self,
        db: AsyncSession,
        *,
        user_id: UUID,
        thought_id: UUID,
        content_type: str,
        data: bytes,
        sha256: str,
    ) -> tuple[ThoughtAudioMetadata, bool]: ...

    async def get_audio(
        self, db: AsyncSession, *, user_id: UUID, thought_id: UUID
    ) -> ThoughtAudioBlobData | None: ...

    async def get_audio_metadata_map(
        self, db: AsyncSession, *, user_id: UUID, thought_ids: Sequence[UUID]
    ) -> dict[UUID, ThoughtAudioMetadata]: ...

    async def delete_audio(
        self, db: AsyncSession, *, user_id: UUID, thought_id: UUID
    ) -> bool: ...

    async def delete_expired_blobs(
        self, db: AsyncSession, *, now: datetime, limit: int = 200
    ) -> tuple[int, int]: ...


class PostgresThoughtAudioStorage:
    """Lưu nhị phân audio vào bảng `thought_audio_blobs` (PostgreSQL BYTEA / SQLite BLOB)."""

    async def put_audio(
        self,
        db: AsyncSession,
        *,
        user_id: UUID,
        thought_id: UUID,
        content_type: str,
        data: bytes,
        sha256: str,
    ) -> tuple[ThoughtAudioMetadata, bool]:
        existing = (
            await db.execute(
                select(
                    ThoughtAudioBlob.id,
                    ThoughtAudioBlob.content_type,
                    ThoughtAudioBlob.byte_size,
                    ThoughtAudioBlob.sha256,
                ).where(
                    ThoughtAudioBlob.user_id == user_id,
                    ThoughtAudioBlob.thought_id == thought_id,
                )
            )
        ).first()
        byte_size = len(data)
        meta = ThoughtAudioMetadata(
            thought_id=thought_id,
            content_type=content_type,
            byte_size=byte_size,
            sha256=sha256,
        )
        if existing is not None:
            if existing.sha256 == sha256 and existing.content_type == content_type:
                return meta, False
            await db.execute(
                update(ThoughtAudioBlob)
                .where(
                    ThoughtAudioBlob.id == existing.id,
                    ThoughtAudioBlob.user_id == user_id,
                )
                .values(
                    content_type=content_type,
                    byte_size=byte_size,
                    sha256=sha256,
                    data=data,
                    revision=ThoughtAudioBlob.revision + 1,
                    updated_at=datetime.now(UTC),
                )
                .execution_options(synchronize_session=False)
            )
            await db.flush()
            return meta, True

        db.add(
            ThoughtAudioBlob(
                user_id=user_id,
                thought_id=thought_id,
                content_type=content_type,
                byte_size=byte_size,
                sha256=sha256,
                data=data,
            )
        )
        await db.flush()
        return meta, True

    async def get_audio(
        self, db: AsyncSession, *, user_id: UUID, thought_id: UUID
    ) -> ThoughtAudioBlobData | None:
        row = await db.scalar(
            select(ThoughtAudioBlob).where(
                ThoughtAudioBlob.user_id == user_id,
                ThoughtAudioBlob.thought_id == thought_id,
            )
        )
        if row is None:
            return None
        return ThoughtAudioBlobData(
            thought_id=row.thought_id,
            content_type=row.content_type,
            byte_size=row.byte_size,
            sha256=row.sha256,
            data=bytes(row.data),
        )

    async def get_audio_metadata_map(
        self, db: AsyncSession, *, user_id: UUID, thought_ids: Sequence[UUID]
    ) -> dict[UUID, ThoughtAudioMetadata]:
        if not thought_ids:
            return {}
        rows = await db.execute(
            select(
                ThoughtAudioBlob.thought_id,
                ThoughtAudioBlob.content_type,
                ThoughtAudioBlob.byte_size,
                ThoughtAudioBlob.sha256,
            ).where(
                ThoughtAudioBlob.user_id == user_id,
                ThoughtAudioBlob.thought_id.in_(list(thought_ids)),
            )
        )
        return {
            row.thought_id: ThoughtAudioMetadata(
                thought_id=row.thought_id,
                content_type=row.content_type,
                byte_size=row.byte_size,
                sha256=row.sha256,
            )
            for row in rows
        }

    async def delete_audio(
        self, db: AsyncSession, *, user_id: UUID, thought_id: UUID
    ) -> bool:
        deleted_id = await db.scalar(
            delete(ThoughtAudioBlob)
            .where(
                ThoughtAudioBlob.user_id == user_id,
                ThoughtAudioBlob.thought_id == thought_id,
            )
            .returning(ThoughtAudioBlob.id)
        )
        return deleted_id is not None

    async def delete_expired_blobs(
        self, db: AsyncSession, *, now: datetime, limit: int = 200
    ) -> tuple[int, int]:
        """Xóa audio blob quá hạn TTL và đặt `audio_storage_ref = None`, giữ nguyên bản ghi Thought."""
        now_utc = now.replace(tzinfo=UTC) if now.tzinfo is None else now.astimezone(UTC)
        blob_exists = exists(
            select(1).where(ThoughtAudioBlob.thought_id == Thought.id)
        )
        expired_ids = list(
            (
                await db.scalars(
                    select(Thought.id)
                    .where(
                        Thought.retention_expires_at.is_not(None),
                        Thought.retention_expires_at <= now_utc,
                        or_(Thought.audio_storage_ref.is_not(None), blob_exists),
                    )
                    .order_by(Thought.retention_expires_at.asc(), Thought.id.asc())
                    .limit(max(1, int(limit)))
                )
            ).all()
        )
        if not expired_ids:
            return 0, 0

        deleted_blob_ids = list(
            (
                await db.scalars(
                    delete(ThoughtAudioBlob)
                    .where(ThoughtAudioBlob.thought_id.in_(expired_ids))
                    .returning(ThoughtAudioBlob.id)
                    .execution_options(synchronize_session=False)
                )
            ).all()
        )
        updated_thought_ids = list(
            (
                await db.scalars(
                    update(Thought)
                    .where(
                        Thought.id.in_(expired_ids),
                        Thought.audio_storage_ref.is_not(None),
                    )
                    .values(
                        audio_storage_ref=None,
                        updated_at=now_utc,
                    )
                    .returning(Thought.id)
                    .execution_options(synchronize_session=False)
                )
            ).all()
        )
        return len(deleted_blob_ids), len(updated_thought_ids)


@lru_cache(maxsize=1)
def get_thought_audio_storage() -> ThoughtAudioStorage:
    return PostgresThoughtAudioStorage()

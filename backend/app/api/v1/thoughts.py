"""Router Thought: metadata UF4, xóa và chuyển nháp theo hợp đồng."""

from typing import Annotated

from fastapi import APIRouter, Path, Query, Request, Response
from starlette.datastructures import UploadFile as StarletteUploadFile

from app.api.deps import CurrentUserDep, DbSessionDep
from app.api.v1.service_dispatch import IdempotencyKey, service_handler, success
from app.core.errors import AppError
from app.models.thought import THOUGHT_AUDIO_MAX_BYTES
from app.schemas.common import ErrorEnvelope, SuccessEnvelope
from app.schemas.thought import (
    ThoughtAudioUploadResult,
    ThoughtCreateRequest,
    ThoughtData,
    ThoughtDeleteRequest,
    ThoughtDeleteResult,
    ThoughtListResult,
    ThoughtToDraftRequest,
    ThoughtToDraftResult,
    ThoughtTranscribeResult,
)

router = APIRouter(prefix="/thoughts", tags=["Thoughts - UF4"])


@router.post("", status_code=201, response_model=SuccessEnvelope[ThoughtData])
async def create_thought(
    request: Request,
    payload: ThoughtCreateRequest,
    current_user: CurrentUserDep,
    db: DbSessionDep,
    idempotency_key: IdempotencyKey,
) -> SuccessEnvelope[ThoughtData]:
    data = await service_handler("thought_service", "capture_thought")(
        db=db, user_id=current_user.user_id, payload=payload, idempotency_key=idempotency_key
    )
    return success(request, data)


@router.get("", response_model=SuccessEnvelope[ThoughtListResult])
async def list_thoughts(
    request: Request,
    current_user: CurrentUserDep,
    db: DbSessionDep,
    limit: Annotated[int, Query(ge=1, le=100)] = 20,
    cursor: Annotated[str | None, Query(min_length=1)] = None,
) -> SuccessEnvelope[ThoughtListResult]:
    data = await service_handler("thought_service", "list_thoughts")(
        db=db, user_id=current_user.user_id, limit=limit, cursor=cursor
    )
    return success(request, data)


@router.get("/{thought_id}", status_code=200, response_model=SuccessEnvelope[ThoughtData])
async def get_thought(
    request: Request,
    thought_id: Annotated[str, Path(min_length=1)],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[ThoughtData]:
    data = await service_handler("thought_service", "get_thought_detail")(
        db=db, user_id=current_user.user_id, thought_id=thought_id
    )
    return success(request, data)


_MULTIPART_OVERHEAD_BYTES = 65536


def _audio_too_large_error() -> AppError:
    return AppError(
        status_code=413,
        code="AUDIO_TOO_LARGE",
        message="File âm thanh vượt quá giới hạn 10 MB.",
        next_action="record_shorter_or_type",
    )


async def _read_limited_upload(
    request: Request,
) -> tuple[bytes, str | None, str | None]:
    content_type = request.headers.get("content-type", "")
    is_multipart = content_type.lower().startswith("multipart/form-data")
    raw_len = request.headers.get("content-length")
    if raw_len is not None:
        try:
            declared_len = int(raw_len)
        except ValueError:
            declared_len = -1
        limit = (
            THOUGHT_AUDIO_MAX_BYTES + _MULTIPART_OVERHEAD_BYTES
            if is_multipart
            else THOUGHT_AUDIO_MAX_BYTES
        )
        if declared_len > limit:
            raise _audio_too_large_error()

    if is_multipart:
        form = await request.form()
        uploaded = form.get("file")
        if not isinstance(uploaded, StarletteUploadFile):
            raise AppError(
                status_code=422,
                code="VALIDATION_ERROR",
                message="Thiếu trường multipart `file` chứa bản ghi âm.",
                next_action="fix_fields",
            )
        buf = bytearray()
        while True:
            chunk = await uploaded.read(65536)
            if not chunk:
                break
            if len(buf) + len(chunk) > THOUGHT_AUDIO_MAX_BYTES:
                raise _audio_too_large_error()
            buf.extend(chunk)
        return bytes(buf), uploaded.content_type, uploaded.filename

    buf = bytearray()
    async for chunk in request.stream():
        if not chunk:
            continue
        if len(buf) + len(chunk) > THOUGHT_AUDIO_MAX_BYTES:
            raise _audio_too_large_error()
        buf.extend(chunk)
    return bytes(buf), content_type or None, None


@router.put(
    "/{thought_id}/audio",
    status_code=200,
    response_model=SuccessEnvelope[ThoughtAudioUploadResult],
    responses={
        404: {"model": ErrorEnvelope, "description": "Không tìm thấy Thought"},
        413: {"model": ErrorEnvelope, "description": "File âm thanh vượt quá 10 MB"},
        422: {"model": ErrorEnvelope, "description": "File rỗng hoặc sai định dạng âm thanh"},
    },
)
async def upload_thought_audio(
    request: Request,
    thought_id: Annotated[str, Path(min_length=1)],
    current_user: CurrentUserDep,
    db: DbSessionDep,
    idempotency_key: IdempotencyKey,
) -> SuccessEnvelope[ThoughtAudioUploadResult]:
    """Tải lên file ghi âm thô (.m4a/.aac/.wav) của Thought; cap RAM <= 10 MB trước khi lưu PostgreSQL."""
    data_bytes, declared_ct, filename = await _read_limited_upload(request)
    data = await service_handler("thought_service", "upload_thought_audio")(
        db=db,
        user_id=current_user.user_id,
        thought_id=thought_id,
        idempotency_key=idempotency_key,
        data=data_bytes,
        declared_content_type=declared_ct,
        filename=filename,
    )
    return success(request, data)


@router.get(
    "/{thought_id}/audio",
    status_code=200,
    response_class=Response,
    responses={
        200: {"content": {"audio/mp4": {}, "audio/aac": {}, "audio/wav": {}}},
        404: {"model": ErrorEnvelope, "description": "Không tìm thấy Thought hoặc audio đã hết hạn"},
    },
)
async def download_thought_audio(
    thought_id: Annotated[str, Path(min_length=1)],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> Response:
    """Tải xuống nhị phân file ghi âm của Thought cho chủ sở hữu."""
    blob = await service_handler("thought_service", "download_thought_audio")(
        db=db, user_id=current_user.user_id, thought_id=thought_id
    )
    return Response(
        content=blob.data,
        media_type=blob.content_type,
        headers={
            "Content-Length": str(blob.byte_size),
            "ETag": f'"{blob.sha256}"',
            "Cache-Control": "private, no-store",
        },
    )


@router.post(
    "/{thought_id}/transcribe",
    status_code=200,
    response_model=SuccessEnvelope[ThoughtTranscribeResult],
    responses={
        404: {"model": ErrorEnvelope, "description": "Không tìm thấy Thought hoặc file ghi âm"},
        409: {"model": ErrorEnvelope, "description": "Đang có phiên tập trung chạy (Zero-AI guard)"},
    },
)
async def transcribe_thought_audio(
    request: Request,
    thought_id: Annotated[str, Path(min_length=1)],
    current_user: CurrentUserDep,
    db: DbSessionDep,
    idempotency_key: IdempotencyKey,
) -> SuccessEnvelope[ThoughtTranscribeResult]:
    """Phiên âm từ file audio đã lưu trên server (tuân thủ Zero-AI guard ngoài phiên)."""
    data = await service_handler("thought_service", "transcribe_thought_audio")(
        db=db,
        user_id=current_user.user_id,
        thought_id=thought_id,
        idempotency_key=idempotency_key,
    )
    return success(request, data)


@router.delete(
    "/{thought_id}", status_code=200, response_model=SuccessEnvelope[ThoughtDeleteResult]
)
async def delete_thought(
    request: Request,
    thought_id: Annotated[str, Path(min_length=1)],
    payload: ThoughtDeleteRequest,
    current_user: CurrentUserDep,
    db: DbSessionDep,
    idempotency_key: IdempotencyKey,
) -> SuccessEnvelope[ThoughtDeleteResult]:
    data = await service_handler("thought_service", "delete_thought")(
        db=db,
        user_id=current_user.user_id,
        thought_id=thought_id,
        payload=payload,
        idempotency_key=idempotency_key,
    )
    return success(request, data)


@router.post(
    "/{thought_id}/draft", status_code=201, response_model=SuccessEnvelope[ThoughtToDraftResult]
)
async def convert_thought_to_draft(
    request: Request,
    thought_id: Annotated[str, Path(min_length=1)],
    payload: ThoughtToDraftRequest,
    current_user: CurrentUserDep,
    db: DbSessionDep,
    idempotency_key: IdempotencyKey,
) -> SuccessEnvelope[ThoughtToDraftResult]:
    data = await service_handler("thought_service", "convert_thought_to_draft")(
        db=db,
        user_id=current_user.user_id,
        thought_id=thought_id,
        payload=payload,
        idempotency_key=idempotency_key,
    )
    return success(request, data)

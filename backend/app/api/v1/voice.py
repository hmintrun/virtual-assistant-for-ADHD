# Router cho API giọng nói (STT POST /voice/transcriptions, TTS POST /voice/tts, Prompt UF5 POST /voice/uf5-checkin-prompt)
import asyncio
import base64
import hashlib
import inspect
import json
import time
from collections import OrderedDict
from typing import Annotated, Any, Literal
from uuid import UUID

import anyio
from fastapi import APIRouter, File, Form, Header, UploadFile
from fastapi.responses import StreamingResponse
from starlette.types import Receive, Scope, Send

from app.api.deps import CurrentUserDep, DbSessionDep
from app.core.config import settings
from app.core.errors import AppError
from app.schemas.common import ErrorEnvelope, FieldError, SuccessEnvelope, build_response_meta
from app.schemas.voice import (
    TranscriptionData,
    TtsSynthesisData,
    TtsSynthesizeRequest,
    UF5VoiceCheckInPromptRequest,
    UF5VoiceCheckInPromptResponse,
)
from app.services import command_service
from app.services.ai_service import ai_service
from app.services.checkin_hint import checkin_hint
from app.services.draft_service import resolve_user_uuid
from app.services.thought_service import ensure_thought_eligible_for_draft_conversion
from app.services.user_vocabulary_service import get_user_vocabulary_service
from app.services.voice_service import (
    GEMINI_TTS_SAMPLE_RATE,
    SttError,
    SttErrorCode,
    TtsError,
    TtsErrorCode,
    get_gemini_tts_streamer,
    get_tts_service,
    get_voice_service,
    normalize_tts_input,
)

router = APIRouter(prefix="/voice", tags=["voice"])

# Bảng đổi mã lỗi STT -> (HTTP status, code, message, next_action) theo Error Envelope của Sheet.
# next_action gợi ý cho Mobile: ghi âm lại / gõ tay / chuyển sang STT on-device (speech_to_text).
_STT_ERROR_MAP: dict[SttErrorCode, tuple[int, str, str, str]] = {
    SttErrorCode.NO_SPEECH: (
        422,
        "NO_SPEECH_DETECTED",
        "Chưa nghe rõ lời nói trong bản ghi. Bạn thử nói lại gần micro hơn hoặc gõ chữ nhé.",
        "record_again_or_type",
    ),
    SttErrorCode.UNSUPPORTED_AUDIO: (
        422,
        "UNSUPPORTED_AUDIO",
        "File âm thanh không đọc được. Bạn thử ghi âm lại hoặc gõ chữ nhé.",
        "record_again_or_type",
    ),
    SttErrorCode.AUDIO_TOO_LARGE: (
        413,
        "AUDIO_TOO_LARGE",
        "Bản ghi quá dài. Bạn thử nói ngắn gọn hơn hoặc gõ chữ nhé.",
        "record_again_or_type",
    ),
    SttErrorCode.PROVIDER_UNAVAILABLE: (
        503,
        "STT_UNAVAILABLE",
        "Dịch vụ nhận giọng nói tạm thời chưa sẵn sàng. Bạn có thể nói lại hoặc gõ chữ.",
        "use_on_device_stt_or_type",
    ),
    SttErrorCode.RATE_LIMITED: (
        503,
        "STT_RATE_LIMITED",
        "Dịch vụ nhận giọng nói đang bận. Bạn có thể nói lại hoặc gõ chữ.",
        "use_on_device_stt_or_type",
    ),
    SttErrorCode.TIMEOUT: (
        504,
        "STT_TIMEOUT",
        "Nhận giọng nói mất nhiều thời gian hơn dự kiến. Bạn có thể nói lại hoặc gõ chữ.",
        "use_on_device_stt_or_type",
    ),
    SttErrorCode.PROVIDER_ERROR: (
        503,
        "STT_PROVIDER_ERROR",
        "Dịch vụ nhận giọng nói gặp sự cố. Bạn có thể nói lại hoặc gõ chữ.",
        "use_on_device_stt_or_type",
    ),
}


def _stt_error_to_app_error(exc: SttError) -> AppError:
    """Đổi lỗi STT sang AppError (không đưa nội dung audio/transcript vào thông báo)."""
    status_code, code, message, next_action = _STT_ERROR_MAP[exc.code]
    return AppError(
        status_code=status_code,
        code=code,
        message=message,
        next_action=next_action,
        retryable=exc.retryable,
    )


def _accepts_kwarg(func: Any, kwarg_name: str) -> bool:
    """Kiểm tra callable có chấp nhận tham số keyword ``kwarg_name`` hoặc ``**kwargs`` hay không."""
    try:
        sig = inspect.signature(func)
    except (TypeError, ValueError):
        return False
    for param in sig.parameters.values():
        if param.kind == inspect.Parameter.VAR_KEYWORD:
            return True
        if param.name == kwarg_name and param.kind in (
            inspect.Parameter.POSITIONAL_OR_KEYWORD,
            inspect.Parameter.KEYWORD_ONLY,
        ):
            return True
    return False


def _accepts_purpose_kwarg(func: Any) -> bool:
    """Kiểm tra callable có chấp nhận tham số keyword ``purpose`` hoặc ``**kwargs`` hay không."""
    return _accepts_kwarg(func, "purpose")


async def _call_transcribe(
    service: Any,
    audio_bytes: bytes,
    *,
    content_type: str | None,
    filename: str | None,
    purpose: str,
    contextual_hints: list[str] | None = None,
) -> Any:
    """Gọi ``service.transcribe`` và chỉ truyền ``purpose``/``contextual_hints`` khi tương thích chữ ký (giữ an toàn cho mock cũ)."""
    extra_kwargs: dict[str, Any] = {}
    if _accepts_kwarg(service.transcribe, "purpose"):
        extra_kwargs["purpose"] = purpose
    if contextual_hints is not None and _accepts_kwarg(service.transcribe, "contextual_hints"):
        extra_kwargs["contextual_hints"] = contextual_hints
    return await service.transcribe(
        audio_bytes,
        content_type=content_type,
        filename=filename,
        **extra_kwargs,
    )


_TTS_ERROR_MAP: dict[TtsErrorCode, tuple[int, str, str, str]] = {
    TtsErrorCode.INVALID_INPUT: (
        422,
        "TTS_INVALID_INPUT",
        "Văn bản đọc không được để trống.",
        "use_on_device_tts",
    ),
    TtsErrorCode.TEXT_TOO_LONG: (
        422,
        "TTS_TEXT_TOO_LONG",
        "Đoạn văn bản quá dài để tổng hợp giọng nói một lượt.",
        "use_on_device_tts",
    ),
    TtsErrorCode.EMPTY_AUDIO: (
        503,
        "TTS_EMPTY_AUDIO",
        "Không tạo được âm thanh lúc này. Ứng dụng sẽ dùng giọng đọc trên máy.",
        "use_on_device_tts",
    ),
    TtsErrorCode.PROVIDER_UNAVAILABLE: (
        503,
        "TTS_UNAVAILABLE",
        "Dịch vụ đọc giọng nói tạm chưa sẵn sàng. Ứng dụng sẽ dùng giọng đọc trên máy.",
        "use_on_device_tts",
    ),
    TtsErrorCode.TIMEOUT: (
        504,
        "TTS_TIMEOUT",
        "Tổng hợp giọng nói mất nhiều thời gian hơn dự kiến.",
        "use_on_device_tts",
    ),
    TtsErrorCode.PROVIDER_ERROR: (
        503,
        "TTS_PROVIDER_ERROR",
        "Dịch vụ đọc giọng nói gặp sự cố. Ứng dụng sẽ dùng giọng đọc trên máy.",
        "use_on_device_tts",
    ),
}


def _tts_error_to_app_error(exc: TtsError) -> AppError:
    """Đổi lỗi TTS sang AppError (chỉ dẫn client chuyển sang flutter_tts trên thiết bị)."""
    status_code, code, message, next_action = _TTS_ERROR_MAP[exc.code]
    return AppError(
        status_code=status_code,
        code=code,
        message=message,
        next_action=next_action,
        retryable=exc.retryable,
    )


class VoiceIdempotencyCache:
    """Bộ đệm bộ nhớ lưu biên nhận Voice Idempotency có TTL và giới hạn kích thước (LRU)."""

    def __init__(self, max_entries: int = 512, ttl_seconds: float = 900.0) -> None:
        self._max_entries = max_entries
        self._ttl_seconds = ttl_seconds
        self._store: OrderedDict[tuple[str, str], tuple[float, str, TranscriptionData]] = (
            OrderedDict()
        )

    def _cleanup_expired(self, now_mono: float) -> None:
        expired_keys = [k for k, (exp, _, _) in self._store.items() if exp <= now_mono]
        for k in expired_keys:
            self._store.pop(k, None)

    def get(self, key: tuple[str, str], default=None) -> tuple[str, TranscriptionData] | None:
        now_mono = time.monotonic()
        self._cleanup_expired(now_mono)
        if key not in self._store:
            return default
        exp, fp, data = self._store[key]
        if exp <= now_mono:
            self._store.pop(key, None)
            return default
        self._store.move_to_end(key)
        return (fp, data)

    def __getitem__(self, key: tuple[str, str]) -> tuple[str, TranscriptionData]:
        val = self.get(key)
        if val is None:
            raise KeyError(key)
        return val

    def __setitem__(self, key: tuple[str, str], value: tuple[str, TranscriptionData]) -> None:
        now_mono = time.monotonic()
        self._cleanup_expired(now_mono)
        fp, data = value
        self._store[key] = (now_mono + self._ttl_seconds, fp, data)
        self._store.move_to_end(key)
        while len(self._store) > self._max_entries:
            self._store.popitem(last=False)

    def __contains__(self, key: tuple[str, str]) -> bool:
        return self.get(key) is not None

    def clear(self) -> None:
        self._store.clear()

    def pop(self, key: tuple[str, str], default=None):
        now_mono = time.monotonic()
        self._cleanup_expired(now_mono)
        item = self._store.pop(key, None)
        if item is None:
            return default
        return (item[1], item[2])


# Lưu biên nhận Idempotency-Key tạm thời cho lệnh chuyển âm: (user_id, idempotency_key) -> (fingerprint, TranscriptionData)
class _VoiceFlightLock:
    def __init__(self) -> None:
        self.lock = asyncio.Lock()
        self.ref_count = 0


_VOICE_IDEMPOTENCY_STORE = VoiceIdempotencyCache(max_entries=512, ttl_seconds=900.0)
_INFLIGHT_VOICE_LOCKS: dict[tuple[str, str], _VoiceFlightLock] = {}


@router.post("/transcriptions", response_model=SuccessEnvelope[TranscriptionData])
async def create_transcription(
    purpose: Annotated[
        Literal["uf1_input", "thought_to_draft", "uf5_checkin"],
        Form(description="Mục đích chuyển giọng nói: uf1_input, thought_to_draft hoặc uf5_checkin"),
    ],
    device_id: Annotated[
        str,
        Form(min_length=1, description="Mã thiết bị gửi file ghi âm (ví dụ: device_1)"),
    ],
    file: Annotated[
        UploadFile,
        File(description="File âm thanh người dùng chủ động gửi lên (.m4a, .wav)"),
    ],
    idempotency_key: Annotated[
        str,
        Header(
            alias="Idempotency-Key",
            min_length=1,
            description="Mã chống gửi lặp cho lệnh chuyển giọng nói (ví dụ: lenh_8_1)",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
    thought_id: Annotated[
        str | None,
        Form(
            min_length=1,
            description="Mã ghi chú suy nghĩ (bắt buộc khi purpose='thought_to_draft', bỏ trống khi purpose='uf1_input')",
        ),
    ] = None,
) -> SuccessEnvelope[TranscriptionData]:
    """Dòng 8 trên API Sheet: Nhận multipart audio do người dùng chủ động gửi, trả về text và nguồn nhận dạng."""
    if purpose == "thought_to_draft" and not thought_id:
        raise AppError(
            status_code=422,
            code="VALIDATION_ERROR",
            message="thought_id là bắt buộc khi purpose='thought_to_draft'.",
            field_errors=[
                FieldError(
                    field_path="thought_id",
                    code="THOUGHT_ID_REQUIRED",
                    message="Bắt buộc cung cấp thought_id khi chuyển Thought sang Draft.",
                )
            ],
            next_action="fix_fields",
        )

    audio_bytes = await file.read(settings.VOICE_MAX_AUDIO_BYTES + 1)
    if len(audio_bytes) > settings.VOICE_MAX_AUDIO_BYTES:
        raise _stt_error_to_app_error(SttError(SttErrorCode.AUDIO_TOO_LARGE))
    if not audio_bytes:
        raise AppError(
            status_code=422,
            code="VALIDATION_ERROR",
            message="Chưa gửi file âm thanh hợp lệ để chuyển thành chữ.",
            field_errors=[
                FieldError(
                    field_path="file",
                    code="EMPTY_AUDIO_FILE",
                    message="File âm thanh không được rỗng.",
                )
            ],
            next_action="fix_fields",
        )

    fingerprint = json.dumps(
        {
            "purpose": purpose,
            "device_id": device_id,
            "thought_id": thought_id,
            "filename": file.filename or "",
            "content_type": file.content_type,
            "audio_sha256": hashlib.sha256(audio_bytes).hexdigest(),
        },
        sort_keys=True,
    )
    digest = command_service.command_hash(
        "voice_transcription", thought_id or "", json.loads(fingerprint)
    )

    # 1. REPLAY FIRST: kiểm tra DB và cache bộ nhớ TRƯỚC khi gọi guard nghiệp vụ
    saved = await command_service.replay(db, current_user.user_id, idempotency_key, digest)
    if saved is not None:
        if db.in_transaction():
            await db.rollback()
        return SuccessEnvelope(
            data=TranscriptionData.model_validate(saved), meta=build_response_meta()
        )
    if db.in_transaction():
        await db.rollback()

    flight_key = (current_user.user_id, idempotency_key)
    idem_record = _VOICE_IDEMPOTENCY_STORE.get(flight_key)
    if idem_record is not None:
        saved_fingerprint, saved_data = idem_record
        if saved_fingerprint != fingerprint:
            raise AppError(
                status_code=409,
                code="IDEMPOTENCY_KEY_REUSED",
                message=(
                    "Mã lệnh đã được dùng với nội dung khác. "
                    "Giữ mã cũ khi retry đúng nội dung; tạo mã mới cho ý định mới."
                ),
                next_action="use_original_payload_or_new_command",
            )
        return SuccessEnvelope(
            data=saved_data,
            meta=build_response_meta(),
        )

    current_lock = _INFLIGHT_VOICE_LOCKS.get(flight_key)
    if current_lock is None:
        current_lock = _VoiceFlightLock()
        _INFLIGHT_VOICE_LOCKS[flight_key] = current_lock
    current_lock.ref_count += 1

    try:
        async with current_lock.lock:
            # Recheck DB & cache sau khi nhận lock để tránh thundering-herd stampede
            saved = await command_service.replay(db, current_user.user_id, idempotency_key, digest)
            if saved is not None:
                if db.in_transaction():
                    await db.rollback()
                return SuccessEnvelope(
                    data=TranscriptionData.model_validate(saved), meta=build_response_meta()
                )
            if db.in_transaction():
                await db.rollback()

            idem_record = _VOICE_IDEMPOTENCY_STORE.get(flight_key)
            if idem_record is not None:
                saved_fingerprint, saved_data = idem_record
                if saved_fingerprint != fingerprint:
                    raise AppError(
                        status_code=409,
                        code="IDEMPOTENCY_KEY_REUSED",
                        message=(
                            "Mã lệnh đã được dùng với nội dung khác. "
                            "Giữ mã cũ khi retry đúng nội dung; tạo mã mới cho ý định mới."
                        ),
                        next_action="use_original_payload_or_new_command",
                    )
                return SuccessEnvelope(
                    data=saved_data,
                    meta=build_response_meta(),
                )

            async def check_thought():
                if purpose != "thought_to_draft":
                    return
                try:
                    thought_uuid = UUID(thought_id)
                except (TypeError, ValueError):
                    raise AppError(
                        status_code=404,
                        code="RESOURCE_NOT_FOUND",
                        message="Không tìm thấy Thought.",
                        next_action="reload",
                    ) from None
                owner = resolve_user_uuid(current_user.user_id)
                await ensure_thought_eligible_for_draft_conversion(db, owner, thought_uuid)

            await check_thought()
            contextual_hints: list[str] | None = None
            if purpose in ("uf1_input", "thought_to_draft"):
                try:
                    contextual_hints = await get_user_vocabulary_service().get_hints(
                        db, resolve_user_uuid(current_user.user_id)
                    )
                except Exception:
                    contextual_hints = []
            # Đóng transaction đọc trước khi chờ provider.
            if db.in_transaction():
                await db.rollback()

            # V01/A21 (Role Voice): chuyển audio thành chữ qua voice_service; lỗi đổi sang Error Envelope.
            try:
                stt_result = await _call_transcribe(
                    get_voice_service(),
                    audio_bytes,
                    content_type=file.content_type,
                    filename=file.filename,
                    purpose=purpose,
                    contextual_hints=contextual_hints,
                )
            except SttError as exc:
                raise _stt_error_to_app_error(exc) from exc

            await command_service.lock_owner(db, current_user.user_id)
            await check_thought()
            low_confidence = bool(getattr(stt_result, "low_confidence", False))
            data = TranscriptionData(
                text=stt_result.text,
                input_source="thought" if purpose == "thought_to_draft" else "voice",
                thought_id=thought_id if purpose == "thought_to_draft" else None,
                low_confidence=low_confidence,
                checkin_hint=(
                    checkin_hint(stt_result.text)
                    if purpose == "uf5_checkin" and not low_confidence else None
                ),
            )
            saved = await command_service.replay(db, current_user.user_id, idempotency_key, digest)
            if saved is not None:
                await db.rollback()
                return SuccessEnvelope(
                    data=TranscriptionData.model_validate(saved), meta=build_response_meta()
                )
            command_service.record(
                db, current_user.user_id, idempotency_key, digest, "voice_transcription", data
            )
            await db.commit()
            _VOICE_IDEMPOTENCY_STORE[flight_key] = (
                fingerprint,
                data,
            )
            return SuccessEnvelope(
                data=data,
                meta=build_response_meta(),
            )
    finally:
        current_lock.ref_count -= 1
        if current_lock.ref_count <= 0:
            if _INFLIGHT_VOICE_LOCKS.get(flight_key) is current_lock:
                _INFLIGHT_VOICE_LOCKS.pop(flight_key, None)


@router.post(
    "/tts",
    response_model=SuccessEnvelope[TtsSynthesisData],
    summary="Tổng hợp giọng nói tiếng Việt qua Edge-TTS",
    responses={
        401: {"model": ErrorEnvelope, "description": "Chưa đăng nhập hoặc thiếu Bearer Token"},
        422: {"model": ErrorEnvelope, "description": "Văn bản TTS rỗng hoặc vượt độ dài cho phép"},
        503: {"model": ErrorEnvelope, "description": "Edge-TTS tạm lỗi, chuyển về flutter_tts on-device"},
        504: {"model": ErrorEnvelope, "description": "Edge-TTS quá thời gian chờ"},
    },
)
async def synthesize_speech(
    payload: TtsSynthesizeRequest,
    current_user: CurrentUserDep,
) -> SuccessEnvelope[TtsSynthesisData]:
    """Tổng hợp giọng nói tiếng Việt từ văn bản và trả về âm thanh mã hóa Base64."""
    _ = current_user
    try:
        result = await get_tts_service().synthesize(payload.text, voice=payload.voice)
    except TtsError as exc:
        raise _tts_error_to_app_error(exc) from exc

    return SuccessEnvelope(
        data=TtsSynthesisData(
            audio_base64=base64.b64encode(result.audio_bytes).decode("ascii"),
            mime_type=result.mime_type,
            provider=result.provider,
            voice=result.voice,
            cached=result.cached,
            duration_ms=result.latency_ms,
        ),
        meta=build_response_meta(),
    )


class _ClosingStreamingResponse(StreamingResponse):
    """Đảm bảo body_iterator.aclose() luôn chạy khi response thoát (ngắt kết nối ASGI 2.3/2.4 hoặc hủy sớm)."""

    async def _close_body_iterator(self) -> None:
        aclose = getattr(self.body_iterator, "aclose", None)
        if callable(aclose):
            with anyio.CancelScope(shield=True):
                res = aclose()
                if inspect.isawaitable(res):
                    await res

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        try:
            await super().__call__(scope, receive, send)
        finally:
            await self._close_body_iterator()


@router.post(
    "/tts/stream",
    summary="Stream giọng Gemini TTS (PCM 16-bit mono 24 kHz) để phát sau ~1–2s",
    response_class=StreamingResponse,
    responses={
        200: {
            "content": {f"audio/pcm;rate={GEMINI_TTS_SAMPLE_RATE};channels=1": {}},
            "description": "Thân là PCM s16le mono; tần số trong header X-Audio-Sample-Rate.",
        },
        401: {"model": ErrorEnvelope, "description": "Chưa đăng nhập hoặc thiếu Bearer Token"},
        422: {"model": ErrorEnvelope, "description": "Văn bản rỗng hoặc quá dài"},
        503: {"model": ErrorEnvelope, "description": "Gemini TTS chưa bật / hết quota → dùng /voice/tts"},
        504: {"model": ErrorEnvelope, "description": "Quá thời gian chờ mẩu âm thanh đầu tiên"},
    },
)
async def stream_speech(
    payload: TtsSynthesizeRequest,
    current_user: CurrentUserDep,
) -> StreamingResponse:
    """Chờ mẩu âm thanh đầu tiên rồi mới trả 200 → lỗi luôn là JSON có mã rõ ràng."""
    _ = current_user
    streamer = get_gemini_tts_streamer()
    try:
        if streamer is None:
            normalize_tts_input(payload.text, settings.VOICE_TTS_MAX_CHARS)
            raise TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, "disabled")
        chunks, cached = await streamer.open_stream(payload.text)
    except TtsError as exc:
        raise _tts_error_to_app_error(exc) from exc
    return _ClosingStreamingResponse(
        chunks,
        media_type=f"audio/pcm;rate={GEMINI_TTS_SAMPLE_RATE};channels=1",
        headers={
            "X-Audio-Format": "pcm_s16le",
            "X-Audio-Sample-Rate": str(GEMINI_TTS_SAMPLE_RATE),
            "X-Audio-Channels": "1",
            "X-TTS-Provider": streamer.name,
            "X-TTS-Voice": streamer.voice,
            "X-TTS-Cached": "true" if cached else "false",
            "Cache-Control": "no-store",
        },
    )


@router.post(
    "/uf5-checkin-prompt",
    response_model=SuccessEnvelope[UF5VoiceCheckInPromptResponse],
    summary="Sinh lời nhắc Voice Check-in 2 chiều + 3 chip Bỏ qua + audio TTS cho UF5",
    responses={
        401: {"model": ErrorEnvelope, "description": "Chưa đăng nhập hoặc thiếu Bearer Token"},
        422: {"model": ErrorEnvelope, "description": "Tham số ngữ cảnh check-in không hợp lệ"},
    },
)
async def create_uf5_checkin_prompt(
    payload: UF5VoiceCheckInPromptRequest,
    current_user: CurrentUserDep,
) -> SuccessEnvelope[UF5VoiceCheckInPromptResponse]:
    """Tạo câu hỏi Check-in 2 chiều không phán xét (UF5) kèm audio TTS hoặc cờ fallback on-device."""
    _ = current_user
    prompt = ai_service.build_uf5_checkin_prompt(
        kind=payload.kind,
        is_final_session_of_step=payload.is_final_session_of_step,
        expected_output=payload.expected_output,
        session_outcome=payload.session_outcome,
    )
    audio_base64: str | None = None
    audio_mime_type: str | None = None
    tts_provider: str | None = None
    fallback_to_device_tts = False

    if payload.include_audio:
        try:
            tts_result = await get_tts_service().synthesize(
                prompt.prompt_text,
                voice=payload.voice,
            )
            audio_base64 = base64.b64encode(tts_result.audio_bytes).decode("ascii")
            audio_mime_type = tts_result.mime_type
            tts_provider = tts_result.provider
        except TtsError:
            fallback_to_device_tts = True

    return SuccessEnvelope(
        data=UF5VoiceCheckInPromptResponse(
            prompt=prompt,
            audio_base64=audio_base64,
            audio_mime_type=audio_mime_type,
            tts_provider=tts_provider,
            fallback_to_device_tts=fallback_to_device_tts,
        ),
        meta=build_response_meta(),
    )

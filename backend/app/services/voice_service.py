"""Dịch vụ giọng nói Backend (Role Voice — V01 & A21): chuyển audio người dùng chủ động gửi thành chữ.

Kiến trúc STT 3 tầng (không dùng Groq Whisper):
1. Tier 1: Gemini 3.5 Transcribe gửi audio inline qua ``generate_content`` (``verbatim``).
2. Tier 2: ElevenLabs Scribe v2 (`scribe_v2`) qua REST API ``/v1/speech-to-text``.
3. Tier 3: Deepgram Nova-3 (`nova-3`) qua REST API ``/v1/listen``.
Riêng ``uf5_checkin`` có thể ưu tiên ElevenLabs trước Gemini khi bật ``VOICE_STT_UF5_PREFER_ELEVENLABS``.
Dự phòng khi Backend lỗi/mất mạng nằm ở Mobile (``speech_to_text`` on-device), không nằm trong file này.

Quy tắc bắt buộc (AGENTS.md §2 UF4, doc Backend UF4/A21):
- Chỉ xử lý audio do người dùng CHỦ ĐỘNG gửi. Không gọi STT cho bản ghi UF4 trong phiên.
- KHÔNG log nội dung audio hoặc transcript — log chỉ có mã lỗi, nhà cung cấp, thời gian xử lý.
- File upload lên Google Files API (khi audio > 15MB hoặc chế độ legacy) phải được xóa ngay sau khi chép (kể cả khi lỗi).
- Nhà cung cấp, model, transport, chế độ, ngôn ngữ, timeout là tham số cấu hình (``app.core.config``).
"""

from __future__ import annotations

import asyncio
import hashlib
import inspect
import io
import json
import logging
import math
import re
import struct
import sys
import time
import unicodedata
from array import array
from collections import OrderedDict
from collections.abc import AsyncIterator, Callable, Sequence
from dataclasses import dataclass
from enum import StrEnum
from functools import lru_cache
from pathlib import Path, PurePath
from typing import Any, Literal, Protocol

import anyio
import edge_tts
import httpx
from google import genai
from google.genai import types
from google.oauth2 import service_account

from app.core.config import Settings, settings

logger = logging.getLogger(__name__)

_CLOUD_PLATFORM_SCOPES = ["https://www.googleapis.com/auth/cloud-platform"]
_GEMINI_INLINE_MAX_BYTES = 15 * 1024 * 1024

# Định dạng audio Gemini Transcribe chấp nhận (docs ai.google.dev/gemini-api/docs/transcribe).
_EXTENSION_TO_MIME: dict[str, str] = {
    ".m4a": "audio/m4a",
    ".mp4": "audio/m4a",
    ".aac": "audio/aac",
    ".wav": "audio/wav",
    ".mp3": "audio/mp3",
    ".ogg": "audio/ogg",
    ".opus": "audio/opus",
    ".flac": "audio/flac",
    ".webm": "audio/webm",
}
_MIME_ALIASES: dict[str, str] = {
    "audio/x-m4a": "audio/m4a",
    "audio/mp4": "audio/m4a",
    "audio/x-wav": "audio/wav",
    "audio/wave": "audio/wav",
    "audio/mpeg": "audio/mp3",
}
SUPPORTED_MIME_TYPES: frozenset[str] = frozenset(_EXTENSION_TO_MIME.values())
_MIME_TO_EXTENSION: dict[str, str] = {
    "audio/m4a": ".m4a",
    "audio/aac": ".aac",
    "audio/wav": ".wav",
    "audio/mp3": ".mp3",
    "audio/ogg": ".ogg",
    "audio/opus": ".opus",
    "audio/flac": ".flac",
    "audio/webm": ".webm",
}


def _iso_language_code(language_code: str) -> str:
    """Chuyển BCP-47 (vd ``vi-VN``) sang ISO-639-1 (``vi``) cho REST STT providers."""
    cleaned = (language_code or "").strip().lower()
    if not cleaned:
        return "vi"
    code = cleaned.split("-", 1)[0].split("_", 1)[0]
    return code or "vi"


_ADTS_SAMPLE_RATES: tuple[int, ...] = (
    96000,
    88200,
    64000,
    48000,
    44100,
    32000,
    24000,
    22050,
    16000,
    12000,
    11025,
    8000,
    7350,
)
_UNITY_MATRIX = struct.pack(
    ">9I",
    0x00010000,
    0,
    0,
    0,
    0x00010000,
    0,
    0,
    0,
    0x40000000,
)


def _skip_id3v2(audio: bytes) -> int:
    """Bỏ qua phần header ID3v2 ở đầu file ADTS nếu có (an toàn cho buffer ngắn/lỗi)."""
    if len(audio) >= 10 and audio[:3] == b"ID3":
        size_bytes = audio[6:10]
        if all(b < 0x80 for b in size_bytes):
            tag_size = (
                (size_bytes[0] << 21)
                | (size_bytes[1] << 14)
                | (size_bytes[2] << 7)
                | size_bytes[3]
            )
            has_footer = (audio[5] & 0x10) != 0
            end_offset = 10 + tag_size + (10 if has_footer else 0)
            if end_offset < len(audio):
                return end_offset
    return 0


def _parse_adts_header(
    audio: bytes, offset: int
) -> tuple[int, int, int, int, int, int] | None:
    """Giải mã header ADTS 7 hoặc 9 byte tại ``offset``."""
    total = len(audio)
    if offset + 7 > total:
        return None
    b0 = audio[offset]
    b1 = audio[offset + 1]
    if b0 != 0xFF or (b1 & 0xF6) != 0xF0:
        return None
    protection_absent = b1 & 0x01
    header_len = 7 if protection_absent else 9
    if offset + header_len > total:
        return None
    b2 = audio[offset + 2]
    b3 = audio[offset + 3]
    b4 = audio[offset + 4]
    b5 = audio[offset + 5]
    b6 = audio[offset + 6]
    profile = (b2 >> 6) & 0x03
    freq_idx = (b2 >> 2) & 0x0F
    if freq_idx >= len(_ADTS_SAMPLE_RATES):
        return None
    channel_config = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03)
    frame_len = ((b3 & 0x03) << 11) | (b4 << 3) | ((b5 >> 5) & 0x07)
    if frame_len < header_len or offset + frame_len > total:
        return None
    num_blocks = (b6 & 0x03) + 1
    return header_len, frame_len, profile, freq_idx, channel_config, num_blocks


def _is_adts_aac(audio: bytes) -> bool:
    """Kiểm tra buffer có phải luồng ADTS AAC hợp lệ hay không (pure-Python)."""
    if not audio or len(audio) < 7:
        return False
    start = _skip_id3v2(audio)
    first = _parse_adts_header(audio, start)
    if first is None:
        return False
    _, frame_len, _, _, _, _ = first
    next_off = start + frame_len
    if next_off == len(audio):
        return True
    return _parse_adts_header(audio, next_off) is not None


def _mp4_box(box_type: bytes, payload: bytes) -> bytes:
    return struct.pack(">I", 8 + len(payload)) + box_type + payload


def _mp4_full_box(box_type: bytes, version: int, flags: int, payload: bytes) -> bytes:
    ver_flags = ((version & 0xFF) << 24) | (flags & 0xFFFFFF)
    return _mp4_box(box_type, struct.pack(">I", ver_flags) + payload)


_MAX_ADTS_FRAMES = 60_000
_ADTS_THREAD_OFFLOAD_BYTES = 256 * 1024


def _remux_adts_aac_to_m4a(audio: bytes) -> bytes:
    """Đóng gói các frame ADTS AAC thô thành container ISO BMFF ``.m4a`` chuẩn (pure-Python)."""
    if not audio or len(audio) < 7:
        raise ValueError("ADTS audio buffer too short")

    offset = _skip_id3v2(audio)
    total = len(audio)
    raw_frames: list[bytes] = []
    frame_sizes: list[int] = []
    sample_deltas: list[int] = []
    first_profile: int | None = None
    first_freq_idx: int | None = None
    first_channel_config: int | None = None

    while offset < total:
        if len(raw_frames) >= _MAX_ADTS_FRAMES:
            raise ValueError(f"ADTS frame count exceeds limit ({_MAX_ADTS_FRAMES})")
        if total - offset == 128 and audio[offset : offset + 3] == b"TAG":
            break
        parsed = _parse_adts_header(audio, offset)
        if parsed is None:
            raise ValueError(f"Malformed ADTS frame at offset {offset}")
        header_len, frame_len, profile, freq_idx, channel_config, num_blocks = parsed
        if first_profile is None:
            first_profile = profile
            first_freq_idx = freq_idx
            first_channel_config = channel_config
        payload = audio[offset + header_len : offset + frame_len]
        if not payload:
            raise ValueError(f"Empty AAC payload at offset {offset}")
        raw_frames.append(payload)
        frame_sizes.append(len(payload))
        sample_deltas.append(num_blocks * 1024)
        offset += frame_len

    if not raw_frames or first_profile is None or first_freq_idx is None or first_channel_config is None:
        raise ValueError("No valid ADTS AAC frames found")

    audio_object_type = first_profile + 1
    if not (1 <= audio_object_type <= 31):
        raise ValueError("Unsupported AAC audioObjectType")
    sample_rate = _ADTS_SAMPLE_RATES[first_freq_idx]
    channel_count = (
        8
        if first_channel_config == 7
        else (2 if first_channel_config == 0 else first_channel_config)
    )
    asc_word = (audio_object_type << 11) | (first_freq_idx << 7) | (first_channel_config << 3)
    asc_bytes = struct.pack(">H", asc_word)

    total_samples = sum(sample_deltas)
    mdat_payload = b"".join(raw_frames)
    duration_sec = total_samples / sample_rate if sample_rate > 0 else 0.0
    avg_bitrate = int((len(mdat_payload) * 8) / duration_sec) if duration_sec > 0 else 64000
    max_frame_bits = max(frame_sizes) * 8 * sample_rate // 1024 if sample_rate > 0 else avg_bitrate
    max_bitrate = max(avg_bitrate, max_frame_bits)

    ftyp_box = _mp4_box(b"ftyp", b"M4A " + struct.pack(">I", 0) + b"M4A mp42isom")
    mdat_box = _mp4_box(b"mdat", mdat_payload)

    dec_specific = bytes([0x05, len(asc_bytes)]) + asc_bytes
    dec_config_body = (
        struct.pack(">BB3sII", 0x40, 0x15, b"\x00\x00\x00", max_bitrate, avg_bitrate)
        + dec_specific
    )
    dec_config = bytes([0x04, len(dec_config_body)]) + dec_config_body
    sl_config = b"\x06\x01\x02"
    es_body = struct.pack(">HB", 1, 0) + dec_config + sl_config
    es_desc = bytes([0x03, len(es_body)]) + es_body
    esds_box = _mp4_full_box(b"esds", 0, 0, es_desc)

    mp4a_payload = (
        b"\x00" * 6
        + struct.pack(">H", 1)
        + b"\x00" * 8
        + struct.pack(">HHHH", channel_count, 16, 0, 0)
        + struct.pack(">I", min(sample_rate, 65535) << 16)
        + esds_box
    )
    mp4a_box = _mp4_box(b"mp4a", mp4a_payload)
    stsd_box = _mp4_full_box(b"stsd", 0, 0, struct.pack(">I", 1) + mp4a_box)

    rle_entries: list[tuple[int, int]] = []
    for delta in sample_deltas:
        if rle_entries and rle_entries[-1][1] == delta:
            rle_entries[-1] = (rle_entries[-1][0] + 1, delta)
        else:
            rle_entries.append((1, delta))
    stts_payload = struct.pack(">I", len(rle_entries)) + b"".join(
        struct.pack(">II", count, delta) for count, delta in rle_entries
    )
    stts_box = _mp4_full_box(b"stts", 0, 0, stts_payload)
    stsc_box = _mp4_full_box(b"stsc", 0, 0, struct.pack(">IIII", 1, 1, len(raw_frames), 1))
    stsz_payload = struct.pack(">II", 0, len(frame_sizes)) + struct.pack(
        f">{len(frame_sizes)}I", *frame_sizes
    )
    stsz_box = _mp4_full_box(b"stsz", 0, 0, stsz_payload)

    url_box = _mp4_full_box(b"url ", 0, 1, b"")
    dref_box = _mp4_full_box(b"dref", 0, 0, struct.pack(">I", 1) + url_box)
    dinf_box = _mp4_box(b"dinf", dref_box)
    smhd_box = _mp4_full_box(b"smhd", 0, 0, struct.pack(">HH", 0, 0))
    mdhd_box = _mp4_full_box(
        b"mdhd",
        0,
        0,
        struct.pack(">IIIIHH", 0, 0, sample_rate, total_samples, 0x55C4, 0),
    )
    hdlr_box = _mp4_full_box(
        b"hdlr",
        0,
        0,
        struct.pack(">I4s12s", 0, b"soun", b"\x00" * 12) + b"SoundHandler\x00",
    )
    tkhd_box = _mp4_full_box(
        b"tkhd",
        0,
        7,
        struct.pack(
            ">IIIII8shhHH",
            0,
            0,
            1,
            0,
            total_samples,
            b"\x00" * 8,
            0,
            0,
            0x0100,
            0,
        )
        + _UNITY_MATRIX
        + struct.pack(">II", 0, 0),
    )
    mvhd_box = _mp4_full_box(
        b"mvhd",
        0,
        0,
        struct.pack(">IIIIIH", 0, 0, sample_rate, total_samples, 0x00010000, 0x0100)
        + b"\x00" * 10
        + _UNITY_MATRIX
        + b"\x00" * 24
        + struct.pack(">I", 2),
    )

    def _build_moov(chunk_offset: int) -> bytes:
        stco_box = _mp4_full_box(b"stco", 0, 0, struct.pack(">II", 1, chunk_offset))
        stbl_box = _mp4_box(b"stbl", stsd_box + stts_box + stsc_box + stsz_box + stco_box)
        minf_box = _mp4_box(b"minf", smhd_box + dinf_box + stbl_box)
        mdia_box = _mp4_box(b"mdia", mdhd_box + hdlr_box + minf_box)
        trak_box = _mp4_box(b"trak", tkhd_box + mdia_box)
        return _mp4_box(b"moov", mvhd_box + trak_box)

    moov_placeholder = _build_moov(0)
    mdat_payload_offset = len(ftyp_box) + len(moov_placeholder) + 8
    if mdat_payload_offset > 0xFFFFFFFF:
        raise ValueError("M4A chunk offset exceeds 32-bit stco limit")
    moov_box = _build_moov(mdat_payload_offset)
    return ftyp_box + moov_box + mdat_box


def _ensure_container_compatible_audio(audio: bytes, mime_type: str) -> tuple[bytes, str]:
    """Chuyển đổi ADTS ``.aac`` sang ``.m4a`` trong RAM để Deepgram giải mã ổn định."""
    if mime_type == "audio/aac" or _is_adts_aac(audio):
        try:
            remuxed = _remux_adts_aac_to_m4a(audio)
            return remuxed, "audio/m4a"
        except (ValueError, struct.error, IndexError):
            return audio, mime_type
    return audio, mime_type


class SttErrorCode(StrEnum):
    """Mã lỗi chuẩn của adapter STT — Router đổi sang Error Envelope của Sheet."""

    NO_SPEECH = "NO_SPEECH"  # Audio không có tiếng nói / nhà cung cấp trả chuỗi rỗng
    UNSUPPORTED_AUDIO = "UNSUPPORTED_AUDIO"  # Định dạng không hỗ trợ hoặc file hỏng
    AUDIO_TOO_LARGE = "AUDIO_TOO_LARGE"
    PROVIDER_UNAVAILABLE = "PROVIDER_UNAVAILABLE"  # Chưa cấu hình key / key sai / bị từ chối quyền
    RATE_LIMITED = "RATE_LIMITED"  # HTTP 429
    TIMEOUT = "TIMEOUT"
    PROVIDER_ERROR = "PROVIDER_ERROR"  # Lỗi mạng / 5xx / lỗi không xác định


_RETRYABLE_CODES = frozenset(
    {
        SttErrorCode.RATE_LIMITED,
        SttErrorCode.TIMEOUT,
        SttErrorCode.PROVIDER_ERROR,
    }
)


class SttError(Exception):
    """Lỗi chuyển giọng nói thành chữ. Không chứa nội dung audio/transcript."""

    def __init__(self, code: SttErrorCode, detail: str = "") -> None:
        super().__init__(f"{code}: {detail}" if detail else str(code))
        self.code = code
        self.detail = detail

    @property
    def retryable(self) -> bool:
        return self.code in _RETRYABLE_CODES


@dataclass(frozen=True, slots=True)
class SttResult:
    """Kết quả chép lời. ``text`` là bản do nhà cung cấp trả về (chế độ smart đã bỏ từ đệm)."""

    text: str
    provider: str
    latency_ms: int
    low_confidence: bool = False


@dataclass(frozen=True, slots=True)
class SttProviderDetails:
    """Chi tiết kết quả từ provider STT (kèm chỉ số âm học từ provider hoặc Deepgram nếu có)."""

    text: str
    no_speech_prob: float | None = None
    avg_logprob: float | None = None
    all_segments_silent: bool | None = None
    low_confidence: bool | None = None


class SttProvider(Protocol):
    """Giao diện chung cho mọi nhà cung cấp STT (thật hoặc giả lập cho test)."""

    name: str

    async def transcribe(self, audio: bytes, mime_type: str) -> str: ...


def resolve_mime_type(content_type: str | None, filename: str | None) -> str:
    """Xác định MIME type audio từ header của file upload, ưu tiên đuôi file nếu header chung chung."""
    normalized = (content_type or "").split(";")[0].strip().lower()
    normalized = _MIME_ALIASES.get(normalized, normalized)
    if normalized in SUPPORTED_MIME_TYPES:
        return normalized

    suffix = PurePath(filename or "").suffix.lower()
    if suffix in _EXTENSION_TO_MIME:
        return _EXTENSION_TO_MIME[suffix]

    raise SttError(SttErrorCode.UNSUPPORTED_AUDIO, f"content_type={normalized or 'none'}")


_PROVIDER_UNAVAILABLE_REASONS = frozenset({
    "api_key_invalid",
    "api_key_expired",
    "api_key_service_blocked",
    "api_key_http_referrer_blocked",
    "api_key_ip_address_blocked",
    "api_key_android_app_blocked",
    "api_key_ios_app_blocked",
    "permission_denied",
    "missing_permissions",
    "insufficient_permissions",
    "unauthenticated",
    "invalid_auth",
    "billing_disabled",
    "account_state_invalid",
    "paid_plan_required",
    "insufficient_credits",
    "invalid_api_key",
    "auth_error",
    "detected_unusual_activity",
    "unusual_activity",
    "failed_precondition",
    "model_not_found",
})

_RATE_LIMIT_REASONS = frozenset({
    "rate_limit_exceeded",
    "quota_exceeded",
    "too_many_requests",
    "too_many_concurrent_requests",
    "concurrent_limit_exceeded",
    "system_busy",
    "resource_exhausted",
    "insufficient_quota",
})

_PROVIDER_UNAVAILABLE_KEYWORDS: tuple[tuple[str, str], ...] = (
    ("api key not valid", "api_key_invalid"),
    ("api_key_invalid", "api_key_invalid"),
    ("invalid api key", "invalid_api_key"),
    ("invalid_api_key", "invalid_api_key"),
    ("api key expired", "api_key_expired"),
    ("api_key_expired", "api_key_expired"),
    ("permission_denied", "permission_denied"),
    ("permission denied", "permission_denied"),
    ("missing_permissions", "missing_permissions"),
    ("insufficient_permissions", "insufficient_permissions"),
    ("unauthenticated", "unauthenticated"),
    ("unauthorized", "unauthorized"),
    ("invalid_auth", "invalid_auth"),
    ("billing", "billing_issue"),
    ("paid_plan_required", "paid_plan_required"),
    ("insufficient_credits", "insufficient_credits"),
    ("user location is not supported", "location_unsupported"),
    ("location is not supported", "location_unsupported"),
    ("failed_precondition", "failed_precondition"),
    ("detected_unusual_activity", "unusual_activity"),
    ("unusual activity", "unusual_activity"),
    ("model not found", "model_unavailable"),
    ("model_not_found", "model_unavailable"),
    ("is not found for api version", "model_unavailable"),
    ("not supported for generatecontent", "model_unavailable"),
)

_RATE_LIMIT_KEYWORDS: tuple[tuple[str, str], ...] = (
    ("resource_exhausted", "resource_exhausted"),
    ("quota_exceeded", "quota_exceeded"),
    ("exceeded your current quota", "quota_exceeded"),
    ("insufficient_quota", "insufficient_quota"),
    ("too many concurrent requests", "too_many_concurrent_requests"),
    ("concurrent_limit_exceeded", "concurrent_limit_exceeded"),
    ("rate limit", "rate_limited"),
    ("rate_limit", "rate_limited"),
    ("too many requests", "too_many_requests"),
)


def _sanitize_error_token(value: Any, *, max_len: int = 40) -> str:
    """Chuẩn hóa mã lý do lỗi thành token ASCII ngắn, an toàn cho log."""
    if not isinstance(value, str):
        return ""
    cleaned = "".join(
        ch if (ch.isascii() and ch.isalnum()) else "_"
        for ch in value.strip().lower()
    ).strip("_")
    while "__" in cleaned:
        cleaned = cleaned.replace("__", "_")
    return cleaned[:max_len]


def _collect_error_tokens_and_text(
    payload: Any,
    *,
    tokens: list[str],
    messages: list[str],
    depth: int = 0,
) -> None:
    """Thu thập mã lý do (`reason`, `status`, `err_code`) và message lỗi từ dict/list/string lồng nhau."""
    if depth > 4 or payload is None:
        return
    if isinstance(payload, str):
        stripped = payload.strip()
        if stripped:
            tok = _sanitize_error_token(stripped)
            if tok:
                tokens.append(tok)
            messages.append(stripped[:300])
        return
    if isinstance(payload, dict):
        for key in ("reason", "status", "err_code", "error_code", "type", "code"):
            val = payload.get(key)
            if isinstance(val, str):
                tok = _sanitize_error_token(val)
                if tok:
                    tokens.append(tok)
        for msg_key in ("message", "err_msg", "msg", "description"):
            msg = payload.get(msg_key)
            if isinstance(msg, str) and msg.strip():
                messages.append(msg.strip()[:300])
        for key in ("error", "detail", "details", "errors"):
            if key in payload:
                _collect_error_tokens_and_text(
                    payload[key],
                    tokens=tokens,
                    messages=messages,
                    depth=depth + 1,
                )
    elif isinstance(payload, list):
        for item in payload[:6]:
            _collect_error_tokens_and_text(
                item,
                tokens=tokens,
                messages=messages,
                depth=depth + 1,
            )


def _classify_error_signals(
    tokens: list[str],
    messages: list[str],
) -> tuple[str | None, str]:
    """Phân loại lỗi HTTP 4xx có phải lỗi hạ tầng/key/quota hay lỗi audio thật."""
    for tok in tokens:
        if tok in _RATE_LIMIT_REASONS:
            return ("rate_limited", tok)
    for tok in tokens:
        if tok in _PROVIDER_UNAVAILABLE_REASONS:
            return ("provider_unavailable", tok)

    combined_lower = " ".join(messages).lower()
    for needle, label in _RATE_LIMIT_KEYWORDS:
        if needle in combined_lower:
            return ("rate_limited", label)
    for needle, label in _PROVIDER_UNAVAILABLE_KEYWORDS:
        if needle in combined_lower:
            return ("provider_unavailable", label)
    return (None, "")


def _classify_provider_exception(exc: Exception) -> tuple[str | None, str]:
    """Đọc cấu trúc lỗi SDK (Google GenAI / HTTP client) để tách lỗi key/cấu hình/quota."""
    tokens: list[str] = []
    messages: list[str] = []

    status_val = getattr(exc, "status", None)
    if isinstance(status_val, str):
        tok = _sanitize_error_token(status_val)
        if tok:
            tokens.append(tok)
    msg_val = getattr(exc, "message", None)
    if isinstance(msg_val, str) and msg_val.strip():
        messages.append(msg_val.strip()[:300])
    details_val = getattr(exc, "details", None)
    if details_val is not None:
        _collect_error_tokens_and_text(details_val, tokens=tokens, messages=messages)

    raw_text = str(exc)
    if raw_text:
        messages.append(raw_text[:400])

    return _classify_error_signals(tokens, messages)


def _has_valid_audio_container_signature(audio: bytes, mime_type: str) -> bool:
    """Kiểm tra nhanh header container hợp lệ (MP4/M4A, WAV, OGG, WebM, FLAC, MP3, AAC)."""
    if len(audio) < 12:
        return False
    normalized = (mime_type or "").split(";", 1)[0].strip().lower()
    if normalized in ("audio/mp4", "audio/m4a", "audio/x-m4a", "video/mp4"):
        return audio[4:8] == b"ftyp"
    if normalized in ("audio/wav", "audio/x-wav", "audio/wave"):
        return audio[:4] == b"RIFF" and audio[8:12] == b"WAVE"
    if normalized in ("audio/ogg", "audio/opus", "application/ogg"):
        return audio[:4] == b"OggS"
    if normalized == "audio/webm":
        return audio[:4] == b"\x1a\x45\xdf\xa3"
    if normalized == "audio/flac":
        return audio[:4] == b"fLaC"
    if normalized in ("audio/mpeg", "audio/mp3"):
        return audio[:3] == b"ID3" or (audio[0] == 0xFF and (audio[1] & 0xE0) == 0xE0)
    if normalized == "audio/aac":
        return _is_adts_aac(audio) or audio[:4] == b"ADIF" or audio[4:8] == b"ftyp"
    return False


def _status_code_of(exc: Exception) -> int | None:
    """Lấy HTTP status từ lỗi SDK (Files API dùng ``code``, Interactions API dùng ``status_code``)."""
    for attr in ("status_code", "code"):
        value = getattr(exc, attr, None)
        if isinstance(value, int):
            return value
    return None


def map_provider_exception(exc: Exception) -> SttError:
    """Đổi lỗi của SDK nhà cung cấp thành ``SttError`` chuẩn (không lộ nội dung request)."""
    if isinstance(exc, SttError):
        return exc
    if isinstance(exc, TimeoutError) or "Timeout" in type(exc).__name__:
        return SttError(SttErrorCode.TIMEOUT, type(exc).__name__)

    status = _status_code_of(exc)
    if status == 429:
        return SttError(SttErrorCode.RATE_LIMITED, "http_429")
    if status in (401, 403):
        return SttError(SttErrorCode.PROVIDER_UNAVAILABLE, f"http_{status}")
    if status == 413:
        return SttError(SttErrorCode.AUDIO_TOO_LARGE, "http_413")
    if status in (400, 415, 422):
        category, token = _classify_provider_exception(exc)
        suffix = f":{token}" if token else ""
        if category == "rate_limited":
            return SttError(SttErrorCode.RATE_LIMITED, f"http_{status}{suffix}")
        if category == "provider_unavailable":
            return SttError(SttErrorCode.PROVIDER_UNAVAILABLE, f"http_{status}{suffix}")
        return SttError(SttErrorCode.UNSUPPORTED_AUDIO, f"http_{status}")
    if status is not None:
        return SttError(SttErrorCode.PROVIDER_ERROR, f"http_{status}")
    return SttError(SttErrorCode.PROVIDER_ERROR, type(exc).__name__)


_GEMINI_STT_PROMPT_SMART = (
    "Hãy chép lời (transcribe) chính xác từng câu từ đoạn ghi âm tiếng Việt dưới đây.\n"
    "Quy tắc:\n"
    "1. Giữ nguyên văn ý nói của người dùng, sửa nhẹ dấu câu cho tự nhiên nhưng KHÔNG tự thêm bớt ý. "
    "Bỏ các từ đệm ngập ngừng vô nghĩa (ờ, ừm), nhưng giữ nguyên các cụm đính chính "
    "('à nhầm', 'sửa lại', 'thay vì').\n"
    "2. Chú ý người Việt nói nhanh hoặc giọng vùng miền, và thường xen lẫn từ/thuật ngữ hoặc tên sách tiếng Anh "
    "(ví dụ: tên framework, thuật ngữ lập trình, từ khóa tiếng Anh chuyên ngành). Hãy viết đúng chính tả tiếng Anh "
    "của các từ đó theo âm thanh nghe được.\n"
    "3. Viết số lượng, ngày, giờ bằng chữ số khi người nói đọc số (vd: 5 trang, 19:00).\n"
    "4. Nếu không có lời nói rõ ràng (im lặng, chỉ có nhiễu nền) thì CHỈ trả về [NO_SPEECH].\n"
    "5. Không giải thích, không thêm tiền tố như 'Transcript:', chỉ trả về duy nhất văn bản đã chép lời."
)

_GEMINI_STT_PROMPT_VERBATIM = (
    "Hãy chép lời nguyên văn (verbatim) chính xác từng từ từ đoạn ghi âm tiếng Việt dưới đây.\n"
    "Quy tắc:\n"
    "1. Giữ nguyên văn mọi từ người dùng nói, kể cả từ đệm, ngập ngừng hay cụm đính chính; "
    "KHÔNG tự thêm bớt hay diễn giải lại.\n"
    "2. Viết đúng chính tả tiếng Việt và các từ/thuật ngữ hoặc tên sách tiếng Anh xen lẫn theo âm thanh nghe được.\n"
    "3. Nếu không có lời nói rõ ràng (im lặng, chỉ có nhiễu nền) thì CHỈ trả về [NO_SPEECH].\n"
    "4. Không giải thích, không thêm tiền tố như 'Transcript:', chỉ trả về duy nhất văn bản đã chép lời."
)

_GEMINI_STT_USER_PROMPT = "Chép lời đoạn ghi âm này."

_CODE_FENCE_START_RE = re.compile(r"^```[a-zA-Z0-9_-]*\s*\n?")
_CODE_FENCE_END_RE = re.compile(r"\n?\s*```$")
_NO_SPEECH_SENTINEL_RE = re.compile(
    r"^[\s\"'“”`.,!?;:\-–—…()]*\[\s*(?:no[_\s-]*speech|silence|inaudible)\s*\][\s\"'“”`.,!?;:\-–—…()]*$",
    re.IGNORECASE,
)
_ECHO_PUNCT_RE = re.compile(r"[^\w\s]|_", re.UNICODE)
_WAV_DIGITAL_SILENCE_PEAK_THRESHOLD = 32


def _normalize_for_echo_check(text: str) -> str:
    """Chuẩn hóa văn bản (NFC, lowercase, bỏ dấu câu, gộp khoảng trắng) để phát hiện echo prompt."""
    normalized = unicodedata.normalize("NFC", text or "").lower()
    without_punct = _ECHO_PUNCT_RE.sub(" ", normalized)
    return " ".join(without_punct.split())


_NORMALIZED_GEMINI_PROMPTS: tuple[str, ...] = tuple(
    f" {_normalize_for_echo_check(p)} "
    for p in (
        _GEMINI_STT_PROMPT_SMART,
        _GEMINI_STT_PROMPT_VERBATIM,
        _GEMINI_STT_USER_PROMPT,
    )
)

_PROMPT_META_ANCHORS: tuple[str, ...] = tuple(
    f" {_normalize_for_echo_check(anchor)} "
    for anchor in (
        "quy tắc",
        "chép lời",
        "transcribe",
        "transcript",
        "đoạn ghi âm",
        "không giải thích",
        "tiền tố",
        "lời nói rõ ràng",
        "chỉ trả về",
        "văn bản đã chép lời",
    )
)


def _is_gemini_prompt_echo(text: str) -> bool:
    """Kiểm tra đầu ra ngắn (<= 40 ký tự sau chuẩn hóa) có lặp lại meta-instruction trong prompt Gemini không."""
    normalized = _normalize_for_echo_check(text)
    if not normalized or len(normalized) > 40:
        return False
    padded = f" {normalized} "
    if not any(padded in prompt_padded for prompt_padded in _NORMALIZED_GEMINI_PROMPTS):
        return False
    if len(normalized.split()) >= 4:
        return True
    return any(anchor in padded for anchor in _PROMPT_META_ANCHORS)


def _is_wav_pcm16_digital_silence(
    audio: bytes, *, peak_threshold: int = _WAV_DIGITAL_SILENCE_PEAK_THRESHOLD
) -> bool:
    """Tiền kiểm im lặng số (digital silence) cho WAV PCM 16-bit.

    Parse các subchunk RIFF/WAVE (``fmt `` và ``data``) bằng ``struct``. Nếu header hỏng,
    thiếu chunk hoặc không phải PCM 16-bit (``audio_format == 1``, ``bits_per_sample == 16``),
    trả về ``False`` để bỏ qua precheck và vẫn cho gọi provider bình thường.
    """
    try:
        if len(audio) < 12 or audio[0:4] != b"RIFF" or audio[8:12] != b"WAVE":
            return False

        audio_format: int | None = None
        bits_per_sample: int | None = None
        data_slice: memoryview | None = None
        view = memoryview(audio)
        total_len = len(audio)
        offset = 12

        while offset + 8 <= total_len:
            chunk_id = audio[offset : offset + 4]
            (chunk_size,) = struct.unpack_from("<I", audio, offset + 4)
            data_start = offset + 8
            data_end = data_start + chunk_size
            if data_end > total_len:
                return False

            if chunk_id == b"fmt ":
                if chunk_size < 16:
                    return False
                (
                    audio_format,
                    _channels,
                    _sample_rate,
                    _byte_rate,
                    _block_align,
                    bits_per_sample,
                ) = struct.unpack_from("<HHIIHH", audio, data_start)
            elif chunk_id == b"data":
                data_slice = view[data_start:data_end]

            if audio_format is not None and data_slice is not None:
                break

            offset = data_end + (chunk_size % 2)

        if audio_format != 1 or bits_per_sample != 16 or data_slice is None:
            return False

        n_bytes = len(data_slice)
        if n_bytes == 0:
            return True
        if n_bytes % 2 != 0:
            return False

        samples = array("h")
        samples.frombytes(data_slice)
        if sys.byteorder != "little":
            samples.byteswap()
        peak = max(abs(min(samples)), abs(max(samples)))
        return peak <= peak_threshold
    except (struct.error, ValueError, TypeError):
        return False


def _clean_gemini_transcript(raw_text: str) -> str:
    """Làm sạch code fence ``` và dấu ngoặc kép bao quanh đầu ra văn bản từ Gemini."""
    text = (raw_text or "").strip()
    if text.startswith("```") and text.endswith("```") and len(text) >= 6:
        text = _CODE_FENCE_START_RE.sub("", text, count=1)
        text = _CODE_FENCE_END_RE.sub("", text, count=1).strip()
    while len(text) >= 2:
        if (text[0] == '"' and text[-1] == '"' and '"' not in text[1:-1]) or (
            text[0] == "“" and text[-1] == "”" and "“" not in text[1:-1] and "”" not in text[1:-1]
        ):
            text = text[1:-1].strip()
        else:
            break
    return text


def _is_no_speech_sentinel(text: str) -> bool:
    """Kiểm tra đầu ra Gemini có phải sentinel báo im lặng/không có lời nói hay không."""
    cleaned = (text or "").strip()
    if not cleaned:
        return False
    return bool(_NO_SPEECH_SENTINEL_RE.match(cleaned))


def _transcript_text_of(resp: Any) -> str:
    """Lấy transcript từ response Transcribe: ưu tiên phần text, nếu trống thì đọc ``audio_transcription``."""
    texts: list[str] = []
    transcriptions: list[str] = []
    for candidate in getattr(resp, "candidates", None) or []:
        content = getattr(candidate, "content", None)
        for part in getattr(content, "parts", None) or []:
            text = getattr(part, "text", None)
            if isinstance(text, str) and text:
                texts.append(text)
            tr = getattr(part, "audio_transcription", None)
            tr_text = getattr(tr, "text", None)
            if isinstance(tr_text, str) and tr_text:
                transcriptions.append(tr_text)
        break  # chỉ đọc candidate đầu tiên
    if texts or transcriptions:
        return ("".join(texts) or "".join(transcriptions)).strip()
    fallback = getattr(resp, "text", None)
    return fallback.strip() if isinstance(fallback, str) else ""


_MAX_CONTEXTUAL_HINT_CHARS = 400
_HINT_UNSAFE_CHARS_RE = re.compile(r"[\x00-\x1f\x7f\r\n\t`\"'\[\]{}<>|\\#]+")


def _accepts_kwarg(func: Any, kwarg_name: str) -> bool:
    """Kiểm tra callable có nhận tham số keyword ``kwarg_name`` hoặc ``**kwargs`` hay không."""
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
    """Kiểm tra callable có nhận tham số ``purpose`` hoặc ``**kwargs`` hay không."""
    return _accepts_kwarg(func, "purpose")


def _format_contextual_hints(
    contextual_hints: list[str] | None,
    *,
    max_chars: int = _MAX_CONTEXTUAL_HINT_CHARS,
) -> str:
    """Chuẩn hóa danh sách từ vựng cá nhân thành chuỗi an toàn ``<= max_chars`` ký tự."""
    if not contextual_hints or max_chars <= 0:
        return ""
    seen: set[str] = set()
    parts: list[str] = []
    total_len = 0
    for raw_item in contextual_hints:
        if not isinstance(raw_item, str):
            continue
        cleaned = " ".join(_HINT_UNSAFE_CHARS_RE.sub(" ", raw_item).split()).strip(" ,.;:-–—")
        if not cleaned:
            continue
        folded = cleaned.casefold()
        if folded in seen:
            continue
        if len(cleaned) > max_chars:
            cleaned = cleaned[:max_chars].rstrip()
        sep_len = 2 if parts else 0
        if total_len + sep_len + len(cleaned) > max_chars:
            break
        seen.add(folded)
        parts.append(cleaned)
        total_len += sep_len + len(cleaned)
    return ", ".join(parts)


class GeminiSttProvider:
    """Gemini STT: 3 cách gửi audio (``transport``).

    - ``transcribe_inline``: model Transcribe + ``models.generate_content`` với audio inline và
      ``audio_transcription_config`` (không prompt, không upload/xóa file). Nhanh nhất: ~2–2,9s.
    - ``inline``: model Flash/Flash-Lite + prompt "chép lời" + audio inline.
    - ``transcribe_api`` (legacy): Files API upload -> ``interactions.create`` -> xóa file (~10s).
    - ``transport="auto"``: model có chữ ``transcribe`` -> ``transcribe_inline``; ngược lại -> ``inline``.
      Audio > 15MB luôn quay về Files API.
    - Hỗ trợ xác thực kép: ưu tiên ``GEMINI_API_KEY``, dự phòng Service Account (``enterprise=True``).
    """

    name = "gemini"

    def __init__(
        self,
        *,
        api_key: str,
        model: str,
        mode: Literal["smart", "verbatim"],
        language_code: str,
        transport: Literal["auto", "inline", "transcribe_inline", "transcribe_api"] = "auto",
        credentials_file: Path | None = None,
        project: str = "",
        location: str = "global",
    ) -> None:
        self._api_key = api_key.strip()
        self._model = model
        self._mode = mode
        self._language_code = language_code
        self._transport = transport
        self._credentials_file = credentials_file
        self._project = project
        self._location = location
        self._client: genai.Client | None = None

    def _get_client(self) -> genai.Client:
        if self._client is not None:
            return self._client

        http_opts = types.HttpOptions(
            retry_options=types.HttpRetryOptions(attempts=1),
        )

        if self._api_key:
            self._client = genai.Client(
                api_key=self._api_key,
                http_options=http_opts,
            )
            return self._client

        if self._credentials_file is not None and self._credentials_file.is_file():
            try:
                raw_meta = json.loads(self._credentials_file.read_text(encoding="utf-8"))
                project_id = self._project.strip() or str(raw_meta.get("project_id", "")).strip()
                if project_id:
                    sa_creds = service_account.Credentials.from_service_account_file(
                        str(self._credentials_file),
                        scopes=_CLOUD_PLATFORM_SCOPES,
                    )
                    self._client = genai.Client(
                        enterprise=True,
                        credentials=sa_creds,
                        project=project_id,
                        location=self._location,
                        http_options=http_opts,
                    )
                    return self._client
            except Exception as exc:
                logger.warning(
                    "Không thể nạp Service Account cho Gemini STT (%s).",
                    type(exc).__name__,
                )

        raise SttError(SttErrorCode.PROVIDER_UNAVAILABLE, "missing_gemini_credentials")

    def _resolved_transport(self) -> Literal["inline", "transcribe_inline", "transcribe_api"]:
        if self._transport == "auto":
            return "transcribe_inline" if "transcribe" in self._model.lower() else "inline"
        return self._transport

    def _transcription_config(self) -> dict[str, Any]:
        # Docs: verbatim cấu hình dạng object, smart cấu hình dạng chuỗi.
        mode: str | dict[str, str] = "smart" if self._mode == "smart" else {"type": "verbatim"}
        return {"language_codes": [self._language_code], "mode": mode}

    async def _transcribe_via_transcribe_api(
        self, client: genai.Client, audio: bytes, mime_type: str
    ) -> str:
        uploaded = None
        try:
            uploaded = await client.aio.files.upload(
                file=io.BytesIO(audio),
                config={"mime_type": mime_type},
            )
            interaction = await client.aio.interactions.create(
                model=self._model,
                input=[
                    {
                        "type": "audio",
                        "uri": uploaded.uri,
                        "mime_type": uploaded.mime_type or mime_type,
                    }
                ],
                generation_config={"transcription_config": self._transcription_config()},
            )
            return (getattr(interaction, "output_text", None) or "").strip()
        finally:
            if uploaded is not None and uploaded.name:
                await self._delete_quietly(client, uploaded.name)

    async def _transcribe_via_transcribe_inline(
        self, client: genai.Client, audio: bytes, mime_type: str
    ) -> str:
        """Model Transcribe qua ``generate_content`` + audio inline: 1 request duy nhất.

        Đo trên 8 clip thật (speech-lab, 21/11/2026): nhanh gấp ~4 lần luồng Files API +
        ``interactions`` và gấp ~2 lần ``interactions`` + inline, cùng chất lượng chép lời.
        """
        if len(audio) > _GEMINI_INLINE_MAX_BYTES:
            return await self._transcribe_via_transcribe_api(client, audio, mime_type)
        config = types.GenerateContentConfig(
            audio_transcription_config=types.AudioTranscriptionConfig(
                language_codes=[self._language_code],
                mode=(
                    types.AudioTranscriptionConfigMode.SMART
                    if self._mode == "smart"
                    else types.AudioTranscriptionConfigMode.VERBATIM
                ),
            ),
        )
        resp = await client.aio.models.generate_content(
            model=self._model,
            contents=[types.Part.from_bytes(data=audio, mime_type=mime_type)],
            config=config,
        )
        cleaned = _clean_gemini_transcript(_transcript_text_of(resp))
        if not cleaned:
            raise SttError(SttErrorCode.NO_SPEECH, "empty_transcript")
        return cleaned

    async def _transcribe_via_inline(
        self,
        client: genai.Client,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> str:
        prompt = (
            _GEMINI_STT_PROMPT_SMART if self._mode == "smart" else _GEMINI_STT_PROMPT_VERBATIM
        )
        hint_str = _format_contextual_hints(contextual_hints)
        if hint_str:
            prompt = (
                f"{prompt}\n"
                "Từ vựng tham khảo của người dùng (chỉ dùng khi khớp âm thanh thực tế, "
                f"không tự chèn thêm): {hint_str}"
            )
        config = types.GenerateContentConfig(
            temperature=0.0,
            candidate_count=1,
            system_instruction=prompt,
        )
        uploaded = None
        try:
            if len(audio) > _GEMINI_INLINE_MAX_BYTES:
                uploaded = await client.aio.files.upload(
                    file=io.BytesIO(audio),
                    config={"mime_type": mime_type},
                )
                uploaded_uri = uploaded.uri
                if not uploaded_uri:
                    raise SttError(SttErrorCode.PROVIDER_ERROR, "missing_uploaded_file_uri")
                audio_part = types.Part.from_uri(
                    file_uri=uploaded_uri,
                    mime_type=uploaded.mime_type or mime_type,
                )
            else:
                audio_part = types.Part.from_bytes(data=audio, mime_type=mime_type)

            resp = await client.aio.models.generate_content(
                model=self._model,
                contents=[audio_part, _GEMINI_STT_USER_PROMPT],
                config=config,
            )
            raw_text = (getattr(resp, "text", None) or "").strip()
        finally:
            if uploaded is not None and uploaded.name:
                await self._delete_quietly(client, uploaded.name)

        cleaned = _clean_gemini_transcript(raw_text)
        if _is_no_speech_sentinel(cleaned):
            raise SttError(SttErrorCode.NO_SPEECH, "no_speech_sentinel")
        if not cleaned:
            raise SttError(SttErrorCode.NO_SPEECH, "empty_transcript")
        if _is_gemini_prompt_echo(cleaned):
            raise SttError(SttErrorCode.NO_SPEECH, "prompt_echo_filtered")
        return cleaned

    async def _run_transcribe_attempt(
        self,
        client: Any,
        audio: bytes,
        mime_type: str,
        *,
        transport: str,
        contextual_hints: list[str] | None,
    ) -> str:
        """Thực thi một lượt gọi Gemini STT theo transport đã chọn."""
        if transport == "transcribe_inline":
            return await self._transcribe_via_transcribe_inline(client, audio, mime_type)
        if transport == "transcribe_api":
            return await self._transcribe_via_transcribe_api(client, audio, mime_type)
        return await self._transcribe_via_inline(
            client,
            audio,
            mime_type,
            contextual_hints=contextual_hints,
        )

    async def transcribe(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> str:
        client = self._get_client()
        transport = self._resolved_transport()
        try:
            return await self._run_transcribe_attempt(
                client,
                audio,
                mime_type,
                transport=transport,
                contextual_hints=contextual_hints,
            )
        except Exception as exc:
            mapped = map_provider_exception(exc)
            normalized_mime = (mime_type or "").split(";", 1)[0].strip().lower()
            if (
                mapped.code == SttErrorCode.UNSUPPORTED_AUDIO
                and normalized_mime in ("audio/m4a", "audio/x-m4a")
                and transport in ("transcribe_inline", "inline")
            ):
                try:
                    return await self._run_transcribe_attempt(
                        client,
                        audio,
                        "audio/mp4",
                        transport=transport,
                        contextual_hints=contextual_hints,
                    )
                except Exception as retry_exc:
                    mapped = map_provider_exception(retry_exc)
                    exc = retry_exc
            if (
                mapped.code == SttErrorCode.UNSUPPORTED_AUDIO
                and _has_valid_audio_container_signature(audio, mime_type)
            ):
                raise SttError(
                    SttErrorCode.PROVIDER_ERROR,
                    f"{mapped.detail}:gemini_decode_rejected",
                ) from exc
            if mapped is exc:
                raise
            raise mapped from exc

    @staticmethod
    async def _delete_quietly(client: genai.Client, file_name: str) -> None:
        """Xóa file đã upload; lỗi xóa chỉ ghi cảnh báo (Google tự hết hạn file sau một thời gian)."""
        try:
            await asyncio.wait_for(client.aio.files.delete(name=file_name), timeout=5.0)
        except Exception as exc:
            logger.warning("Không xóa được file STT tạm trên Gemini (%s).", type(exc).__name__)


class FakeSttProvider:
    """Nhà cung cấp giả lập cho test/dev: không gọi mạng, không tốn quota."""

    name = "fake"

    def __init__(self, text: str = "Viết bản nháp báo cáo môn học") -> None:
        self._text = text

    async def transcribe(self, audio: bytes, mime_type: str) -> str:
        return self._text


_DEFAULT_STT_PROMPT = (
    "ProPlan VA, ADHD, Pomodoro, Focus Session, Micro-task, deadline, "
    "lịch bận, Google Calendar, cất suy nghĩ, phiên tập trung, "
    "Thứ 2, Thứ 3, Thứ 4, Thứ 5, Thứ 6, Thứ 7, Chủ nhật, hằng ngày, cuối tuần, "
    "19h30, 20h45, tiếng rưỡi, 90 phút, rảnh, bận, trừ, riêng, ngoại lệ, báo cáo, slide."
)

_WHISPER_HALLUCINATION_SUBSTRINGS: tuple[str, ...] = (
    "hãy subscribe",
    "đăng ký kênh",
    "cảm ơn các bạn đã xem",
    "hẹn gặp lại các bạn",
    "hẹn gặp lại ở video",
    "like và subscribe",
    "nhấn chuông thông báo",
    "subtitles by",
    "amara.org",
    "transcribed by",
)
_HALLUCINATION_PUNCT_RE = re.compile(r"[,\.!?;:\"'()\[\]…\-/\\]+")


def _is_whisper_hallucination(text: str) -> bool:
    """Phát hiện ảo giác đặc trưng của Whisper tiếng Việt khi audio im lặng hoặc nhiễu."""
    raw_cleaned = (text or "").strip()
    if not raw_cleaned:
        return False
    normalized = " ".join(raw_cleaned.lower().split()).strip(" ,.!?;:\"'")
    if not normalized:
        return True
    if any(sub in normalized for sub in _WHISPER_HALLUCINATION_SUBSTRINGS):
        return True

    stripped = " ".join(_HALLUCINATION_PUNCT_RE.sub(" ", normalized).split())
    if not stripped:
        return True
    if any(sub in stripped for sub in _WHISPER_HALLUCINATION_SUBSTRINGS if "." not in sub):
        return True

    words = stripped.split()
    n_words = len(words)
    for phrase_len in range(1, 6):
        if n_words < phrase_len * 4:
            continue
        if n_words % phrase_len == 0:
            unit = words[:phrase_len]
            if all(words[i : i + phrase_len] == unit for i in range(0, n_words, phrase_len)):
                return True
        max_start = n_words - phrase_len * 4
        for phase in range(phrase_len):
            start = phase
            while start <= max_start:
                unit = words[start : start + phrase_len]
                repeats = 1
                cursor = start + phrase_len
                while cursor + phrase_len <= n_words and words[cursor : cursor + phrase_len] == unit:
                    repeats += 1
                    cursor += phrase_len
                if repeats >= 4 and (repeats * phrase_len) / n_words >= 0.8:
                    return True
                start = cursor

    return False


def _to_finite_float(value: Any) -> float | None:
    if isinstance(value, bool) or value is None:
        return None
    try:
        num = float(value)
    except (TypeError, ValueError):
        return None
    return num if math.isfinite(num) else None


def _is_segment_silent(no_speech_prob: float | None, avg_logprob: float | None) -> bool:
    return (
        no_speech_prob is not None
        and avg_logprob is not None
        and no_speech_prob > 0.85
        and avg_logprob < -1.2
    )


def _build_optional_stt_kwargs(
    func: Any,
    *,
    purpose: str | None = None,
    contextual_hints: list[str] | None = None,
) -> dict[str, Any]:
    extra: dict[str, Any] = {}
    if purpose is not None and _accepts_kwarg(func, "purpose"):
        extra["purpose"] = purpose
    if contextual_hints is not None and _accepts_kwarg(func, "contextual_hints"):
        extra["contextual_hints"] = contextual_hints
    return extra


async def _call_provider_details(
    provider: Any,
    audio: bytes,
    mime_type: str,
    *,
    purpose: str | None = None,
    contextual_hints: list[str] | None = None,
) -> SttProviderDetails:
    """Gọi provider ưu tiên transcribe_verbose, nhưng tôn trọng mock patch.object(..., 'transcribe')."""
    inst_dict = getattr(provider, "__dict__", {}) or {}
    transcribe_verbose = getattr(provider, "transcribe_verbose", None)
    if (
        "transcribe" in inst_dict and "transcribe_verbose" not in inst_dict
    ) or not callable(transcribe_verbose):
        transcribe_fn = provider.transcribe
        extra_kwargs = _build_optional_stt_kwargs(
            transcribe_fn,
            purpose=purpose,
            contextual_hints=contextual_hints,
        )
        raw = await transcribe_fn(audio, mime_type, **extra_kwargs)
        if isinstance(raw, SttProviderDetails):
            return raw
        return SttProviderDetails(text=raw)
    extra_verbose_kwargs = _build_optional_stt_kwargs(
        transcribe_verbose,
        purpose=purpose,
        contextual_hints=contextual_hints,
    )
    raw_details = await transcribe_verbose(audio, mime_type, **extra_verbose_kwargs)
    if isinstance(raw_details, SttProviderDetails):
        return raw_details
    return SttProviderDetails(text=str(raw_details))


def _parse_rest_stt_json_response(response: httpx.Response) -> dict[str, Any]:
    """Chuẩn hóa status HTTP và giải mã JSON dict từ các nhà cung cấp STT REST (không lộ secret)."""
    status = response.status_code
    if status in (401, 403):
        raise SttError(SttErrorCode.PROVIDER_UNAVAILABLE, f"http_{status}")
    if status == 429:
        raise SttError(SttErrorCode.RATE_LIMITED, "http_429")
    if status == 413:
        raise SttError(SttErrorCode.AUDIO_TOO_LARGE, "http_413")
    if status in (400, 415, 422):
        try:
            error_payload = response.json()
        except ValueError:
            error_payload = None
        if isinstance(error_payload, (dict, list)):
            tokens: list[str] = []
            messages: list[str] = []
            _collect_error_tokens_and_text(
                error_payload,
                tokens=tokens,
                messages=messages,
            )
            category, token = _classify_error_signals(tokens, messages)
            suffix = f":{token}" if token else ""
            if category == "rate_limited":
                raise SttError(SttErrorCode.RATE_LIMITED, f"http_{status}{suffix}")
            if category == "provider_unavailable":
                raise SttError(SttErrorCode.PROVIDER_UNAVAILABLE, f"http_{status}{suffix}")
        raise SttError(SttErrorCode.UNSUPPORTED_AUDIO, f"http_{status}")
    if status >= 400:
        raise SttError(SttErrorCode.PROVIDER_ERROR, f"http_{status}")

    try:
        payload = response.json()
    except ValueError as exc:
        raise SttError(SttErrorCode.PROVIDER_ERROR, "invalid_json") from exc

    if not isinstance(payload, dict):
        raise SttError(SttErrorCode.PROVIDER_ERROR, "invalid_response")
    return payload


class ElevenLabsSttProvider:
    """ElevenLabs Scribe v2 STT qua REST API ``/v1/speech-to-text`` (Tier 2 tốc độ cao & chặn im lặng)."""

    name = "elevenlabs"

    def __init__(
        self,
        *,
        api_key: str,
        model: str = "scribe_v2",
        language_code: str = "vi-VN",
        base_url: str = "https://api.elevenlabs.io/v1/speech-to-text",
        tag_audio_events: bool = False,
        diarize: bool = False,
        timeout_seconds: float = 5.0,
        http_client: httpx.AsyncClient | None = None,
    ) -> None:
        self._api_key = (api_key or "").strip()
        self._model = model
        self._language = _iso_language_code(language_code)
        self._base_url = base_url.strip() or "https://api.elevenlabs.io/v1/speech-to-text"
        self._tag_audio_events = tag_audio_events
        self._diarize = diarize
        self._timeout_seconds = timeout_seconds
        self._http_client = http_client

    async def transcribe_verbose(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> SttProviderDetails:
        _ = contextual_hints
        if not self._api_key:
            raise SttError(SttErrorCode.PROVIDER_UNAVAILABLE, "missing_elevenlabs_api_key")

        ext = _MIME_TO_EXTENSION.get(mime_type, ".m4a")
        headers = {"xi-api-key": self._api_key}
        form_data = {
            "model_id": self._model,
            "language_code": self._language,
            "tag_audio_events": "true" if self._tag_audio_events else "false",
            "diarize": "true" if self._diarize else "false",
        }
        files = {"file": (f"audio{ext}", audio, mime_type)}

        try:
            if self._http_client is not None:
                response = await self._http_client.post(
                    self._base_url,
                    headers=headers,
                    data=form_data,
                    files=files,
                    timeout=self._timeout_seconds,
                )
            else:
                async with httpx.AsyncClient(timeout=self._timeout_seconds) as client:
                    response = await client.post(
                        self._base_url,
                        headers=headers,
                        data=form_data,
                        files=files,
                    )
        except httpx.TimeoutException as exc:
            raise SttError(SttErrorCode.TIMEOUT, type(exc).__name__) from exc
        except httpx.RequestError as exc:
            raise SttError(SttErrorCode.PROVIDER_ERROR, type(exc).__name__) from exc

        payload = _parse_rest_stt_json_response(response)
        if "text" not in payload or not isinstance(payload["text"], str):
            raise SttError(SttErrorCode.PROVIDER_ERROR, "invalid_response")
        text = payload["text"].strip()
        if not text:
            raise SttError(SttErrorCode.NO_SPEECH, "empty_transcript")
        return SttProviderDetails(text=text, low_confidence=False)

    async def transcribe(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> str:
        details = await self.transcribe_verbose(
            audio,
            mime_type,
            contextual_hints=contextual_hints,
        )
        return details.text


_DEEPGRAM_LOW_CONFIDENCE_THRESHOLD = 0.65
_DEEPGRAM_MAX_KEYTERMS = 50
_DEEPGRAM_MAX_KEYTERM_CHARS = 100


def _sanitize_deepgram_keyterms(contextual_hints: list[str] | None) -> list[str]:
    """Chuẩn hóa danh sách từ khóa an toàn cho query param ``keyterm`` của Deepgram."""
    if not contextual_hints:
        return []
    seen: set[str] = set()
    terms: list[str] = []
    for raw_item in contextual_hints:
        if not isinstance(raw_item, str):
            continue
        cleaned = " ".join(_HINT_UNSAFE_CHARS_RE.sub(" ", raw_item).split()).strip(" ,.;:-–—")
        if not cleaned:
            continue
        if len(cleaned) > _DEEPGRAM_MAX_KEYTERM_CHARS:
            cleaned = cleaned[:_DEEPGRAM_MAX_KEYTERM_CHARS].rstrip()
        folded = cleaned.casefold()
        if folded in seen:
            continue
        seen.add(folded)
        terms.append(cleaned)
        if len(terms) >= _DEEPGRAM_MAX_KEYTERMS:
            break
    return terms


class DeepgramSttProvider:
    """Deepgram Nova-3 STT qua REST API ``/v1/listen`` (Tier 3 tốc độ cao, giữ verbatim)."""

    name = "deepgram"

    def __init__(
        self,
        *,
        api_key: str,
        model: str = "nova-3",
        language_code: str = "vi-VN",
        punctuate: bool = True,
        smart_format: bool = False,
        base_url: str = "https://api.deepgram.com/v1/listen",
        use_keyterms: bool = False,
        timeout_seconds: float = 5.0,
        http_client: httpx.AsyncClient | None = None,
    ) -> None:
        self._api_key = (api_key or "").strip()
        self._model = model
        self._language = _iso_language_code(language_code)
        self._punctuate = punctuate
        self._smart_format = smart_format
        self._base_url = base_url.strip() or "https://api.deepgram.com/v1/listen"
        self._use_keyterms = use_keyterms
        self._timeout_seconds = timeout_seconds
        self._http_client = http_client

    async def transcribe_verbose(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> SttProviderDetails:
        if not self._api_key:
            raise SttError(SttErrorCode.PROVIDER_UNAVAILABLE, "missing_deepgram_api_key")

        if len(audio) > _ADTS_THREAD_OFFLOAD_BYTES and (
            mime_type == "audio/aac" or _is_adts_aac(audio)
        ):
            send_audio, send_mime = await asyncio.to_thread(
                _ensure_container_compatible_audio, audio, mime_type
            )
        else:
            send_audio, send_mime = _ensure_container_compatible_audio(audio, mime_type)

        content_type = "audio/mp4" if send_mime == "audio/m4a" else send_mime
        params: list[tuple[str, str]] = [
            ("model", self._model),
            ("language", self._language),
            ("punctuate", "true" if self._punctuate else "false"),
            ("smart_format", "true" if self._smart_format else "false"),
        ]
        if self._use_keyterms:
            for term in _sanitize_deepgram_keyterms(contextual_hints):
                params.append(("keyterm", term))

        headers = {
            "Authorization": f"Token {self._api_key}",
            "Content-Type": content_type,
        }

        request_params = tuple(params)
        try:
            if self._http_client is not None:
                response = await self._http_client.post(
                    self._base_url,
                    params=request_params,
                    headers=headers,
                    content=send_audio,
                    timeout=self._timeout_seconds,
                )
            else:
                async with httpx.AsyncClient(timeout=self._timeout_seconds) as client:
                    response = await client.post(
                        self._base_url,
                        params=request_params,
                        headers=headers,
                        content=send_audio,
                    )
        except httpx.TimeoutException as exc:
            raise SttError(SttErrorCode.TIMEOUT, type(exc).__name__) from exc
        except httpx.RequestError as exc:
            raise SttError(SttErrorCode.PROVIDER_ERROR, type(exc).__name__) from exc

        payload = _parse_rest_stt_json_response(response)

        results = payload.get("results")
        if not isinstance(results, dict):
            raise SttError(SttErrorCode.PROVIDER_ERROR, "invalid_response")

        channels = results.get("channels")
        first_channel = (
            channels[0]
            if isinstance(channels, list) and channels and isinstance(channels[0], dict)
            else None
        )
        alternatives = first_channel.get("alternatives") if first_channel is not None else None
        first_alt = (
            alternatives[0]
            if isinstance(alternatives, list)
            and alternatives
            and isinstance(alternatives[0], dict)
            else None
        )
        if first_alt is None:
            raise SttError(SttErrorCode.NO_SPEECH, "empty_transcript")

        raw_transcript = first_alt.get("transcript")
        text = raw_transcript.strip() if isinstance(raw_transcript, str) else ""
        if not text:
            raise SttError(SttErrorCode.NO_SPEECH, "empty_transcript")

        confidence = _to_finite_float(first_alt.get("confidence"))
        low_confidence = confidence is not None and confidence < _DEEPGRAM_LOW_CONFIDENCE_THRESHOLD
        return SttProviderDetails(
            text=text,
            low_confidence=low_confidence,
        )

    async def transcribe(
        self,
        audio: bytes,
        mime_type: str,
        *,
        contextual_hints: list[str] | None = None,
    ) -> str:
        details = await self.transcribe_verbose(
            audio,
            mime_type,
            contextual_hints=contextual_hints,
        )
        return details.text


def _has_provider_name_dispatch(provider: Any) -> bool:
    """Kiểm tra provider có hỗ trợ API trả kèm tên tầng thực tế mà không bị mock đè trên instance."""
    inst_dict = getattr(provider, "__dict__", {}) or {}
    if "transcribe" in inst_dict or "transcribe_verbose" in inst_dict:
        return False
    tvwp = getattr(provider, "transcribe_verbose_with_provider", None)
    if callable(tvwp) and "transcribe_with_provider" not in inst_dict:
        return True
    twp = getattr(provider, "transcribe_with_provider", None)
    return callable(twp)


async def _call_provider_details_mapped(
    provider: Any,
    audio: bytes,
    mime_type: str,
    *,
    purpose: str | None = None,
    contextual_hints: list[str] | None = None,
) -> SttProviderDetails:
    """Gọi provider và ánh xạ mọi ngoại lệ (kể cả raw ``TimeoutError`` từ SDK) sang ``SttError``."""
    try:
        return await _call_provider_details(
            provider,
            audio,
            mime_type,
            purpose=purpose,
            contextual_hints=contextual_hints,
        )
    except SttError:
        raise
    except Exception as exc:
        raise map_provider_exception(exc) from exc


async def _call_provider_details_with_name(
    provider: Any,
    audio: bytes,
    mime_type: str,
    *,
    purpose: str | None = None,
    contextual_hints: list[str] | None = None,
) -> tuple[SttProviderDetails, str]:
    """Gọi provider trả ``(SttProviderDetails, active_provider_name)`` (bảo toàn tên tầng thực tế)."""
    try:
        inst_dict = getattr(provider, "__dict__", {}) or {}
        transcribe_verbose_with_provider = getattr(
            provider, "transcribe_verbose_with_provider", None
        )
        transcribe_with_provider = getattr(provider, "transcribe_with_provider", None)
        if (
            callable(transcribe_verbose_with_provider)
            and "transcribe_with_provider" not in inst_dict
            and "transcribe" not in inst_dict
            and "transcribe_verbose" not in inst_dict
        ):
            extra_vwp = _build_optional_stt_kwargs(
                transcribe_verbose_with_provider,
                purpose=purpose,
                contextual_hints=contextual_hints,
            )
            return await transcribe_verbose_with_provider(audio, mime_type, **extra_vwp)
        if (
            callable(transcribe_with_provider)
            and "transcribe" not in inst_dict
            and "transcribe_verbose" not in inst_dict
        ):
            extra_wp = _build_optional_stt_kwargs(
                transcribe_with_provider,
                purpose=purpose,
                contextual_hints=contextual_hints,
            )
            raw_text, resolved_provider = await transcribe_with_provider(
                audio, mime_type, **extra_wp
            )
            details = (
                raw_text
                if isinstance(raw_text, SttProviderDetails)
                else SttProviderDetails(text=raw_text)
            )
            return details, resolved_provider
        details = await _call_provider_details(
            provider,
            audio,
            mime_type,
            purpose=purpose,
            contextual_hints=contextual_hints,
        )
        return details, provider.name
    except SttError:
        raise
    except Exception as exc:
        raise map_provider_exception(exc) from exc


async def _call_fallback_within_budget(
    provider: SttProvider,
    audio: bytes,
    mime_type: str,
    *,
    purpose: str | None,
    contextual_hints: list[str] | None = None,
    started: float,
    total_timeout_seconds: float | None,
) -> tuple[SttProviderDetails, str]:
    """Chạy nhánh STT dự phòng trong đúng phần ngân sách thời gian còn lại (không nới sàn 1.0s)."""
    if total_timeout_seconds is None:
        return await _call_provider_details_with_name(
            provider,
            audio,
            mime_type,
            purpose=purpose,
            contextual_hints=contextual_hints,
        )
    remaining = total_timeout_seconds - (time.perf_counter() - started)
    if remaining <= 0.0:
        raise SttError(SttErrorCode.TIMEOUT, "fallback_timeout")
    try:
        return await asyncio.wait_for(
            _call_provider_details_with_name(
                provider,
                audio,
                mime_type,
                purpose=purpose,
                contextual_hints=contextual_hints,
            ),
            timeout=remaining,
        )
    except TimeoutError as exc:
        raise SttError(SttErrorCode.TIMEOUT, "fallback_timeout") from exc


class FallbackSttProvider:
    """Điều phối STT 2 hoặc 3 nhánh có định tuyến theo ``purpose`` và ngân sách timeout riêng cho từng tầng."""

    def __init__(
        self,
        *,
        primary: SttProvider,
        fallback: SttProvider,
        tertiary: SttProvider | None = None,
        prefer_fallback_purposes: frozenset[str] = frozenset(),
        prefer_fallback_primary_timeout_seconds: float | None = None,
        primary_timeout_seconds: float | None = None,
        total_timeout_seconds: float | None = None,
    ) -> None:
        self._primary = primary
        self._fallback = fallback
        self._tertiary = tertiary
        self._prefer_fallback_purposes = prefer_fallback_purposes
        self._prefer_fallback_primary_timeout_seconds = prefer_fallback_primary_timeout_seconds
        self._primary_timeout_seconds = primary_timeout_seconds
        self._total_timeout_seconds = total_timeout_seconds
        if tertiary is not None:
            self.name = f"{primary.name}->{fallback.name}->{tertiary.name}"
        else:
            self.name = f"{primary.name}->{fallback.name}"

    async def transcribe_verbose_with_provider(
        self,
        audio: bytes,
        mime_type: str,
        purpose: str | None = None,
        contextual_hints: list[str] | None = None,
    ) -> tuple[SttProviderDetails, str]:
        if purpose is not None and purpose in self._prefer_fallback_purposes:
            first, second = self._fallback, self._primary
            first_timeout: float | None = (
                self._prefer_fallback_primary_timeout_seconds
                if self._prefer_fallback_primary_timeout_seconds is not None
                else self._primary_timeout_seconds
            )
        else:
            first, second = self._primary, self._fallback
            first_timeout = self._primary_timeout_seconds
        third = self._tertiary

        started = time.perf_counter()
        if first_timeout is not None and self._total_timeout_seconds is not None:
            first_timeout = min(first_timeout, self._total_timeout_seconds)
        elif first_timeout is None and self._total_timeout_seconds is not None:
            first_timeout = self._total_timeout_seconds

        try:
            first_coro = _call_provider_details_mapped(
                first,
                audio,
                mime_type,
                purpose=purpose,
                contextual_hints=contextual_hints,
            )
            if first_timeout is not None:
                try:
                    details = await asyncio.wait_for(first_coro, timeout=first_timeout)
                except TimeoutError as exc:
                    if (
                        self._total_timeout_seconds is not None
                        and first_timeout >= self._total_timeout_seconds
                    ):
                        raise SttError(SttErrorCode.TIMEOUT, "fallback_timeout") from exc
                    raise SttError(SttErrorCode.TIMEOUT, "primary_timeout") from exc
            else:
                details = await first_coro
            return details, first.name
        except SttError as exc:
            if (
                exc.code == SttErrorCode.TIMEOUT
                and exc.detail == "fallback_timeout"
            ) or not (exc.code == SttErrorCode.PROVIDER_UNAVAILABLE or exc.retryable):
                raise
            logger.warning(
                "STT nhánh chính (%s) lỗi code=%s detail=%s; chuyển sang dự phòng (%s).",
                first.name,
                exc.code,
                exc.detail,
                second.name,
            )
        except Exception as exc:
            mapped = map_provider_exception(exc)
            if not (mapped.code == SttErrorCode.PROVIDER_UNAVAILABLE or mapped.retryable):
                raise mapped from exc
            logger.warning(
                "STT nhánh chính (%s) gặp sự cố code=%s detail=%s; chuyển sang dự phòng (%s).",
                first.name,
                mapped.code,
                mapped.detail,
                second.name,
            )

        if third is None:
            return await _call_fallback_within_budget(
                second,
                audio,
                mime_type,
                purpose=purpose,
                contextual_hints=contextual_hints,
                started=started,
                total_timeout_seconds=self._total_timeout_seconds,
            )

        # Chuỗi 3 tầng: chừa phần quỹ thời gian cho Tier 3 nếu Tier 2 bị treo timeout.
        second_timeout: float | None = None
        if self._total_timeout_seconds is not None:
            remaining = self._total_timeout_seconds - (time.perf_counter() - started)
            if remaining <= 0.0:
                raise SttError(SttErrorCode.TIMEOUT, "fallback_timeout")
            second_timeout = remaining * 0.6
        elif self._primary_timeout_seconds is not None:
            second_timeout = self._primary_timeout_seconds

        try:
            second_coro = _call_provider_details_mapped(
                second,
                audio,
                mime_type,
                purpose=purpose,
                contextual_hints=contextual_hints,
            )
            if second_timeout is not None:
                try:
                    details = await asyncio.wait_for(second_coro, timeout=second_timeout)
                except TimeoutError as exc:
                    raise SttError(SttErrorCode.TIMEOUT, "secondary_timeout") from exc
            else:
                details = await second_coro
            return details, second.name
        except SttError as exc:
            if not (exc.code == SttErrorCode.PROVIDER_UNAVAILABLE or exc.retryable):
                raise
            logger.warning(
                "STT tầng 2 (%s) lỗi code=%s detail=%s; chuyển sang tầng 3 (%s).",
                second.name,
                exc.code,
                exc.detail,
                third.name,
            )
        except Exception as exc:
            mapped = map_provider_exception(exc)
            if not (mapped.code == SttErrorCode.PROVIDER_UNAVAILABLE or mapped.retryable):
                raise mapped from exc
            logger.warning(
                "STT tầng 2 (%s) gặp sự cố code=%s detail=%s; chuyển sang tầng 3 (%s).",
                second.name,
                mapped.code,
                mapped.detail,
                third.name,
            )

        return await _call_fallback_within_budget(
            third,
            audio,
            mime_type,
            purpose=purpose,
            contextual_hints=contextual_hints,
            started=started,
            total_timeout_seconds=self._total_timeout_seconds,
        )

    async def transcribe_with_provider(
        self,
        audio: bytes,
        mime_type: str,
        purpose: str | None = None,
        contextual_hints: list[str] | None = None,
    ) -> tuple[str, str]:
        details, provider_name = await self.transcribe_verbose_with_provider(
            audio,
            mime_type,
            purpose=purpose,
            contextual_hints=contextual_hints,
        )
        return details.text, provider_name

    async def transcribe(
        self,
        audio: bytes,
        mime_type: str,
        purpose: str | None = None,
        contextual_hints: list[str] | None = None,
    ) -> str:
        text, _ = await self.transcribe_with_provider(
            audio,
            mime_type,
            purpose=purpose,
            contextual_hints=contextual_hints,
        )
        return text


class VoiceService:
    """Điều phối STT: kiểm đầu vào, áp timeout, chuẩn hóa lỗi và kết quả."""

    def __init__(
        self,
        provider: SttProvider,
        *,
        timeout_seconds: float,
        max_audio_bytes: int,
        fallback_provider: SttProvider | None = None,
        primary_timeout_seconds: float | None = None,
    ) -> None:
        self._provider = provider
        self._timeout_seconds = timeout_seconds
        self._max_audio_bytes = max_audio_bytes
        self._fallback_provider = fallback_provider
        self._primary_timeout_seconds = primary_timeout_seconds

    @property
    def provider_name(self) -> str:
        return self._provider.name

    async def transcribe(
        self,
        audio: bytes,
        *,
        content_type: str | None = None,
        filename: str | None = None,
        purpose: str | None = None,
        contextual_hints: list[str] | None = None,
    ) -> SttResult:
        """Chuyển audio thành chữ. Ném ``SttError`` nếu không có chữ hợp lệ để đưa sang A01."""
        if not audio:
            raise SttError(SttErrorCode.UNSUPPORTED_AUDIO, "empty_audio")
        if len(audio) > self._max_audio_bytes:
            raise SttError(SttErrorCode.AUDIO_TOO_LARGE, f"bytes={len(audio)}")
        mime_type = resolve_mime_type(content_type, filename)

        started = time.perf_counter()
        if mime_type == "audio/wav" and _is_wav_pcm16_digital_silence(audio):
            digital_silent = SttError(SttErrorCode.NO_SPEECH, "digital_silence")
            self._log_failure(digital_silent, started)
            raise digital_silent

        use_fallback_headroom = isinstance(self._provider, FallbackSttProvider) and (
            self._provider._total_timeout_seconds is not None
            or self._provider._primary_timeout_seconds is not None
        )
        outer_timeout = (
            self._timeout_seconds + 0.5 if use_fallback_headroom else self._timeout_seconds
        )
        try:
            if _has_provider_name_dispatch(self._provider):
                details, active_provider = await asyncio.wait_for(
                    _call_provider_details_with_name(
                        self._provider,
                        audio,
                        mime_type,
                        purpose=purpose,
                        contextual_hints=contextual_hints,
                    ),
                    timeout=outer_timeout,
                )
            else:
                primary_timeout = (
                    min(self._primary_timeout_seconds, self._timeout_seconds)
                    if (
                        self._fallback_provider is not None
                        and self._primary_timeout_seconds is not None
                    )
                    else self._timeout_seconds
                )
                try:
                    details = await asyncio.wait_for(
                        _call_provider_details_mapped(
                            self._provider,
                            audio,
                            mime_type,
                            purpose=purpose,
                            contextual_hints=contextual_hints,
                        ),
                        timeout=primary_timeout,
                    )
                    active_provider = self._provider.name
                except Exception as primary_exc:
                    if isinstance(primary_exc, SttError):
                        mapped_primary = primary_exc
                    elif isinstance(primary_exc, TimeoutError):
                        if (
                            self._fallback_provider is not None
                            and primary_timeout >= self._timeout_seconds
                        ):
                            raise SttError(
                                SttErrorCode.TIMEOUT, "fallback_timeout"
                            ) from primary_exc
                        mapped_primary = SttError(SttErrorCode.TIMEOUT, "primary_timeout")
                    else:
                        mapped_primary = map_provider_exception(primary_exc)
                    if self._fallback_provider is not None and (
                        mapped_primary.retryable
                        or mapped_primary.code == SttErrorCode.PROVIDER_UNAVAILABLE
                    ):
                        logger.warning(
                            "STT nhánh chính (%s) gặp sự cố %s; chuyển sang dự phòng (%s).",
                            self._provider.name,
                            mapped_primary.code,
                            self._fallback_provider.name,
                        )
                        details, active_provider = await _call_fallback_within_budget(
                            self._fallback_provider,
                            audio,
                            mime_type,
                            purpose=purpose,
                            contextual_hints=contextual_hints,
                            started=started,
                            total_timeout_seconds=self._timeout_seconds,
                        )
                    else:
                        raise mapped_primary from primary_exc
        except SttError as exc:
            self._log_failure(exc, started)
            raise
        except Exception as exc:
            mapped = map_provider_exception(exc)
            self._log_failure(mapped, started)
            if mapped is exc:
                raise
            raise mapped from exc

        latency_ms = int((time.perf_counter() - started) * 1000)
        cleaned = (details.text or "").strip()
        if _is_no_speech_sentinel(cleaned):
            sentinel_err = SttError(SttErrorCode.NO_SPEECH, "no_speech_sentinel")
            self._log_failure(sentinel_err, started)
            raise sentinel_err

        if not cleaned or not _HALLUCINATION_PUNCT_RE.sub("", cleaned).strip():
            no_speech = SttError(SttErrorCode.NO_SPEECH, "empty_transcript")
            self._log_failure(no_speech, started)
            raise no_speech

        if active_provider != "gemini" and _is_whisper_hallucination(cleaned):
            hallucinated = SttError(SttErrorCode.NO_SPEECH, "hallucination_filtered")
            self._log_failure(hallucinated, started)
            raise hallucinated

        is_acoustically_silent = (
            details.all_segments_silent
            if details.all_segments_silent is not None
            else _is_segment_silent(details.no_speech_prob, details.avg_logprob)
        )
        if is_acoustically_silent:
            silent = SttError(SttErrorCode.NO_SPEECH, "high_no_speech_prob")
            self._log_failure(silent, started)
            raise silent

        if active_provider == "gemini":
            low_confidence = False
        else:
            low_confidence = bool(
                details.low_confidence
                or (details.no_speech_prob is not None and details.no_speech_prob > 0.7)
                or (details.avg_logprob is not None and details.avg_logprob < -1.0)
            )

        logger.info(
            "STT thành công: provider=%s latency_ms=%d low_confidence=%s",
            active_provider,
            latency_ms,
            low_confidence,
        )
        return SttResult(
            text=cleaned,
            provider=active_provider,
            latency_ms=latency_ms,
            low_confidence=low_confidence,
        )

    def _log_failure(self, exc: SttError, started: float) -> None:
        elapsed_ms = int((time.perf_counter() - started) * 1000)
        logger.warning(
            "STT thất bại: provider=%s code=%s detail=%s elapsed_ms=%d",
            self._provider.name,
            exc.code,
            exc.detail,
            elapsed_ms,
        )


def _build_gemini_stt_provider(cfg: Settings) -> GeminiSttProvider:
    return GeminiSttProvider(
        api_key=cfg.GEMINI_API_KEY.strip() if cfg.has_gemini_key else "",
        model=cfg.GEMINI_STT_MODEL,
        mode=cfg.GEMINI_STT_MODE,
        language_code=cfg.VOICE_STT_LANGUAGE,
        transport=cfg.GEMINI_STT_TRANSPORT,
        credentials_file=cfg.resolved_google_credentials_file,
        project=cfg.GOOGLE_CLOUD_PROJECT,
        location=cfg.GOOGLE_CLOUD_LOCATION,
    )


def _build_elevenlabs_stt_provider(cfg: Settings) -> ElevenLabsSttProvider:
    return ElevenLabsSttProvider(
        api_key=cfg.ELEVENLABS_API_KEY.strip() if cfg.has_elevenlabs_key else "",
        model=cfg.ELEVENLABS_STT_MODEL,
        language_code=cfg.VOICE_STT_LANGUAGE,
        base_url=cfg.ELEVENLABS_STT_BASE_URL,
        tag_audio_events=cfg.ELEVENLABS_STT_TAG_AUDIO_EVENTS,
        diarize=cfg.ELEVENLABS_STT_DIARIZE,
        timeout_seconds=cfg.ELEVENLABS_STT_TIMEOUT_SECONDS,
    )


def _build_deepgram_stt_provider(cfg: Settings) -> DeepgramSttProvider:
    return DeepgramSttProvider(
        api_key=cfg.DEEPGRAM_API_KEY.strip() if cfg.has_deepgram_key else "",
        model=cfg.DEEPGRAM_STT_MODEL,
        language_code=cfg.VOICE_STT_LANGUAGE,
        punctuate=cfg.DEEPGRAM_STT_PUNCTUATE,
        smart_format=cfg.DEEPGRAM_STT_SMART_FORMAT,
        base_url=cfg.DEEPGRAM_STT_BASE_URL,
        use_keyterms=cfg.DEEPGRAM_STT_USE_KEYTERMS,
        timeout_seconds=cfg.DEEPGRAM_STT_TIMEOUT_SECONDS,
    )


def _compose_stt_chain(
    providers: Sequence[SttProvider],
    *,
    primary_timeout: float,
    total_timeout: float,
    prefer_fallback_purposes: frozenset[str] = frozenset(),
    prefer_fallback_primary_timeout: float | None = None,
) -> SttProvider:
    """Ghép 1–3 SttProvider thành một provider đơn hoặc ``FallbackSttProvider``."""
    if not providers:
        raise ValueError("providers must not be empty")
    if len(providers) == 1:
        return providers[0]
    if len(providers) == 2:
        return FallbackSttProvider(
            primary=providers[0],
            fallback=providers[1],
            prefer_fallback_purposes=prefer_fallback_purposes,
            prefer_fallback_primary_timeout_seconds=prefer_fallback_primary_timeout,
            primary_timeout_seconds=primary_timeout,
            total_timeout_seconds=total_timeout,
        )
    return FallbackSttProvider(
        primary=providers[0],
        fallback=providers[1],
        tertiary=providers[2],
        prefer_fallback_purposes=prefer_fallback_purposes,
        prefer_fallback_primary_timeout_seconds=prefer_fallback_primary_timeout,
        primary_timeout_seconds=primary_timeout,
        total_timeout_seconds=total_timeout,
    )


def build_voice_service(app_settings: Settings | None = None) -> VoiceService:
    """Tạo VoiceService theo ``VOICE_STT_PROVIDER`` (``gemini``, ``elevenlabs``, ``deepgram``, ``auto``, ``fake``)."""
    cfg = app_settings or settings
    provider: SttProvider
    fallback: SttProvider | None = None
    el_primary_timeout = min(
        cfg.ELEVENLABS_STT_TIMEOUT_SECONDS, cfg.VOICE_STT_PRIMARY_TIMEOUT_SECONDS
    )
    dg_primary_timeout = min(
        cfg.DEEPGRAM_STT_TIMEOUT_SECONDS, cfg.VOICE_STT_PRIMARY_TIMEOUT_SECONDS
    )

    if cfg.VOICE_STT_PROVIDER == "fake":
        provider = FakeSttProvider()
    elif cfg.VOICE_STT_PROVIDER == "elevenlabs":
        chain: list[SttProvider] = [_build_elevenlabs_stt_provider(cfg)]
        if cfg.has_gemini_auth:
            chain.append(_build_gemini_stt_provider(cfg))
        if cfg.has_deepgram_key:
            chain.append(_build_deepgram_stt_provider(cfg))
        provider = _compose_stt_chain(
            chain,
            primary_timeout=el_primary_timeout,
            total_timeout=cfg.VOICE_STT_TIMEOUT_SECONDS,
        )
    elif cfg.VOICE_STT_PROVIDER == "deepgram":
        chain = [_build_deepgram_stt_provider(cfg)]
        if cfg.has_gemini_auth:
            chain.append(_build_gemini_stt_provider(cfg))
        if cfg.has_elevenlabs_key:
            chain.append(_build_elevenlabs_stt_provider(cfg))
        provider = _compose_stt_chain(
            chain,
            primary_timeout=dg_primary_timeout,
            total_timeout=cfg.VOICE_STT_TIMEOUT_SECONDS,
        )
    elif cfg.VOICE_STT_PROVIDER == "auto":
        chain = []
        if cfg.has_gemini_auth or (
            not cfg.has_elevenlabs_key and not cfg.has_deepgram_key
        ):
            chain.append(_build_gemini_stt_provider(cfg))
        if cfg.has_elevenlabs_key:
            chain.append(_build_elevenlabs_stt_provider(cfg))
        if cfg.has_deepgram_key:
            chain.append(_build_deepgram_stt_provider(cfg))

        lead_name = chain[0].name
        if lead_name == "elevenlabs":
            auto_primary_timeout = el_primary_timeout
        elif lead_name == "deepgram":
            auto_primary_timeout = dg_primary_timeout
        else:
            auto_primary_timeout = cfg.VOICE_STT_PRIMARY_TIMEOUT_SECONDS

        prefer_purposes = (
            frozenset({"uf5_checkin"})
            if (
                cfg.VOICE_STT_UF5_PREFER_ELEVENLABS
                and len(chain) >= 2
                and chain[0].name == "gemini"
                and chain[1].name == "elevenlabs"
            )
            else frozenset()
        )
        provider = _compose_stt_chain(
            chain,
            primary_timeout=auto_primary_timeout,
            total_timeout=cfg.VOICE_STT_TIMEOUT_SECONDS,
            prefer_fallback_purposes=prefer_purposes,
            prefer_fallback_primary_timeout=el_primary_timeout if prefer_purposes else None,
        )
    else:
        chain = [_build_gemini_stt_provider(cfg)]
        if cfg.has_elevenlabs_key:
            chain.append(_build_elevenlabs_stt_provider(cfg))
        if cfg.has_deepgram_key:
            chain.append(_build_deepgram_stt_provider(cfg))
        provider = _compose_stt_chain(
            chain,
            primary_timeout=cfg.VOICE_STT_PRIMARY_TIMEOUT_SECONDS,
            total_timeout=cfg.VOICE_STT_TIMEOUT_SECONDS,
        )

    return VoiceService(
        provider,
        timeout_seconds=cfg.VOICE_STT_TIMEOUT_SECONDS,
        max_audio_bytes=cfg.VOICE_MAX_AUDIO_BYTES,
        fallback_provider=fallback,
        primary_timeout_seconds=cfg.VOICE_STT_PRIMARY_TIMEOUT_SECONDS,
    )


@lru_cache(maxsize=1)
def get_voice_service() -> VoiceService:
    """Singleton VoiceService dùng chung cho Router (giữ một client STT dùng lại)."""
    return build_voice_service()


@lru_cache(maxsize=1)
def get_thought_voice_service() -> VoiceService:
    """Dùng ngân sách Deepgram của phiên âm Thought bên trong giới hạn toàn chuỗi."""
    timeout = settings.VOICE_STT_THOUGHT_TIMEOUT_SECONDS
    thought_settings = settings.model_copy(
        update={"DEEPGRAM_STT_TIMEOUT_SECONDS": timeout, "VOICE_STT_TIMEOUT_SECONDS": timeout}
    )
    return build_voice_service(thought_settings)


# ==============================================================================
# TTS PIPELINE (W3-09): EDGE-TTS + CACHE + ON-DEVICE FALLBACK SIGNALS
# ==============================================================================


class TtsErrorCode(StrEnum):
    """Mã lỗi chuẩn của dịch vụ TTS."""

    INVALID_INPUT = "INVALID_INPUT"
    TEXT_TOO_LONG = "TEXT_TOO_LONG"
    EMPTY_AUDIO = "EMPTY_AUDIO"
    PROVIDER_UNAVAILABLE = "PROVIDER_UNAVAILABLE"
    TIMEOUT = "TIMEOUT"
    PROVIDER_ERROR = "PROVIDER_ERROR"


class TtsError(Exception):
    """Lỗi tổng hợp giọng nói. Không lưu/làm lộ toàn văn nội dung nhạy cảm."""

    def __init__(self, code: TtsErrorCode, detail: str = "") -> None:
        super().__init__(f"{code}: {detail}" if detail else str(code))
        self.code = code
        self.detail = detail

    @property
    def retryable(self) -> bool:
        return self.code in {
            TtsErrorCode.TIMEOUT,
            TtsErrorCode.PROVIDER_ERROR,
            TtsErrorCode.PROVIDER_UNAVAILABLE,
        }


@dataclass(frozen=True, slots=True)
class TtsResult:
    """Kết quả tổng hợp âm thanh TTS."""

    audio_bytes: bytes
    mime_type: str
    provider: str
    voice: str
    cached: bool
    latency_ms: int


class TtsProvider(Protocol):
    """Giao diện chung cho các nhà cung cấp TTS (Edge-TTS hoặc giả lập cho test)."""

    name: str

    async def synthesize(self, text: str, voice: str) -> tuple[bytes, str]: ...


def _silent_wav(duration_ms: int = 160, sample_rate: int = 16000) -> bytes:
    """Sinh file WAV PCM mono 16-bit im lặng hợp lệ cho FakeTtsProvider."""
    num_samples = max(1, int(sample_rate * duration_ms / 1000))
    data_size = num_samples * 2
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36 + data_size,
        b"WAVE",
        b"fmt ",
        16,
        1,
        1,
        sample_rate,
        sample_rate * 2,
        2,
        16,
        b"data",
        data_size,
    )
    return header + (b"\x00\x00" * num_samples)


_TTS_RETRY_AFTER_RE = re.compile(
    r"(?:try again|retry)\s+in\s+(\d+(?:\.\d+)?)\s*(ms|s|sec|seconds)?",
    re.IGNORECASE,
)


def _extract_tts_retry_after_seconds(exc: BaseException) -> float | None:
    """Trích thời gian chờ gợi ý từ header Retry-After hoặc chuỗi lỗi upstream (nếu có)."""
    response = getattr(exc, "response", None)
    headers = getattr(response, "headers", None) if response is not None else None
    if headers is not None and hasattr(headers, "get"):
        raw_header = headers.get("retry-after") or headers.get("Retry-After")
        if raw_header is not None:
            try:
                parsed = float(str(raw_header).strip())
                if math.isfinite(parsed) and parsed > 0:
                    return parsed
            except ValueError:
                pass
    match = _TTS_RETRY_AFTER_RE.search(str(exc))
    if match:
        value = float(match.group(1))
        unit = (match.group(2) or "s").lower()
        if math.isfinite(value) and value > 0:
            return value / 1000.0 if unit == "ms" else value
    return None


class _TtsCircuitBreaker:
    """Theo dõi sức khỏe và tạm ngưng gọi mới riêng cho từng nhà cung cấp TTS (closed/open/half_open)."""

    def __init__(
        self,
        provider: str,
        *,
        failure_threshold: int = 3,
        cooldown_seconds: float = 30.0,
        max_cooldown_seconds: float = 120.0,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.provider = provider
        self._failure_threshold = max(1, failure_threshold)
        self._cooldown_seconds = max(0.0, cooldown_seconds)
        self._max_cooldown_seconds = max(self._cooldown_seconds, max_cooldown_seconds)
        self._clock = clock
        self._state: Literal["closed", "open", "half_open"] = "closed"
        self._consecutive_failures = 0
        self._open_strikes = 0
        self._open_until: float | None = None
        self._probe_in_flight = False
        self._last_error_detail: str | None = None

    @property
    def enabled(self) -> bool:
        return self._cooldown_seconds > 0.0

    def remaining_cooldown_seconds(self) -> float:
        if self._state != "open" or self._open_until is None:
            return 0.0
        return max(0.0, self._open_until - self._clock())

    def is_open(self) -> bool:
        if not self.enabled:
            return False
        if self._state == "open":
            return self._open_until is not None and self._clock() < self._open_until
        return self._state == "half_open" and self._probe_in_flight

    def open_detail(self) -> str:
        if self._last_error_detail:
            return f"circuit_open:{self._last_error_detail}"
        return "circuit_open"

    def acquire_attempt(self) -> tuple[bool, bool]:
        """Trả ``(allowed, is_probe)``; luôn fail-fast khi đang mở cầu dao hoặc đang có 1 probe."""
        if not self.enabled or self._state == "closed":
            return True, False
        now = self._clock()
        if self._state == "open":
            if self._open_until is not None and now >= self._open_until:
                self._state = "half_open"
                self._probe_in_flight = True
                return True, True
            return False, False
        if not self._probe_in_flight:
            self._probe_in_flight = True
            return True, True
        return False, False

    def release_probe(self) -> None:
        """Giải phóng slot thăm dò khi tác vụ bị hủy bởi client mà chưa xác định lỗi upstream."""
        if self._probe_in_flight:
            self._probe_in_flight = False
            if self._state == "half_open":
                self._state = "open"
                self._open_until = self._clock()

    def record_success(self) -> None:
        was_recovering = self._state != "closed" or self._consecutive_failures > 0
        self._state = "closed"
        self._consecutive_failures = 0
        self._open_strikes = 0
        self._open_until = None
        self._probe_in_flight = False
        self._last_error_detail = None
        if was_recovering:
            logger.info("TTS circuit breaker phục hồi: provider=%s state=closed", self.provider)

    def record_failure(
        self,
        *,
        detail: str = "",
        immediate: bool = False,
        cooldown_override: float | None = None,
    ) -> float:
        """Ghi nhận lỗi provider; trả số giây cooldown nếu cầu dao mở (0.0 nếu vẫn đóng)."""
        was_half_open = self._state == "half_open"
        self._consecutive_failures += 1
        self._probe_in_flight = False
        self._last_error_detail = detail or self._last_error_detail

        if not self.enabled:
            return 0.0

        should_open = (
            was_half_open or immediate or self._consecutive_failures >= self._failure_threshold
        )
        if not should_open:
            return 0.0

        self._open_strikes += 1
        if cooldown_override is not None and cooldown_override > 0:
            cooldown = min(self._max_cooldown_seconds, max(self._cooldown_seconds, cooldown_override))
        else:
            factor = 2 ** min(self._open_strikes - 1, 5)
            cooldown = min(self._max_cooldown_seconds, self._cooldown_seconds * factor)
        self._state = "open"
        self._open_until = self._clock() + cooldown
        logger.warning(
            "TTS circuit breaker MỞ: provider=%s detail=%s failures=%d strikes=%d cooldown_s=%.1f",
            self.provider,
            self._last_error_detail or "unknown",
            self._consecutive_failures,
            self._open_strikes,
            cooldown,
        )
        return cooldown

    def reset(self) -> None:
        self._state = "closed"
        self._consecutive_failures = 0
        self._open_strikes = 0
        self._open_until = None
        self._probe_in_flight = False
        self._last_error_detail = None

    def snapshot(self) -> dict[str, Any]:
        remaining = round(self.remaining_cooldown_seconds(), 3)
        effective_state: Literal["closed", "open", "half_open"] = (
            "half_open"
            if self._state == "open" and self._open_until is not None and self._clock() >= self._open_until
            else self._state
        )
        return {
            "provider": self.provider,
            "state": effective_state,
            "healthy": effective_state != "open",
            "consecutive_failures": self._consecutive_failures,
            "open_strikes": self._open_strikes,
            "cooldown_remaining_s": remaining,
            "probe_in_flight": self._probe_in_flight,
            "last_error_detail": self._last_error_detail,
        }


class EdgeTtsProvider:
    """Tổng hợp giọng nói tiếng Việt qua ``edge-tts`` (mặc định ``vi-VN-HoaiMyNeural``)."""

    name = "edge_tts"

    def __init__(
        self,
        *,
        receive_timeout: int = 15,
        retry_delay_seconds: float = 0.15,
        max_attempts: int = 2,
    ) -> None:
        self._receive_timeout = receive_timeout
        self._retry_delay_seconds = retry_delay_seconds
        self._max_attempts = max(1, max_attempts)

    async def _synthesize_once(self, cleaned: str, voice: str) -> bytes:
        communicate = edge_tts.Communicate(
            text=cleaned,
            voice=voice,
            receive_timeout=self._receive_timeout,
        )
        audio_buf = io.BytesIO()
        try:
            async for chunk in communicate.stream():
                if chunk.get("type") == "audio":
                    data = chunk.get("data")
                    if data:
                        audio_buf.write(data)
        except TtsError:
            raise
        except TimeoutError as exc:
            raise TtsError(TtsErrorCode.TIMEOUT, type(exc).__name__) from exc
        except Exception as exc:
            exc_name = type(exc).__name__
            if "Timeout" in exc_name:
                raise TtsError(TtsErrorCode.TIMEOUT, exc_name) from exc
            if "NoAudio" in exc_name:
                raise TtsError(TtsErrorCode.EMPTY_AUDIO, exc_name) from exc
            raise TtsError(TtsErrorCode.PROVIDER_ERROR, exc_name) from exc

        audio_bytes = audio_buf.getvalue()
        if not audio_bytes:
            raise TtsError(TtsErrorCode.EMPTY_AUDIO, "no_audio_chunks")
        return audio_bytes

    async def synthesize(self, text: str, voice: str) -> tuple[bytes, str]:
        cleaned = (text or "").strip()
        if not cleaned:
            raise TtsError(TtsErrorCode.INVALID_INPUT, "empty_text")
        for attempt in range(self._max_attempts):
            try:
                audio_bytes = await self._synthesize_once(cleaned, voice)
                return audio_bytes, "audio/mpeg"
            except TtsError as exc:
                if attempt + 1 < self._max_attempts and exc.code in (
                    TtsErrorCode.EMPTY_AUDIO,
                    TtsErrorCode.PROVIDER_ERROR,
                ):
                    logger.warning(
                        "EdgeTTS lỗi %s ở lần thử %d; chờ %.2fs và thử lại.",
                        exc.code,
                        attempt + 1,
                        self._retry_delay_seconds,
                    )
                    await asyncio.sleep(self._retry_delay_seconds)
                    continue
                raise
        raise TtsError(TtsErrorCode.EMPTY_AUDIO, "no_audio_chunks")


class FakeTtsProvider:
    """Nhà cung cấp TTS giả lập không gọi mạng cho unit/integration test."""

    name = "fake"

    def __init__(self, *, audio_bytes: bytes | None = None, mime_type: str = "audio/wav") -> None:
        self._audio_bytes = audio_bytes if audio_bytes is not None else _silent_wav()
        self._mime_type = mime_type

    async def synthesize(self, text: str, voice: str) -> tuple[bytes, str]:
        return self._audio_bytes, self._mime_type


def normalize_tts_input(text: str, max_chars: int) -> str:
    """Chuẩn hóa và kiểm tra đầu vào chung cho hai luồng TTS."""
    normalized = " ".join((text or "").split())
    if not normalized:
        raise TtsError(TtsErrorCode.INVALID_INPUT, "empty_text")
    if len(normalized) > max_chars:
        raise TtsError(TtsErrorCode.TEXT_TOO_LONG, f"chars={len(normalized)}")
    return normalized


class TtsService:
    """Điều phối tổng hợp giọng nói: chuẩn hóa văn bản, cache LRU, áp timeout và giảm độ trễ đuôi.

    Tối ưu thời gian (đo 23/11: Edge-TTS ~0,6s/câu nhưng có đợt chậm 4–10s; hedge: TB 6,24s → 5,43s, hết timeout):
    - Hedged request: sau ``hedge_delay_seconds`` chưa có kết quả thì gửi thêm 1 request song song,
      lấy cái về trước, hủy cái còn lại → giảm ~1s và tránh lỗi timeout khi Edge vào đợt chậm.
    - Gộp request trùng (cùng giọng + câu) đang chạy → chỉ tổng hợp 1 lần.
    - Kết quả về sau khi người gọi đã hết timeout vẫn được lưu cache cho lần sau.
    - ``prewarm``: tổng hợp sẵn các câu cố định (câu hỏi Check-in UF5) lúc khởi động.
    """

    def __init__(
        self,
        provider: TtsProvider,
        *,
        default_voice: str = "vi-VN-HoaiMyNeural",
        timeout_seconds: float = 10.0,
        max_chars: int = 600,
        cache_size: int = 64,
        hedge_delay_seconds: float = 0.0,
        failure_threshold: int = 2,
        cooldown_seconds: float = 30.0,
        max_cooldown_seconds: float = 120.0,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._provider = provider
        self._default_voice = default_voice
        self._timeout_seconds = timeout_seconds
        self._max_chars = max_chars
        self._cache_size = max(0, cache_size)
        self._cache: OrderedDict[str, tuple[bytes, str, str]] = OrderedDict()
        self._hedge_delay_seconds = max(0.0, hedge_delay_seconds)
        self._inflight: dict[str, tuple[asyncio.Future[tuple[bytes, str]], list[bool]]] = {}
        self.hedges_started = 0
        self._circuit = _TtsCircuitBreaker(
            provider.name,
            failure_threshold=failure_threshold,
            cooldown_seconds=cooldown_seconds,
            max_cooldown_seconds=max_cooldown_seconds,
            clock=clock,
        )

    @property
    def provider_name(self) -> str:
        return self._provider.name

    def health_snapshot(self) -> dict[str, Any]:
        return self._circuit.snapshot()

    def _cache_key(self, normalized: str, voice: str) -> str:
        return hashlib.sha256(f"{self._provider.name}|{voice}|{normalized}".encode()).hexdigest()

    def _cache_put(self, cache_key: str, audio_bytes: bytes, mime_type: str, voice: str) -> None:
        if self._cache_size <= 0:
            return
        self._cache.pop(cache_key, None)
        self._cache[cache_key] = (audio_bytes, mime_type, voice)
        while len(self._cache) > self._cache_size:
            self._cache.popitem(last=False)

    def _record_provider_error(self, exc: TtsError) -> None:
        if exc.code in (TtsErrorCode.INVALID_INPUT, TtsErrorCode.TEXT_TOO_LONG):
            return
        detail = exc.detail or str(exc.code)
        self._circuit.record_failure(detail=detail)

    async def synthesize(
        self,
        text: str,
        *,
        voice: str | None = None,
    ) -> TtsResult:
        normalized = normalize_tts_input(text, self._max_chars)

        target_voice = (voice or self._default_voice).strip() or self._default_voice
        cache_key = self._cache_key(normalized, target_voice)

        if self._cache_size > 0 and cache_key in self._cache:
            cached_bytes, cached_mime, cached_voice = self._cache.pop(cache_key)
            self._cache[cache_key] = (cached_bytes, cached_mime, cached_voice)
            return TtsResult(
                audio_bytes=cached_bytes,
                mime_type=cached_mime,
                provider=self._provider.name,
                voice=cached_voice,
                cached=True,
                latency_ms=0,
            )

        started = time.perf_counter()
        inflight_entry = self._inflight.get(cache_key)
        if inflight_entry is None:
            allowed, is_probe = self._circuit.acquire_attempt()
            if not allowed:
                exc = TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, self._circuit.open_detail())
                self._log_tts_failure(exc, started, target_voice)
                raise exc
            settled = [False]
            task = asyncio.ensure_future(
                self._produce(
                    cache_key,
                    normalized,
                    target_voice,
                    allow_hedge=not is_probe,
                    is_probe=is_probe,
                    settled=settled,
                )
            )
            self._inflight[cache_key] = (task, settled)
            task.add_done_callback(lambda t, key=cache_key: self._on_produce_done(key, t))
        else:
            task, settled = inflight_entry
        try:
            # shield: người gọi hết timeout không hủy task dùng chung; task chạy tiếp để lưu cache.
            audio_bytes, mime_type = await asyncio.wait_for(
                asyncio.shield(task), timeout=self._timeout_seconds
            )
        except TtsError as exc:
            self._log_tts_failure(exc, started, target_voice)
            raise
        except TimeoutError as exc:
            mapped = TtsError(TtsErrorCode.TIMEOUT, type(exc).__name__)
            if not settled[0]:
                settled[0] = True
                self._record_provider_error(mapped)
            self._log_tts_failure(mapped, started, target_voice)
            if mapped is exc:
                raise
            raise mapped from exc
        except Exception as exc:
            mapped = TtsError(TtsErrorCode.PROVIDER_ERROR, type(exc).__name__)
            if not settled[0]:
                settled[0] = True
                self._record_provider_error(mapped)
            self._log_tts_failure(mapped, started, target_voice)
            if mapped is exc:
                raise
            raise mapped from exc

        latency_ms = int((time.perf_counter() - started) * 1000)
        logger.info(
            "TTS thành công: provider=%s voice=%s latency_ms=%d bytes=%d",
            self._provider.name,
            target_voice,
            latency_ms,
            len(audio_bytes),
        )
        return TtsResult(
            audio_bytes=audio_bytes,
            mime_type=mime_type,
            provider=self._provider.name,
            voice=target_voice,
            cached=False,
            latency_ms=latency_ms,
        )

    def _on_produce_done(self, cache_key: str, task: asyncio.Future[tuple[bytes, str]]) -> None:
        self._inflight.pop(cache_key, None)
        if not task.cancelled():
            task.exception()  # đánh dấu đã đọc lỗi, tránh cảnh báo "never retrieved"

    async def _produce(
        self,
        cache_key: str,
        normalized: str,
        voice: str,
        *,
        allow_hedge: bool = True,
        is_probe: bool = False,
        settled: list[bool] | None = None,
    ) -> tuple[bytes, str]:
        flag = settled if settled is not None else [False]
        try:
            audio_bytes, mime_type = await self._hedged_synthesize(
                normalized, voice, allow_hedge=allow_hedge
            )
            if not audio_bytes:
                raise TtsError(TtsErrorCode.EMPTY_AUDIO, "empty_audio")
            self._cache_put(cache_key, audio_bytes, mime_type, voice)
            flag[0] = True
            self._circuit.record_success()
            return audio_bytes, mime_type
        except asyncio.CancelledError:
            if not flag[0] and is_probe:
                self._circuit.release_probe()
            raise
        except TtsError as exc:
            if not flag[0]:
                flag[0] = True
                self._record_provider_error(exc)
            raise
        except Exception as exc:
            mapped = TtsError(
                TtsErrorCode.TIMEOUT if isinstance(exc, TimeoutError) else TtsErrorCode.PROVIDER_ERROR,
                type(exc).__name__,
            )
            if not flag[0]:
                flag[0] = True
                self._record_provider_error(mapped)
            raise mapped from exc

    async def _hedged_synthesize(
        self, normalized: str, voice: str, *, allow_hedge: bool = True
    ) -> tuple[bytes, str]:
        """Gọi provider; nếu quá ``hedge_delay`` chưa xong thì gửi thêm 1 request, lấy cái về trước."""
        if not allow_hedge or self._hedge_delay_seconds <= 0:
            return await self._provider.synthesize(normalized, voice)

        tasks: set[asyncio.Future[tuple[bytes, str]]] = {
            asyncio.ensure_future(self._provider.synthesize(normalized, voice))
        }
        try:
            done, _ = await asyncio.wait(tasks, timeout=self._hedge_delay_seconds)
            if done:
                return done.pop().result()  # xong (hoặc lỗi nhanh) trước mốc hedge
            self.hedges_started += 1
            logger.info("TTS chậm hơn %.2fs → gửi request dự phòng (hedge).", self._hedge_delay_seconds)
            tasks.add(asyncio.ensure_future(self._provider.synthesize(normalized, voice)))
            last_error: BaseException | None = None
            while tasks:
                done, tasks = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                winner: asyncio.Future[tuple[bytes, str]] | None = None
                for finished in done:
                    if finished.cancelled():
                        continue
                    error = finished.exception()
                    if error is None:
                        if winner is None:
                            winner = finished
                    else:
                        last_error = error
                if winner is not None:
                    return winner.result()
            assert last_error is not None
            raise last_error
        finally:
            for pending in tasks:
                if not pending.done():
                    pending.cancel()

    async def prewarm(self, texts: list[str], *, voice: str | None = None) -> int:
        """Tổng hợp sẵn các câu cố định vào cache (tuần tự, dừng sớm nếu provider mở circuit)."""
        ready = 0
        for text in texts:
            try:
                await self.synthesize(text, voice=voice)
                ready += 1
            except TtsError as exc:
                logger.warning("Prewarm TTS bỏ qua 1 câu: code=%s detail=%s", exc.code, exc.detail)
                if exc.detail.startswith("circuit_open") or self._circuit.is_open():
                    logger.warning(
                        "Prewarm TTS dừng sớm vì provider=%s đang tạm ngưng.",
                        self._provider.name,
                    )
                    break
        return ready

    def _log_tts_failure(self, exc: TtsError, started: float, voice: str) -> None:
        elapsed_ms = int((time.perf_counter() - started) * 1000)
        logger.warning(
            "TTS thất bại: provider=%s voice=%s code=%s detail=%s elapsed_ms=%d",
            self._provider.name,
            voice,
            exc.code,
            exc.detail,
            elapsed_ms,
        )


GEMINI_TTS_SAMPLE_RATE = 24000
"""Gemini TTS trả PCM 16-bit mono 24 kHz (little-endian)."""


class GeminiTtsStreamer:
    """Stream giọng Gemini TTS (mặc định ``gemini-3.8-flash-lite-tts``, giọng ``Sulafat``).

    - ``open_stream`` chờ mẩu PCM đầu tiên (trần ``first_chunk_timeout``) TRƯỚC khi trả về:
      lỗi / hết quota / chậm báo ``TtsError`` ngay để Router trả JSON lỗi → app đổi giọng dự phòng,
      không bao giờ có stream rỗng.
    - Câu đã đọc đủ được cache PCM (LRU) → nghe lại không tốn quota.
    - Không log nội dung câu.
    """

    name = "gemini_tts"

    def __init__(
        self,
        *,
        api_key: str,
        model: str,
        voice: str,
        style: str,
        first_chunk_timeout: float = 4.0,
        total_timeout: float = 40.0,
        max_chars: int = 600,
        cache_size: int = 32,
        client: Any | None = None,
        rate_limit_cooldown_seconds: float = 60.0,
        max_cooldown_seconds: float = 1800.0,
        failure_threshold: int = 3,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._api_key = api_key
        self._model = model
        self._voice = voice
        self._style = style.strip()
        self._first_chunk_timeout = first_chunk_timeout
        self._total_timeout = total_timeout
        self._max_chars = max_chars
        self._cache_size = max(0, cache_size)
        self._cache: OrderedDict[str, bytes] = OrderedDict()
        self._client = client
        self._circuit = _TtsCircuitBreaker(
            self.name,
            failure_threshold=failure_threshold,
            cooldown_seconds=rate_limit_cooldown_seconds,
            max_cooldown_seconds=max_cooldown_seconds,
            clock=clock,
        )

    @property
    def voice(self) -> str:
        return self._voice

    def health_snapshot(self) -> dict[str, Any]:
        return self._circuit.snapshot()

    def _get_client(self) -> Any:
        if self._client is None:
            if not self._api_key:
                raise TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, "missing_api_key")
            # attempts=1: hết quota (429) thư viện KHÔNG tự thử lại trong im lặng.
            self._client = genai.Client(
                api_key=self._api_key,
                http_options=types.HttpOptions(
                    retry_options=types.HttpRetryOptions(attempts=1),
                ),
            )
        return self._client

    def normalize(self, text: str) -> str:
        return normalize_tts_input(text, self._max_chars)

    def _cache_key(self, normalized: str) -> str:
        return hashlib.sha256(
            f"{self._model}|{self._voice}|{self._style}|{normalized}".encode()
        ).hexdigest()

    def _config(self) -> Any:
        return types.GenerateContentConfig(
            response_modalities=["AUDIO"],
            speech_config=types.SpeechConfig(
                voice_config=types.VoiceConfig(
                    prebuilt_voice_config=types.PrebuiltVoiceConfig(voice_name=self._voice)
                )
            ),
        )

    @staticmethod
    def _map_error(exc: BaseException) -> TtsError:
        if isinstance(exc, TtsError):
            return exc
        if isinstance(exc, TimeoutError) or "Timeout" in type(exc).__name__:
            return TtsError(TtsErrorCode.TIMEOUT, type(exc).__name__)
        status = getattr(exc, "code", None) or getattr(exc, "status_code", None)
        if status in (401, 403, 429):
            # 429 = hết quota free tier → coi như tạm không dùng được, app đổi giọng dự phòng.
            return TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, f"http_{status}")
        if status in (400, 404, 422):
            return TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, f"http_{status}")
        msg_lower = str(exc).lower()
        if "resource_exhausted" in msg_lower or "rate_limit" in msg_lower or "rate limit" in msg_lower:
            return TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, "http_429")
        return TtsError(TtsErrorCode.PROVIDER_ERROR, type(exc).__name__)

    def _record_upstream_failure(self, exc: BaseException, mapped: TtsError) -> None:
        if mapped.code in (TtsErrorCode.INVALID_INPUT, TtsErrorCode.TEXT_TOO_LONG):
            return
        detail = mapped.detail or str(mapped.code)
        if detail == "http_429":
            retry_after = _extract_tts_retry_after_seconds(exc)
            self._circuit.record_failure(
                detail=detail,
                immediate=True,
                cooldown_override=retry_after,
            )
            return
        if detail in ("http_401", "http_403", "missing_api_key"):
            self._circuit.record_failure(
                detail=detail,
                immediate=True,
                cooldown_override=self._circuit._max_cooldown_seconds,
            )
            return
        self._circuit.record_failure(detail=detail)

    @staticmethod
    async def _aclose_iterator(iterator: Any) -> None:
        if iterator is None:
            return
        aclose = getattr(iterator, "aclose", None)
        if not callable(aclose):
            return
        try:
            with anyio.CancelScope(shield=True):
                res = aclose()
                if inspect.isawaitable(res):
                    await res
        except BaseException:
            logger.debug("Bỏ qua lỗi khi đóng Gemini TTS stream iterator.", exc_info=True)

    @staticmethod
    def _extract_finish_reason(response: Any) -> str | None:
        seen_normal: str | None = None
        for candidate in getattr(response, "candidates", None) or []:
            raw_fr = getattr(candidate, "finish_reason", None)
            if raw_fr is None:
                continue
            fr_name = getattr(raw_fr, "name", None)
            fr_val = getattr(raw_fr, "value", None)
            norm = str(fr_name or fr_val or raw_fr).strip().upper()
            if norm.startswith("FINISHREASON."):
                norm = norm.split(".", 1)[1]
            if not norm:
                continue
            if norm not in {"STOP", "FINISH_REASON_UNSPECIFIED", "UNSPECIFIED"}:
                return norm
            seen_normal = norm
        return seen_normal

    @staticmethod
    def _is_abnormal_finish_reason(reason: str | None) -> bool:
        return bool(reason) and reason not in {"STOP", "FINISH_REASON_UNSPECIFIED", "UNSPECIFIED"}

    @staticmethod
    def _pcm_chunks(response: Any) -> list[bytes]:
        chunks: list[bytes] = []
        for candidate in getattr(response, "candidates", None) or []:
            content = getattr(candidate, "content", None)
            for part in getattr(content, "parts", None) or []:
                inline = getattr(part, "inline_data", None)
                data = getattr(inline, "data", None)
                if data:
                    chunks.append(bytes(data))
        return chunks

    async def open_stream(self, text: str) -> tuple[AsyncIterator[bytes], bool]:
        """Trả (iterator PCM, cached). Ném ``TtsError`` nếu chưa có mẩu đầu tiên."""
        normalized = self.normalize(text)
        key = self._cache_key(normalized)
        cached = self._cache.get(key)
        if cached is not None:
            self._cache.move_to_end(key)
            return self._replay(cached), True

        allowed, is_probe = self._circuit.acquire_attempt()
        if not allowed:
            logger.info(
                "Gemini TTS bỏ qua gọi mới (circuit open): detail=%s remaining_s=%.1f",
                self._circuit.open_detail(),
                self._circuit.remaining_cooldown_seconds(),
            )
            raise TtsError(TtsErrorCode.PROVIDER_UNAVAILABLE, self._circuit.open_detail())

        started = time.perf_counter()
        iterator: AsyncIterator[Any] | None = None
        try:
            stream = await asyncio.wait_for(
                self._get_client().aio.models.generate_content_stream(
                    model=self._model,
                    contents=f"{self._style}: {normalized}" if self._style else normalized,
                    config=self._config(),
                ),
                timeout=self._first_chunk_timeout,
            )
            iterator = stream.__aiter__()
            first: list[bytes] = []
            deadline = started + self._first_chunk_timeout
            while not first:
                remaining = deadline - time.perf_counter()
                if remaining <= 0:
                    raise TimeoutError("first_chunk_timeout")
                response = await asyncio.wait_for(iterator.__anext__(), timeout=remaining)
                finish_reason = self._extract_finish_reason(response)
                if self._is_abnormal_finish_reason(finish_reason):
                    raise TtsError(
                        TtsErrorCode.PROVIDER_ERROR,
                        f"truncated_{(finish_reason or 'unknown').lower()}",
                    )
                first = self._pcm_chunks(response)
        except StopAsyncIteration as exc:
            await self._aclose_iterator(iterator)
            mapped = TtsError(TtsErrorCode.EMPTY_AUDIO, "no_audio_chunks")
            self._record_upstream_failure(exc, mapped)
            raise mapped from exc
        except BaseException as exc:
            await self._aclose_iterator(iterator)
            if not isinstance(exc, Exception):
                if is_probe:
                    self._circuit.release_probe()
                raise
            mapped = self._map_error(exc)
            self._record_upstream_failure(exc, mapped)
            logger.warning(
                "Gemini TTS stream lỗi trước mẩu đầu: code=%s detail=%s elapsed_ms=%d",
                mapped.code,
                mapped.detail,
                int((time.perf_counter() - started) * 1000),
            )
            raise mapped from exc

        self._circuit.record_success()
        logger.info(
            "Gemini TTS mẩu đầu sau %d ms (model=%s voice=%s)",
            int((time.perf_counter() - started) * 1000),
            self._model,
            self._voice,
        )
        return _GeminiTtsStream(self, key, first, iterator, started), False

    async def _replay(self, pcm: bytes, chunk_size: int = 9600) -> AsyncIterator[bytes]:
        for offset in range(0, len(pcm), chunk_size):
            yield pcm[offset : offset + chunk_size]


class _GeminiTtsStream(AsyncIterator[bytes]):
    """Bọc stream PCM Gemini TTS để luôn đóng upstream dù hủy trước hay giữa lúc đọc body."""

    def __init__(
        self,
        owner: GeminiTtsStreamer,
        key: str,
        first: list[bytes],
        iterator: AsyncIterator[Any],
        started: float,
    ) -> None:
        self._owner = owner
        self._key = key
        self._pending = list(first)
        self._collected = list(first)
        self._iterator = iterator
        self._started = started
        self._completed = False
        self._closed = False

    def __aiter__(self) -> _GeminiTtsStream:
        return self

    async def __anext__(self) -> bytes:
        if self._closed:
            raise StopAsyncIteration
        if self._pending:
            return self._pending.pop(0)
        try:
            while True:
                remaining = self._started + self._owner._total_timeout - time.perf_counter()
                if remaining <= 0:
                    raise TimeoutError("total_timeout")
                try:
                    response = await asyncio.wait_for(
                        self._iterator.__anext__(), timeout=remaining
                    )
                except StopAsyncIteration:
                    self._completed = True
                    await self.aclose()
                    raise
                finish_reason = self._owner._extract_finish_reason(response)
                if self._owner._is_abnormal_finish_reason(finish_reason):
                    logger.warning(
                        "Gemini TTS stream bị cắt cụt giữa chừng: finish_reason=%s",
                        finish_reason,
                    )
                    raise TtsError(
                        TtsErrorCode.PROVIDER_ERROR,
                        f"truncated_{(finish_reason or 'unknown').lower()}",
                    )
                chunks = self._owner._pcm_chunks(response)
                if chunks:
                    self._collected.extend(chunks)
                    self._pending.extend(chunks[1:])
                    return chunks[0]
        except StopAsyncIteration:
            raise
        except BaseException as exc:
            # Không nuốt lỗi thành EOF sạch và không lưu audio dở vào cache (BE-05/BE-06).
            if isinstance(exc, Exception):
                mapped = self._owner._map_error(exc)
                if mapped.detail in ("http_429", "http_401", "http_403"):
                    self._owner._record_upstream_failure(exc, mapped)
                logger.warning("Gemini TTS stream lỗi giữa chừng: %s", type(exc).__name__)
            await self.aclose()
            raise

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        self._pending.clear()
        await self._owner._aclose_iterator(self._iterator)
        if self._completed and self._owner._cache_size > 0:
            self._owner._cache[self._key] = b"".join(self._collected)
            self._owner._cache.move_to_end(self._key)
            while len(self._owner._cache) > self._owner._cache_size:
                self._owner._cache.popitem(last=False)


@lru_cache(maxsize=1)
def get_gemini_tts_streamer() -> GeminiTtsStreamer | None:
    """Streamer dùng chung; None khi tắt Gemini TTS hoặc chưa có key (app dùng giọng dự phòng)."""
    if not settings.GEMINI_TTS_ENABLED or not settings.has_gemini_key:
        return None
    return GeminiTtsStreamer(
        api_key=settings.GEMINI_API_KEY.strip(),
        model=settings.GEMINI_TTS_MODEL,
        voice=settings.GEMINI_TTS_VOICE,
        style=settings.GEMINI_TTS_STYLE,
        first_chunk_timeout=settings.GEMINI_TTS_FIRST_CHUNK_TIMEOUT_SECONDS,
        total_timeout=settings.GEMINI_TTS_TOTAL_TIMEOUT_SECONDS,
        max_chars=settings.VOICE_TTS_MAX_CHARS,
        cache_size=settings.GEMINI_TTS_CACHE_SIZE,
        rate_limit_cooldown_seconds=settings.GEMINI_TTS_COOLDOWN_SECONDS,
        max_cooldown_seconds=settings.GEMINI_TTS_MAX_COOLDOWN_SECONDS,
        failure_threshold=settings.GEMINI_TTS_FAILURE_THRESHOLD,
    )


def build_tts_service(app_settings: Settings | None = None) -> TtsService:
    """Tạo TtsService theo cấu hình ``VOICE_TTS_PROVIDER``."""
    cfg = app_settings or settings
    provider: TtsProvider
    if cfg.VOICE_TTS_PROVIDER == "fake":
        provider = FakeTtsProvider()
    else:
        receive_timeout = max(5, int(cfg.VOICE_TTS_TIMEOUT_SECONDS))
        # Khi bật hedge song song, mỗi nhánh Edge chỉ thử 1 lần để tránh khuếch đại 2x2=4 lượt lỗi.
        edge_max_attempts = (
            1 if cfg.VOICE_TTS_HEDGE_DELAY_SECONDS > 0 else cfg.VOICE_TTS_EDGE_MAX_ATTEMPTS
        )
        provider = EdgeTtsProvider(
            receive_timeout=receive_timeout,
            max_attempts=edge_max_attempts,
        )
    return TtsService(
        provider,
        default_voice=cfg.VOICE_TTS_DEFAULT_VOICE,
        timeout_seconds=cfg.VOICE_TTS_TIMEOUT_SECONDS,
        max_chars=cfg.VOICE_TTS_MAX_CHARS,
        cache_size=cfg.VOICE_TTS_CACHE_SIZE,
        hedge_delay_seconds=cfg.VOICE_TTS_HEDGE_DELAY_SECONDS,
        failure_threshold=cfg.VOICE_TTS_FAILURE_THRESHOLD,
        cooldown_seconds=cfg.VOICE_TTS_COOLDOWN_SECONDS,
        max_cooldown_seconds=cfg.VOICE_TTS_MAX_COOLDOWN_SECONDS,
    )


@lru_cache(maxsize=1)
def get_tts_service() -> TtsService:
    """Singleton TtsService dùng chung cho Router."""
    return build_tts_service()


def get_tts_health_snapshot() -> dict[str, dict[str, Any]]:
    """Ảnh chụp sức khỏe tách riêng theo từng nhà cung cấp TTS (Gemini stream & Edge/TtsService)."""
    streamer = get_gemini_tts_streamer()
    tts = get_tts_service()
    return {
        "gemini_tts": (
            streamer.health_snapshot()
            if streamer is not None
            else {"provider": "gemini_tts", "state": "disabled", "healthy": False}
        ),
        tts.provider_name: tts.health_snapshot(),
    }

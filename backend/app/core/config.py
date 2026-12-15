"""Cấu hình hệ thống và đọc biến môi trường qua Pydantic Settings."""

from __future__ import annotations

import base64
from functools import lru_cache
from pathlib import Path
from typing import Literal
from urllib.parse import urlsplit

from pydantic import Field, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

BACKEND_DIR = Path(__file__).resolve().parents[2]
ENV_FILE_PATH = BACKEND_DIR / ".env"
DEFAULT_SECRET_KEY = "change-this-to-a-super-secret-jwt-key"


MAX_TTS_TEXT_CHARS = 2000


class Settings(BaseSettings):
    """Cấu hình trung tâm cho Backend ProPlan VA (Pydantic v2 Settings)."""

    model_config = SettingsConfigDict(
        env_file=ENV_FILE_PATH,
        env_file_encoding="utf-8",
        case_sensitive=True,
        extra="ignore",
        hide_input_in_errors=True,
    )

    # Cấu hình chung của ứng dụng
    ENVIRONMENT: Literal["development", "staging", "production", "testing"] = "development"
    PROJECT_NAME: str = "ProPlan VA"
    API_V1_STR: str = "/api/v1"
    CORS_ALLOWED_ORIGINS: list[str] | None = None
    SECRET_KEY: str = Field(
        default=DEFAULT_SECRET_KEY,
        repr=False,
        description="Khóa tương thích dùng để dẫn xuất khóa Calendar cục bộ.",
    )

    # App authentication is separate from Calendar OAuth/credential encryption.
    AUTH_MODE: Literal["dev_user", "google"] = "dev_user"
    JWT_SECRET_KEY: str = Field(default="", repr=False)
    METRICS_AUTH_TOKEN: str = Field(
        default="",
        repr=False,
        description="Bearer token bảo vệ endpoint /metrics và /api/v1/metrics khi ENVIRONMENT là staging/production.",
    )
    JWT_ISSUER: str = "proplan-va"
    JWT_AUDIENCE: str = "proplan-va-api"
    ACCESS_TOKEN_TTL_SECONDS: int = Field(default=3600, ge=60, le=86400)
    REFRESH_TOKEN_TTL_SECONDS: int = Field(default=30 * 86400, ge=300, le=90 * 86400)
    AUTH_CLOCK_SKEW_SECONDS: int = Field(default=30, ge=0, le=300)
    GOOGLE_SIGN_IN_AUDIENCES: list[str] = []
    GOOGLE_AUTH_TIMEOUT_SECONDS: float = Field(default=5.0, gt=0, le=30)

    # Cơ sở dữ liệu (SQLite cho Dev, PostgreSQL cho Production)
    DATABASE_URL: str = "sqlite+aiosqlite:///./proplan.db"

    # Khóa API & Chứng thực Cloud cho AI/Voice (ẩn khỏi repr/log theo quy tắc bảo mật O00-O26)
    GEMINI_API_KEY: str = Field(default="", repr=False)
    GROQ_API_KEY: str = Field(default="", repr=False)
    ELEVENLABS_API_KEY: str = Field(default="", repr=False)
    DEEPGRAM_API_KEY: str = Field(default="", repr=False)
    GOOGLE_CREDENTIALS_PATH: str = Field(
        default="",
        repr=False,
        description=(
            "Đường dẫn tương đối (từ backend/) hoặc tuyệt đối tới file JSON Service Account "
            "khi dùng Vertex AI / Agent Platform Postpay. Tự động ưu tiên nếu file tồn tại."
        ),
    )
    GOOGLE_CLOUD_PROJECT: str = Field(default="", repr=False)
    GOOGLE_CLOUD_LOCATION: str = "global"

    # Định danh Model AI & Voice (Đã kiểm chứng thực nghiệm trên Postpay Tier 1 & Groq 2026)
    GEMINI_FLASH_MODEL: str = "gemini-3.5-flash-lite"
    GEMINI_BACKUP_MODEL: str = "gemini-3.5-flash-lite"
    GEMINI_UF1_MODEL: str = "gemini-3.5-flash-lite"
    GEMINI_UF1_BACKUP_MODEL: str = ""
    GROQ_FALLBACK_MODEL: str = "qwen/qwen3.8-27b"
    GROQ_SECONDARY_FALLBACK_MODEL: str = "openai/gpt-oss-20b"

    # Tích hợp Google Calendar (A22.1 — O23 CalendarConnection & Event Ingestion)
    # Mode "fake": chạy mock adapter hoàn toàn offline, an toàn cho dev/CI/unit test.
    # Mode "real": gọi live Google Calendar API v3 qua httpx bằng token/credentials.
    CALENDAR_PROVIDER_MODE: Literal["real", "fake"] = "fake"
    GOOGLE_OAUTH_CLIENT_ID: str = Field(
        default="",
        repr=False,
        description="OAuth 2.0 Client ID đăng ký trên Google Cloud Console.",
    )
    GOOGLE_OAUTH_CLIENT_SECRET: str = Field(
        default="",
        repr=False,
        description="OAuth 2.0 Client Secret; ẩn hoàn toàn khỏi log/repr để bảo mật.",
    )
    GOOGLE_OAUTH_REDIRECT_URI: str = (
        "https://virtual-assistant-for-adhd.onrender.com/api/v1/calendar/oauth/callback"
    )
    CALENDAR_CREDENTIAL_SECRET_KEY: str = Field(
        default="",
        repr=False,
        description="Fernet 32-byte base64 encryption key dùng cho credential_ref.",
    )
    GOOGLE_CALENDAR_DEFAULT_SCOPES: list[str] = [
        "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
        "https://www.googleapis.com/auth/calendar.events.readonly",
        "https://www.googleapis.com/auth/calendar",
    ]
    ENABLE_CALENDAR_SYNC_WORKER: bool = True
    CALENDAR_SYNC_WORKER_INTERVAL_SECONDS: float = Field(default=5.0, ge=1.0, le=300.0)
    ENABLE_MAINTENANCE_WORKER: bool = True
    MAINTENANCE_WORKER_INTERVAL_SECONDS: float = Field(default=300.0, ge=5.0, le=86400.0)
    MAINTENANCE_WORKER_INITIAL_DELAY_SECONDS: float = Field(default=30.0, ge=0.0, le=600.0)
    MAINTENANCE_A20_BATCH_LIMIT: int = Field(default=50, ge=1, le=500)
    MAINTENANCE_STALE_PROPOSAL_BATCH_LIMIT: int = Field(default=100, ge=1, le=1000)
    TESTING: bool = False

    # Pure ASGI Sliding-Window Rate Limiting cho các endpoint tốn tài nguyên AI/Voice/Auth
    RATE_LIMIT_ENABLED: bool = True
    RATE_LIMIT_WINDOW_SECONDS: int = Field(default=60, ge=1, le=3600)
    RATE_LIMIT_ANALYZE_MAX_REQUESTS: int = Field(default=20, ge=1, le=10000)
    RATE_LIMIT_VOICE_MAX_REQUESTS: int = Field(default=30, ge=1, le=10000)
    RATE_LIMIT_AUTH_MAX_REQUESTS: int = Field(default=20, ge=1, le=10000)
    RATE_LIMIT_AUTH_ME_MAX_REQUESTS: int = Field(default=120, ge=1, le=10000)
    RATE_LIMIT_MAX_KEYS: int = Field(default=10_000, ge=100, le=500_000)
    RATE_LIMIT_TRUST_PROXY_HEADERS: bool = False

    # Voice STT (V01 & A21) — Kiến trúc 3 tầng không dùng Groq STT:
    # Gemini 3.5 Transcribe (Tier 1) -> ElevenLabs Scribe v2 (Tier 2) -> Deepgram Nova-3 (Tier 3).
    # Số đo chọn model: docs/backend/VOICE_STT_BENCHMARK.md.
    # Mode "auto": ghép chuỗi theo thứ tự [gemini, elevenlabs, deepgram] dựa trên key đã cấu hình
    # (uf5_checkin ưu tiên ElevenLabs trước Gemini nếu bật VOICE_STT_UF5_PREFER_ELEVENLABS).
    # Dự phòng khi Backend lỗi/mất mạng nằm ở Mobile (speech_to_text on-device).
    VOICE_STT_PROVIDER: Literal["gemini", "elevenlabs", "deepgram", "auto", "fake"] = "auto"
    ELEVENLABS_STT_MODEL: str = "scribe_v2"
    ELEVENLABS_STT_BASE_URL: str = "https://api.elevenlabs.io/v1/speech-to-text"
    ELEVENLABS_STT_TAG_AUDIO_EVENTS: bool = False
    ELEVENLABS_STT_DIARIZE: bool = False
    ELEVENLABS_STT_TIMEOUT_SECONDS: float = Field(default=5.0, gt=0.0, le=30.0)
    DEEPGRAM_STT_MODEL: str = "nova-3"
    DEEPGRAM_STT_PUNCTUATE: bool = True
    # Giữ verbatim để tầng T2 ITN/ReALM chuẩn hóa và giữ cụm tự đính chính của người dùng.
    DEEPGRAM_STT_SMART_FORMAT: bool = False
    DEEPGRAM_STT_BASE_URL: str = "https://api.deepgram.com/v1/listen"
    DEEPGRAM_STT_USE_KEYTERMS: bool = False
    DEEPGRAM_STT_TIMEOUT_SECONDS: float = Field(default=5.0, gt=0.0, le=30.0)
    VOICE_STT_THOUGHT_TIMEOUT_SECONDS: float = Field(default=20.0, gt=0.0, le=30.0)
    GEMINI_STT_MODEL: str = "gemini-3.5-transcribe"
    GEMINI_STT_TRANSPORT: Literal["auto", "inline", "transcribe_inline", "transcribe_api"] = "auto"
    GEMINI_STT_MODE: Literal["smart", "verbatim"] = "verbatim"
    VOICE_STT_LANGUAGE: str = "vi-VN"
    VOICE_STT_UF5_PREFER_ELEVENLABS: bool = True
    # Cắt nhánh chính ở 7.0s để giữ đủ 5.0s còn lại trong ngân sách 12s cho ElevenLabs (3.0s) -> Deepgram (2.0s).
    VOICE_STT_PRIMARY_TIMEOUT_SECONDS: float = Field(default=7.0, gt=0.0, le=60.0)
    # Tổng ngân sách STT 12s cho phép đủ 3 tầng chạy lần lượt khi nhánh trước lỗi hoặc timeout.
    VOICE_STT_TIMEOUT_SECONDS: float = Field(default=12.0, gt=0.0, le=120.0)
    VOICE_MAX_AUDIO_BYTES: int = Field(default=10 * 1024 * 1024, gt=0)
    MAX_JSON_BODY_BYTES: int = Field(default=1 * 1024 * 1024, gt=0)
    VOICE_MULTIPART_OVERHEAD_BYTES: int = Field(default=1 * 1024 * 1024, gt=0)

    # Voice TTS (W3-09) — ưu tiên Edge-TTS trên Backend, fallback sang flutter_tts on-device.
    VOICE_TTS_PROVIDER: Literal["edge_tts", "fake"] = "edge_tts"
    VOICE_TTS_DEFAULT_VOICE: str = "vi-VN-HoaiMyNeural"
    VOICE_TTS_TIMEOUT_SECONDS: float = Field(default=10.0, gt=0.0, le=60.0)
    VOICE_TTS_MAX_CHARS: int = Field(default=600, gt=0, le=MAX_TTS_TEXT_CHARS)
    VOICE_TTS_CACHE_SIZE: int = Field(default=64, ge=0, le=512)
    # Edge-TTS ~0,6s/câu nhưng có đợt chậm 4–10s → sau mốc này gửi thêm 1 request song song (0 = tắt).
    VOICE_TTS_HEDGE_DELAY_SECONDS: float = Field(default=1.2, ge=0.0, le=10.0)
    # Số lần thử nội bộ của Edge khi tắt hedge; khi bật hedge luôn khóa về 1 để tránh nhân 2x2=4 lượt lỗi.
    VOICE_TTS_EDGE_MAX_ATTEMPTS: int = Field(default=2, ge=1, le=3)
    # Circuit breaker riêng cho Edge-TTS: mở cầu dao sau N lỗi liên tiếp để trả 503 nhanh thay vì treo 6–10s.
    VOICE_TTS_FAILURE_THRESHOLD: int = Field(default=2, ge=1, le=20)
    VOICE_TTS_COOLDOWN_SECONDS: float = Field(default=30.0, ge=0.0, le=600.0)
    VOICE_TTS_MAX_COOLDOWN_SECONDS: float = Field(default=120.0, ge=0.0, le=1800.0)
    # Tổng hợp sẵn các câu hỏi Check-in UF5 (mẫu cố định, không gọi LLM) khi server khởi động.
    VOICE_TTS_PREWARM: bool = True
    # Gemini TTS stream (UF2 Melbel đọc kế hoạch): giọng tự nhiên, phát sau ~1–2s nhờ stream.
    # Free tier ~10 lượt/ngày → endpoint stream có cache; lỗi/hết quota → app dùng /voice/tts rồi giọng máy.
    GEMINI_TTS_ENABLED: bool = True
    GEMINI_TTS_MODEL: str = "gemini-3.8-flash-lite-tts"
    GEMINI_TTS_VOICE: str = "Sulafat"
    # Để trống: model TTS hay ĐỌC TO luôn câu mô tả phong cách ghép trước nội dung
    # (đo 08/12: câu 6–7s ra 17,6s audio). Giọng Sulafat vốn đã ấm áp.
    GEMINI_TTS_STYLE: str = ""
    # Chờ mẩu âm thanh đầu tiên tối đa chừng này; quá thì báo lỗi để app đổi giọng dự phòng.
    GEMINI_TTS_FIRST_CHUNK_TIMEOUT_SECONDS: float = Field(default=4.0, gt=0.0, le=30.0)
    GEMINI_TTS_TOTAL_TIMEOUT_SECONDS: float = Field(default=40.0, gt=0.0, le=120.0)
    GEMINI_TTS_CACHE_SIZE: int = Field(default=32, ge=0, le=256)
    # Circuit breaker riêng cho Gemini TTS: gặp 429/401/403 tạm ngưng gọi mới ngay, ưu tiên cache và thử lại có kiểm soát.
    GEMINI_TTS_COOLDOWN_SECONDS: float = Field(default=60.0, ge=0.0, le=3600.0)
    GEMINI_TTS_MAX_COOLDOWN_SECONDS: float = Field(default=1800.0, ge=0.0, le=3600.0)
    GEMINI_TTS_FAILURE_THRESHOLD: int = Field(default=3, ge=1, le=20)

    # UF1: trần cơ sở, ưu tiên Gemini và mốc hedge là ba giới hạn riêng.
    UF1_AUDIO_NATIVE_ENABLED: bool = False
    AI_UF1_TIMEOUT_SECONDS: float = Field(default=6.0, gt=0.0, le=15.0)
    AI_UF1_ADAPTIVE_TIMEOUT_ENABLED: bool = True
    AI_UF1_PRIMARY_PRIORITY_SECONDS: float = Field(default=4.5, ge=0.0, le=15.0)
    AI_UF1_GROQ_FAST_FAIL_SECONDS: float = Field(default=3.5, ge=0.0, le=15.0)

    # Khung thời gian A — Chỉnh kế hoạch bằng ngôn ngữ tự nhiên và UF6:
    # 0.0s Primary -> 1.5s Warm Backup -> 2.2s Groq -> ưu tiên Primary tới 3.0s -> cắt 4.5s.
    AI_TIMEOUT_SECONDS: float = Field(default=4.5, gt=0.0, le=20.0)
    AI_PRIMARY_PRIORITY_SECONDS: float = Field(default=3.0, gt=0.0, le=20.0)
    AI_WARM_BACKUP_DELAY_SECONDS: float = Field(default=1.5, ge=0.0, le=20.0)
    AI_GROQ_HEDGE_DELAY_SECONDS: float = Field(default=2.2, ge=0.0, le=20.0)

    # Khung thời gian B — Luồng chia nhỏ công việc (UF2 - có màn hình Breathing Circle):
    AI_UF2_TIMEOUT_SECONDS: float = Field(default=9.0, gt=0.0, le=25.0)
    AI_UF2_PRIMARY_PRIORITY_SECONDS: float = Field(default=4.5, gt=0.0, le=25.0)
    AI_UF2_WARM_BACKUP_DELAY_SECONDS: float = Field(default=2.0, ge=0.0, le=25.0)
    AI_UF2_GROQ_HEDGE_DELAY_SECONDS: float = Field(default=5.0, ge=0.0, le=25.0)

    # Khung thời gian C — Làm giàu ngữ nghĩa từng phiên khi Step tách >= 2 phiên (UF2 Nhịp 1B):
    AI_UF2_ENRICH_TIMEOUT_SECONDS: float = Field(default=3.0, gt=0.0, le=10.0)
    AI_UF2_ENRICH_PRIMARY_PRIORITY_SECONDS: float = Field(default=1.8, gt=0.0, le=10.0)
    AI_UF2_ENRICH_WARM_BACKUP_DELAY_SECONDS: float = Field(default=1.0, ge=0.0, le=10.0)
    AI_UF2_ENRICH_GROQ_HEDGE_DELAY_SECONDS: float = Field(default=1.6, ge=0.0, le=10.0)

    # Cấu hình mặc định của Trợ lý ở Giai đoạn Lập kế hoạch Tuần 1 (O01 UserPreference)
    DEFAULT_WORK_INTERVAL_SECONDS: int = 1500  # 25 phút tập trung
    DEFAULT_REST_INTERVAL_SECONDS: int = 300  # 5 phút nghỉ ngắn
    DEFAULT_MICRO_TASK_SECONDS: int = 120  # 2 phút khởi động phá vỡ tê liệt ADHD
    PLANNING_REVIEW_LEAD_SECONDS: int = Field(default=300, ge=120)
    DEFAULT_PLANNING_HORIZON_DAYS: int = Field(default=14, ge=7, le=21)
    MAX_PLANNING_HORIZON_DAYS: int = Field(default=21, ge=14, le=30)
    DEFAULT_MIN_INTER_SESSION_GAP_SECONDS: int = 900  # Khoảng cách tối thiểu 15 phút giữa 2 phiên
    DEFAULT_BUFFER_MULTIPLIER: float = 1.2
    DEFAULT_TIMEZONE: str = "Asia/Ho_Chi_Minh"

    @field_validator("CORS_ALLOWED_ORIGINS")
    @classmethod
    def validate_cors_origins(cls, origins: list[str] | None) -> list[str] | None:
        for origin in origins or []:
            try:
                parsed = urlsplit(origin)
                port = parsed.port
            except ValueError:
                raise ValueError("CORS_ALLOWED_ORIGINS cần các HTTP(S) origin hợp lệ") from None
            if (
                parsed.scheme not in {"http", "https"}
                or not parsed.hostname
                or parsed.username is not None
                or origin != f"{parsed.scheme}://{parsed.netloc}"
                or port == 0
                or not origin.isprintable()
                or any(char.isspace() or char in "*\\%" for char in origin)
            ):
                raise ValueError(
                    "CORS_ALLOWED_ORIGINS chỉ nhận origin HTTP(S) đầy đủ, không wildcard"
                )
        return origins

    @property
    def is_deployed(self) -> bool:
        return self.ENVIRONMENT in {"staging", "production"}

    @property
    def browser_origins(self) -> list[str]:
        if self.CORS_ALLOWED_ORIGINS is not None:
            return self.CORS_ALLOWED_ORIGINS
        if self.is_deployed:
            return []
        return ["http://localhost:8080", "http://127.0.0.1:8080"]

    def validate_secret_configuration(self) -> None:
        if not self.is_deployed:
            return
        key = self.SECRET_KEY.strip()
        if len(key.encode()) < 32 or key == DEFAULT_SECRET_KEY:
            raise ValueError("Staging/production yêu cầu SECRET_KEY riêng, tối thiểu 32 byte")
        self.calendar_credential_key()
        redirect_uri = self.GOOGLE_OAUTH_REDIRECT_URI.strip()
        try:
            parsed_redirect = urlsplit(redirect_uri)
        except ValueError:
            raise ValueError(
                "Staging/production yêu cầu GOOGLE_OAUTH_REDIRECT_URI là URL HTTPS hợp lệ (không dùng localhost)"
            ) from None
        if (
            not redirect_uri
            or any(ch.isspace() for ch in redirect_uri)
            or parsed_redirect.scheme != "https"
            or not parsed_redirect.hostname
            or parsed_redirect.hostname.lower() in {"localhost", "127.0.0.1"}
        ):
            raise ValueError(
                "Staging/production yêu cầu GOOGLE_OAUTH_REDIRECT_URI là URL HTTPS hợp lệ (không dùng localhost)"
            )

    def calendar_credential_key(self) -> bytes | None:
        """Trả khóa Fernet tường minh, hoặc cho phép khóa dẫn xuất ở dev/test."""
        value = self.CALENDAR_CREDENTIAL_SECRET_KEY.strip()
        if value:
            try:
                key = value.encode("ascii")
                raw = base64.b64decode(key, altchars=b"-_", validate=True)
                if len(raw) == 32 and base64.urlsafe_b64encode(raw) == key:
                    return key
            except ValueError:
                pass
        if self.is_deployed:
            raise ValueError(
                "Staging/production yêu cầu CALENDAR_CREDENTIAL_SECRET_KEY hợp lệ (Fernet)"
            )
        return None

    @property
    def resolved_google_credentials_file(self) -> Path | None:
        """Trả về đường dẫn file Service Account JSON nếu được cấu hình và tồn tại trên đĩa."""
        raw_path = self.GOOGLE_CREDENTIALS_PATH.strip()
        if not raw_path:
            return None
        candidate = Path(raw_path)
        if not candidate.is_absolute():
            candidate = BACKEND_DIR / candidate
        return candidate if candidate.is_file() else None

    @property
    def has_vertex_credentials(self) -> bool:
        """Kiểm tra có sẵn file Service Account JSON cho Vertex AI / Agent Platform Postpay."""
        return self.resolved_google_credentials_file is not None

    @property
    def has_gemini_key(self) -> bool:
        """Kiểm tra đã cấu hình GEMINI_API_KEY hợp lệ (khác rỗng và khác giá trị mẫu)."""
        cleaned = self.GEMINI_API_KEY.strip()
        return bool(cleaned and cleaned != "your-gemini-api-key-here")

    @property
    def has_gemini_auth(self) -> bool:
        """Kiểm tra có thể xác thực Gemini qua Service Account Postpay hoặc GEMINI_API_KEY."""
        return self.has_vertex_credentials or self.has_gemini_key

    @property
    def has_groq_key(self) -> bool:
        """Kiểm tra đã cấu hình GROQ_API_KEY hợp lệ (khác rỗng và khác giá trị mẫu)."""
        cleaned = self.GROQ_API_KEY.strip()
        return bool(cleaned and cleaned != "your-groq-api-key-here")

    @property
    def has_deepgram_key(self) -> bool:
        """Kiểm tra đã cấu hình DEEPGRAM_API_KEY hợp lệ (khác rỗng và khác giá trị mẫu)."""
        cleaned = self.DEEPGRAM_API_KEY.strip()
        return bool(cleaned and cleaned != "your-deepgram-api-key-here")

    @property
    def has_elevenlabs_key(self) -> bool:
        """Kiểm tra đã cấu hình ELEVENLABS_API_KEY hợp lệ (khác rỗng và khác giá trị mẫu)."""
        cleaned = self.ELEVENLABS_API_KEY.strip()
        return bool(cleaned and cleaned != "your-elevenlabs-api-key-here")

    @property
    def has_google_oauth_credentials(self) -> bool:
        """Kiểm tra đã cấu hình đủ Client ID và Client Secret cho Google OAuth 2.0."""
        client_id = self.GOOGLE_OAUTH_CLIENT_ID.strip()
        client_secret = self.GOOGLE_OAUTH_CLIENT_SECRET.strip()
        return bool(
            client_id
            and client_id != "your-google-oauth-client-id-here.apps.googleusercontent.com"
            and client_secret
            and client_secret != "your-google-oauth-client-secret-here"
        )

    @property
    def is_calendar_real_mode(self) -> bool:
        """Kiểm tra hệ thống có đang bật mode gọi Google Calendar thật hay không."""
        return self.CALENDAR_PROVIDER_MODE == "real" and self.has_google_oauth_credentials


@lru_cache(maxsize=1)
def get_settings() -> Settings:
    """Trả về singleton Settings được cache trong bộ nhớ."""
    config = Settings()
    config.validate_secret_configuration()
    return config


settings = get_settings()

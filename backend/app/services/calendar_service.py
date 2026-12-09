"""Dịch vụ quản lý kết nối Google Calendar (O23 CalendarConnection), xác thực OAuth 2.0 và danh sách lịch."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import re
import secrets
import zoneinfo
from collections.abc import AsyncGenerator, Sequence
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import NAMESPACE_DNS, UUID, uuid4, uuid5

from sqlalchemy import delete, func, or_, select, update
from sqlalchemy.exc import IntegrityError, SQLAlchemyError
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.config import settings
from app.models.calendar import (
    CalendarAuthorization,
    CalendarConnection,
    CalendarEventLink,
    CalendarPreview,
    CalendarSyncJob,
)
from app.models.session import Session
from app.models.settings import Availability
from app.models.step import Step
from app.models.task import Task
from app.models.user import User
from app.schemas.calendar import (
    CalendarConnectionRead,
    CalendarListResponse,
    CalendarSummaryItem,
    CalendarSyncHealth,
)
from app.services import command_service
from app.services.credential_crypto import (
    ENVELOPE_PREFIX,
    decrypt_credentials,
    encrypt_credentials,
)
from app.services.google_calendar_client import (
    CalendarAuthError,
    CalendarClientError,
    get_calendar_client,
)
from app.services.plan.enrichment import build_calendar_event_text

logger = logging.getLogger(__name__)

_CALENDAR_WRITE_SCOPES = frozenset(
    {
        "https://www.googleapis.com/auth/calendar",
        "https://www.googleapis.com/auth/calendar.events",
    }
)
_PLACEHOLDER_ACCOUNT_REFS = frozenset(
    {
        "google_calendar_user",
        "unknown@gmail.com",
        "unknown@google.com",
    }
)
_WRITABLE_ACCESS_ROLES = frozenset({"owner", "writer"})
_BACKFILL_RETRY_TOKEN_RE = re.compile(r":r(\d+)$")

@dataclass
class _RefCountedLock:
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    ref_count: int = 0


_OWNER_CALENDAR_LOCKS: dict[tuple[int, str], _RefCountedLock] = {}
_CONNECTION_SYNC_LOCKS: dict[tuple[int, str], _RefCountedLock] = {}


@asynccontextmanager
async def _acquire_refcounted_lock(
    lock_map: dict[tuple[int, str], _RefCountedLock],
    key: tuple[int, str],
) -> AsyncGenerator[None]:
    entry = lock_map.get(key)
    if entry is None:
        entry = _RefCountedLock()
        lock_map[key] = entry
    entry.ref_count += 1
    try:
        async with entry.lock:
            yield
    finally:
        entry.ref_count -= 1
        if entry.ref_count <= 0 and lock_map.get(key) is entry:
            lock_map.pop(key, None)


@asynccontextmanager
async def get_owner_calendar_lock(owner_id: str) -> AsyncGenerator[None]:
    """Tuần tự hóa thao tác confirm song song theo (event_loop_id, owner_id) và tự dọn entry khi hết người chờ."""
    loop = asyncio.get_running_loop()
    key = (id(loop), str(owner_id))
    async with _acquire_refcounted_lock(_OWNER_CALENDAR_LOCKS, key):
        yield


@asynccontextmanager
async def get_connection_sync_lock(connection_id: UUID | str) -> AsyncGenerator[None]:
    """Tuần tự hóa đồng bộ theo cặp (event_loop_id, connection_id) và tự dọn entry khi hết người chờ."""
    loop = asyncio.get_running_loop()
    key = (id(loop), str(_resolve_uuid(connection_id)))
    async with _acquire_refcounted_lock(_CONNECTION_SYNC_LOCKS, key):
        yield


def _hash_state(state: str) -> str:
    """Băm state token bằng SHA256 để lưu trữ an toàn trong DB."""
    return hashlib.sha256(state.encode("utf-8")).hexdigest()


def _ensure_utc(dt: datetime) -> datetime:
    """Chuẩn hóa datetime về UTC có nhận biết múi giờ."""
    if dt.tzinfo is None:
        return dt.replace(tzinfo=UTC)
    return dt.astimezone(UTC)


def _resolve_uuid(value: str | UUID) -> UUID:
    """Chuyển đổi string sang UUID đối tượng nếu cần, hỗ trợ chuỗi dev identifier."""
    if isinstance(value, UUID):
        return value
    try:
        return UUID(str(value))
    except ValueError:
        # Match the Draft service owner namespace in dev_user mode.
        return uuid5(NAMESPACE_DNS, f"proplan.user:{value}")


async def _ensure_user_exists(db: AsyncSession, user_id: UUID) -> None:
    """Đảm bảo tài khoản người dùng tồn tại trong DB (hỗ trợ dev user seed)."""
    user = await db.get(User, user_id)
    if not user:
        dev_user = User(
            id=user_id,
            email=f"dev_{user_id.hex[:8]}@example.com",
            display_name="ProPlan User",
            is_active=True,
            current_streak_days=0,
            streak_frozen=False,
            streak_freeze_tokens=2,
        )
        db.add(dev_user)
        await db.flush()


def _deserialize_credentials_safe(
    credential_ref: str,
    user_id: UUID | None = None,
    connection_id: UUID | None = None,
) -> dict[str, Any]:
    """Giải mã an toàn credential_ref (hỗ trợ Fernet Envelope có binding và fallback legacy JSON)."""
    if credential_ref.startswith(ENVELOPE_PREFIX):
        return decrypt_credentials(
            credential_ref,
            expected_user_id=str(user_id) if user_id else None,
            expected_connection_id=str(connection_id) if connection_id else None,
        )
    try:
        return json.loads(credential_ref)
    except Exception:
        return {}


def _has_calendar_write_scope(granted_scopes: Sequence[str] | None) -> bool:
    """Kiểm tra token OAuth có chứa scope ghi sự kiện Google Calendar hay không."""
    for scope in granted_scopes or ():
        if isinstance(scope, str) and scope.strip() in _CALENDAR_WRITE_SCOPES:
            return True
    return False


def _is_real_email_account_ref(account_ref: str | None) -> bool:
    """Kiểm tra account_ref có phải email thật (không phải placeholder) hay không."""
    if not isinstance(account_ref, str):
        return False
    cleaned = account_ref.strip()
    return bool(cleaned) and "@" in cleaned and cleaned.lower() not in _PLACEHOLDER_ACCOUNT_REFS


def _resolve_primary_calendar_id(
    raw_calendars: Sequence[dict[str, Any]] | None,
    *,
    account_ref: str | None = None,
    require_writable: bool = False,
) -> str | None:
    """Tìm ID email thật của lịch primary từ calendarList (không trả literal 'primary')."""
    if raw_calendars is not None:
        for cal in raw_calendars:
            if not cal.get("primary"):
                continue
            cal_id = cal.get("id")
            if not isinstance(cal_id, str):
                continue
            cleaned = cal_id.strip()
            if not cleaned or cleaned == "primary":
                continue
            if require_writable:
                role = str(cal.get("accessRole") or "").strip().lower()
                if role not in _WRITABLE_ACCESS_ROLES:
                    continue
            return cleaned
        return None
    if _is_real_email_account_ref(account_ref):
        return str(account_ref).strip()
    return None


def _resolve_default_write_calendar_id(
    raw_calendars: Sequence[dict[str, Any]] | None,
    *,
    granted_scopes: Sequence[str] | None,
    account_ref: str | None = None,
) -> str | None:
    """Chọn lịch ghi mặc định: ưu tiên 'ProPlan VA Focus' có quyền ghi -> ID email thật của primary."""
    if not _has_calendar_write_scope(granted_scopes):
        return None
    if raw_calendars is not None:
        for cal in raw_calendars:
            summary = str(cal.get("summary") or "").strip().lower()
            role = str(cal.get("accessRole") or "").strip().lower()
            cal_id = cal.get("id")
            if (
                summary == "proplan va focus"
                and role in _WRITABLE_ACCESS_ROLES
                and isinstance(cal_id, str)
                and cal_id.strip()
                and cal_id.strip() != "primary"
            ):
                return cal_id.strip()
        return _resolve_primary_calendar_id(
            raw_calendars,
            account_ref=account_ref,
            require_writable=True,
        )
    # Fallback khi list_calendar_list lỗi lúc callback (EC-T1.2): chỉ dùng email thật, không dùng placeholder
    if _is_real_email_account_ref(account_ref):
        return str(account_ref).strip()
    return None


def _normalize_primary_calendar_id(
    calendar_id: str | None,
    *,
    raw_calendars: Sequence[dict[str, Any]] | None = None,
    account_ref: str | None = None,
) -> str | None:
    """Chuẩn hóa literal 'primary' thành ID email thật của lịch primary khi có thể phân giải."""
    if calendar_id is None:
        return None
    cleaned = calendar_id.strip()
    if not cleaned:
        return None
    if cleaned != "primary":
        return cleaned
    resolved = _resolve_primary_calendar_id(
        raw_calendars,
        account_ref=account_ref,
        require_writable=False,
    )
    return resolved or cleaned


def _validate_iana_timezone(raw_tz: Any, default: str = "Asia/Ho_Chi_Minh") -> str:
    """Xác thực chuỗi múi giờ IANA, fallback về default nếu không hợp lệ."""
    if isinstance(raw_tz, str) and raw_tz.strip():
        candidate = raw_tz.strip()
        try:
            zoneinfo.ZoneInfo(candidate)
            return candidate
        except Exception:
            pass
    return default


def resolve_task_iana_timezone(
    task: Task | None,
    *,
    fallback_tz: str = "Asia/Ho_Chi_Minh",
) -> str:
    """Lấy IANA timezone của Task từ availability -> time_constraint -> fallback_tz."""
    if task is not None:
        if isinstance(task.availability, dict):
            raw = task.availability.get("timezone")
            if isinstance(raw, str) and raw.strip():
                validated = _validate_iana_timezone(raw, default="")
                if validated:
                    return validated
        if isinstance(task.time_constraint, dict):
            for key in ("input_timezone", "timezone"):
                raw = task.time_constraint.get(key)
                if isinstance(raw, str) and raw.strip():
                    validated = _validate_iana_timezone(raw, default="")
                    if validated:
                        return validated
    if not fallback_tz:
        return ""
    return _validate_iana_timezone(fallback_tz)


async def resolve_user_iana_timezone(
    db: AsyncSession,
    owner: UUID,
    *,
    task: Task | None = None,
    default: str = "Asia/Ho_Chi_Minh",
) -> str:
    """Phân giải IANA timezone của Task/User từ DB (không hardcode cố định Asia/Ho_Chi_Minh)."""
    if task is not None:
        task_tz = resolve_task_iana_timezone(task, fallback_tz="")
        if task_tz:
            return task_tz
    avail_tz = await db.scalar(
        select(Availability.timezone)
        .where(Availability.user_id == owner)
        .order_by(Availability.revision.desc())
        .limit(1)
    )
    if isinstance(avail_tz, str) and avail_tz.strip():
        validated = _validate_iana_timezone(avail_tz, default="")
        if validated:
            return validated
    return _validate_iana_timezone(default)


async def next_session_google_event_id(
    db: AsyncSession,
    *,
    connection_id: UUID,
    calendar_id: str,
    session_id: UUID,
) -> str:
    """Sinh google_event_id hợp chuẩn base32hex ([a-v0-9]) không trùng link lịch sử (UF6-BUG-03 / RG06)."""
    base_id = f"session{session_id.hex}"
    used_ids = set(
        (
            await db.scalars(
                select(CalendarEventLink.google_event_id).where(
                    CalendarEventLink.connection_id == connection_id,
                    CalendarEventLink.google_calendar_id == calendar_id,
                    CalendarEventLink.google_event_id.like(f"{base_id}%"),
                )
            )
        ).all()
    )
    if base_id not in used_ids:
        return base_id
    gen = 2
    while True:
        candidate = f"{base_id}v{gen}"
        if candidate not in used_ids:
            return candidate
        gen += 1


def is_primary_alias_for_connection(
    conn: CalendarConnection,
    target_cal_id: str,
) -> bool:
    """Kiểm tra target_cal_id có đúng là email lịch primary của kết nối hay không (không áp dụng cho lịch phụ)."""
    target = (target_cal_id or "").strip().lower()
    return bool(
        target
        and _is_real_email_account_ref(conn.account_ref)
        and target == str(conn.account_ref).strip().lower()
    )


async def migrate_primary_alias_link_in_place(
    db: AsyncSession,
    *,
    conn: CalendarConnection,
    current_links: Sequence[CalendarEventLink],
    target_cal_id: str,
    session_id: UUID,
    now_utc: datetime,
) -> tuple[CalendarEventLink | None, list[CalendarEventLink]]:
    """Chuyển link bí danh 'primary' -> primary_email tại chỗ mà không xóa/tạo trùng (M-T1-3)."""
    same_cal_link = next(
        (
            lk
            for lk in current_links
            if lk.connection_id == conn.id and lk.google_calendar_id == target_cal_id
        ),
        None,
    )
    is_alias_target = is_primary_alias_for_connection(conn, target_cal_id)
    alias_links = [
        lk
        for lk in current_links
        if is_alias_target and lk.connection_id == conn.id and lk.google_calendar_id == "primary"
    ]
    other_links = [
        lk for lk in current_links if lk is not same_cal_link and lk not in alias_links
    ]
    if not alias_links:
        return same_cal_link, other_links

    if same_cal_link is not None:
        for al in alias_links:
            al.is_current = False
            al.updated_at = now_utc
            al.revision += 1
        await db.flush()
        return same_cal_link, other_links

    al = alias_links[0]
    for extra_al in alias_links[1:]:
        extra_al.is_current = False
        extra_al.updated_at = now_utc
        extra_al.revision += 1

    if al.google_event_id:
        dup_row = await db.scalar(
            select(CalendarEventLink)
            .where(
                CalendarEventLink.connection_id == conn.id,
                CalendarEventLink.google_calendar_id == target_cal_id,
                CalendarEventLink.google_event_id == al.google_event_id,
            )
            .execution_options(populate_existing=True)
        )
        if dup_row is None:
            al.google_calendar_id = target_cal_id
            al.updated_at = now_utc
            al.revision += 1
            await db.flush()
            return al, other_links
        if dup_row.session_id == session_id:
            al.is_current = False
            al.updated_at = now_utc
            al.revision += 1
            await db.flush()
            dup_row.is_current = True
            dup_row.sync_state = al.sync_state
            dup_row.desired_schedule_revision = max(
                dup_row.desired_schedule_revision or 0,
                al.desired_schedule_revision or 0,
            )
            if al.synced_schedule_revision is not None and (
                dup_row.synced_schedule_revision is None
                or al.synced_schedule_revision >= dup_row.synced_schedule_revision
            ):
                dup_row.synced_schedule_revision = al.synced_schedule_revision
                dup_row.google_etag = al.google_etag or dup_row.google_etag
                dup_row.last_synced_at = al.last_synced_at or dup_row.last_synced_at
            dup_row.updated_at = now_utc
            dup_row.revision += 1
            await db.flush()
            return dup_row, other_links
        if al.synced_schedule_revision is None:
            al.google_event_id = await next_session_google_event_id(
                db,
                connection_id=conn.id,
                calendar_id=target_cal_id,
                session_id=session_id,
            )
            al.google_calendar_id = target_cal_id
            al.updated_at = now_utc
            al.revision += 1
            await db.flush()
            return al, other_links
        al.is_current = False
        al.updated_at = now_utc
        al.revision += 1
        await db.flush()
        return None, other_links

    al.google_calendar_id = target_cal_id
    al.updated_at = now_utc
    al.revision += 1
    await db.flush()
    return al, other_links


class CalendarService:
    """Dịch vụ nghiệp vụ chính quản lý OAuth và Calendar Connections."""

    def __init__(self, db: AsyncSession):
        self.db = db
        self.client = get_calendar_client()

    @staticmethod
    def _sanitize_read_calendar_ids(
        read_calendar_ids: list[str] | None,
        write_calendar_id: str | None,
        *,
        account_ref: str | None = None,
        raw_calendars: list[dict[str, Any]] | None = None,
    ) -> list[str]:
        """Loại bỏ lịch ghi chuyên dụng (ví dụ ProPlan VA Focus) và giá trị rỗng/trùng khỏi danh sách đọc lịch bận."""
        primary_ids: set[str] = {"primary"}
        excluded_ids: set[str] = set()

        if isinstance(account_ref, str):
            acct = account_ref.strip()
            if acct and acct.lower() not in _PLACEHOLDER_ACCOUNT_REFS:
                primary_ids.add(acct)

        if raw_calendars:
            for cal in raw_calendars:
                cal_id = cal.get("id")
                if not isinstance(cal_id, str):
                    continue
                cal_id_clean = cal_id.strip()
                if not cal_id_clean:
                    continue
                if cal.get("primary"):
                    primary_ids.add(cal_id_clean)
                elif str(cal.get("summary") or "").strip().lower() == "proplan va focus":
                    excluded_ids.add(cal_id_clean)

        if isinstance(write_calendar_id, str):
            write_id_clean = write_calendar_id.strip()
            if (
                write_id_clean
                and write_id_clean not in ("provision_new", "create_new")
                and write_id_clean not in primary_ids
            ):
                excluded_ids.add(write_id_clean)

        # Giữ nguyên literal "primary" trong read_calendar_ids để tương thích ngược
        # với hợp đồng lưu trữ (khử trùng fetch thực hiện tại calendar_ingestion.py).
        sanitized: list[str] = []
        seen: set[str] = set()
        for raw_id in read_calendar_ids or []:
            if not isinstance(raw_id, str):
                continue
            cal_id = raw_id.strip()
            if not cal_id or cal_id in excluded_ids or cal_id in seen:
                continue
            seen.add(cal_id)
            sanitized.append(cal_id)
        return sanitized

    async def _try_fetch_calendars_for_sanitization_detached(
        self,
        *,
        credential_ref: str,
        user_id: UUID,
        connection_id: UUID,
        connection_state: str,
        read_calendar_ids: list[str] | None,
        force_fetch: bool = False,
    ) -> list[dict[str, Any]] | None:
        """Đọc danh sách lịch không chạm DB (dùng ngoài DB lock cho Pha A)."""
        has_non_primary_read = any(
            isinstance(cid, str) and cid.strip() not in ("", "primary")
            for cid in (read_calendar_ids or [])
        )
        if (not has_non_primary_read and not force_fetch) or connection_state != "connected":
            return None
        try:
            creds = _deserialize_credentials_safe(
                credential_ref,
                user_id=user_id,
                connection_id=connection_id,
            )
            access_token = creds.get("access_token")
            if not isinstance(access_token, str) or not access_token:
                return None
            return await self.client.list_calendar_list(access_token)
        except Exception:
            return None

    async def _try_fetch_calendars_for_sanitization(
        self,
        conn: CalendarConnection,
        read_calendar_ids: list[str] | None,
        *,
        force_fetch: bool = False,
    ) -> list[dict[str, Any]] | None:
        """Đọc danh sách lịch ở chế độ read-only (không commit DB) để nhận diện ProPlan VA Focus / primary IDs."""
        return await self._try_fetch_calendars_for_sanitization_detached(
            credential_ref=conn.credential_ref,
            user_id=conn.user_id,
            connection_id=conn.id,
            connection_state=conn.connection_state,
            read_calendar_ids=read_calendar_ids,
            force_fetch=force_fetch,
        )

    async def create_authorization(
        self,
        user_id: str | UUID,
        device_id: str = "default_device",
        return_target: str | None = None,
        redirect_uri: str | None = None,
    ) -> tuple[CalendarAuthorization, str]:
        """Khởi tạo authorization intent và trả về authorization record cùng auth URL."""
        uid = _resolve_uuid(user_id)
        await _ensure_user_exists(self.db, uid)
        state = secrets.token_urlsafe(32)
        state_hash = _hash_state(state)

        now_utc = datetime.now(UTC)
        # BUG-13: Chỉ dọn dẹp các authorization đã hết hạn hoặc đã tiêu thụ, giữ lại các session khác đang mở của user
        await self.db.execute(
            delete(CalendarAuthorization).where(
                CalendarAuthorization.user_id == uid,
                or_(
                    CalendarAuthorization.expires_at < now_utc,
                    CalendarAuthorization.consumed_at.is_not(None),
                ),
            )
        )

        expires_at = now_utc + timedelta(minutes=15)

        auth_intent = CalendarAuthorization(
            id=uuid4(),
            user_id=uid,
            state_hash=state_hash,
            redirect_uri=redirect_uri or "",
            return_target=return_target,
            expires_at=expires_at,
        )
        self.db.add(auth_intent)
        await self.db.commit()
        await self.db.refresh(auth_intent)

        auth_url = self.client.build_authorization_url(state=state, redirect_uri=redirect_uri)
        return auth_intent, auth_url

    async def create_authorization_url(
        self, user_id: str | UUID, redirect_uri: str | None = None
    ) -> str:
        """Sinh URL Google OAuth 2.0 (tương thích ngược với endpoint cũ)."""
        _, auth_url = await self.create_authorization(user_id, redirect_uri=redirect_uri)
        return auth_url

    async def _consume_valid_authorization(
        self,
        state: str,
        user_id: str | UUID | None = None,
    ) -> tuple[CalendarAuthorization, UUID, str | None]:
        """Xác thực state token chưa hết hạn/tiêu thụ, đánh dấu đã tiêu thụ và trả về metadata."""
        state_hash = _hash_state(state)
        now_utc = datetime.now(UTC)

        query = select(CalendarAuthorization).where(
            CalendarAuthorization.state_hash == state_hash,
            CalendarAuthorization.consumed_at.is_(None),
            CalendarAuthorization.expires_at > now_utc,
        )
        if user_id:
            uid = _resolve_uuid(user_id)
            query = query.where(CalendarAuthorization.user_id == uid)

        auth_intent = (await self.db.execute(query)).scalar_one_or_none()
        if not auth_intent:
            logger.warning("Invalid or expired OAuth state")
            raise CalendarAuthError("Trạng thái OAuth không hợp lệ hoặc phiên đăng nhập đã hết hạn.")

        uid = auth_intent.user_id
        await _ensure_user_exists(self.db, uid)

        # Lấy return_target và tiêu thụ authorization ngay để chống race condition / code reuse
        return_target = auth_intent.return_target
        auth_intent.consumed_at = now_utc
        await self.db.commit()
        return auth_intent, uid, return_target

    async def handle_oauth_error(
        self,
        state: str,
        user_id: str | UUID | None = None,
    ) -> str | None:
        """Xác thực và tiêu thụ authorization intent khi Google OAuth callback trả lỗi/từ chối."""
        _, _, return_target = await self._consume_valid_authorization(state=state, user_id=user_id)
        return return_target

    async def handle_oauth_callback(
        self,
        user_id: str | UUID | None,
        code: str,
        state: str,
        redirect_uri: str | None = None,
    ) -> tuple[CalendarConnection, str | None]:
        """Xác thực mã callback từ Google và tạo hoặc cập nhật CalendarConnection với Fernet encryption."""
        now_utc = datetime.now(UTC)
        auth_intent, uid, return_target = await self._consume_valid_authorization(
            state=state, user_id=user_id
        )
        if not code:
            raise CalendarAuthError("Thiếu mã xác thực OAuth từ Google.")

        # Đổi authorization code lấy token (đảm bảo không mở DB TX trong lúc chờ Google HTTP — BUG-03)
        target_redirect_uri = redirect_uri or auth_intent.redirect_uri or None
        token_data = await self.client.exchange_auth_code(code, redirect_uri=target_redirect_uri)

        account_ref = token_data.get("account_ref", "unknown@gmail.com")
        granted_scopes = (
            token_data.get("scope", "").split()
            if isinstance(token_data.get("scope"), str)
            else []
        )

        # Gọi list_calendar_list best-effort TRƯỚC mọi lệnh DB (self.db.in_transaction() == False)
        raw_cals: list[dict[str, Any]] | None = None
        new_access_token = token_data.get("access_token")
        if isinstance(new_access_token, str) and new_access_token:
            try:
                raw_cals = await self.client.list_calendar_list(new_access_token)
            except Exception as exc:  # noqa: BLE001
                logger.warning(
                    "Best-effort list_calendar_list failed during OAuth callback: %s",
                    type(exc).__name__,
                )
                raw_cals = None

        if not _is_real_email_account_ref(account_ref) and raw_cals:
            resolved_primary = _resolve_primary_calendar_id(raw_cals, require_writable=False)
            if resolved_primary and _is_real_email_account_ref(resolved_primary):
                account_ref = resolved_primary

        # Kiểm tra xem kết nối này đã tồn tại chưa
        conn_stmt = select(CalendarConnection).where(
            CalendarConnection.user_id == uid,
            CalendarConnection.provider == "google",
            CalendarConnection.account_ref == account_ref,
        )
        existing_conn = (await self.db.execute(conn_stmt)).scalar_one_or_none()
        if existing_conn is None and account_ref.lower() not in _PLACEHOLDER_ACCOUNT_REFS:
            unknown_stmt = (
                select(CalendarConnection)
                .where(
                    CalendarConnection.user_id == uid,
                    CalendarConnection.provider == "google",
                    func.lower(CalendarConnection.account_ref).in_(_PLACEHOLDER_ACCOUNT_REFS),
                )
                .order_by(CalendarConnection.created_at.desc())
            )
            existing_conn = (await self.db.execute(unknown_stmt)).scalars().first()
            if existing_conn is not None:
                existing_conn.account_ref = account_ref

        if existing_conn:
            conn = existing_conn
            conn_id = conn.id
            # EC-T1.1 & EC-T1.3: Nếu user bỏ tick quyền ghi khi reconnect -> gỡ write_calendar_id;
            # ngược lại giữ nguyên write_calendar_id cũ khác None và chỉ chuẩn hóa literal "primary".
            if not _has_calendar_write_scope(granted_scopes):
                conn.write_calendar_id = None
            elif conn.write_calendar_id is None:
                conn.write_calendar_id = _resolve_default_write_calendar_id(
                    raw_cals,
                    granted_scopes=granted_scopes,
                    account_ref=account_ref,
                )
            elif conn.write_calendar_id.strip() == "primary":
                conn.write_calendar_id = _normalize_primary_calendar_id(
                    conn.write_calendar_id,
                    raw_calendars=raw_cals,
                    account_ref=account_ref,
                )
            if not conn.read_calendar_ids:
                primary_read_id = _resolve_primary_calendar_id(
                    raw_cals,
                    account_ref=account_ref,
                    require_writable=False,
                )
                if primary_read_id:
                    conn.read_calendar_ids = self._sanitize_read_calendar_ids(
                        [primary_read_id],
                        conn.write_calendar_id,
                        account_ref=account_ref,
                        raw_calendars=raw_cals,
                    )
            else:
                conn.read_calendar_ids = self._sanitize_read_calendar_ids(
                    conn.read_calendar_ids,
                    conn.write_calendar_id,
                    account_ref=account_ref,
                    raw_calendars=raw_cals,
                )
        else:
            conn_id = uuid4()
            default_write_id = _resolve_default_write_calendar_id(
                raw_cals,
                granted_scopes=granted_scopes,
                account_ref=account_ref,
            )
            primary_read_id = _resolve_primary_calendar_id(
                raw_cals,
                account_ref=account_ref,
                require_writable=False,
            )
            default_read_ids = (
                self._sanitize_read_calendar_ids(
                    [primary_read_id],
                    default_write_id,
                    account_ref=account_ref,
                    raw_calendars=raw_cals,
                )
                if primary_read_id
                else []
            )
            conn = CalendarConnection(
                id=conn_id,
                user_id=uid,
                provider="google",
                account_ref=account_ref,
                read_calendar_ids=default_read_ids,
                write_calendar_id=default_write_id,
                granted_scopes=granted_scopes,
                connection_state="connected",
                credential_ref="",
                last_successful_sync_at=now_utc,
            )
            self.db.add(conn)

        # Giữ lại refresh_token cũ nếu Google không trả refresh_token mới khi reconnect
        existing_refresh_token = None
        if existing_conn and existing_conn.credential_ref:
            try:
                old_creds = _deserialize_credentials_safe(
                    existing_conn.credential_ref,
                    user_id=existing_conn.user_id,
                    connection_id=existing_conn.id,
                )
                existing_refresh_token = old_creds.get("refresh_token")
            except Exception:
                pass

        final_refresh_token = token_data.get("refresh_token") or existing_refresh_token

        # Mã hóa Fernet Envelope có ràng buộc user_id và connection_id
        token_payload = {
            "access_token": token_data.get("access_token"),
            "refresh_token": final_refresh_token,
            "expires_in": token_data.get("expires_in"),
            "token_type": token_data.get("token_type", "Bearer"),
            "account_ref": account_ref,
            "user_id": str(uid),
            "connection_id": str(conn_id),
            "stored_at": now_utc.isoformat(),
        }
        conn.credential_ref = encrypt_credentials(token_payload)
        conn.granted_scopes = granted_scopes
        conn.connection_state = "connected"
        conn.last_successful_sync_at = now_utc

        await self.db.commit()
        await self.db.refresh(conn)
        return conn, return_target

    async def _compute_sync_health_map(
        self,
        connections: Sequence[CalendarConnection],
    ) -> dict[UUID, CalendarSyncHealth]:
        """Tính chẩn đoán đồng bộ 2 chiều (CalendarSyncHealth) theo batch cho danh sách kết nối."""
        if not connections:
            return {}
        conn_ids = [c.id for c in connections]
        provider_mode: Any = "real" if settings.is_calendar_real_mode else "fake"

        synced_rows = (
            await self.db.execute(
                select(CalendarEventLink.connection_id, func.count(CalendarEventLink.id))
                .where(
                    CalendarEventLink.connection_id.in_(conn_ids),
                    CalendarEventLink.is_current.is_(True),
                    CalendarEventLink.sync_state == "synced",
                )
                .group_by(CalendarEventLink.connection_id)
            )
        ).all()
        synced_map = {cid: int(cnt) for cid, cnt in synced_rows}

        job_rows = (
            await self.db.execute(
                select(
                    CalendarSyncJob.connection_id,
                    CalendarSyncJob.job_state,
                    func.count(CalendarSyncJob.id),
                )
                .where(
                    CalendarSyncJob.connection_id.in_(conn_ids),
                    CalendarSyncJob.job_state.in_(("queued", "running", "retry", "failed", "conflict")),
                )
                .group_by(CalendarSyncJob.connection_id, CalendarSyncJob.job_state)
            )
        ).all()
        queued_map: dict[UUID, int] = {}
        failed_map: dict[UUID, int] = {}
        for cid, state, cnt in job_rows:
            if state in ("queued", "running", "retry"):
                queued_map[cid] = queued_map.get(cid, 0) + int(cnt)
            elif state in ("failed", "conflict"):
                failed_map[cid] = failed_map.get(cid, 0) + int(cnt)

        err_rows = (
            await self.db.execute(
                select(CalendarSyncJob.connection_id, CalendarSyncJob.last_error_code)
                .where(
                    CalendarSyncJob.connection_id.in_(conn_ids),
                    CalendarSyncJob.job_state.in_(("failed", "conflict")),
                    CalendarSyncJob.last_error_code.is_not(None),
                )
                .order_by(CalendarSyncJob.updated_at.desc(), CalendarSyncJob.created_at.desc())
            )
        ).all()
        last_err_map: dict[UUID, str] = {}
        for cid, err_code in err_rows:
            if cid not in last_err_map and isinstance(err_code, str) and err_code.strip():
                last_err_map[cid] = err_code.strip()

        result: dict[UUID, CalendarSyncHealth] = {}
        for c in connections:
            if c.connection_state == "connected" and not _has_calendar_write_scope(
                c.granted_scopes
            ):
                last_err: str | None = "MISSING_WRITE_SCOPE"
            else:
                last_err = last_err_map.get(c.id)
            result[c.id] = CalendarSyncHealth(
                synced_links=synced_map.get(c.id, 0),
                queued_jobs=queued_map.get(c.id, 0),
                failed_jobs=failed_map.get(c.id, 0),
                last_error_code=last_err,
                provider_mode=provider_mode,
            )
        return result

    async def build_connection_read(self, conn: CalendarConnection) -> CalendarConnectionRead:
        """Đóng gói DTO CalendarConnectionRead kèm sync_health chẩn đoán."""
        health_map = await self._compute_sync_health_map([conn])
        return CalendarConnectionRead(
            connection_id=str(conn.id),
            provider=conn.provider,
            account_ref=conn.account_ref,
            connection_state=conn.connection_state,
            read_calendar_ids=conn.read_calendar_ids or [],
            write_calendar_id=conn.write_calendar_id,
            granted_scopes=conn.granted_scopes or [],
            last_successful_sync_at=conn.last_successful_sync_at,
            sync_health=health_map.get(conn.id),
        )

    async def get_connections(self, user_id: str | UUID) -> list[CalendarConnectionRead]:
        """Lấy danh sách các kết nối Calendar của người dùng."""
        uid = _resolve_uuid(user_id)
        stmt = (
            select(CalendarConnection)
            .where(CalendarConnection.user_id == uid)
            .order_by(CalendarConnection.created_at.desc())
        )
        connections = (await self.db.scalars(stmt)).all()
        health_map = await self._compute_sync_health_map(connections)
        return [
            CalendarConnectionRead(
                connection_id=str(c.id),
                provider=c.provider,
                account_ref=c.account_ref,
                connection_state=c.connection_state,
                read_calendar_ids=c.read_calendar_ids or [],
                write_calendar_id=c.write_calendar_id,
                granted_scopes=c.granted_scopes or [],
                last_successful_sync_at=c.last_successful_sync_at,
                sync_health=health_map.get(c.id),
            )
            for c in connections
        ]

    async def get_connection_by_id(
        self, user_id: str | UUID, connection_id: str | UUID
    ) -> CalendarConnection | None:
        """Tìm kiếm kết nối theo ID."""
        uid = _resolve_uuid(user_id)
        cid = _resolve_uuid(connection_id)
        stmt = select(CalendarConnection).where(
            CalendarConnection.user_id == uid,
            CalendarConnection.id == cid,
        )
        return (await self.db.execute(stmt)).scalar_one_or_none()

    async def mark_connection_needs_reconnect(
        self,
        connection_id: UUID,
        *,
        commit: bool = True,
    ) -> None:
        """Đánh dấu kết nối cần xác thực lại bằng Core SQL atomic, giữ nguyên disconnected."""
        now_utc = datetime.now(UTC)
        await self.db.execute(
            update(CalendarConnection)
            .where(
                CalendarConnection.id == connection_id,
                CalendarConnection.connection_state != "disconnected",
            )
            .values(
                connection_state="needs_reconnect",
                revision=CalendarConnection.revision + 1,
                updated_at=now_utc,
            )
            .execution_options(synchronize_session="fetch")
        )
        if commit:
            await self.db.commit()
        else:
            await self.db.flush()

    async def get_valid_access_token(self, connection: CalendarConnection) -> str:
        """Lấy access_token hợp lệ từ Fernet credential_ref, tự động refresh nếu hết hạn."""
        if connection.connection_state == "disconnected":
            raise CalendarAuthError(
                "Kết nối Google Calendar đã bị ngắt. Vui lòng kết nối lại."
            )

        should_commit = not bool(self.db.info.get("defer_command_commit"))
        try:
            creds = _deserialize_credentials_safe(
                connection.credential_ref,
                user_id=connection.user_id,
                connection_id=connection.id,
            )
        except ValueError as exc:
            await self.mark_connection_needs_reconnect(connection.id, commit=should_commit)
            raise CalendarAuthError(
                "Thông tin xác thực Google Calendar không thể giải mã hoặc đã hết hiệu lực. Vui lòng kết nối lại."
            ) from exc

        access_token = creds.get("access_token")
        refresh_token = creds.get("refresh_token")
        stored_at_str = creds.get("stored_at")
        expires_in = creds.get("expires_in") or 3600

        is_expired = False
        if stored_at_str:
            try:
                stored_at = datetime.fromisoformat(stored_at_str)
                # Đệm an toàn 5 phút (300s) trước khi token hết hạn thực sự
                if datetime.now(UTC) >= stored_at + timedelta(seconds=max(0, expires_in - 300)):
                    is_expired = True
            except Exception:
                pass

        if (not access_token or is_expired) and refresh_token:
            try:
                new_token_data = await self.client.refresh_access_token(refresh_token)
                access_token = new_token_data.get("access_token")
                new_expires_in = new_token_data.get("expires_in", 3600)
                now_utc = datetime.now(UTC)
                creds["access_token"] = access_token
                creds["expires_in"] = new_expires_in
                creds["stored_at"] = now_utc.isoformat()
                if new_token_data.get("refresh_token"):
                    creds["refresh_token"] = new_token_data.get("refresh_token")
                connection.credential_ref = encrypt_credentials(creds)
                connection.connection_state = "connected"
                if should_commit:
                    await self.db.commit()
                    await self.db.refresh(connection)
                else:
                    await self.db.flush()
            except CalendarAuthError as e:
                logger.error(
                    "Permanent auth failure refreshing token for connection %s: %s",
                    connection.id,
                    e,
                )
                await self.mark_connection_needs_reconnect(connection.id, commit=should_commit)
                raise CalendarAuthError(
                    "Phiên đăng nhập Google Calendar đã hết hạn và không thể làm mới. Vui lòng kết nối lại."
                ) from e
            except Exception as e:
                logger.warning(
                    "Transient network error refreshing token for connection %s: %s",
                    connection.id,
                    e,
                )
                raise CalendarClientError(
                    "Không thể kết nối đến Google Calendar để làm mới token. Vui lòng thử lại sau.",
                    status_code=502,
                ) from e

        if not access_token:
            await self.mark_connection_needs_reconnect(connection.id, commit=should_commit)
            raise CalendarAuthError(
                "Không tìm thấy thông tin đăng nhập hợp lệ. Vui lòng kết nối lại."
            )

        return access_token

    async def list_calendars(
        self, user_id: str | UUID, connection_id: str | UUID
    ) -> CalendarListResponse:
        """Lấy danh sách các Calendar của một kết nối tài khoản."""
        conn = await self.get_connection_by_id(user_id, connection_id)
        if not conn:
            raise CalendarClientError("Không tìm thấy kết nối lịch tương ứng.", status_code=404)

        access_token = await self.get_valid_access_token(conn)
        try:
            raw_items = await self.client.list_calendar_list(access_token)
        except CalendarAuthError:
            await self.mark_connection_needs_reconnect(conn.id)
            raise
        restored_placeholder_account_ref = False
        if (conn.account_ref or "").strip().lower() in _PLACEHOLDER_ACCOUNT_REFS:
            for item in raw_items:
                cal_id = item.get("id")
                if (
                    item.get("primary")
                    and isinstance(cal_id, str)
                    and "@" in cal_id
                    and cal_id.strip() != "primary"
                ):
                    resolved_email = cal_id.strip()
                    conflict_id = await self.db.scalar(
                        select(CalendarConnection.id).where(
                            CalendarConnection.user_id == conn.user_id,
                            CalendarConnection.provider == conn.provider,
                            CalendarConnection.account_ref == resolved_email,
                            CalendarConnection.id != conn.id,
                        )
                    )
                    if conflict_id is None:
                        conn.account_ref = resolved_email
                        try:
                            await self.db.commit()
                            await self.db.refresh(conn)
                            restored_placeholder_account_ref = True
                        except IntegrityError:
                            await self.db.rollback()
                            conn = await self.get_connection_by_id(user_id, connection_id) or conn
                    break

        current_read_ids = list(conn.read_calendar_ids or [])
        normalized_write_id = conn.write_calendar_id
        if normalized_write_id is None and _has_calendar_write_scope(conn.granted_scopes):
            has_confirmed_cfg = (
                await self.db.scalar(
                    select(CalendarPreview.id)
                    .where(
                        CalendarPreview.user_id == conn.user_id,
                        CalendarPreview.connection_id == conn.id,
                        CalendarPreview.kind == "configuration",
                        CalendarPreview.status == "confirmed",
                    )
                    .limit(1)
                )
            ) is not None
            if restored_placeholder_account_ref or (conn.revision == 1 and not has_confirmed_cfg):
                normalized_write_id = _resolve_default_write_calendar_id(
                    raw_items,
                    granted_scopes=conn.granted_scopes,
                    account_ref=conn.account_ref,
                )
        elif isinstance(normalized_write_id, str) and normalized_write_id.strip() == "primary":
            normalized_write_id = _normalize_primary_calendar_id(
                normalized_write_id,
                raw_calendars=raw_items,
                account_ref=conn.account_ref,
            )

        sanitized_read_ids = self._sanitize_read_calendar_ids(
            current_read_ids,
            normalized_write_id,
            account_ref=conn.account_ref,
            raw_calendars=raw_items,
        )
        needs_persist = (
            sanitized_read_ids != current_read_ids or normalized_write_id != conn.write_calendar_id
        )
        if needs_persist:
            conn.read_calendar_ids = sanitized_read_ids
            conn.write_calendar_id = normalized_write_id
            try:
                await self.db.commit()
                await self.db.refresh(conn)
            except SQLAlchemyError:
                await self.db.rollback()
                conn = await self.get_connection_by_id(user_id, connection_id) or conn
                sanitized_read_ids = self._sanitize_read_calendar_ids(
                    conn.read_calendar_ids,
                    conn.write_calendar_id,
                    account_ref=conn.account_ref,
                    raw_calendars=raw_items,
                )

        read_ids = set(sanitized_read_ids)
        write_id = conn.write_calendar_id

        items = [
            CalendarSummaryItem(
                id=item.get("id", ""),
                summary=item.get("summary", "Không có tiêu đề"),
                description=item.get("description"),
                primary=item.get("primary", False),
                access_role=item.get("accessRole", "reader"),
                background_color=item.get("backgroundColor"),
                selected_for_read=(
                    item.get("id") in read_ids
                    or ("primary" in read_ids and bool(item.get("primary")))
                ),
                selected_for_write=(
                    item.get("id") == write_id
                    or (write_id == "primary" and bool(item.get("primary")))
                ),
            )
            for item in raw_items
            if item.get("id")
        ]

        return CalendarListResponse(
            connection_id=str(conn.id),
            account_ref=conn.account_ref,
            items=items,
        )

    async def update_calendar_selection(
        self,
        user_id: str | UUID,
        connection_id: str | UUID,
        read_calendar_ids: list[str],
        write_calendar_id: str | None,
    ) -> CalendarConnectionRead:
        """Cập nhật các lịch được chọn để đọc lịch bận hoặc ghi phiên tập trung."""
        conn = await self.get_connection_by_id(user_id, connection_id)
        if not conn:
            raise CalendarClientError("Không tìm thấy kết nối lịch tương ứng.", status_code=404)

        needs_primary_norm = isinstance(write_calendar_id, str) and write_calendar_id.strip() == "primary"
        raw_cals = await self._try_fetch_calendars_for_sanitization(
            conn,
            read_calendar_ids,
            force_fetch=needs_primary_norm,
        )
        normalized_write_id = _normalize_primary_calendar_id(
            write_calendar_id,
            raw_calendars=raw_cals,
            account_ref=conn.account_ref,
        )
        conn.read_calendar_ids = self._sanitize_read_calendar_ids(
            read_calendar_ids,
            normalized_write_id,
            account_ref=conn.account_ref,
            raw_calendars=raw_cals,
        )
        conn.write_calendar_id = normalized_write_id
        await self.db.commit()
        await self.db.refresh(conn)

        return await self.build_connection_read(conn)

    async def create_configuration_preview(
        self,
        user_id: str | UUID,
        connection_id: str | UUID,
        read_calendar_ids: list[str],
        write_calendar_id: str | None,
        existing_event_action: str | None = None,
    ) -> CalendarPreview:
        """Tạo bản xem trước thay đổi cấu hình lịch (O24 CalendarPreview)."""
        uid = _resolve_uuid(user_id)
        conn = await self.get_connection_by_id(uid, connection_id)
        if not conn:
            raise CalendarClientError("Không tìm thấy kết nối lịch.", status_code=404)

        raw_cals = await self._try_fetch_calendars_for_sanitization(conn, read_calendar_ids)
        sanitized_read_ids = self._sanitize_read_calendar_ids(
            read_calendar_ids,
            write_calendar_id,
            account_ref=conn.account_ref,
            raw_calendars=raw_cals,
        )
        preview = CalendarPreview(
            id=uuid4(),
            user_id=uid,
            connection_id=conn.id,
            kind="configuration",
            base_connection_revision=conn.revision,
            source_revisions={
                "read_calendar_ids": conn.read_calendar_ids,
                "write_calendar_id": conn.write_calendar_id,
                "connection_revision": conn.revision,
            },
            payload={
                "read_calendar_ids": sanitized_read_ids,
                "write_calendar_id": write_calendar_id,
                "existing_event_action": existing_event_action,
            },
            status="pending",
            expires_at=datetime.now(UTC) + timedelta(minutes=15),
        )
        self.db.add(preview)
        await self.db.commit()
        await self.db.refresh(preview)
        return preview

    async def confirm_configuration_preview(
        self,
        user_id: str | UUID,
        preview_id: str | UUID,
        expected_preview_revision: int | None = None,
    ) -> CalendarConnection:
        """Áp dụng cấu hình từ preview đã xác nhận theo 2 pha lock-free I/O mạng ngoài."""
        uid = _resolve_uuid(user_id)
        pid = _resolve_uuid(preview_id)

        async with get_owner_calendar_lock(str(uid)):
            # Pha A (Read-only pre-check + External Google HTTP — KHÔNG giữ lock_owner)
            preview = (
                await self.db.execute(
                    select(CalendarPreview)
                    .where(
                        CalendarPreview.user_id == uid,
                        CalendarPreview.id == pid,
                        CalendarPreview.kind == "configuration",
                    )
                    .execution_options(populate_existing=True)
                )
            ).scalar_one_or_none()
            if not preview:
                raise CalendarClientError(
                    "Bản xem trước cấu hình không tồn tại.", status_code=404
                )

            if expected_preview_revision is None:
                raise CalendarClientError(
                    "Thiếu expected_preview_revision khi xác nhận bản xem trước cấu hình.",
                    status_code=422,
                )

            conn = (
                await self.db.execute(
                    select(CalendarConnection)
                    .where(CalendarConnection.id == preview.connection_id)
                    .execution_options(populate_existing=True)
                )
            ).scalar_one_or_none()
            if not conn or conn.user_id != uid:
                raise CalendarClientError("Không tìm thấy kết nối liên quan.", status_code=404)

            if preview.status == "confirmed":
                valid_replay_revisions = {preview.revision, max(1, preview.revision - 1)}
                if expected_preview_revision not in valid_replay_revisions:
                    raise CalendarClientError(
                        "Phiên bản bản xem trước không khớp (đã bị cập nhật).",
                        status_code=409,
                        error_code="REVISION_CONFLICT",
                    )
                # Không rollback() ở đây để giữ nguyên thuộc tính ORM trên conn khi router serialize (HIGH-2)
                return conn

            if preview.status == "expired":
                raise CalendarClientError(
                    "Bản xem trước cấu hình đã hết hạn. Vui lòng tạo bản xem trước mới.",
                    status_code=409,
                    error_code="PREVIEW_EXPIRED",
                )

            if preview.status != "pending":
                raise CalendarClientError(
                    "Bản xem trước cấu hình đã được xử lý hoặc hết hạn.",
                    status_code=409,
                    error_code="PREVIEW_ALREADY_PROCESSED",
                )

            if preview.revision != expected_preview_revision:
                raise CalendarClientError(
                    "Phiên bản bản xem trước không khớp (đã bị cập nhật).",
                    status_code=409,
                    error_code="REVISION_CONFLICT",
                )

            now_utc = datetime.now(UTC)
            if preview.expires_at and _ensure_utc(preview.expires_at) < now_utc:
                preview_id_uuid = preview.id
                if self.db.in_transaction():
                    await self.db.rollback()
                await command_service.lock_owner(self.db, str(uid))
                fresh_preview = (
                    await self.db.execute(
                        select(CalendarPreview)
                        .where(
                            CalendarPreview.user_id == uid,
                            CalendarPreview.id == preview_id_uuid,
                            CalendarPreview.kind == "configuration",
                        )
                        .execution_options(populate_existing=True)
                    )
                ).scalar_one_or_none()
                if fresh_preview is not None and fresh_preview.status == "pending":
                    fresh_preview.status = "expired"
                    await self.db.commit()
                raise CalendarClientError(
                    "Bản xem trước cấu hình đã hết hạn. Vui lòng tạo bản xem trước mới.",
                    status_code=409,
                    error_code="PREVIEW_EXPIRED",
                )

            if conn.connection_state != "connected":
                raise CalendarClientError(
                    "Kết nối lịch không ở trạng thái đang kết nối. Vui lòng kết nối lại.",
                    status_code=409,
                    error_code="CALENDAR_CONFLICT",
                )

            if (
                preview.base_connection_revision is None
                or conn.revision != preview.base_connection_revision
            ):
                raise CalendarClientError(
                    "Kết nối lịch đã thay đổi kể từ khi tạo bản xem trước. Vui lòng tạo lại bản xem trước.",
                    status_code=409,
                    error_code="REVISION_CONFLICT",
                )

            payload = preview.payload or {}
            read_ids = list(payload.get("read_calendar_ids") or [])
            write_id = payload.get("write_calendar_id")
            action = payload.get("existing_event_action")
            conn_id = conn.id
            expected_conn_rev = conn.revision
            conn_cred_ref = conn.credential_ref
            conn_state_snap = conn.connection_state
            needs_provision = action == "provision_new" or write_id in (
                "provision_new",
                "create_new",
            )
            provision_tz = await resolve_user_iana_timezone(self.db, uid) if needs_provision else "Asia/Ho_Chi_Minh"

            # Giải phóng read transaction trước khi thực hiện HTTP Google bên ngoài DB lock
            if self.db.in_transaction():
                await self.db.rollback()

            raw_cals: list[dict[str, Any]] | None = None
            if needs_provision:
                fresh_conn = (
                    await self.db.execute(
                        select(CalendarConnection)
                        .where(CalendarConnection.id == conn_id)
                        .execution_options(populate_existing=True)
                    )
                ).scalar_one_or_none()
                if not fresh_conn or fresh_conn.user_id != uid:
                    raise CalendarClientError("Không tìm thấy kết nối liên quan.", status_code=404)
                if fresh_conn.connection_state != "connected":
                    raise CalendarClientError(
                        "Kết nối lịch không ở trạng thái đang kết nối. Vui lòng kết nối lại.",
                        status_code=409,
                        error_code="CALENDAR_CONFLICT",
                    )
                if fresh_conn.revision != expected_conn_rev:
                    raise CalendarClientError(
                        "Kết nối lịch đã thay đổi kể từ khi tạo bản xem trước. Vui lòng tạo lại bản xem trước.",
                        status_code=409,
                        error_code="REVISION_CONFLICT",
                    )

                access_token = await self.get_valid_access_token(fresh_conn)
                expected_conn_rev = fresh_conn.revision
                if self.db.in_transaction():
                    await self.db.rollback()

                try:
                    existing_cals = await self.client.list_calendar_list(access_token)
                except CalendarAuthError:
                    await self.mark_connection_needs_reconnect(conn_id)
                    raise
                raw_cals = existing_cals
                found_id = None
                for c in existing_cals:
                    if str(c.get("summary") or "").strip().lower() == "proplan va focus":
                        found_id = c.get("id")
                        break

                if found_id:
                    write_id = found_id
                else:
                    try:
                        new_cal = await self.client.provision_proactive_calendar(
                            access_token=access_token,
                            summary="ProPlan VA Focus",
                            time_zone=provision_tz,
                        )
                        write_id = new_cal.get("id")
                    except CalendarAuthError:
                        await self.mark_connection_needs_reconnect(conn_id)
                        raise
                    except Exception as e:
                        logger.error("Failed to provision secondary calendar: %s", e)
                        raise CalendarClientError(
                            f"Không thể tạo lịch ProPlan VA Focus: {e}", status_code=502
                        ) from e
            else:
                needs_primary_norm = isinstance(write_id, str) and write_id.strip() == "primary"
                raw_cals = await self._try_fetch_calendars_for_sanitization_detached(
                    credential_ref=conn_cred_ref,
                    user_id=uid,
                    connection_id=conn_id,
                    connection_state=conn_state_snap,
                    read_calendar_ids=read_ids,
                    force_fetch=needs_primary_norm,
                )

            # Pha B (Short Atomic DB Write dưới lock_owner — 0 HTTP calls)
            if self.db.in_transaction():
                await self.db.rollback()
            await command_service.lock_owner(self.db, str(uid))

            preview = (
                await self.db.execute(
                    select(CalendarPreview)
                    .where(
                        CalendarPreview.user_id == uid,
                        CalendarPreview.id == pid,
                        CalendarPreview.kind == "configuration",
                    )
                    .execution_options(populate_existing=True)
                )
            ).scalar_one_or_none()
            if not preview:
                raise CalendarClientError(
                    "Bản xem trước cấu hình không tồn tại.", status_code=404
                )

            conn = (
                await self.db.execute(
                    select(CalendarConnection)
                    .where(CalendarConnection.id == preview.connection_id)
                    .execution_options(populate_existing=True)
                )
            ).scalar_one_or_none()
            if not conn or conn.user_id != uid:
                raise CalendarClientError("Không tìm thấy kết nối liên quan.", status_code=404)

            if preview.status == "confirmed":
                valid_replay_revisions = {preview.revision, max(1, preview.revision - 1)}
                if expected_preview_revision not in valid_replay_revisions:
                    raise CalendarClientError(
                        "Phiên bản bản xem trước không khớp (đã bị cập nhật).",
                        status_code=409,
                        error_code="REVISION_CONFLICT",
                    )
                await self.db.rollback()
                fresh_replay_conn = (
                    await self.db.execute(
                        select(CalendarConnection)
                        .where(CalendarConnection.id == conn_id)
                        .execution_options(populate_existing=True)
                    )
                ).scalar_one()
                return fresh_replay_conn

            if preview.status == "expired":
                raise CalendarClientError(
                    "Bản xem trước cấu hình đã hết hạn. Vui lòng tạo bản xem trước mới.",
                    status_code=409,
                    error_code="PREVIEW_EXPIRED",
                )

            if preview.status != "pending":
                raise CalendarClientError(
                    "Bản xem trước cấu hình đã được xử lý hoặc hết hạn.",
                    status_code=409,
                    error_code="PREVIEW_ALREADY_PROCESSED",
                )

            if preview.revision != expected_preview_revision:
                raise CalendarClientError(
                    "Phiên bản bản xem trước không khớp (đã bị cập nhật).",
                    status_code=409,
                    error_code="REVISION_CONFLICT",
                )

            now_utc_b = datetime.now(UTC)
            if preview.expires_at and _ensure_utc(preview.expires_at) < now_utc_b:
                preview.status = "expired"
                await self.db.commit()
                raise CalendarClientError(
                    "Bản xem trước cấu hình đã hết hạn. Vui lòng tạo bản xem trước mới.",
                    status_code=409,
                    error_code="PREVIEW_EXPIRED",
                )

            if conn.connection_state != "connected":
                raise CalendarClientError(
                    "Kết nối lịch không ở trạng thái đang kết nối. Vui lòng kết nối lại.",
                    status_code=409,
                    error_code="CALENDAR_CONFLICT",
                )

            if conn.revision != expected_conn_rev:
                raise CalendarClientError(
                    "Kết nối lịch đã thay đổi kể từ khi tạo bản xem trước. Vui lòng tạo lại bản xem trước.",
                    status_code=409,
                    error_code="REVISION_CONFLICT",
                )

            normalized_write_id = _normalize_primary_calendar_id(
                write_id,
                raw_calendars=raw_cals,
                account_ref=conn.account_ref,
            )
            conn.read_calendar_ids = self._sanitize_read_calendar_ids(
                read_ids,
                normalized_write_id,
                account_ref=conn.account_ref,
                raw_calendars=raw_cals,
            )
            conn.write_calendar_id = normalized_write_id
            conn.last_successful_sync_at = now_utc_b
            preview.status = "confirmed"

            await self.db.commit()
            await self.db.refresh(conn)
            return conn

    async def disconnect(
        self, user_id: str | UUID, connection_id: str | UUID
    ) -> CalendarConnection:
        """Ngắt kết nối tài khoản Calendar, hủy toàn bộ sync job còn mở và bảo toàn Task/Step/Session."""
        uid = _resolve_uuid(user_id)
        cid = _resolve_uuid(connection_id)
        await self.db.rollback()
        async with get_connection_sync_lock(cid):
            conn = (
                await self.db.execute(
                    select(CalendarConnection)
                    .where(CalendarConnection.user_id == uid, CalendarConnection.id == cid)
                    .execution_options(populate_existing=True)
                )
            ).scalar_one_or_none()
            if not conn:
                raise CalendarClientError("Không tìm thấy kết nối lịch tương ứng.", status_code=404)

            now_utc = datetime.now(UTC)
            await self.db.execute(
                update(CalendarConnection)
                .where(CalendarConnection.id == cid, CalendarConnection.user_id == uid)
                .values(
                    connection_state="disconnected",
                    updated_at=now_utc,
                    revision=CalendarConnection.revision + 1,
                )
                .execution_options(synchronize_session="fetch")
            )
            await self.db.execute(
                update(CalendarSyncJob)
                .where(
                    CalendarSyncJob.user_id == uid,
                    CalendarSyncJob.connection_id == cid,
                    CalendarSyncJob.job_state.in_(("queued", "retry", "conflict", "running")),
                )
                .values(
                    job_state="cancelled",
                    last_error_code="DISCONNECTED",
                    next_retry_at=None,
                    lease_expires_at=None,
                    updated_at=now_utc,
                    revision=CalendarSyncJob.revision + 1,
                )
                .execution_options(synchronize_session="fetch")
            )
            await self.db.commit()
            fresh_conn = (
                await self.db.execute(
                    select(CalendarConnection)
                    .where(CalendarConnection.user_id == uid, CalendarConnection.id == cid)
                    .execution_options(populate_existing=True)
                )
            ).scalar_one()
            return fresh_conn

    async def enqueue_missing_session_links(
        self,
        user_id: str | UUID,
        conn: CalendarConnection,
        *,
        connection_lock_held: bool = False,
    ) -> int:
        """Backfill & khôi phục đồng bộ an toàn cho các phiên scheduled còn hiệu lực (BUG-03)."""
        if not connection_lock_held:
            async with get_connection_sync_lock(conn.id):
                return await self.enqueue_missing_session_links(
                    user_id, conn, connection_lock_held=True
                )

        if conn.connection_state != "connected" or not conn.write_calendar_id:
            return 0
        if not _has_calendar_write_scope(conn.granted_scopes):
            return 0

        uid = _resolve_uuid(user_id)
        write_cal_id = conn.write_calendar_id.strip()
        if not write_cal_id:
            return 0

        now_utc = datetime.now(UTC)
        sess_rows = (
            await self.db.execute(
                select(Session, Step, Task)
                .join(Step, Session.step_id == Step.id)
                .join(Task, Step.task_id == Task.id)
                .where(
                    Session.user_id == uid,
                    Session.status == "scheduled",
                    Session.scheduled_end > now_utc,
                    Step.user_id == uid,
                    Step.status.notin_(("completed", "skipped", "cancelled", "archived")),
                    Task.user_id == uid,
                    Task.status.notin_(("completed", "skipped", "cancelled", "archived")),
                )
                .order_by(Session.scheduled_start.asc(), Session.id.asc())
            )
        ).all()
        if not sess_rows:
            return 0

        default_user_tz = await resolve_user_iana_timezone(self.db, uid)
        latest_cfg = await self.db.scalar(
            select(CalendarPreview)
            .where(
                CalendarPreview.user_id == uid,
                CalendarPreview.connection_id == conn.id,
                CalendarPreview.kind == "configuration",
                CalendarPreview.status == "confirmed",
            )
            .order_by(CalendarPreview.updated_at.desc(), CalendarPreview.created_at.desc())
            .limit(1)
        )
        existing_event_action = (
            (latest_cfg.payload or {}).get("existing_event_action")
            if latest_cfg is not None
            else None
        )

        session_uuids = [sess.id for sess, _, _ in sess_rows]
        session_id_strs = [str(sid) for sid in session_uuids]

        all_links = (
            await self.db.scalars(
                select(CalendarEventLink)
                .where(
                    CalendarEventLink.user_id == uid,
                    CalendarEventLink.connection_id == conn.id,
                    CalendarEventLink.session_id.in_(session_uuids),
                )
                .execution_options(populate_existing=True)
            )
        ).all()
        links_by_session: dict[UUID, list[CalendarEventLink]] = {}
        link_to_session: dict[UUID, UUID] = {}
        for lk in all_links:
            links_by_session.setdefault(lk.session_id, []).append(lk)
            link_to_session[lk.id] = lk.session_id

        active_jobs = (
            await self.db.execute(
                select(CalendarSyncJob.target_ref, CalendarSyncJob.event_link_id).where(
                    CalendarSyncJob.user_id == uid,
                    CalendarSyncJob.connection_id == conn.id,
                    CalendarSyncJob.job_state.in_(("queued", "running", "retry")),
                )
            )
        ).all()
        busy_session_ids: set[str] = set()
        for t_ref, e_link_id in active_jobs:
            if isinstance(t_ref, str) and t_ref in session_id_strs:
                busy_session_ids.add(t_ref)
            if e_link_id is not None and e_link_id in link_to_session:
                busy_session_ids.add(str(link_to_session[e_link_id]))

        existing_idem_keys = set(
            (
                await self.db.scalars(
                    select(CalendarSyncJob.idempotency_key).where(
                        CalendarSyncJob.user_id == uid,
                        CalendarSyncJob.target_ref.in_(session_id_strs),
                    )
                )
            ).all()
        )

        def _next_retry_seq(prefix: str) -> int:
            max_seq = 0
            for key in existing_idem_keys:
                if key.startswith(prefix):
                    m = _BACKFILL_RETRY_TOKEN_RE.search(key)
                    if m:
                        max_seq = max(max_seq, int(m.group(1)))
            return max_seq + 1

        def _build_payload(
            sess: Session,
            step: Step,
            task: Task,
            event_id: str,
        ) -> dict[str, Any]:
            tz_name = resolve_task_iana_timezone(task, fallback_tz=default_user_tz)
            summary, description = build_calendar_event_text(
                sess.title,
                step.title,
                sess.session_goal,
                sess.expected_output,
            )
            payload_snapshot: dict[str, Any] = {
                "id": event_id,
                "summary": summary,
                "start": {
                    "dateTime": _ensure_utc(sess.scheduled_start).isoformat(),
                    "timeZone": tz_name,
                },
                "end": {
                    "dateTime": _ensure_utc(sess.scheduled_end).isoformat(),
                    "timeZone": tz_name,
                },
                "transparency": "opaque",
                "reminders": {"useDefault": False, "overrides": []},
                "extendedProperties": {
                    "private": {
                        "proactive_session_id": str(sess.id),
                        "proactive_schedule_revision": str(sess.schedule_revision),
                    }
                },
            }
            if description is not None:
                payload_snapshot["description"] = description
            return payload_snapshot

        async def _cancel_failed_conflict_jobs_for_link(target_link_id: UUID) -> None:
            await self.db.execute(
                update(CalendarSyncJob)
                .where(
                    CalendarSyncJob.user_id == uid,
                    CalendarSyncJob.event_link_id == target_link_id,
                    CalendarSyncJob.job_state.in_(("failed", "conflict")),
                )
                .values(
                    job_state="cancelled",
                    updated_at=now_utc,
                    revision=CalendarSyncJob.revision + 1,
                )
                .execution_options(synchronize_session="fetch")
            )

        enqueued = 0
        for sess, step, task in sess_rows:
            if str(sess.id) in busy_session_ids:
                continue

            sess_links = links_by_session.get(sess.id, [])
            current_links = [lk for lk in sess_links if lk.is_current]

            try:
                async with self.db.begin_nested():
                    same_cal_link, non_alias_current_links = await migrate_primary_alias_link_in_place(
                        self.db,
                        conn=conn,
                        current_links=current_links,
                        target_cal_id=write_cal_id,
                        session_id=sess.id,
                        now_utc=now_utc,
                    )
                    for prev_lk in current_links:
                        if not prev_lk.is_current and prev_lk not in non_alias_current_links:
                            await _cancel_failed_conflict_jobs_for_link(prev_lk.id)
                    if same_cal_link is not None:
                        if (
                            same_cal_link.sync_state == "synced"
                            and same_cal_link.synced_schedule_revision == sess.schedule_revision
                        ):
                            await _cancel_failed_conflict_jobs_for_link(same_cal_link.id)
                            continue
                        if same_cal_link.sync_state == "diverged":
                            # Giữ is_current=True, để reconcile_external_link_changes xử lý, không INSERT trùng
                            continue

                        was_conflict = same_cal_link.sync_state == "conflict"
                        op = (
                            "create"
                            if (
                                same_cal_link.synced_schedule_revision is None
                                and same_cal_link.google_etag is None
                            )
                            else "update"
                        )
                        if was_conflict:
                            same_cal_link.google_etag = None
                            expected_etag: str | None = None
                        else:
                            expected_etag = same_cal_link.google_etag if op == "update" else None

                        event_id = (
                            same_cal_link.google_event_id
                            if same_cal_link.google_event_id
                            else await next_session_google_event_id(
                                self.db,
                                connection_id=conn.id,
                                calendar_id=write_cal_id,
                                session_id=sess.id,
                            )
                        )
                        same_cal_link.google_event_id = event_id
                        same_cal_link.sync_state = "pending"
                        same_cal_link.desired_schedule_revision = sess.schedule_revision
                        same_cal_link.updated_at = now_utc
                        same_cal_link.revision += 1

                        await _cancel_failed_conflict_jobs_for_link(same_cal_link.id)

                        key_prefix = f"bf:{sess.id.hex}:v{sess.schedule_revision}:r"
                        retry_seq = _next_retry_seq(key_prefix)
                        idem_key = f"{key_prefix}{retry_seq}"
                        existing_idem_keys.add(idem_key)

                        self.db.add(
                            CalendarSyncJob(
                                id=uuid4(),
                                user_id=uid,
                                connection_id=conn.id,
                                event_link_id=same_cal_link.id,
                                target_kind="session_event",
                                target_ref=str(sess.id),
                                operation=op,
                                target_schedule_revision=sess.schedule_revision,
                                expected_google_etag=expected_etag,
                                payload_snapshot=_build_payload(sess, step, task, event_id),
                                idempotency_key=idem_key,
                                job_state="queued",
                                attempt_count=0,
                            )
                        )
                        await self.db.flush()
                        enqueued += 1
                    else:
                        if not non_alias_current_links:
                            # Tôn trọng K19: nếu sự kiện ở đúng revision và đúng lịch đã bị xóa ngoài Google thì không tự tạo lại
                            already_deleted_ext = any(
                                (not lk.is_current)
                                and lk.google_calendar_id == write_cal_id
                                and lk.sync_state == "deleted_externally"
                                and lk.desired_schedule_revision == sess.schedule_revision
                                for lk in sess_links
                            )
                            if already_deleted_ext:
                                continue

                        # Đóng các link is_current cũ ở lịch khác (nếu user vừa đổi write_calendar_id)
                        for old_lk in non_alias_current_links:
                            old_lk.is_current = False
                            old_lk.desired_schedule_revision = sess.schedule_revision
                            old_lk.updated_at = now_utc
                            old_lk.revision += 1
                            await _cancel_failed_conflict_jobs_for_link(old_lk.id)
                            if existing_event_action != "keep" and old_lk.google_event_id:
                                old_lk.sync_state = "pending"
                                del_prefix = (
                                    f"bfdel:{sess.id.hex}:v{sess.schedule_revision}:"
                                    f"{old_lk.id.hex[:8]}:r"
                                )
                                del_seq = _next_retry_seq(del_prefix)
                                del_key = f"{del_prefix}{del_seq}"
                                existing_idem_keys.add(del_key)
                                self.db.add(
                                    CalendarSyncJob(
                                        id=uuid4(),
                                        user_id=uid,
                                        connection_id=old_lk.connection_id,
                                        event_link_id=old_lk.id,
                                        target_kind="session_event",
                                        target_ref=str(sess.id),
                                        operation="delete",
                                        target_schedule_revision=sess.schedule_revision,
                                        expected_google_etag=old_lk.google_etag,
                                        payload_snapshot={
                                            "id": old_lk.google_event_id,
                                            "google_calendar_id": old_lk.google_calendar_id,
                                        },
                                        idempotency_key=del_key,
                                        job_state="queued",
                                        attempt_count=0,
                                    )
                                )
                        await self.db.flush()

                        event_id = await next_session_google_event_id(
                            self.db,
                            connection_id=conn.id,
                            calendar_id=write_cal_id,
                            session_id=sess.id,
                        )
                        new_link = CalendarEventLink(
                            id=uuid4(),
                            user_id=uid,
                            session_id=sess.id,
                            connection_id=conn.id,
                            google_calendar_id=write_cal_id,
                            google_event_id=event_id,
                            google_etag=None,
                            desired_schedule_revision=sess.schedule_revision,
                            synced_schedule_revision=None,
                            sync_state="pending",
                            is_current=True,
                        )
                        self.db.add(new_link)
                        await self.db.flush()

                        key_prefix = f"bf:{sess.id.hex}:v{sess.schedule_revision}:r"
                        retry_seq = _next_retry_seq(key_prefix)
                        idem_key = f"{key_prefix}{retry_seq}"
                        existing_idem_keys.add(idem_key)

                        self.db.add(
                            CalendarSyncJob(
                                id=uuid4(),
                                user_id=uid,
                                connection_id=conn.id,
                                event_link_id=new_link.id,
                                target_kind="session_event",
                                target_ref=str(sess.id),
                                operation="create",
                                target_schedule_revision=sess.schedule_revision,
                                expected_google_etag=None,
                                payload_snapshot=_build_payload(sess, step, task, event_id),
                                idempotency_key=idem_key,
                                job_state="queued",
                                attempt_count=0,
                            )
                        )
                        await self.db.flush()
                        enqueued += 1
            except IntegrityError:
                logger.info(
                    "Skipped backfill IntegrityError for session %s on connection %s",
                    sess.id,
                    conn.id,
                )
                continue

        return enqueued

    async def reconcile_external_link_changes(
        self, user_id: str | UUID, connection_id: str | UUID
    ) -> dict[str, int]:
        """Đối soát thay đổi bên ngoài trên Google Calendar cho các CalendarEventLink hiện hành (A22.3 / K19 / K20)."""
        from app.services.planning.calendar_ingestion import normalize_google_event

        conn = await self.get_connection_by_id(user_id, connection_id)
        if not conn:
            raise CalendarClientError("Không tìm thấy kết nối lịch.", status_code=404)

        if conn.connection_state == "disconnected":
            return {
                "links_checked": 0,
                "links_deleted_externally": 0,
                "links_diverged": 0,
            }

        active_links = (
            await self.db.scalars(
                select(CalendarEventLink).where(
                    CalendarEventLink.user_id == conn.user_id,
                    CalendarEventLink.connection_id == conn.id,
                    CalendarEventLink.is_current.is_(True),
                    CalendarEventLink.google_event_id.is_not(None),
                )
            )
        ).all()
        if not active_links:
            return {
                "links_checked": 0,
                "links_deleted_externally": 0,
                "links_diverged": 0,
            }

        link_ids = [lk.id for lk in active_links]
        conn_id = conn.id
        conn_user_id = conn.user_id

        access_token = await self.get_valid_access_token(conn)

        active_links = (
            await self.db.scalars(
                select(CalendarEventLink).where(
                    CalendarEventLink.user_id == conn_user_id,
                    CalendarEventLink.connection_id == conn_id,
                    CalendarEventLink.id.in_(link_ids),
                    CalendarEventLink.is_current.is_(True),
                )
            )
        ).all()

        pending_job_link_ids = set(
            (
                await self.db.scalars(
                    select(CalendarSyncJob.event_link_id).where(
                        CalendarSyncJob.user_id == conn_user_id,
                        CalendarSyncJob.connection_id == conn_id,
                        CalendarSyncJob.event_link_id.in_(link_ids),
                        CalendarSyncJob.job_state.in_(("queued", "running", "retry")),
                    )
                )
            ).all()
        )

        links_checked = 0
        links_deleted_externally = 0
        links_diverged = 0

        for link in active_links:
            if not link.google_event_id:
                continue
            links_checked += 1
            try:
                remote_event = await self.client.get_event(
                    access_token, link.google_calendar_id, str(link.google_event_id)
                )
            except CalendarAuthError:
                await self.db.rollback()
                await self.mark_connection_needs_reconnect(conn_id)
                raise
            now_utc = datetime.now(UTC)

            if (
                remote_event is None
                or str(remote_event.get("status", "")).lower() == "cancelled"
            ):
                if link.id not in pending_job_link_ids:
                    link.sync_state = "deleted_externally"
                    link.is_current = False
                    link.updated_at = now_utc
                    links_deleted_externally += 1
                continue

            sess = await self.db.get(Session, link.session_id)
            norm = normalize_google_event(
                remote_event, str(conn_id), link.google_calendar_id
            )
            time_drifted = False
            if sess is not None and norm is not None:
                sess_start = _ensure_utc(sess.scheduled_start)
                sess_end = _ensure_utc(sess.scheduled_end)
                rem_start = _ensure_utc(norm.start_at)
                rem_end = _ensure_utc(norm.end_at)
                if (
                    abs((rem_start - sess_start).total_seconds()) > 1
                    or abs((rem_end - sess_end).total_seconds()) > 1
                ):
                    time_drifted = True

            remote_etag = remote_event.get("etag")
            etag_drifted = bool(
                link.google_etag is not None
                and remote_etag is not None
                and str(remote_etag) != str(link.google_etag)
            )

            if (time_drifted or etag_drifted) and link.id not in pending_job_link_ids:
                link.sync_state = "diverged"
                link.updated_at = now_utc
                links_diverged += 1

        await self.db.commit()
        return {
            "links_checked": links_checked,
            "links_deleted_externally": links_deleted_externally,
            "links_diverged": links_diverged,
        }

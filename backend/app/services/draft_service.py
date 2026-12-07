"""Facade tương thích ngược cho PlanningDraft UF1; mã nguồn chi tiết nằm trong `app.services.draft`."""

from __future__ import annotations

from datetime import datetime as datetime

from app.schemas.common import TimeConstraint as TimeConstraint
from app.schemas.draft import PlanningDraft as PlanningDraft
from app.services.ai_service import ai_service as ai_service
from app.services.command_service import lock_owner as lock_owner
from app.services.draft.analyzer import (
    _INFLIGHT_ANALYZE_LOCKS as _INFLIGHT_ANALYZE_LOCKS,
)
from app.services.draft.analyzer import (
    _analyze_draft_impl as _analyze_draft_impl,
)
from app.services.draft.analyzer import (
    _AnalyzeFlightLock as _AnalyzeFlightLock,
)
from app.services.draft.analyzer import (
    analyze_draft as analyze_draft,
)
from app.services.draft.availability_merge import (
    _availability_proposal as _availability_proposal,
)
from app.services.draft.availability_merge import (
    _effective_time_dates as _effective_time_dates,
)
from app.services.draft.availability_merge import (
    _format_availability_for_review as _format_availability_for_review,
)
from app.services.draft.availability_merge import (
    _item_dates as _item_dates,
)
from app.services.draft.availability_merge import (
    _merge_free_windows as _merge_free_windows,
)
from app.services.draft.availability_merge import (
    _summary_availability as _summary_availability,
)
from app.services.draft.crud import (
    confirm_draft_summary as confirm_draft_summary,
)
from app.services.draft.crud import (
    create_draft as create_draft,
)
from app.services.draft.crud import (
    delete_draft as delete_draft,
)
from app.services.draft.crud import (
    get_draft_by_id as get_draft_by_id,
)
from app.services.draft.crud import (
    list_drafts as list_drafts,
)
from app.services.draft.crud import (
    patch_draft as patch_draft,
)
from app.services.draft.evaluation import (
    _assert_draft_not_confirmed as _assert_draft_not_confirmed,
)
from app.services.draft.evaluation import (
    _build_initial_summary as _build_initial_summary,
)
from app.services.draft.evaluation import (
    _evaluate_summary_for_user as _evaluate_summary_for_user,
)
from app.services.draft.evaluation import (
    _evaluate_summary_issues as _evaluate_summary_issues,
)
from app.services.draft.issue_dedup import (
    _canonical_uf1_issue_field_path as _canonical_uf1_issue_field_path,
)
from app.services.draft.issue_dedup import (
    _is_availability_clarification_issue as _is_availability_clarification_issue,
)
from app.services.draft.issue_dedup import (
    _summary_change_canonical_root as _summary_change_canonical_root,
)
from app.services.draft.persistence import (
    _build_seed_draft as _build_seed_draft,
)
from app.services.draft.persistence import (
    _fallback_notice as _fallback_notice,
)
from app.services.draft.persistence import (
    _persist_draft_to_db as _persist_draft_to_db,
)
from app.services.draft.persistence import (
    _restore_summary as _restore_summary,
)
from app.services.draft.persistence import (
    _row_to_schema as _row_to_schema,
)
from app.services.draft.persistence import (
    _serialize_summary_payload as _serialize_summary_payload,
)
from app.services.draft.persistence import (
    _validate_source_thought as _validate_source_thought,
)
from app.services.draft.persistence import (
    ensure_dev_seed_in_db as ensure_dev_seed_in_db,
)
from app.services.draft.persistence import (
    get_user_availability as get_user_availability,
)
from app.services.draft.persistence import (
    resolve_draft_uuid as resolve_draft_uuid,
)
from app.services.draft.persistence import (
    resolve_user_uuid as resolve_user_uuid,
)
from app.services.draft.sanitization import (
    _UF1_KEEP_CURRENT_RE as _UF1_KEEP_CURRENT_RE,
)
from app.services.draft.sanitization import (
    _UF1_SCOPE_ALT_DELIVERABLE_RE as _UF1_SCOPE_ALT_DELIVERABLE_RE,
)
from app.services.draft.sanitization import (
    _UF1_SCOPE_UNDECIDED_RE as _UF1_SCOPE_UNDECIDED_RE,
)
from app.services.draft.sanitization import (
    _detect_zone2_deadline_confirmation_issue as _detect_zone2_deadline_confirmation_issue,
)
from app.services.draft.sanitization import (
    _extract_explicit_duration_minutes as _extract_explicit_duration_minutes,
)
from app.services.draft.sanitization import (
    _has_explicit_deadline_marker as _has_explicit_deadline_marker,
)
from app.services.draft.sanitization import (
    _uf1_requested_edits as _uf1_requested_edits,
)
from app.services.draft.sanitization import (
    _user_accepts_review_proposal as _user_accepts_review_proposal,
)
from app.services.draft.sanitization import (
    _user_requests_default_availability as _user_requests_default_availability,
)

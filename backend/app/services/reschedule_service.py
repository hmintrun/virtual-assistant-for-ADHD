"""Facade tương thích ngược cho Reschedule UF6; mã nguồn chi tiết nằm trong `app.services.reschedule`."""

from __future__ import annotations

from datetime import datetime as datetime

from app.services.ai_service import ai_service as ai_service
from app.services.reschedule.approval import (
    _next_session_google_event_id as _next_session_google_event_id,
)
from app.services.reschedule.approval import (
    approve_proposal as approve_proposal,
)
from app.services.reschedule.availability import (
    _compute_db_source_revisions as _compute_db_source_revisions,
)
from app.services.reschedule.availability import (
    _current_utc_now as _current_utc_now,
)
from app.services.reschedule.availability import (
    _get_current_schedule_revision as _get_current_schedule_revision,
)
from app.services.reschedule.availability import (
    _load_google_busy_items as _load_google_busy_items,
)
from app.services.reschedule.constants import (
    START_GRACE_SECONDS as START_GRACE_SECONDS,
)
from app.services.reschedule.constants import (
    FeasibilityData as FeasibilityData,
)
from app.services.reschedule.constants import (
    GenerationTier as GenerationTier,
)
from app.services.reschedule.constants import (
    SourceRevisions as SourceRevisions,
)
from app.services.reschedule.context import (
    _compute_max_extension_without_borrow as _compute_max_extension_without_borrow,
)
from app.services.reschedule.context import (
    get_upcoming_schedule_context as get_upcoming_schedule_context,
)
from app.services.reschedule.empathy import (
    _UF6_REASON_MAP as _UF6_REASON_MAP,
)
from app.services.reschedule.empathy import (
    _call_uf6_explanation_and_tier as _call_uf6_explanation_and_tier,
)
from app.services.reschedule.empathy import (
    _generate_uf6_explanation_and_tier as _generate_uf6_explanation_and_tier,
)
from app.services.reschedule.empathy import (
    _has_schedule_diff as _has_schedule_diff,
)
from app.services.reschedule.lifecycle import (
    create_proposal as create_proposal,
)
from app.services.reschedule.lifecycle import (
    get_current_proposal as get_current_proposal,
)
from app.services.reschedule.lifecycle import (
    get_proposal_detail as get_proposal_detail,
)
from app.services.reschedule.lifecycle import (
    rebuild_proposal as rebuild_proposal,
)
from app.services.reschedule.lifecycle import (
    reject_proposal as reject_proposal,
)
from app.services.reschedule.planner import (
    _build_normal_proposal_plan as _build_normal_proposal_plan,
)
from app.services.reschedule.settings_bridge import (
    compute_settings_change_revisions as compute_settings_change_revisions,
)
from app.services.reschedule.settings_bridge import (
    create_settings_change_proposal as create_settings_change_proposal,
)
from app.services.reschedule.settings_bridge import (
    generate_settings_change_empathy as generate_settings_change_empathy,
)
from app.services.reschedule.settings_bridge import (
    preview_settings_change_context as preview_settings_change_context,
)
from app.services.reschedule.settings_bridge import (
    sync_active_steps_buffer_multiplier as sync_active_steps_buffer_multiplier,
)
from app.services.reschedule.staleness import (
    _evaluate_proposal_staleness as _evaluate_proposal_staleness,
)

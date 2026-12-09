"""Facade tương thích ngược cho Planning UF2; mã nguồn chi tiết nằm trong `app.services.plan`."""

from __future__ import annotations

from datetime import datetime as datetime

from app.services.ai_service import ai_service as ai_service
from app.services.plan.candidate_edits import (
    patch_candidate as patch_candidate,
)
from app.services.plan.candidate_edits import (
    undo_candidate_edit as undo_candidate_edit,
)
from app.services.plan.candidates import (
    _concrete_issues as _concrete_issues,
)
from app.services.plan.candidates import (
    _read_candidate as _read_candidate,
)
from app.services.plan.candidates import (
    _review_feasibility as _review_feasibility,
)
from app.services.plan.candidates import (
    apply_candidate_deadline as apply_candidate_deadline,
)
from app.services.plan.candidates import (
    create_candidate as create_candidate,
)
from app.services.plan.candidates import (
    get_candidate_by_id as get_candidate_by_id,
)
from app.services.plan.confirm import confirm_candidate as confirm_candidate
from app.services.plan.contexts import _sources as _sources
from app.services.plan.contexts import (
    create_planning_context as create_planning_context,
)
from app.services.plan.contexts import (
    get_planning_context as get_planning_context,
)
from app.services.plan.enrichment import (
    _enrich_candidate_sessions as _enrich_candidate_sessions,
)
from app.services.plan.enrichment import (
    _fallback_continuation_micro as _fallback_continuation_micro,
)
from app.services.plan.enrichment import (
    build_calendar_event_text as build_calendar_event_text,
)
from app.services.plan.helpers import (
    PlanningSources as PlanningSources,
)
from app.services.plan.helpers import (
    _horizon as _horizon,
)
from app.services.plan.helpers import (
    get_preferences as get_preferences,
)
from app.services.plan.tasks_schedule import (
    _calendar_state as _calendar_state,
)
from app.services.plan.tasks_schedule import (
    delete_task as delete_task,
)
from app.services.plan.tasks_schedule import (
    get_command_result as get_command_result,
)
from app.services.plan.tasks_schedule import (
    get_schedule as get_schedule,
)
from app.services.plan.tasks_schedule import (
    get_task_by_id as get_task_by_id,
)
from app.services.plan.tasks_schedule import (
    list_tasks as list_tasks,
)
from app.services.plan.tasks_schedule import (
    update_task_metadata as update_task_metadata,
)

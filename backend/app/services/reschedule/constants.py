"""Các hằng số và alias schema dùng chung trong package reschedule UF6."""

from __future__ import annotations

import logging

from app.schemas.reschedule import (
    ProposalFeasibilityData,
    ProposalGenerationTier,
    ProposalScheduleVersionData,
    ProposalSessionData,
    ProposalSourceRevisions,
)

logger = logging.getLogger(__name__)

STANDARD_INTER_SESSION_GAP_SECONDS = 900
TERMINAL_PARENT_STATUSES = ("completed", "skipped", "cancelled")
SourceRevisions = ProposalSourceRevisions
FeasibilityData = ProposalFeasibilityData
GenerationTier = ProposalGenerationTier

ScheduleVersionData = ProposalScheduleVersionData
SessionData = ProposalSessionData

IMMEDIATE_CONTINUATION_GAP_SECONDS = 120
MAX_BORROW_BREAK_SECONDS = 120
MIN_BORROWED_GAP_SECONDS = STANDARD_INTER_SESSION_GAP_SECONDS - MAX_BORROW_BREAK_SECONDS  # 780s
START_GRACE_SECONDS = 900

_TERMINAL_OR_ARCHIVED_STATUSES = ("completed", "skipped", "cancelled", "archived")

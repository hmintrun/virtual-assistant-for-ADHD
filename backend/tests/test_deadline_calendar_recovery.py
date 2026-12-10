from datetime import UTC, datetime, time, timedelta
from unittest.mock import AsyncMock

import pytest
from sqlalchemy.ext.asyncio import AsyncSession

from app.schemas.availability import DraftAvailability, WeeklyRule
from app.schemas.calendar import CalendarContext, CalendarEvent, CalendarSource
from app.schemas.common import SourceRevisions, TimeInterval
from app.schemas.planning import (
    CandidateStep,
    CandidateVerificationScope,
    FeasibilityReport,
    PlanCandidate,
)
from app.schemas.settings import UserPreference
from app.services.plan import candidates
from app.services.plan.helpers import PlanningSources
from app.services.planning.calendar_ingestion import CalendarIngestionResult


@pytest.mark.asyncio
@pytest.mark.parametrize("calendar_result", ["exception", "degraded", "busy", "clear"])
async def test_deadline_suggestion_requires_calendar_coverage(monkeypatch, calendar_result):
    start = datetime(2026, 11, 2, 8, tzinfo=UTC)
    horizon = TimeInterval(start_at=start, end_at=start + timedelta(hours=1))
    revisions = SourceRevisions(preferences=1, schedule=0)
    calendar = CalendarSource(connection_id="connection", google_calendar_id="primary")
    context = CalendarContext(
        context_id="context",
        revision=1,
        selected_calendar_sources=[calendar],
        query_start_end=horizon,
        fetched_at=start,
        sync_state="valid",
        coverage_state="complete",
    )
    source = PlanningSources(
        availability=DraftAvailability(
            timezone="UTC",
            weekly_rules=[
                WeeklyRule(weekday=weekday, start_local=time(8), end_local=time(9))
                for weekday in range(1, 8)
            ],
        ),
        preferences=UserPreference(
            revision=1,
            effective_revision=1,
            work_interval_seconds=1500,
            rest_interval_seconds=300,
            micro_task_seconds=120,
            reminder_offsets=[900],
            buffer_multiplier=1.2,
            reminder_style="gentle",
        ),
        context=context,
        revisions=revisions,
        fixed_sessions=[],
    )
    keys = ["first", "second"]
    steps = [
        CandidateStep(
            client_step_key=key,
            title=key,
            expected_output="Done",
            order_index=index,
            estimated_base_seconds=seconds,
            remaining_base_seconds=seconds,
            buffer_multiplier=1.2,
            estimate_source="manual",
            status="planned",
        )
        for index, (key, seconds) in enumerate(zip(keys, [1200, 3600], strict=True))
    ]
    candidate = PlanCandidate(
        candidate_id="candidate",
        draft_id="draft",
        source_summary_revision=1,
        source_planning_input_revision=1,
        review_revision=1,
        steps=steps,
        sessions=[],
        planning_horizon=horizon,
        source_revisions=revisions,
        min_inter_session_gap_seconds=900,
        feasibility=FeasibilityReport(
            status="infeasible",
            verification_scope=CandidateVerificationScope(
                client_step_keys=keys, planning_horizon=horizon
            ),
            fully_scheduled=False,
            deficit_seconds=3600,
            earliest_feasible_end_at=start + timedelta(days=2),
        ),
        stale=False,
    )

    query_ends = []

    async def ingest(*args, query_start, query_end, **kwargs):
        query_ends.append(query_end)
        if calendar_result == "exception":
            raise RuntimeError("Calendar unavailable")
        if calendar_result == "degraded":
            return CalendarIngestionResult([], [], [], "degraded")
        if calendar_result == "busy":
            event = CalendarEvent(
                connection_id=calendar.connection_id,
                google_calendar_id=calendar.google_calendar_id,
                google_event_id="blocking-event",
                start_at=query_start,
                end_at=query_end,
            )
            return CalendarIngestionResult([event], [], [], "complete")
        return CalendarIngestionResult([], [], [], "complete")

    monkeypatch.setattr(candidates, "ingest_calendar_sources", ingest)
    db = AsyncMock(spec=AsyncSession)
    result = await candidates._refine_recovery_with_extended_calendar(
        db=db,
        user_id="user",
        candidate=candidate,
        source=source,
        selected=keys,
        full_end=horizon.end_at,
        extra_requirements=None,
        allow_horizon_slice=True,
    )

    db.rollback.assert_awaited_once()
    deadline = result.feasibility.earliest_feasible_end_at
    if calendar_result == "clear":
        assert deadline is not None
        assert horizon.end_at < deadline <= query_ends[0]
    else:
        assert deadline is None

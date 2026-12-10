"""Regression tests for confirm_candidate with allow_partial=True vs False."""

from __future__ import annotations

import asyncio
import unittest
from datetime import UTC, datetime, timedelta

from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

from app.core.errors import AppError
from app.models import Base
from app.schemas.availability import DraftAvailability, WeeklyRule
from app.schemas.common import TimeConstraint
from app.schemas.draft import (
    ConfirmSummaryRequest,
    CreateDraftRequest,
    SummaryInput,
)
from app.schemas.planning import (
    ConfirmCandidateRequest,
    GenerateCandidateRequest,
    ManualStepInput,
)
from app.services import draft_service, plan_service


class TestConfirmPartialCandidate(unittest.TestCase):
    def test_infeasible_candidate_requires_allow_partial_to_confirm(self):
        async def _run():
            engine = create_async_engine("sqlite+aiosqlite:///:memory:")
            try:
                async with engine.begin() as conn:
                    await conn.run_sync(Base.metadata.create_all)
                factory = async_sessionmaker(engine, expire_on_commit=False)
                async with factory() as db:
                    await draft_service.ensure_dev_seed_in_db(db)

                start = datetime.now(UTC).replace(
                    hour=8, minute=0, second=0, microsecond=0
                ) + timedelta(days=1)
                # Only 1 hour free on the first day before deadline, while 2 steps need > 1h.
                payload = CreateDraftRequest(
                    client_draft_id="partial_confirm_test",
                    input_source="text",
                    raw_input="Làm bài tập tổng hợp",
                    summary=SummaryInput(
                        title="Bài tập tổng hợp",
                        description="Làm 2 phần bài tập",
                        scope="2 phần",
                        time_constraint=TimeConstraint(
                            kind="deadline",
                            start_at=start,
                            deadline_at=start + timedelta(hours=1),
                            input_timezone="UTC",
                        ),
                        availability=DraftAvailability(
                            timezone="UTC",
                            weekly_rules=[
                                WeeklyRule(weekday=w, start_local="08:00", end_local="09:00")
                                for w in range(1, 8)
                            ],
                        ),
                    ),
                )
                async with factory() as db:
                    draft = await draft_service.create_draft(
                        user_id="user_a",
                        idempotency_key="draft_partial_1",
                        payload=payload,
                        db=db,
                    )
                async with factory() as db:
                    confirmed_summary = await draft_service.confirm_draft_summary(
                        user_id="user_a",
                        draft_id=draft.draft_id,
                        idempotency_key="summary_partial_1",
                        payload=ConfirmSummaryRequest(
                            expected_summary_revision=draft.summary_revision
                        ),
                        db=db,
                    )
                async with factory() as db:
                    cand = await plan_service.create_candidate(
                        user_id="user_a",
                        draft_id=draft.draft_id,
                        idempotency_key="cand_partial_1",
                        payload=GenerateCandidateRequest(
                            source_summary_revision=confirmed_summary.summary_revision,
                            source_planning_input_revision=confirmed_summary.planning_input_revision,
                            manual_steps=[
                                ManualStepInput(
                                    order_index=0,
                                    title="Phần 1",
                                    expected_output="Xong phần 1",
                                    estimated_base_seconds=1200,
                                ),
                                ManualStepInput(
                                    order_index=1,
                                    title="Phần 2",
                                    expected_output="Xong phần 2",
                                    estimated_base_seconds=3600,
                                ),
                            ],
                        ),
                        db=db,
                    )
                self.assertEqual(cand.feasibility.status, "infeasible")
                self.assertFalse(cand.feasibility.fully_scheduled)
                self.assertGreaterEqual(len(cand.sessions), 1)

                # Default allow_partial=False must still reject infeasible candidates.
                async with factory() as db:
                    with self.assertRaises(AppError) as ctx:
                        await plan_service.confirm_candidate(
                            user_id="user_a",
                            candidate_id=cand.candidate_id,
                            idempotency_key="conf_partial_reject",
                            payload=ConfirmCandidateRequest(
                                expected_review_revision=cand.review_revision,
                                expected_summary_revision=cand.source_summary_revision,
                                expected_planning_input_revision=cand.source_planning_input_revision,
                                expected_source_revisions=cand.source_revisions,
                            ),
                            db=db,
                        )
                self.assertEqual(ctx.exception.code, "PLAN_NOT_CONFIRMABLE")

                # Explicit allow_partial=True confirms the scheduled sessions cleanly.
                async with factory() as db:
                    confirmed = await plan_service.confirm_candidate(
                        user_id="user_a",
                        candidate_id=cand.candidate_id,
                        idempotency_key="conf_partial_accept",
                        payload=ConfirmCandidateRequest(
                            expected_review_revision=cand.review_revision,
                            expected_summary_revision=cand.source_summary_revision,
                            expected_planning_input_revision=cand.source_planning_input_revision,
                            expected_source_revisions=cand.source_revisions,
                            allow_partial=True,
                        ),
                        db=db,
                    )
                self.assertEqual(confirmed.app_save_state, "saved")
                self.assertEqual(confirmed.task.decomposition_state, "partial")
                self.assertEqual(len(confirmed.task.sessions), len(cand.sessions))
            finally:
                await engine.dispose()

        asyncio.run(_run())

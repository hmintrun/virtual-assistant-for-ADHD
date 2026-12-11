"""Persist estimation snapshots for FB22."""

import sqlalchemy as sa
from alembic import op

revision = "20261212_01"
down_revision = "20261211_01"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for table in ("steps", "adaptation_suggestions"):
        op.add_column(table, sa.Column("estimation_basis", sa.JSON(), nullable=True))


def downgrade() -> None:
    for table in ("adaptation_suggestions", "steps"):
        op.drop_column(table, "estimation_basis")

"""Add thought_audio_blobs table for server-side raw audio storage and retention index (Issue #95).

Revision ID: 20261211_01
Revises: 20261124_01
"""

import sqlalchemy as sa
from alembic import op

revision = "20261211_01"
down_revision = "20261124_01"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "thought_audio_blobs",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("revision", sa.Integer(), nullable=False, server_default="1"),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("thought_id", sa.Uuid(), nullable=False),
        sa.Column("content_type", sa.String(length=64), nullable=False),
        sa.Column("byte_size", sa.Integer(), nullable=False),
        sa.Column("sha256", sa.String(length=64), nullable=False),
        sa.Column("data", sa.LargeBinary(), nullable=False),
        sa.CheckConstraint(
            "byte_size > 0 AND byte_size <= 10485760",
            name="ck_thought_audio_blobs_audio_blob_size_limit",
        ),
        sa.ForeignKeyConstraint(
            ["thought_id"],
            ["thoughts.id"],
            name="fk_thought_audio_blobs_thought_id_thoughts",
            ondelete="CASCADE",
        ),
        sa.ForeignKeyConstraint(
            ["thought_id", "user_id"],
            ["thoughts.id", "thoughts.user_id"],
            name="fk_thought_audio_blobs_thought_id_owner",
            ondelete="RESTRICT",
        ),
        sa.ForeignKeyConstraint(
            ["user_id"],
            ["users.id"],
            name="fk_thought_audio_blobs_user_id_users",
            ondelete="RESTRICT",
        ),
        sa.PrimaryKeyConstraint("id", name="pk_thought_audio_blobs"),
        sa.UniqueConstraint("id", "user_id", name="uq_thought_audio_blobs_id_user"),
        sa.UniqueConstraint("thought_id", name="uq_thought_audio_blobs_thought_id"),
    )
    op.create_index(
        "ix_thought_audio_blobs_user_id",
        "thought_audio_blobs",
        ["user_id"],
        unique=False,
    )
    op.create_index(
        "ix_thought_audio_blobs_thought_id",
        "thought_audio_blobs",
        ["thought_id"],
        unique=False,
    )
    op.create_index(
        "ix_thoughts_retention_expires_at",
        "thoughts",
        ["retention_expires_at"],
        unique=False,
    )


def downgrade() -> None:
    op.drop_index("ix_thoughts_retention_expires_at", table_name="thoughts")
    op.drop_index("ix_thought_audio_blobs_thought_id", table_name="thought_audio_blobs")
    op.drop_index("ix_thought_audio_blobs_user_id", table_name="thought_audio_blobs")
    op.drop_table("thought_audio_blobs")

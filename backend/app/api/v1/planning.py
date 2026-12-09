# Router cho nhóm API lập kế hoạch UF2 (Dòng 9, 10, 11, 12 trên API Sheet: Candidates & Confirm)
from typing import Annotated

from fastapi import APIRouter, Header, Path

from app.api.deps import CurrentUserDep, DbSessionDep
from app.schemas.common import SuccessEnvelope, build_response_meta
from app.schemas.planning import (
    ApplyDeadlineSuggestionRequest,
    ConfirmCandidateRequest,
    ConfirmCandidateResult,
    GenerateCandidateRequest,
    PlanCandidate,
    UndoCandidateRequest,
    UpdateCandidateRequest,
)
from app.services import plan_service

router = APIRouter(tags=["planning"])


@router.post(
    "/drafts/{draft_id}/candidates",
    status_code=201,
    response_model=SuccessEnvelope[PlanCandidate],
)
async def create_candidate(
    draft_id: Annotated[
        str,
        Path(
            min_length=1,
            description="Mã bản nháp đã xác nhận UF1 để tạo phương án lịch UF2 (ví dụ: draft_025)",
        ),
    ],
    payload: GenerateCandidateRequest,
    idempotency_key: Annotated[
        str,
        Header(
            alias="Idempotency-Key",
            min_length=1,
            description="Mã chống gửi lặp cho lệnh tạo Candidate (ví dụ: lenh_9_1)",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[PlanCandidate]:
    """Dòng 9 trên API Sheet: Tạo phương án từ nháp đã xác nhận; AI chia bước hoặc user gửi manual_steps (UF2)."""
    candidate = await plan_service.create_candidate(
        user_id=current_user.user_id,
        db=db,
        draft_id=draft_id,
        idempotency_key=idempotency_key,
        payload=payload,
    )
    return SuccessEnvelope(
        data=candidate,
        meta=build_response_meta(),
    )


@router.get(
    "/candidates/{candidate_id}",
    response_model=SuccessEnvelope[PlanCandidate],
)
async def get_candidate(
    candidate_id: Annotated[
        str,
        Path(
            min_length=1,
            description="Mã phương án lịch cần mở lại (ví dụ: candidate_1)",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[PlanCandidate]:
    """Dòng 10 trên API Sheet: Xem phương án chia bước và xếp lịch chưa duyệt (UF2)."""
    candidate = await plan_service.get_candidate_by_id(
        user_id=current_user.user_id,
        db=db,
        candidate_id=candidate_id,
    )
    return SuccessEnvelope(
        data=candidate,
        meta=build_response_meta(),
    )


@router.patch(
    "/candidates/{candidate_id}",
    response_model=SuccessEnvelope[PlanCandidate],
)
async def patch_candidate(
    candidate_id: Annotated[
        str,
        Path(
            min_length=1,
            description="Mã phương án lịch cần chỉnh sửa (ví dụ: candidate_1)",
        ),
    ],
    payload: UpdateCandidateRequest,
    idempotency_key: Annotated[
        str,
        Header(
            alias="Idempotency-Key",
            min_length=1,
            description="Mã chống gửi lặp cho lệnh sửa Candidate (ví dụ: lenh_11_1)",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[PlanCandidate]:
    """Dòng 11 trên API Sheet: Sửa bằng edits theo client keys hoặc user_instruction; cùng kiểm nguồn và lịch (UF2)."""
    candidate = await plan_service.patch_candidate(
        user_id=current_user.user_id,
        db=db,
        candidate_id=candidate_id,
        idempotency_key=idempotency_key,
        payload=payload,
    )
    return SuccessEnvelope(
        data=candidate,
        meta=build_response_meta(),
    )


@router.post(
    "/candidates/{candidate_id}/confirm",
    status_code=201,
    response_model=SuccessEnvelope[ConfirmCandidateResult],
)
async def confirm_candidate(
    candidate_id: Annotated[
        str,
        Path(
            min_length=1,
            description="Mã phương án lịch cần duyệt và lưu chính thức (ví dụ: candidate_1)",
        ),
    ],
    payload: ConfirmCandidateRequest,
    idempotency_key: Annotated[
        str,
        Header(
            alias="Idempotency-Key",
            min_length=1,
            description="Mã chống gửi lặp cho lệnh duyệt kế hoạch UF2 (ví dụ: lenh_confirm_1)",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[ConfirmCandidateResult]:
    """Dòng 12 trên API Sheet: Duyệt và lưu kế hoạch chính thức nguyên tử (UF2)."""
    result = await plan_service.confirm_candidate(
        user_id=current_user.user_id,
        db=db,
        candidate_id=candidate_id,
        idempotency_key=idempotency_key,
        payload=payload,
    )
    return SuccessEnvelope(
        data=result,
        meta=build_response_meta(),
    )


@router.post(
    "/candidates/{candidate_id}/undo",
    response_model=SuccessEnvelope[PlanCandidate],
)
async def undo_candidate(
    candidate_id: Annotated[
        str,
        Path(
            min_length=1,
            description="Mã phương án lịch cần hoàn tác chỉnh sửa gần nhất (UF2).",
        ),
    ],
    payload: UndoCandidateRequest,
    idempotency_key: Annotated[
        str,
        Header(
            alias="Idempotency-Key",
            min_length=1,
            description="Mã chống gửi lặp cho lệnh hoàn tác Candidate.",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[PlanCandidate]:
    """Hoàn tác 1 bước chỉnh sửa gần nhất trên Candidate trước khi Confirm (UF2)."""
    candidate = await plan_service.undo_candidate_edit(
        user_id=current_user.user_id,
        db=db,
        candidate_id=candidate_id,
        idempotency_key=idempotency_key,
        payload=payload,
    )
    return SuccessEnvelope(
        data=candidate,
        meta=build_response_meta(),
    )


@router.post(
    "/candidates/{candidate_id}/apply-deadline",
    response_model=SuccessEnvelope[PlanCandidate],
)
async def apply_candidate_deadline(
    candidate_id: Annotated[
        str,
        Path(
            min_length=1,
            description="Mã phương án lịch cần áp dụng mốc hạn chót khả thi đề xuất (UF2).",
        ),
    ],
    payload: ApplyDeadlineSuggestionRequest,
    idempotency_key: Annotated[
        str,
        Header(
            alias="Idempotency-Key",
            min_length=1,
            description="Mã chống gửi lặp cho lệnh áp dụng hạn chót đề xuất.",
        ),
    ],
    current_user: CurrentUserDep,
    db: DbSessionDep,
) -> SuccessEnvelope[PlanCandidate]:
    """Áp dụng hạn chót khả thi đề xuất, giữ nguyên bước đã chia và tính lại lịch tức thì (UF2)."""
    candidate = await plan_service.apply_candidate_deadline(
        user_id=current_user.user_id,
        db=db,
        candidate_id=candidate_id,
        idempotency_key=idempotency_key,
        payload=payload,
    )
    return SuccessEnvelope(
        data=candidate,
        meta=build_response_meta(),
    )

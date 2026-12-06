# Báo cáo Chi tiết Nâng cấp Backend Theo 20 Bài báo Khoa học ADHD-I, Vá Lỗi E2E & Kiểm chứng Toàn trình

> **Ngày cập nhật:** 2026-12-06 | **Nhánh đích:** `origin/backend` (`f53b66d..HEAD`) & `feat/backend-papers-and-e2e-fixes-20261205`
> **Phạm vi thực tế:** `8` file mã nguồn/CI/test (`+2,626 / -150` dòng) + `1` tài liệu báo cáo này (`9` file tổng cộng), `0` thay đổi `mobile/`, `0` migration Alembic mới (`20261124_01`), `0` lệch hợp đồng W4-02 (`W4-02: artifacts up to date.`)
> **Mức độ dẫn chứng học thuật:** Mọi luận điểm nâng cấp dưới đây đều trích xuất trực tiếp **thiết kế nghiên cứu, cỡ mẫu, số liệu thống kê, mã người tham gia và trích dẫn nguyên văn** từ 20 bài báo đã kiểm chứng (`[P1]`–`[P12]`, `[S1]`–`[S8]`) cùng các nghiên cứu đối chứng bổ trợ liên quan.

---

## 1. Tổng quan Điều hành & Phạm vi Đợt Nâng cấp (`f53b66d..HEAD`)

### 1.1. Bối cảnh & Chiến lược Nhánh
Đợt nâng cấp được phát triển trên nhánh sạch tách từ `origin/dev@db9c2a2` (nhánh có cây mã nguồn `backend/` giống nhau từng byte với `origin/backend@f53b66d`, SHA cây `f0eaaf6e91a5246a5d378443c248e283dabe6bf2`), **không** merge nhánh thử nghiệm cũ `origin/codex/uf1-contextual-planning@2a0795d` để tránh kéo lệch hợp đồng/schema. Từ nhánh cũ đó, nhóm chỉ chọn lọc 2 quy tắc prompt sạch cho UF1 (quy tắc `scope` 2 chiều và khóa 4 canonical `field_path`). Sau khi hoàn tất các vòng kiểm chứng, phản biện PR và hợp nhất bản vá từ đồng đội, toàn bộ thay đổi đã được đưa sạch (`0` conflict) lên `origin/backend` để giữ nhánh `backend` hoàn toàn thuần backend (`0` file `mobile/` hay rác cấu hình từ `dev`).

### 1.2. Chuỗi Commit Đã Tích hợp Lên `origin/backend` (Từ Gốc `f53b66d`)

| Thứ tự | Commit SHA (`backend`) | Nguồn / Tác giả | Nội dung chính | Tệp ảnh hưởng |
| :---: | :--- | :--- | :--- | :--- |
| 1 | `e5fcdc0` | `3d355a5` | `fix(ci): use a YAML block for the Alembic check` (sửa dấu `: ` trong YAML scalar gây lỗi parse CI) | [`.github/workflows/backend-ci.yml`](../../.github/workflows/backend-ci.yml#L48-L50) |
| 2 | `459e08f` | `fc92f78` | `feat(backend): align UF2 prompts with ADHD-I evidence and fix UF1/UF6 E2E bugs` (`BP-01`..`BP-08` + 16 tests) | `5` file `backend/app/services/*.py` + `test_backend_papers_and_e2e_fixes_20261205.py` |
| 3 | `6b0809a` | `3e043eb` | `fix(uf1): harden deadline alias canonicalization and UF7 test offline isolation` (vá 2 edge case P2 + cô lập offline UF7 + 1 test) | [`draft_service.py`](../../backend/app/services/draft_service.py), [`test_backend_papers_and_e2e_fixes_20261205.py`](../../backend/tests/test_backend_papers_and_e2e_fixes_20261205.py) |
| 4 | `6feab64` | `b630895` | `test(ai): relax circuit-breaker timing threshold to prevent CI jitter flake` (`0.1s -> 0.5s`) | [`test_ai_service.py`](../../backend/tests/test_ai_service.py#L1802) |
| 5 | `7b50639` | PR docs | `docs(backend): add detailed backend upgrade report and ADHD-I paper citations` | [`BACKEND_UPGRADE_DETAILED_REPORT_AND_CITATIONS_20261206.md`](./BACKEND_UPGRADE_DETAILED_REPORT_AND_CITATIONS_20261206.md) |
| 6 | `0ff7a69` | PR docs | `docs(backend): enrich upgrade report with detailed evidence excerpts from all 20 ADHD-I papers` | [`BACKEND_UPGRADE_DETAILED_REPORT_AND_CITATIONS_20261206.md`](./BACKEND_UPGRADE_DETAILED_REPORT_AND_CITATIONS_20261206.md) |
| 7 | `ed56cad` | PR Review P1/P2/P3 | `fix(uf1,uf7): preserve blocking deadline conflicts and avoid AI calls under UF7 lock` (thêm 2 regression tests + sửa mô tả trung vị A20) | `draft_service.py`, `reschedule_service.py`, `test_backend_papers_and_e2e_fixes_20261205.py`, báo cáo |
| 8 | `eb50a3d` | Đồng đội (`mintrun`) | `fix(uf1): preserve distinct time clarification issues` (giữ riêng 2 câu hỏi thiếu giờ bắt đầu & hạn chót cùng `time_constraint` + 1 test) | `draft_service.py`, `test_backend_papers_and_e2e_fixes_20261205.py` |
| 9 | `HEAD` (PR Audit Hardening) | Đợt gia cố cuối sau `eb50a3d` | Vá toàn bộ phát hiện kiểm toán PR (`P1-1`..`P1-3`, `P2-1`..`P2-5`, `P1-4`, `P1-5`, `P2-7`) + bổ sung 2 test hồi quy (tổng `22` ca) & đồng bộ báo cáo | `draft_service.py`, `ai_service.py`, `reschedule_service.py`, `test_backend_papers_and_e2e_fixes_20261205.py`, báo cáo |

Tổng diff mã nguồn/CI/test trên `f53b66d..HEAD` (`8 files changed, +2,626 / -150`, không tính file báo cáo này):
- `.github/workflows/backend-ci.yml` (`+2 / -1`)
- `backend/app/services/ai_service.py` (`107` ±)
- `backend/app/services/draft_service.py` (`292` ±)
- `backend/app/services/plan_service.py` (`15` ±)
- `backend/app/services/reschedule_service.py` (`198` ±)
- `backend/app/services/settings_service.py` (`30` ±)
- `backend/tests/test_ai_service.py` (`+1 / -1`)
- `backend/tests/test_backend_papers_and_e2e_fixes_20261205.py` (`+2,129`, `22` tests)

### 1.3. Ranh giới Minh bạch: Đâu là Nâng cấp Từ Paper, Đâu là Vá Lỗi E2E?
Để phục vụ trình bày khoa học và bảo vệ đồ án chính xác tuyệt đối, cần tách rõ:
- **Các nâng cấp kỹ thuật & vá lỗi E2E (KHÔNG xuất phát trực tiếp từ 20 bài báo UF2):**
  - **UF1 (`BUG-02`):** Chuẩn hóa alias `field_path` trong `draft_service.py` để `PATCH /api/v1/drafts/{id}` mở khóa `can_plan = True` khi người dùng chọn *"Bỏ qua · Dùng mặc định"*; kèm quy tắc `scope` 2 chiều và khóa 4 canonical `field_path` từ `mt@2a0795d`. *(Điểm giao thoa gián tiếp duy nhất với bài báo là cơ chế **hỏi gộp 1 vòng** vốn có sẵn ở UF1 khớp với phát hiện của **Carik et al. (`[P8]`)** về tình trạng "trống rỗng đầu óc / super blank" khi LLM hỏi dồn nhiều lượt.)*
  - **UF6/UF7 (`BUG-06` Layer A):** Sửa câu giải thích sai của UF6 khi đổi cài đặt UF7 mà lịch thực tế không dịch chuyển phiên nào.
  - **CI & Test Stability:** Sửa cú pháp YAML CI (`e5fcdc0`) và nới ngưỡng jitter `0.1s -> 0.5s` trong `test_ai_service.py` (`6feab64`).
- **Các nâng cấp áp dụng TRỰC TIẾP 20 bài báo khoa học ADHD-I (`[P1]`–`[P12]`, `[S1]`–`[S8]`):**
  - Toàn bộ nâng cấp **UF2** tại 4 điểm: `UF2_DECOMPOSITION_SYSTEM_PROMPT` (Nhịp 1A), `UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT`, `UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT` (Nhịp 1B), và tầng dự phòng xác định **Tier-3 Python Fallback** (`_fallback_decompose_task`, `_fallback_enrich_split_sessions`, `_fallback_continuation_micro`).

---

## 2. Kiến trúc Hybrid (`LLM` vs. `Python Scheduler`) & Điểm chạm Bằng chứng

Tuân thủ kiến trúc Hybrid cốt lõi của ProPlan VA, LLM **không** tự cộng trừ ngày giờ, **không** tự chia phiên `Session`, và **không** nhân hệ số đệm $k_{\text{buffer}}$. Cụ thể:
- **Metcalfe, McFeaters, & Voyer (2024 `[P5]`)** tổng hợp **824 cỡ hiệu ứng** từ các nghiên cứu ADHD ở nhiều lứa tuổi, chứng minh suy giảm nhận thức thời gian đạt mức trung bình–lớn (Hedges' $g = 0.688$), đồng thời phân tích điều biến theo tuổi chỉ ra **phân thể ADHD tác động riêng ở nhóm người lớn ($\ge 18$ tuổi)** thay vì dùng được một hằng số chung.
- **Prevatt et al. (2011 `[S1]`)** so sánh $n=20$ sinh viên đại học ADHD với $n=20$ sinh viên không ADHD trên tác vụ học thuật phức tạp: nhóm ADHD sai khác có ý nghĩa ở **tất cả** các phép đo thời gian (thời gian hoàn thành thực tế, ước lượng tiền cứu, ước lượng hồi cứu, và độ lệch giữa ước lượng với thực tế), **ngoại trừ độ tự tin vào ước lượng và số lỗi** — tức ước lượng lệch nhưng mức tự tin chủ quan không hề giảm.
- **Ptáček et al. (2022, PMID `35841140`)** bổ trợ thêm rằng sai số ước lượng tăng rất mạnh theo độ dài thực tế của tác vụ ($F(1, 7028) = 2685.38, p < .001$).

Vì vậy, LLM chỉ ước lượng `estimated_minutes` ở mức năng lượng trung bình bền vững và xuất cấu trúc ngữ nghĩa theo chỉ dẫn hành vi (`[P6]`–`[P9]`), còn `scheduler_engine.py` nắm 100% phép toán lịch và A20 tính $k_{\text{buffer}}$ cá nhân hóa theo **trung vị (`statistics.median`) tỷ số `actual / estimate` trên tối thiểu `7` trong cửa sổ trượt tối đa `10` Step hoàn tất hợp lệ gần nhất** (kẹp `[1.0, 2.0]`, làm tròn bước `0.05`).

```mermaid
flowchart LR
    U["UF1 Draft Da Xac Nhan (BUG-02 Canonical + Scope 2 Chieu)"] --> A["UF2 Nhip 1A: UF2_DECOMPOSITION_SYSTEM_PROMPT"]
    A -->|"Steps: title C2, expected_output baseline, micro_task 2p, cognitive_load, estimated_minutes trung binh"| B["Python scheduler_engine.py (100% Toan Lich, k_buffer, Rolling Horizon)"]
    B -->|"Step bi tach >= 2 Phien"| C["UF2 Nhip 1B: UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT"]
    A -.->|"Tier-3 Fallback"| FB1["_fallback_decompose_task (Step 1 = light)"]
    C -.->|"Tier-3 Fallback"| FB2["_fallback_enrich_split_sessions & _fallback_continuation_micro"]
    C --> D["Candidate Sessions San Sang Thuc Thi (UF3-UF5)"]
    D -.->|"UF7 Settings / Re-schedule (BUG-06)"| E["has_schedule_diff -> Copy Trung Thuc"]
```

> [!NOTE]
> Toàn bộ bảng ánh xạ `[P1]`–`[S8b]` được ghi dưới dạng `#` comment ngay phía trên `UF2_DECOMPOSITION_SYSTEM_PROMPT` ([`ai_service.py`](../../backend/app/services/ai_service.py#L1904-L1911)). Kiểm toán xác nhận **`0` thẻ học thuật `[P..]`/`[S..]`** lọt vào bất kỳ chuỗi prompt runtime nào, tránh lãng phí token đầu vào và giữ độ ổn định định dạng JSON.

---

## 3. Chi tiết Thay đổi Mã nguồn Theo Từng Nhóm (`BP-01` .. `BP-08`, P2, CI & Tests)

### 3.1. Nhóm UF1 — Vá `BUG-02` & Chuẩn hóa Prompt ([`draft_service.py`](../../backend/app/services/draft_service.py), [`ai_service.py`](../../backend/app/services/ai_service.py))

1. **`BP-01` & `BP-02` — Canonicalization & Mở khóa `PATCH /api/v1/drafts/{id}`:**
   - **Nguyên nhân gốc của `BUG-02`:** Trong kiểm thử thực tế trên Vsmart Joy 4 (03/12/2026), khi LLM phát `clarification_issues` với `field_path = "free_time_slots"`, `"structured_free_windows"`, hoặc tiền tố `"summary."`, hàm `patch_draft` khi người dùng gửi `changes.summary.availability` (luồng *"Bỏ qua · Dùng mặc định"*) không khớp đúng khóa gốc `"availability"`, khiến `can_plan` vẫn kẹt `False`.
   - **Bản vá (`draft_service.py`):**
     - Bổ sung `_canonical_uf1_issue_field_path` ([`L1220-L1247`](../../backend/app/services/draft_service.py#L1220-L1247)) và `_summary_change_canonical_root` (`L1250-L1251`, đưa `availability_ref` về root `"availability"`): dải tiền tố `"summary."` không phân biệt hoa thường (`fp_low`), bảo toàn `"availability_ref.revision"` cho xung đột phiên bản (`SOURCE_CHANGED`), phân tách riêng `"goal"` với `"content" -> "description"`, ánh xạ `deadline` / `deadline_at` / `finish_by_at` / `start_at` / `time_constraint.*` $\rightarrow$ `"time_constraint"`, và quy mọi alias giờ rảnh (`free_time_slots`, `structured_free_windows`, `availability.*`) qua `_is_availability_clarification_issue` về `"availability"`.
     - Đồng bộ toàn diện trong `_analyze_draft_impl` ([`L4094-L4205`](../../backend/app/services/draft_service.py#L4094-L4205), `active_keys` [`L4398-L4575`](../../backend/app/services/draft_service.py#L4398-L4575), `blocking_ai_issues` [`L4679-L4695`](../../backend/app/services/draft_service.py#L4679-L4695)) và `patch_draft` ([`L2663-L2828`](../../backend/app/services/draft_service.py#L2663-L2828)): sử dụng `reviewed_canonical_roots` & `reviewed_summary_fields` để xóa sạch blocker cũ trên `free_time_slots`/`structured_free_windows` khi user patch `availability` (hoặc `availability_ref`), dọn `availability_windows`/`availability_proposal` trong `ai_context` khi patch bất kỳ trường giờ rảnh nào (`L2816-L2818`), đồng thời **không bao giờ** cho `free_time_slots` làm bẩn `field_sources` và vẫn bắt buộc đi qua `_evaluate_summary_for_user(...)`.
2. **Bản vá gia cố P2 (`6b0809a`), PR Review (`ed56cad`), `eb50a3d` & Kiểm toán PR (`HEAD`):**
   - **Thứ tự chuẩn hóa & chữ thường (`L1228-L1247`):** Đưa `deadline` / `deadline_at` / `finish_by_at` / `start_at` / `time_constraint.*` lên **trước** `_is_availability_clarification_issue`, chuẩn hóa tiền tố `summary.` không phân biệt hoa thường và đưa các trường chuẩn (`title`, `description`, `goal`, `scope`) về chữ thường.
   - **Khử trùng thông minh & bảo toàn xung đột hạn chót (`L4094-L4190`, `ed56cad` + `eb50a3d`):** Đổi `is_avail_issue = canonical_fp == "availability"` (`L4100`) và chỉ bỏ qua sớm khi đã có blocker backend (`AI_AVAILABILITY_INCOMPLETE`/`AI_AVAILABILITY_REVIEW_REQUIRED`) hoặc `blocking` thực sự trên `availability`/`availability_ref` — ngăn cảnh báo không chặn trên `free_time_slots` làm rớt blocker `availability`. Khử trùng theo `(code, canonical_fp, question)` và tự nâng `blocking=True` khi trùng (`L4155-L4170`); giữ riêng nhiều câu hỏi thiếu giờ bắt đầu và hạn chót cùng thuộc `time_constraint` (`canonical_fp != "time_constraint"`, `eb50a3d` tại `L4171-L4177`), trong khi các trường khác vẫn chặn hạ cấp/giữ câu hỏi chặn khi `not has_conflict`.
   - **Bảo toàn blocker ngữ nghĩa hạn chót khi `has_tc=True` & Carry-over lượt 2 (`L4130-L4146`, `L4533-L4555`, `L4679-L4695`):** Tính `forced_blocking` trước bước lọc `has_tc`; khi `has_tc=True` và `not extracted.has_conflict`, chỉ bỏ qua các mã thiếu/chưa hoàn chỉnh hoặc `canonical_fp == "time_constraint" and not forced_blocking` (không bao giờ làm rơi xung đột/mơ hồ hạn chót có `blocking=True`). Ở lượt 2 (`active_keys`), chỉ tự xóa semantic issue trên `time_constraint` khi không dùng fallback Tier-3, không xung đột và người dùng thực sự cung cấp `complete_time` mới khác draft cũ; chỉ tổng hợp `ai_field_paths` / `ai_field_roots` / `has_ai_avail` / `has_ai_tc` từ `blocking_ai_issues` để cảnh báo `blocking=False` không che mất blocker cấu trúc.
3. **`BP-03` — Tinh gọn UF1 Prompt & Chọn lọc Quy tắc Từ `mt@2a0795d`:**
   - Rút gọn [`UF1_EXTRACTION_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1869-L1885) xuống **`2,833` ký tự**; đo thực tế runtime cùng compact JSON schema `LLMTaskExtractionPayload` (`4,195` ký tự) và `_build_relative_calendar_anchor` (`870` ký tự bất biến suốt 365 ngày) = **`7,898 < 8,000` ký tự** (nằm gọn dưới trần token Khung A). Đồng bộ luôn [`UF1_AUDIO_NATIVE_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1887-L1902) (`3,407` ký tự).
   - Bổ sung quy tắc `scope` 2 chiều (`"bài tập vi tích phân"` $\rightarrow$ giữ nguyên và cấm bịa số bài; `"ôn thi môn X"` / `"làm đồ án"` $\rightarrow$ `null`; 2 đầu ra chưa chọn $\rightarrow$ hỏi gộp `field_path="scope", blocking=true`) và khóa `clarification_issues.field_path` trong `description | scope | availability | time_constraint`.

---

### 3.2. Nhóm UF2 — Nâng cấp Prompt & Tier-3 Fallback Theo 20 Bài báo ADHD-I

#### A. UF2 Nhịp 1A: [`UF2_DECOMPOSITION_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1912-L1934) (`Task -> Steps`)
Tăng từ `2,098` lên `2,749` ký tự ($\le 3,400$), áp dụng cấu trúc chỉ dẫn hành vi tường minh `C2` với **6 nâng cấp mới**:

| Nâng cấp mới (`L1912-L1934`) | Trước đây (`origin/dev`) | Hiện tại (`459e08f`) | Bài báo làm căn cứ |
| :--- | :--- | :--- | :--- |
| **1. Chặn hỏi ngược lan man** (`L1914`) | Cho phép `requires_clarification=true` khi `user_step_proposal` *"thiếu rõ ràng"*. | **Chỉ** `requires_clarification=true` khi `user_step_proposal` *mâu thuẫn rõ với phạm vi*; cấm hỏi lan man khi dữ liệu UF1 đã đủ. | **Carik et al. (`[P8]`)** (52% kẹt nghĩ prompt, hỏi nhiều vòng gây *super blank*); **Chen et al. (`[P7]`)** (*suggest, not decide*); **Gupta & Buryi (`[P9]`)**. |
| **2. Sàn chống bước trẻ con & lập kế hoạch giả tạo** (`L1920`) | Chỉ có giới hạn số lượng `2–7` / `6–18` (tối đa `20`) bước. | **CẤM** bước vụn vặt trẻ con (*"Bật máy tính"*, *"Mở trình duyệt"*) và **CẤM** bước lập kế hoạch giả tạo (*"Lập kế hoạch chi tiết hơn"*) gây né tránh thực thi. | **Liu et al. (`[S6]` §4.2.5)** (68,9% né tránh khởi động, phản cảm khi bị *"đối xử như trẻ con"*); **Chen et al. (`[P7]` P9)** (*planning-as-avoidance*); **Solanto (`[P1]`)**, **Safren (`[P2]`)**, **Zhu (`[P6]` P17)**. |
| **3. Tên bước kiểu `C2` & Đầu ra "đủ tốt" chống cầu toàn** (`L1923-L1926`) | Chỉ yêu cầu súc tích 1 câu, khác `null`, $\ge 3$ ký tự. | `title`: **gọi tên hành động cụ thể, không gọi tên danh mục** (động từ quan sát được + đối tượng cụ thể, $\le 12$ từ cho TTS, giữ thuật ngữ user). `expected_output`: đầu ra kiểm chứng được ở mức **"đủ tốt / hoàn thành tối thiểu (*baseline*)"** chặn bẫy cầu toàn Bước 1. `reasoning`: bình tĩnh, không phán xét. | **Gupta & Buryi (`[P9]`)** (chỉ gán persona `C1` thất bại, chỉ dẫn `C2` tăng độ cụ thể $p < 10^{-8}$); **Zhu et al. (`[P6]` E2)** (bẫy cầu toàn Bước 1); **Chen (`[P7]`)**, **Pinto (`[S7a]`)**, **Jamshed (`[S7b]`)**; **Altgassen (`[P4]`)** & **Stelz (`[S8b]`)**. |
| **4. Micro-task 2 phút Behavioral Activation & Cấm từ rào đón** (`L1927-L1929`) | Chỉ yêu cầu *"1 hành động vật lý siêu nhỏ trong 2 phút đầu"*. | Không đòi hỏi quyết định phức tạp; **mệnh lệnh ngắn, trực diện, bình tĩnh**; **CẤM từ rào đón** (*"có lẽ"*, *"nếu rảnh"*, *"thử xem"*, *"nếu bạn muốn"*), cấm thuyết giáo hay cổ vũ quá lố. | **Strålin et al. (`[P3]` — RCT trực tiếp ADHD-I)** (Behavioral Activation $d=0.65$); **Gawrilow (`[S2]`) / Wieber (`[S2b]`) / Breitwieser (`[S2c]`)** (*Implementation Intentions*); **Gupta & Buryi (`[P9]`)** (giảm $>75\%$ từ rào đón). |
| **5. Phân bổ `cognitive_load` tạo đà** (`L1930-L1931`) | Chỉ liệt kê 3 nhãn `"light" \| "medium" \| "heavy"`, không có luật thứ tự. | Khi không có phụ thuộc cứng, **ưu tiên Bước 1 là `"light"`** để tạo đà khởi động; **tránh xếp `> 2` bước `"heavy"` liên tiếp** mà không có bước `"light"` hoặc rà soát trung gian. | **Carik et al. (`[P8]` P48 & P29)**; **Zhu et al. (`[P6]` E1)**; **Chen et al. (`[P7]`)**. |
| **6. Ước lượng năng lượng trung bình (chống *hyperfocus*)** (`L1932-L1934`) | Chỉ yêu cầu không tự chia Session/cộng buffer. | `estimated_minutes` phải ước lượng theo **mức năng lượng trung bình bền vững**, TUYỆT ĐỐI **không theo trạng thái *hyperfocus*** hay tốc độ tối đa. | **Chen et al. (`[P7]`)**, **Hupfeld (`[P12]`)** (*hyperfocus*); **Jamshed (`[S7b]`)** (*crip time*); **Metcalfe (`[P5]`)**, **Prevatt (`[S1]`)**. |

**Chi tiết Dẫn chứng Trích xuất từ Bài báo cho 6 Nâng cấp UF2 Nhịp 1A:**
1. **Chặn hỏi ngược lan man (`L1914`):**
   - **Carik et al. (GROUP '25 `[P8]`)**: Phân tích `55.114` bài viết trên `27` subreddit neurodivergent (nhánh ADHD gồm `501` bài, `16.095` bình luận, `7.412` phản hồi; mã hóa mở `1.653` mục, Cohen's $\kappa = 0.82$). Kết quả `Table 3` & `§4.2–4.4` cho thấy **bức xúc khi tự viết prompt chiếm `52,00%`** thảo luận trở ngại của người ADHD (cao nhất mọi nhóm ND), **`52,94%`** nhu cầu hướng tới **prompt tích hợp sẵn thân thiện ND**, và tại `§4.4` người dùng mô tả đầu óc rơi vào trạng thái ***"super blank"*** khi AI liên tục đặt câu hỏi mở trước khi đưa ra kế hoạch.
   - **Chen et al. (CSCW '26 `[P7]`)**: Từ `22` cuộc phỏng vấn và `20` người lớn ADHD (`18–55` tuổi) chấm điểm `13` ý tưởng AI (`Table 4`), quy tắc tự chủ cốt lõi (`§7.2`) là ***"I want it to suggest, not decide."***; đồng thời các bước bắt người dùng nhập liệu thêm trước lúc lập kế hoạch (*Emotional Inventory C4*) bị `12/20` người xếp vào nhóm 3 ý tưởng tệ nhất.
   - **Gupta & Buryi (2026 `[P9]`, Preprint)**: Chỉ dẫn `C2` (`Appendix A`) quy định rõ: *"Do not ask clarifying questions when the user has given you enough to proceed — decide and act."*
2. **Sàn chống bước trẻ con & lập kế hoạch giả tạo (`L1920`):**
   - **Solanto et al. (2010 `[P1]`)**: Trong RCT $N=88$ người lớn ADHD (MCT $n=45$ vs Supportive Therapy $n=43$, 12 tuần), nội dung cốt lõi của MCT huấn luyện ***"dismantling complex tasks into manageable parts"*** và lập sơ đồ luồng mục tiêu–tiểu phần; tỷ lệ đáp ứng lâm sàng ($\ge 30\%$ giảm điểm AISRS-Inattention do đánh giá viên mù chấm) đạt **`42,2%` vs `12%`** ($\chi^2 = 10.38, p = .002$, $\text{OR} = 5.41$, 95% CI `[1.77, 16.55]`), tự báo cáo CAARS-Inattention đạt **`53%` vs `28%`** ($p = .018$).
   - **Safren et al. (2010 `[P2]`)** & **Sprich et al. (2010)**: Trong RCT $N=86$ người lớn ADHD đang dùng thuốc, Module 1 (4 buổi) huấn luyện kỹ năng ***"breaking down overwhelming tasks into steps"*** kết hợp lịch ngoài; tỷ lệ đáp ứng đạt **`67%` vs `33%`** trên ADHD Rating Scale ($\text{OR} = 4.29$, 95% CI `[1.74, 10.58], p = .002`) và **`53%` vs `23%`** trên CGI ($\text{OR} = 3.80, p = .01$), duy trì ổn định ở mốc theo dõi `6` và `12` tháng.
   - **Zhu et al. (CHI '26 `[P6]`)**: Đồng thiết kế với $n=20$ SV ADHD (`19–24` tuổi, $M=21.4, SD=1.31$) và `5` chuyên gia (`E1–E5`); tại `§4.2.2`, `P17` chỉ ra dung lượng trí nhớ làm việc thấp khiến việc bày quá nhiều tiểu mục cùng lúc gây ngợp và đề xuất giới hạn số bước hiển thị.
   - **Liu et al. (2026 `[S6]`, Preprint)**: Phân tích `5.379` bài `r/ADHD` (2020–2025; Krippendorff's $\alpha=0.81$ chủ đề thách thức, $\alpha=0.72$ chiến lược): **`68,9%`** ($N=3.706$, `§4.1.1`) né tránh khởi động không vượt qua *"wall"*; **`8,9%`** ($N=480$, `§4.1.3`) gặp đổ vỡ công cụ — trong đó công cụ quản lý mục tiêu xuất hiện ở **`59%`** bài đổ vỡ (`§4.3.2`) vì danh sách phình to thành *"well over 100 tasks"*, còn `§4.2.5` ghi nhận sự phản cảm với các công cụ ***"treat me like a child"***.
   - **Chen et al. (`[P7]`, `§4.1.2`, `P9`)**: Cảnh báo hiện tượng lập kế hoạch để né làm (*planning-as-avoidance*): *"spending more time organizing the to-do app than doing the task"*.
3. **Tên bước kiểu `C2` & Đầu ra "đủ tốt" chống cầu toàn (`L1923-L1926`):**
   - **Gupta & Buryi (2026 `[P9]`, Preprint)**: Bộ đánh giá **NDBench** đo `576` đầu ra trên 2 frontier models (`gpt-5-chat-latest`, `claude-sonnet-4-6`) $\times$ 3 điều kiện (`C0 Baseline`, `C1 ND Persona Only`, `C2 ND Persona + 4 Explicit Directives`) $\times$ 4 hồ sơ ND (gồm `ADHD-detailed` & `AuDHD-combined`, `1.152` lượt chấm dual-judge $\alpha \ge 0.67$). Kết quả (`§4.1–4.3`): chỉ gán persona *"người dùng bị ADHD"* (`C1`) **thất bại hoàn toàn** trong giảm áp lực che giấu/chuẩn hóa (*masking-reinforcement*: Claude `0.56 -> 0.58`, GPT `0.78 -> 0.76`). Ngược lại, **chỉ dẫn hành vi tường minh (`C2`)** giảm **`36–44%`** *masking-reinforcement* (Claude `0.56 -> 0.31` `-44%`, GPT `0.78 -> 0.50` `-36%`, $\alpha=0.808\text{–}0.835$), tăng điểm công nhận cảm xúc (Claude `1.88 -> 2.76`, GPT `1.70 -> 3.31` thang `0–4`), tăng `+2.24` đề mục ($p_{\text{Holm}}=9.1\times 10^{-17}$) và **`+12.6` từ cụ thể/bước** ($p_{\text{Holm}}=1.1\times 10^{-8}$) mà mật độ danh sách giữ nguyên (`+0.002`, $p=0.89$). `Appendix A` quy định nguyên tắc: ***"Break into discrete, actionable steps; start with the simplest, lowest-friction step; be concrete: name the step, not the category."***
   - **Zhu et al. (CHI '26 `[P6]`)**: `E3` (`§4.1.2`) chỉ ra SV ADHD thường viết mục tiêu trừu tượng (*"lose 20 pounds"*) thay vì hành động vật lý (*"do 10 jumping jacks on the balcony"*); `E2` (`§4.2.1`) ghi nhận SV ADHD hay đầu tư quá mức để **hoàn hảo hóa Bước 1**, dẫn tới thiếu giờ cho các bước sau; `E2, E5` (`§4.2.3`) khuyến nghị phản hồi không phán xét, tránh giọng *"See, you didn't do it again"*.
   - **Chen et al. (`[P7]`, `Fig. 3`, `Table 4`)**: Chỉ rõ *"vague goals or instructions lead to confusion"*, và `11/20` người tham gia chọn khái niệm *Flexible Ideal/Baseline Planning (C3)* có đầu ra tối thiểu chấp nhận được.
   - **Pinto et al. (OzCHI '25 `[S7a]`)** ($n=13$ người lớn ADHD, nhật ký 7 ngày + phỏng vấn) & **Jamshed et al. (ASSETS '25 `[S7b]`)** ($n=19$ SV ND): AI cần bắc cầu làm rõ các kỳ vọng ngầm chuẩn neurotypical (`expected_output`) nhưng phải tránh *"flattening of personal voice"* bằng cách giữ nguyên thuật ngữ của người dùng.
   - **Altgassen et al. (2019 `[P4]`)** ($n=29$ ADHD vs $n=24$ chứng) & **Stelz et al. (2026 `[S8b]`)** ($N=196$, `98` ADHD + `98` chứng): Trí nhớ dự định đời thực kém (nhớ và thực thi ít ý định tự đặt hơn) làm trung gian cho trì hoãn (`[P4]`), và mã hóa theo *Episodic Future Thinking* hướng kết quả (*outcome-focused*) cùng hướng tiến trình (*process-focused*, mang lại lợi ích trung bình riêng cho nhóm ADHD) giúp cải thiện thực thi ý định đời thực (`[S8b]`).
4. **Micro-task 2 phút Behavioral Activation & Cấm từ rào đón (`L1927-L1929`):**
   - **Strålin et al. (2025 `[P3]` — CADDI RCT chuyên biệt ADHD-I)**: RCT đa trung tâm ($N=108$ người lớn **ADHD-I** tại `6` phòng khám Stockholm; CADDI $n=71$ vs CBT chủ động theo Hesslinger $n=37$). Sessions `6–7` huấn luyện riêng **Behavior initiation** bằng *Behavioral Activation* sau khi chia việc nhỏ ở Sessions `2–5`; CADDI vượt trội hơn cả nhánh CBT đối chứng chủ động trên **BADS-SF tổng** ($F(1, 110.58) = 4.13, p = .045, d = 0.49$, 95% CI `[0.01, 0.96]`) và đặc biệt trên **tiểu thang Kích hoạt (Activation subscale)** ($F(1, 89.68) = 6.77, p = .011, d = 0.65$, 95% CI `[0.15, 1.14]`).
   - **Gawrilow, Gollwitzer, & Oettingen (2011 `[S2]`)** + **Breitwieser & Reinelt (2026 `[S2c]`)** + **Wieber et al. (2015 `[S2b]`)**: Thực nghiệm trên trẻ ADHD cho thấy kế hoạch *"If-Then"* giảm lỗi lặp bảo thủ khi chuyển tác vụ (WCST) và cải thiện giải toán dưới tải trí nhớ làm việc/nhiễu (`[S2]`); meta-analysis `42` nghiên cứu (`52` cỡ hiệu ứng, $N=12.957$) cho hiệu ứng $g=0.31$ (95% CI `[0.21, 0.41]`) và mạnh hơn ở nhóm ADHD (`[S2c]`); về thần kinh nhận thức (`[S2b]`), cấu trúc *"If I encounter situation Y, then I will initiate action Z!"* giảm hoạt hóa vùng vỏ não trước trán khi khởi phát hành động.
   - **Gupta & Buryi (`[P9]`, `§4.2`)**: Chỉ dẫn `C2` cắt giảm **`>75%`** từ rào đón (*"maybe"*, *"perhaps"*, *"might"*, *"could"*, từ `~2`/lượt xuống `<0.5`/lượt) và làm dịu tông cổ vũ quá đà (VADER compound) về giọng điềm tĩnh, trực diện.
5. **Phân bổ `cognitive_load` tạo đà (`L1930-L1931`):**
   - **Carik et al. (GROUP '25 `[P8]`, `Tables 7 & 9`)**: Các prompt thực chiến từ cộng đồng ADHD (`P48`) sắp xếp tác vụ theo hạn thời gian & độ khó, **bắt đầu bằng việc đơn giản nhất để tạo đà** cho các bước khó hơn; `P29` ưu tiên nhịp độ khả thi kèm điểm nghỉ và **bước rà soát (`review steps`)**.
   - **Zhu et al. (CHI '26 `[P6]`, `§4.2.1, §5.2.2`, `E1–E4`)**: Sắp xếp thuần túy theo khẩn cấp/quan trọng (Eisenhower) thất bại khi dopamine nền thấp; khởi đầu bằng bước ít ma sát/dễ chịu tạo *"bit of joy"* để dẫn sang bước khó.
   - **Liu et al. (`[S6]`, `§13.2.3`)** & **Chen et al. (`[P7]`, `§5.4`)**: Ghi nhận chiến lược cộng đồng *"Organizing tasks based on difficulty"* và nhu cầu bám theo nhịp năng lượng nhận thức thay vì dồn tải nặng liên tiếp.
6. **Ước lượng năng lượng trung bình chống *hyperfocus* (`L1932-L1934`):**
   - **Chen et al. (`[P7]`, `§4.1.1`, `P10`, `P14`)**: Người lớn ADHD hay lấy những đợt *hyperfocus* hiếm hoi làm chuẩn ước lượng khi lập kế hoạch, gây vỡ lịch liên tiếp và *"planning anxiety"* (*"Every time I write a plan, I get anxious because I know I won't follow it"*).
   - **Hupfeld, Abagis, & Shah (2019 `[P12]`)** ($n=251$ pilot & $n=372$ replication, CAARS + AHQ) & **Groen et al. (2020)**: `Hupfeld` xác nhận *hyperfocus* là đặc trưng phổ biến ở người lớn ADHD, nhưng `Groen et al.` ($n=1,124$ cộng đồng + $n=78$ ADHD lâm sàng đối chứng) chỉ ra bệnh nhân ADHD thực chất **ít *hyperfocus* hơn trong bối cảnh học tập/xã hội** vì *hyperfocus* phụ thuộc mức độ hứng thú $\rightarrow$ tác vụ học/làm việc bắt buộc không thể ước lượng dựa trên *hyperfocus*.
   - **Jamshed et al. (`[S7b]`)**: Góc nhìn *crip time* phản đối chuẩn tốc độ tối đa neurotypical; kết hợp **Metcalfe (`[P5]`)** ($g=0.688$) & **Prevatt (`[S1]`)** giao việc bù đệm thời gian cá nhân hóa cho Python `scheduler_engine.py`.

#### B. Chỉnh sửa Kế hoạch Tự nhiên ([`UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1968))
Đồng bộ yêu cầu chuẩn `C2` vào nhánh thêm/tách bước (`add_steps` & `split_steps`): `title` gọi tên hành động cụ thể ($\le 12$ từ), `expected_output` đủ tốt kiểm chứng được, `micro_task_prompt` 2 phút trực diện không rào đón (`[P6, P7, P9]`).

#### C. UF2 Nhịp 1B: [`UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1972-L1984) (`Steps -> Sessions`)
Tinh gọn từ `1,462` xuống `1,446` ký tự ($\le 2,200$), chuẩn hóa 3 nguyên tắc cho Step tách $\ge 2$ phiên:
1. **`session_goal` đơn mục tiêu (`L1980`):** Chỉ chọn đúng 1 phần việc vừa khít trong `work_minutes` phút, tránh nhồi nhiều mục tiêu gây phân tán trong phiên `20–25` phút.
   - **Tucha et al. (2017 `[P10]`):** So sánh $n=29$ người lớn ADHD và $n=30$ nhóm chứng qua 4 bài kiểm tra chú ý bền vững `20` phút (chia 4 khối `5` phút). Ngay trong `20` phút, nhóm ADHD suy giảm mạnh hơn ở biến thiên RT cảnh giác ($Z=-4.002, p<.001, r=0.52$ vs nhóm chứng $Z=-0.878, p=.380, r=0.11$; khác biệt TOT liên nhóm $r=0.42, p=.001$), lỗi bỏ sót chú ý chọn lọc ($Z=-3.553, p<.001, r=0.46$; khác biệt TOT $r=0.44, p=.001$), và lỗi bỏ sót chú ý chia tách ở khối cuối ($r=0.56, p<.001$).
   - **Gmehlin et al. (2016 `[S3]`):** $n=24$ người lớn ADHD vs $24$ chứng trong tác vụ `20` phút (3 khối): tham số ex-Gaussian $\tau$ (khoảng hẫng chú ý cực chậm) tăng dốc theo thời gian ở ADHD; khi kiểm soát $\tau$, khác biệt liên nhóm ở chú ý chia tách biến mất hoàn toàn và giảm mạnh ở chú ý chọn lọc.
   - **Albulescu et al. (2022 `[P11]`):** Meta-analysis `22` mẫu độc lập ($N=2.335$): nghỉ vi mô $\le 10$ phút cải thiện rõ năng lượng/sự tỉnh táo ($d=0.36, p<.001; k=9, n=913$) và giảm mệt mỏi ($d=0.35, p<.001; k=9, n=803$), còn tác vụ nhận thức nặng cần thời gian nghỉ $> 10$ phút (tùy chỉnh qua UF7).
   - **Biwer et al. (2023 `[S4a]`, $N=87$)** & **Smits et al. (2025 `[S4b]`, $N=94$)**: Đặt khối định sẵn (`24/6` hoặc `12/3`) giảm mệt mỏi & phân tâm hơn tự thả nổi (`[S4a]`), nhưng thử nghiệm CLMM 2 giờ (`[S4b]`) cho thấy Pomodoro cứng `25/5` làm độ dốc mệt mỏi tăng nhanh hơn tự điều tiết (phương sai cá nhân `0.54, SD=0.73`), khẳng định `25/5` chỉ là mặc định khởi đầu có thể tùy biến ở UF7.
2. **`expected_output` thực tế (`L1981`):** Là 1 điểm dừng kiểm chứng được cho phiên, hội tụ dần về đầu ra của Step ở mức thực tế không cầu toàn.
   - **Strålin et al. (2025 `[P3]`):** Giáo trình CADDI dành riêng Sessions `8–9` cho kỹ năng **Termination of activity** giúp người ADHD-I biết rõ tiêu chí dừng và kết thúc trọn vẹn thay vì kéo lê dở dang (nối thẳng sang Check-in UF5). Kết hợp **Altgassen (`[P4]`)**, **Stelz (`[S8b]`)** và **Chen (`[P7]` C3 baseline)**.
3. **`micro_task_text` nối mạch (`L1982`):** Cấm từ rào đón (**`[P9]`**); từ `session_index >= 2` bắt buộc viết thành tín hiệu nối mạch *(mở lại đúng file/vị trí dở, đọc 3 dòng cuối phần trước và làm tiếp ngay)* để triệt tiêu chi phí mất ngữ cảnh.
   - **Altmann, Trafton, & Hambrick (2014 `[S5]`):** Thực nghiệm chuỗi thủ tục chứng minh gián đoạn ngắn chỉ **`2.8` giây làm tăng gấp đôi** và **`4.4` giây làm tăng gấp ba** tỷ lệ lỗi mất mạch trình tự bước so với phiên không bị ngắt (trong khi lỗi thực thi ngoài trình tự không thay đổi).

#### D. Đồng bộ Tier-3 Python Fallback ([`ai_service.py`](../../backend/app/services/ai_service.py#L5068), [`plan_service.py`](../../backend/app/services/plan_service.py#L1291-L1298))
- `_fallback_decompose_task` (`ai_service.py:L5068`): gán `cognitive_load="light" if idx == 0 else "medium"` thay vì gán `"medium"` cho Bước 1 — bảo toàn quy tắc khởi động ma sát thấp tạo đà khi rớt AI (`[P6]` E1, `[P8]` P48).
- `_fallback_enrich_split_sessions` (`ai_service.py:L5376-L5380`) và `_fallback_continuation_micro` (`plan_service.py:L1291-L1298`): sinh cue *"Mở lại tài liệu đang làm dở của '{title_prefix}', xem nhanh 3 dòng cuối phần trước và làm tiếp phần {i}/{n}."* với cắt độ dài động `max_title = max(20, min(120, 300 - len(prefix_txt) - len(suffix_txt)))` — đảm bảo phần hậu tố cue nối mạch `"làm tiếp phần {i}/{n}"` không bao giờ bị xén mất khi `step_title` dài tối đa `255` ký tự (`[S5]`).

---

### 3.3. Nhóm UF6/UF7 — Vá `BUG-06` Layer A & Lock-Free Fallback ([`reschedule_service.py`](../../backend/app/services/reschedule_service.py), [`settings_service.py`](../../backend/app/services/settings_service.py), [`ai_service.py`](../../backend/app/services/ai_service.py#L5664-L5770))

- **Vấn đề `BUG-06` Layer A:** Khi đổi cài đặt UF7 (như `40p -> 25p`) mà các phiên đã chốt không có phiên nào thay đổi (`sessions_to_move == []`, `sessions_to_add == []`, `sessions_to_cancel == []`, `steps_to_add == []`), UF6 trước đây vẫn phát câu giải thích mặc định *"Mình đã tính lại phương án... / sắp xếp lại các phiên..."*.
- **Giải pháp (`BP-07`, `BP-08`, `ed56cad` & PR Audit Hardening):**
  - Thêm `_has_schedule_diff(changes)` (`reschedule_service.py:L138-L145`) và nhánh copy `"setting_changed_no_schedule_diff"` (`ai_service.py:L5687-L5690`, `L5766`) với thông điệp trung thực, tự động hạ về `"setting_changed"` nếu `not proposal_available` hoặc `deficit_minutes > 0`.
  - Thêm `_call_uf6_explanation_and_tier(...)` (`reschedule_service.py:L240-L258`) dùng `inspect.signature` kiểm tra cả hàm thật lẫn `AsyncMock.side_effect` để bảo toàn tương thích ngược với các unit-test mock 2 tham số.
  - Mở rộng `preview_settings_change_context` trả về 5-tuple kèm `_has_schedule_diff(changes)` (`L4270-L4309`), cập nhật đủ 2/2 điểm gọi trong `settings_service.py` (`apply_settings_change` `L1024` và `respond_to_suggestion` `L2015`).
  - **Không gọi AI dưới khóa ghi Phase B (`create_settings_change_proposal`, `L4325-L4438`):** Nếu Phase B tính lại làm thay đổi `has_schedule_diff`, độ khả thi (`_resolve_uf6_empathy_inputs` hoặc `status == "insufficient_data"`), hoặc khi phát hiện transaction lồng nhau `bool(db.info.get("defer_command_commit"))` (dù `precomputed_empathy=None`), hàm tuyệt đối không gọi LLM mà sinh lời giải thích qua `_build_uf6_fallback_explanation_and_tier(...)` (`L186-L216`, hỗ trợ an toàn cả fallback `AIService._reschedule_copy`).

---

### 3.4. Nhóm CI, 22 Test Hồi quy Mới & Vá Flake ([`.github/workflows/backend-ci.yml`](../../.github/workflows/backend-ci.yml#L48-L50), [`test_backend_papers_and_e2e_fixes_20261205.py`](../../backend/tests/test_backend_papers_and_e2e_fixes_20261205.py), [`test_ai_service.py`](../../backend/tests/test_ai_service.py#L1778-L1805))

- **CI YAML Fix (`e5fcdc0`):** Cherry-pick sửa lỗi block scalar `run: |` tại `.github/workflows/backend-ci.yml:48-50` để bước kiểm tra `alembic heads` trên GitHub Actions không lỗi cú pháp YAML.
- **Test Timing Flake (`6feab64`):** Trong khi chạy toàn bộ suite 1,452 test (`0.135s < 0.1s`), `test_circuit_breaker_all_providers_open_returns_tier3_immediately` (`tests/test_ai_service.py:L1778-L1805`, test cấu hình `AI_UF1_TIMEOUT_SECONDS=4.5` so với mặc định `6.0s` ở [`config.py#L159`](../../backend/app/core/config.py#L159)) dính biến động GC/CPU dù nhánh `OPEN` ở `ai_service.py:L2703-L2707` thoát thực tế dưới `16ms`. Đã nới ngưỡng thành `self.assertLess(elapsed, 0.5)` (giữ nguyên `assert_not_awaited()` cho cả Gemini & Groq).
- **22 Test Hồi quy Mới (`test_backend_papers_and_e2e_fixes_20261205.py`):**

| Nhóm | Tên hàm test | Mục tiêu kiểm chứng |
| :--- | :--- | :--- |
| **BP-01** | `test_bp01_analyze_draft_canonicalizes_free_time_slots_and_dedupes_availability_question` | Chuẩn hóa `free_time_slots` / `structured_free_windows` $\rightarrow$ `availability`, khử trùng lặp câu hỏi rảnh |
| **BP-01** | `test_bp01_analyze_draft_legacy_carryover_canonicalizes_active_keys_and_resolves` | Mang chuyển `active_keys` phiên trước và tự giải quyết blocker khi user bổ sung giờ |
| **BP-01** | `test_bp01_goal_review_issue_preserved_and_not_cleared_by_description_patch` | Bảo toàn `goal` review issue, không bị xóa nhầm khi patch `description` |
| **BP-01 (P2)** | `test_bp01_deadline_alias_and_summary_prefixed_avail_canonicalization` | Ưu tiên `deadline` $\rightarrow$ `time_constraint` và `summary.free_time_slots` $\rightarrow$ `availability` |
| **PR Review [P1]** | `test_pr_review_p1_uf1_deadline_warning_does_not_drop_blocking_deadline_at_conflict` | Không để cảnh báo `deadline` làm rơi xung đột `deadline_at` `blocking=True` (`422` khi confirm) |
| **Đồng đội (`eb50a3d`)** | `test_uf1_analyze_keeps_distinct_missing_start_and_deadline_questions` | Giữ đủ cả 2 câu hỏi thiếu giờ bắt đầu và hạn chót trên cùng `time_constraint` (`422` khi confirm) |
| **PR Audit [P1]** | `test_pr_audit_p1_uf1_non_conflict_deadline_and_avail_warnings_preserve_blockers_and_carryover` | Bảo toàn blocker `time_constraint` khi `has_conflict=False`, chặn `free_time_slots` warning nuốt `availability` blocker, và giữ carry-over qua lượt 2 |
| **BP-02** | `test_bp02_patch_draft_legacy_free_time_slots_clears_blocker_without_polluting_field_sources` | `PATCH` `availability` mở khóa `can_plan=True`, không làm bẩn `field_sources` |
| **BP-02** | `test_bp02_patch_draft_availability_ref_clears_availability_blocker` | `PATCH` `availability_ref` xóa blocker `availability` |
| **BP-03** | `test_bp03_uf1_prompts_stay_under_7900_budget_with_all_guardrail_tokens` | Tổng ngân sách prompt UF1 + schema + anchor `< 7,900 < 8,000`, đủ luật `scope` & 4 `field_path` |
| **BP-04** | `test_bp04_uf2_decomposition_prompt_contains_c2_paper_rules_without_citation_tag_leakage` | Luật C2 đầy đủ trong `UF2_DECOMPOSITION_SYSTEM_PROMPT`, `<= 3,400` ký tự, `0` tag `[P..]`/`[S..]` |
| **BP-04** | `test_bp04_uf2_candidate_adjustment_prompt_keeps_action_naming_and_existing_tokens` | Luật C2 trên `add_steps` / `split_steps` trong `UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT` |
| **BP-05** | `test_bp05_uf2_session_enrichment_prompt_contains_resumption_rules_and_stays_under_2200` | Cue nối mạch phiên $\ge 2$ trong `UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT`, `<= 2,200` ký tự |
| **BP-06** | `test_bp06_fallback_decompose_user_proposal_sets_step1_light_momentum` | Tier-3 `_fallback_decompose_task` đặt Bước 1 `cognitive_load="light"` |
| **BP-06** | `test_bp06_fallback_enrich_split_sessions_255char_title_keeps_resumption_and_suffix` | Tiêu đề `255` ký tự vẫn giữ trọn cue `"3 dòng cuối"` + `"làm tiếp phần {i}/{n}"` (`<= 300`) |
| **BP-06** | `test_bp06_plan_service_fallback_continuation_micro_255char_title_keeps_suffix` | `_fallback_continuation_micro` trên `plan_service.py` khớp đồng nhất ngưỡng 300 ký tự |
| **BP-07/08** | `test_bp07_bp08_settings_change_zero_diff_returns_truthful_copy_via_change_request` | `settings_change` có 0 thay đổi lịch $\rightarrow$ phát copy trung thực `setting_changed_no_schedule_diff` |
| **BP-07/08** | `test_bp07_bp08_rebuild_proposal_zero_diff_preserves_truthful_copy` | `rebuild_proposal` có 0 diff vẫn giữ copy trung thực |
| **BP-07/08** | `test_bp07_bp08_settings_change_with_real_resegment_keeps_standard_setting_changed_copy` | Đổi lịch thật (`real_resegment`) vẫn phát copy điều chỉnh lịch chuẩn |
| **BP-07/08** | `test_bp07_bp08_existing_mock_signature_compatibility_for_generate_reschedule_empathy` | Tương thích ngược hoàn toàn với mock 2 tham số trên `_generate_uf6_explanation_and_tier` |
| **PR Review [P2]** | `test_pr_review_p2_uf7_phase_b_diff_change_uses_python_fallback_without_ai_call` | Khi Phase B đổi `has_schedule_diff`, dùng fallback Python và không gọi AI dưới khóa ghi |
| **PR Audit [P2]** | `test_pr_audit_p2_uf7_feasibility_mismatch_and_mock_compat_stay_lock_free` | Kiểm tra lệch feasibility (`feasible -> infeasible`), `defer_command_commit`, tương thích `AsyncMock.side_effect` 2 tham số |

*(Trong `_make_uf7_client_env` của tệp test này, `reschedule_service.ai_service` cũng được cô lập về bản offline không key để tránh chạm cấu hình `.env` cục bộ.)*

---

## 4. Kết quả Kiểm chứng Toàn diện (`[VERIFIED]`)

### 4.1. Static Analysis, Hợp đồng API & Kiểm toán PR Hiện hành

| Cổng kiểm chứng | Phạm vi | Kết quả trực tiếp |
| :--- | :--- | :--- |
| **Static Hygiene (`git diff --check`, `ruff`, `ty`)** | Toàn bộ `backend/app` & `backend/tests` sau hợp nhất `eb50a3d` + PR Audit | Exit `0`, `All checks passed!` |
| **Schema & Contracts (`alembic heads`, `export_w4_contracts.py --check`)** | Schema DB & hợp đồng OpenAPI/JSON W4-02 | `20261124_01 (head)` & `W4-02: artifacts up to date.` |
| **Targeted 8 Suites UF1/UF6/UF7/Restart** | `test_backend_papers_and_e2e_fixes_20261205.py` (22 tests) + 7 suites UF1/UF6/UF7/restart | **`121 passed in 57.48s`** (`0` failed) |
| **Full Backend Pytest (`tests -q` với `NO_PROXY=127.0.0.1,localhost`)** | Toàn bộ suite backend trên cây hợp nhất `eb50a3d` + PR Audit Hardening | **`1,457 passed, 4 skipped, 7 warnings, 48 subtests passed in 791.81s`** (`0` failed) |
| **Kiểm toán PR & Merge Hygiene (`origin/dev...HEAD`)** | Soát UF1/UF2, UF6/UF7 lock, Tài liệu/Mobile W4-02, Git merge-tree & bí mật | **`0` conflict khi ghép thử vào `origin/dev`**, `0` thay đổi `mobile/`, `0` lọt secret/key |

### 4.2. Lịch sử Các Mốc Kiểm chứng Cốt lõi
- Sau đợt vá đầu (`6feab64`): toàn bộ suite đạt `1,451 passed, 4 skipped, 48 subtests passed`; riêng `tests/test_ai_service.py` sau khi sửa timing flake đạt **`60 passed, 1 warning, 48 subtests passed in 8.90s`**.
- Sau khi hợp nhất commit `eb50a3d` của đồng đội và toàn bộ bản vá kiểm toán PR: toàn bộ suite backend chạy sạch với **`1,457 passed, 4 skipped, 7 warnings, 48 subtests passed`** (`0` test lỗi; 7 warning đều từ Starlette/Pydantic hiện hữu trước đó).

### 4.3. Benchmark 30 Voice Thật trên Docker Desktop PostgreSQL 16 (`Gate 3A`)
Chạy trên Docker PG16 `proactive_bench_papers_20261205` (`alembic` `20261124_01`), `CALENDAR_PROVIDER_MODE="fake"`, `reference_now = 2026-11-24T10:00:00+07:00`, gồm **`28` voice người thật (`HUMAN_VOICE_28`)** và **`2` voice TTS (`EDGE_TTS_AUDIO`: `S01`, `S02`)**:

- **STT `200 OK`:** **`29 / 30`** qua `elevenlabs` (`1,841.8ms`–`4,190.7ms`). `T32` gặp `504 STT_TIMEOUT` ngoài mạng ở lượt đo sạch cuối (ở lượt đo ngay trước đó 6 phút, `T32` qua ElevenLabs $\rightarrow$ `BUG-02` unlock $\rightarrow$ UF2 `201`).
- **UF1 & `BUG-02`:** `29/29` ca analyze thành công (`14` `tier_1_gemini`, `14` `tier_2_groq`, `1` `tier_3_rule_based`); **`0 / 29`** rò legacy key `free_time_slots`/`structured_free_windows`. `T16` và `T24` mở khóa thành công `can_plan: False -> True` qua `PATCH /api/v1/drafts/{id}` và tạo Candidate UF2 `201`; `S01` trả đúng `AVAILABILITY_OUTSIDE_TIME_CONSTRAINT` trên canonical `field_path="availability"`.
- **UF2 & Lưu trữ PostgreSQL 16:** **`11 / 11` (`100%`)** ca vào UF2 (`T01, T02, T06, T11, T13, T16, T22, T24, T25, T26, S02`) tạo Candidate `201 Created` và **`11 / 11` (`100%`)** khởi đầu Bước 1 với **`cognitive_load == "light"`**. Ca `S02` (>14 ngày) confirm `201` xuống PG16 (`1` task, `6` steps, `13` sessions; `pg_stat_user_tables` ghi nhận `27` inserts / `55` updates `planning_drafts`, `11` `plan_candidates`, `11` `planning_contexts`).
- **Live `BUG-06` trên PG16:** Nhánh `0-diff` (`settings_change` `a806c224...` & `rebuild_proposal`, `total_diff_items=0`) phát đúng thông điệp không đổi giờ (`"Các phiên đã xếp hiện tại đều phù hợp với cài đặt mới nên không cần thay đổi giờ..."`); nhánh `real-diff` (`work_interval_seconds: 1500 -> 1200`, `total_diff_items=27`) phát thông điệp tính lại lịch bình thường.

<details>
<summary>Bảng chi tiết 30 ca Benchmark Voice trên PG16 (bấm để mở rộng)</summary>

| ID | Nguồn | STT (`ms`) | UF1 Tier (`ms`) | `can_plan` / Issues | `BUG-02` Patch | UF2 (`status / tier / feas / S-P / load1`) | Transcript rút gọn |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `T01` | `HUMAN_VOICE_28` | `elevenlabs` (1841.8) | `tier_1_gemini` (2428.3) | `True` / `[]` | — | `201` / `tier_1_gemini` / `infeasible` / `3-2` / `light` | Làm báo cáo thực tập khoảng năm trang... |
| `T02` | `HUMAN_VOICE_28` | `elevenlabs` (2815.1) | `tier_2_groq` (4831.9) | `True` / `[]` | — | `201` / `tier_2_groq` / `search_inconclusive` / `4-3` / `light` | Soạn mười câu hỏi ôn tập môn Hệ điều hành... |
| `T03` | `HUMAN_VOICE_28` | `elevenlabs` (2818.1) | `tier_1_gemini` (4059.1) | `False` / `['time_constraint']` | — | skip (`can_plan=False`) | Ừm, tối nay từ bảy giờ đến chín giờ rưỡi... |
| `T04` | `HUMAN_VOICE_28` | `elevenlabs` (3322.3) | `tier_1_gemini` (2201.1) | `False` / `['time_constraint']` | — | skip (`can_plan=False`) | Giải hai để thi thử. Rãnh sáng thứ Năm... |
| `T05` | `HUMAN_VOICE_28` | `elevenlabs` (3541.0) | `tier_2_groq` (4491.7) | `False` / `['availability', 'time_constraint', ...]` | — | skip (`can_plan=False`) | Viết đề cương năm phần... |
| `T06` | `HUMAN_VOICE_28` | `elevenlabs` (2894.3) | `tier_2_groq` (5020.1) | `True` / `[]` | — | `201` / `tier_1_gemini` / `infeasible` / `4-3` / `light` | Ôn tập Flask API, SQLA, Docker Compose... |
| `T07` | `HUMAN_VOICE_28` | `elevenlabs` (3216.6) | `tier_3_rule_based` (4742.0) | `False` / `['scope', 'time_constraint', 'summary']` | — | skip (`can_plan=False`) | À thì, ờm, tôi muốn làm bài thuyết trình... |
| `T08` | `HUMAN_VOICE_28` | `elevenlabs` (3135.8) | `tier_2_groq` (5323.8) | `False` / `['availability', 'time_constraint']` | — | skip (`can_plan=False`) | Làm bài tiểu luận năm trang... |
| `T09` | `HUMAN_VOICE_28` | `elevenlabs` (4157.9) | `tier_1_gemini` (3298.5) | `False` / `['availability', 'time_constraint']` | — | skip (`can_plan=False`) | Có chức năng đăng nhập gồm hai màn hình... |
| `T10` | `HUMAN_VOICE_28` | `elevenlabs` (3833.8) | `tier_1_gemini` (4143.9) | `False` / `['scope', 'clarification_questions[0]']` | — | skip (`can_plan=False`) | Làm tài liệu tổng kết dự án... |
| `T11` | `HUMAN_VOICE_28` | `elevenlabs` (3102.3) | `tier_1_gemini` (4259.7) | `True` / `[]` | — | `201` / `tier_1_gemini` / `infeasible` / `4-2` / `light` | *(Lượt 2 của T10)* Thôi chốt làm bản tóm tắt... |
| `T12` | `HUMAN_VOICE_28` | `elevenlabs` (4190.7) | `tier_1_gemini` (3277.7) | `False` / `['time_constraint', 'clarification_questions[0]']` | — | skip (`can_plan=False`) | Tổng hợp và phân tích toàn bộ dữ liệu... |
| `T13` | `HUMAN_VOICE_28` | `elevenlabs` (3173.9) | `tier_2_groq` (4938.5) | `True` / `[]` | — | `201` / `tier_1_gemini` / `infeasible` / `4-3` / `light` | OK. Chết rồi! Gấp lắm rồi. Phải hoàn thành bốn bài lab... |
| `T14` | `HUMAN_VOICE_28` | `elevenlabs` (2596.6) | `tier_2_groq` (4621.9) | `False` / `['title', 'scope', 'time_constraint', 'availability']` | — | skip (`can_plan=False`) | Ờm, à ừm, để xem nào... |
| `T15` | `HUMAN_VOICE_28` | `elevenlabs` (2791.0) | `tier_1_gemini` (5134.6) | `False` / `['availability', 'scope']` | — | skip (`can_plan=False`) | Ôn tập chương năm môn Giải tích... |
| `T16` | `HUMAN_VOICE_28` | `elevenlabs` (3052.8) | `tier_2_groq` (5413.5) | `False` $\rightarrow$ **`True`** / `['availability']` | **Unlocked** | `201` / `tier_2_groq` / `search_inconclusive` / `6-7` / `light` | *(Lượt 2 của T15)* Làm mười lăm bài tập trọng tâm... |
| `T17` | `HUMAN_VOICE_28` | `elevenlabs` (3382.3) | `tier_1_gemini` (3583.9) | `False` / `['time_constraint', 'availability']` | — | skip (`can_plan=False`) | Đọc và tóm tắt hai chương sách Kỹ năng mềm... |
| `T18` | `HUMAN_VOICE_28` | `elevenlabs` (2464.9) | `tier_2_groq` (4539.3) | `False` / `['title', 'scope', 'time_constraint', 'availability']` | — | skip (`can_plan=False`) | Nhắc mình viết báo cáo đồ án |
| `T19` | `HUMAN_VOICE_28` | `elevenlabs` (2740.0) | `tier_1_gemini` (4736.7) | `False` / `['time_constraint', 'availability', 'scope']` | — | skip (`can_plan=False`) | Làm bài tập cơ sở dữ liệu năm câu SQL... |
| `T20` | `HUMAN_VOICE_28` | `elevenlabs` (2688.4) | `tier_2_groq` (5096.2) | `False` / `['scope', 'time_constraint', 'clarification_questions[0]']` | — | skip (`can_plan=False`) | Chọn slide giới thiệu nhóm... |
| `T21` | `HUMAN_VOICE_28` | `elevenlabs` (3840.6) | `tier_2_groq` (5784.3) | `False` / `['time_constraint']` | — | skip (`can_plan=False`) | Viết bài thu hoạch bốn trang... |
| `T22` | `HUMAN_VOICE_28` | `elevenlabs` (2869.9) | `tier_1_gemini` (7327.5) | `True` / `[]` | — | `201` / `tier_1_gemini` / `infeasible` / `3-2` / `light` | Làm slide thuyết trình sáu trang... |
| `T23` | `HUMAN_VOICE_28` | `elevenlabs` (2964.8) | `tier_2_groq` (5292.6) | `False` / `['title', 'availability']` | — | skip (`can_plan=False`) | Chỉnh sửa lại CV xin thực tập... |
| `T24` | `HUMAN_VOICE_28` | `elevenlabs` (3017.0) | `tier_1_gemini` (6342.6) | `False` $\rightarrow$ **`True`** / `['availability']` | **Unlocked** | `201` / `tier_1_gemini` / `infeasible` / `4-3` / `light` | Hoàn thành ba bài tập Python... |
| `T25` | `HUMAN_VOICE_28` | `elevenlabs` (3598.5) | `tier_1_gemini` (5055.1) | `True` / `[]` | — | `201` / `tier_2_groq` / `search_inconclusive` / `7-7` / `light` | Hoàn thiện mười trang báo cáo nghiên cứu... |
| `T26` | `HUMAN_VOICE_28` | `elevenlabs` (2868.4) | `tier_2_groq` (6316.9) | `True` / `[]` | — | `201` / `tier_1_gemini` / `infeasible` / `3-2` / `light` | Tối mai bảy giờ đến chín giờ làm xong năm trang... |
| `T28` | `HUMAN_VOICE_28` | `elevenlabs` (3517.9) | `tier_1_gemini` (1951.3) | `False` / `['time_constraint']` | — | skip (`can_plan=False`) | Chuẩn bị câu hỏi phỏng vấn người dùng... |
| `T32` | `HUMAN_VOICE_28` | `504` (`STT_TIMEOUT`) | — | — | — | skip (`STT_TIMEOUT`) | *(Timeout ElevenLabs ở lượt cuối; lượt ngay trước đó 6 phút đạt `201`)* |
| `S01` | `EDGE_TTS_AUDIO` | `elevenlabs` (2589.2) | `tier_1_gemini` (2356.0) | `False` / `['availability']` | `False` | skip (`can_plan=False`) | Chiều nay mình cần làm slide báo cáo... |
| `S02` | `EDGE_TTS_AUDIO` | `elevenlabs` (2747.3) | `tier_2_groq` (5094.9) | `True` / `[]` | — | **`201` / `tier_1_gemini` / `feasible` / `6-13` / `light`** | Mình cần hoàn thành đề án tốt nghiệp đến 20/12... |

</details>

### 4.4. Live A/B Evaluation Before (`origin/dev`) vs. After (Nâng cấp Papers) (`Gate 3B`)
So sánh trên cùng 5 ca `decompose_task` (`T01`, `T06`, `T12`, `T32`, `S02_gt14d`) + 1 ca `enrich_split_sessions` 3 phiên nối tiếp (`ENRICH_3PART`):

| Chỉ số | Before (`origin/dev`) | After (`459e08f`) | Ghi nhận |
| :--- | :---: | :---: | :--- |
| **Step 1 `cognitive_load == 'light'`** | **`2 / 5` (`40%`)** | **`5 / 5` (`100%`)** | **`+60%`** — `T01`, `T06`, `T32` không còn khởi đầu bằng `"medium"`. |
| **Độ dài `UF2_DECOMPOSITION` / `UF2_ENRICH`** | `2,098` / `1,462` ký tự | `2,749` / `1,446` ký tự | Đạt trần `<= 3,400` và `<= 2,200`. |
| **Latency `P50` / `P95`** | `3,122.6ms` / `6,916.0ms` | `4,562.7ms` / `6,752.1ms` | `P95` giảm `-163.9ms`. |
| **Đầu ra quan sát được (`expected_output`)** | `1.000` (`100%`) | `1.000` (`100%`) | 100% bước có tiêu chí hoàn thành rõ. |
| **Chỉ số `verb_first_rate` (từ điển prefix cố định)** | `0.883` | `0.713` | `After` dùng động từ cụ thể khác (`"Xác định..."`, `"Thu thập..."`, `"Chuẩn hóa..."`) nằm ngoài mảng prefix hẹp của script chấm tự động. |
| **`ENRICH_3PART` (3 phiên nối tiếp)** | `3/3` tiêu đề, `2/2` cues (`tier_2_groq`, `2,865.2ms`) | `3/3` tiêu đề, `2/2` cues (`tier_3_rule_based`, `3,010.9ms` khi AI timeout) | Kiểm chứng thực tế nhánh Tier-3 fallback vẫn tạo đủ `3/3` tiêu đề `(Phần 1/3..3/3)` và cue đọc 3 dòng cuối. |

**Ví dụ nguyên văn Step 1 & `micro_task_prompt` (`Before` $\rightarrow$ `After`):**
- **`T01` (Báo cáo thực tập 5 trang):**
  - *Before:* `[medium]` `"Lập khung sườn và viết phần Mở đầu"`
  - *After:* **`[light]`** `"Xác định cấu trúc báo cáo"` — `micro_task_prompt`: `"Mở tài liệu Word mới và ghi tiêu đề \"Báo cáo thực tập\""`
- **`T06` (Bài tập lớn CSDL):**
  - *Before:* `[medium]` `"Thiết kế sơ đồ ERD tổng quan"`
  - *After:* **`[light]`** `"Xác định các thực thể và vẽ sơ đồ ERD sơ khởi"` — `micro_task_prompt`: `"Mở một file trắng hoặc giấy mới, viết tên 3 bảng cốt lõi của đề tài."`
- **`T32` (Đồ án 8 trang + 12 slide):**
  - *Before:* `[medium]` `"Lập dàn ý chi tiết 8 trang tài liệu"`
  - *After:* **`[light]`** `"Liệt kê 5 ý chính cho 12 slide"` — `micro_task_prompt`: `"Mở file Word và gõ tiêu đề 'Ý chính slide'."`

---

## 5. Phân tầng Bằng chứng, Giới hạn Nghiên cứu & Hỏi–Đáp Phản biện

### 5.1. Phân tầng Mức độ Bằng chứng & Giới hạn Trung thực
- **`[Direct Adult ADHD-I]` (`[P3]`):** RCT ($N=108$) chuyên biệt cho thể giảm chú ý (**Strålin et al., 2025**) — nền tảng lâm sàng trực tiếp nhất cho Behavioral Activation và kết thúc phiên tường minh.
- **`[Direct Adult ADHD]` (`[P1, P2, P4, P10, P12, S1, S3, S8a, S8b]`):** Thực nghiệm trực tiếp trên người trưởng thành ADHD (mẫu hỗn hợp các phân thể).
- **`[Direct Adult ADHD HCI]` (`[P6, P7, P8, S7a, S7b]`):** Nghiên cứu HCI về người lớn / sinh viên ADHD làm việc với AI tạo sinh ($n=13\text{–}42$ định tính + 55.114 bài đăng cộng đồng).
- **`[Preprints chưa bình duyệt]` (`[P9]`, `[S6]`):** Chỉ dùng ở vai trò định hướng kỹ thuật prompt `C2` (`[P9]`) và chống bước trẻ con (`[S6]`), luôn ghép cùng các công trình đã bình duyệt tại CHI '26 (`[P6]`), CSCW '26 (`[P7]`), GROUP '25 (`[P8]`).
- **`[Applied Foundation]` (`[P5, P11, S2, S4, S5]`):** Meta-analysis và tâm lý học nhận thức hỗ trợ nghỉ vi mô, implementation intentions và chi phí gián đoạn.
- **Giới hạn hiện tại:** A/B Eval (`n=6`) và 30-Voice Benchmark là **đánh giá kỹ thuật trên đầu ra AI/hệ thống**, chưa phải thử nghiệm lâm sàng dọc trên bệnh nhân ADHD-I thực tế.

### 5.2. Cẩm nang Phản biện Nhanh (Panel Defense Q&A)

| Câu hỏi phản biện | Trả lời ngắn gọn kèm trích dẫn |
| :--- | :--- |
| **Tại sao không nhắc chung chung "người dùng bị ADHD" là đủ?** | **Gupta & Buryi (`[P9]`)** đo 576 đầu ra của frontier LLMs cho thấy gán persona (`C1`) hầu như vô tác dụng; phải dùng chỉ dẫn hành vi tường minh (`C2`: gọi tên hành động, cấm từ rào đón) mới cải thiện cấu trúc bước ($p < 10^{-8}$) và giảm $>75\%$ câu chữ mơ hồ. |
| **Tại sao Bước 1 ưu tiên `light` và cấm bước quá nhỏ?** | **Carik et al. (`[P8]`)** & **Zhu et al. (`[P6]`)** chỉ ra người ADHD dễ gãy ở bước khởi đầu nếu Bước 1 nặng hoặc đòi hỏi hoàn hảo hóa; ngược lại **Liu et al. (`[S6]`)** chỉ ra họ phản cảm khi bị chia bước quá trẻ con — do đó bước nhỏ nhất chỉ đặt trong `micro_task_prompt` 2 phút (`[P3, S2]`). |
| **Tại sao LLM không tự tính giờ và cộng buffer `k_buffer`?** | **Metcalfe et al. (`[P5]`, $g=0.688$)** & **Prevatt et al. (`[S1]`)** cho thấy sai lệch ước lượng thời gian mang tính cá nhân hóa mạnh theo từng người, nên Python `scheduler_engine.py` nắm 100% phép toán lịch và A20 tính `k_buffer` bằng **trung vị (`median`) trên tối thiểu `7` trong tối đa `10` Step hoàn tất hợp lệ gần nhất** (làm tròn `0.05`, kẹp `[1.0, 2.0]`, chỉ gợi ý khi lệch `> 0.2`). |
| **Tại sao phiên từ 2 trở đi bắt buộc phải có câu nối mạch?** | **Altmann et al. (`[S5]`)** chứng minh gián đoạn chỉ `2.8`–`4.4` giây làm tăng gấp `2`–`3` lần tỷ lệ lỗi mất mạch trình tự; câu nối mạch đọc lại 3 dòng cuối phần trước triệt tiêu chi phí nạp lại trí nhớ làm việc giữa các phiên. |

---

## 6. Danh mục 20 Bài báo Khoa học & Bảng Ánh xạ vào Mã nguồn

### 6.1. Bảng Ánh xạ Trực tiếp Paper $\rightarrow$ Mã nguồn

| Mã | Nguồn ngắn | Vị trí áp dụng trong Backend |
| :--- | :--- | :--- |
| `[P1]`, `[P2]` | Solanto et al. (2010); Safren et al. (2010) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1912-L1922), [`L1980`](../../backend/app/services/ai_service.py#L1980) |
| `[P3]` | Strålin et al. (2025, ADHD-I RCT) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1927-L1929), [`L1981-L1982`](../../backend/app/services/ai_service.py#L1981-L1982) |
| `[P4]`, `[S8b]` | Altgassen et al. (2019); Stelz et al. (2026) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1925), [`L1981`](../../backend/app/services/ai_service.py#L1981) |
| `[P5]`, `[S1]` | Metcalfe et al. (2024); Prevatt et al. (2011) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1933-L1934) |
| `[P6]`, `[P7]`, `[S6]`, `[S7]` | Zhu et al. (CHI '26); Chen et al. (CSCW '26); Liu et al. (2026); Pinto/Jamshed (2025) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1914-L1933), [`L1968`](../../backend/app/services/ai_service.py#L1968), [`L1981`](../../backend/app/services/ai_service.py#L1981) |
| `[P8]`, `[P9]` | Carik et al. (GROUP '25); Gupta & Buryi (2026) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1914-L1931), [`L1968`](../../backend/app/services/ai_service.py#L1968), [`L1982`](../../backend/app/services/ai_service.py#L1982), [`L5068`](../../backend/app/services/ai_service.py#L5068) |
| `[P10]`, `[P11]`, `[P12]`, `[S3]`, `[S4]` | Tucha (2017); Albulescu (2022); Hupfeld (2019); Gmehlin (2016); Biwer/Smits | [`ai_service.py`](../../backend/app/services/ai_service.py#L1933), [`L1980`](../../backend/app/services/ai_service.py#L1980) |
| `[S2]` | Gawrilow et al. (2011); Wieber et al. (2015); Breitwieser & Reinelt (2026) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1927-L1929) |
| `[S5]` | Altmann, Trafton, & Hambrick (2014) | [`ai_service.py`](../../backend/app/services/ai_service.py#L1982), [`L5376-L5380`](../../backend/app/services/ai_service.py#L5376-L5380); [`plan_service.py`](../../backend/app/services/plan_service.py#L1291-L1298) |

### 6.2. Hồ sơ Trích xuất Dẫn chứng Chi tiết Theo Từng Bài báo (12 Bài Lõi `[P1]`–`[P12]` & 8 Nhóm Bổ trợ `[S1]`–`[S8]`)

Dưới đây là phần trích xuất nguyên gốc thiết kế nghiên cứu, cỡ mẫu, số liệu thống kê, trích dẫn người tham gia/chuyên gia và vai trò ánh xạ của **từng bài báo** để phục vụ đối chiếu trực tiếp khi thẩm định chuyên môn hoặc bảo vệ đồ án.

#### 6.2.1. Nhóm Tâm lý học Lâm sàng, CBT/MCT, Trí nhớ Dự định & Sai lệch Thời gian (`[P1]`–`[P5]`, `[S1]`, `[S2]`, `[S8]`)

- **`[P1]` Solanto et al. (2010) — *Am. J. Psychiatry*, 167(8), 958–968 | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** Thử nghiệm đối chứng ngẫu nhiên (RCT) $N = 88$ người lớn chẩn đoán ADHD theo DSM-IV (nhóm Meta-Cognitive Therapy $n = 45$ vs nhóm Supportive Therapy cân bằng thời lượng $n = 43$, phân tầng theo trạng thái dùng thuốc; 12 buổi nhóm hằng tuần $\times$ 2 giờ; đánh giá bởi chuyên gia độc lập mù AISRS, tự đánh giá CAARS và người thân).
  - **Thông tin & Số liệu trích xuất từ bài báo:** Chương trình MCT huấn luyện tuần tự: nhận thức thời gian (*time-awareness*), khởi phát & hoàn thành tác vụ bằng cách ***"dismantling complex tasks into manageable parts"***, lập sơ đồ luồng mục tiêu–tiểu phần (*planning guided by flow-charting of goals and sub-components*), sắp xếp ưu tiên và tự thưởng có điều kiện. Tỷ lệ đáp ứng lâm sàng ($\ge 30\%$ giảm điểm AISRS-Inattention mù): **`42,2%` (MCT) vs `12%` (Support)** ($\chi^2 = 10.38, p = .002$, $\text{OR} = 5.41$, 95% CI `[1.77, 16.55]`); tự báo cáo Conners-Inattention: **`53%` vs `28%`** ($p = .018$). Nhóm có triệu chứng giảm chú ý ban đầu nặng hơn hưởng lợi chênh lệch cao hơn từ MCT.
  - **Ứng dụng trong ProPlan VA:** Bắt buộc phân rã phân cấp `Task -> manageable Steps` (`UF2_DECOMPOSITION_SYSTEM_PROMPT`) và sinh sẵn đề xuất thay vì để người dùng tự đối mặt mục tiêu nguyên khối.

- **`[P2]` Safren et al. (2010) — *JAMA*, 304(8), 875–880 (kèm protocol companion Sprich et al., 2010) | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** RCT $N = 86$ người lớn ADHD đang điều trị thuốc nhưng còn triệu chứng tồn dư (79 hoàn thành can thiệp, 70 hoàn thành theo dõi 6 và 12 tháng), phân ngẫu nhiên vào 12 buổi cá nhân CBT vs thư giãn kèm giáo dục hỗ trợ.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Core Module 1 (4 buổi) rèn tổ chức lịch + danh sách việc và giải quyết vấn đề, nêu rõ ***"breaking down overwhelming tasks into steps"***; Core Module 2 (2 buổi) tập trung giảm phân tâm gồm ***"techniques to time the length of one's attention"*** (căn độ dài phiên khớp ngưỡng chú ý thực tế) và kỹ thuật ***"distractibility delay"*** (ghi nhanh ý nghĩ chen ngang để xử lý sau khi xong đơn vị việc hiện tại, mô tả trong `Sprich et al., 2010`). Nhóm CBT giảm rõ rệt điểm ADHD Rating Scale mù sau điều trị (`-4.631`, 95% CI `[-8.30, -0.963], p = .02`), CGI (`p = .03`), tỷ lệ đáp ứng ADHD Rating Scale **`67%` vs `33%`** ($\text{OR} = 4.29$, 95% CI `[1.74, 10.58], p = .002`) và CGI **`53%` vs `23%`** ($\text{OR} = 3.80$, 95% CI `[1.50, 9.59], p = .01`), duy trì hiệu quả tại mốc `6` và `12` tháng.
  - **Ứng dụng trong ProPlan VA:** Căn thời lượng phiên UF2/UF3 khớp sức chú ý (`20–25` phút mặc định, tùy biến tại UF7) và cung cấp nền tảng lâm sàng cho cơ chế UF4 (*Cất suy nghĩ* Raw Audio = phiên bản ma sát thấp của *distractibility delay*).

- **`[P3]` Strålin et al. (2025) — *Frontiers in Psychiatry*, 16:1564506 | Tier: `[Direct Adult ADHD-I]` *(Đúng phân thể mục tiêu)***
  - **Thiết kế & Cỡ mẫu:** RCT thực dụng đa trung tâm hai nhánh song song trên **$N = 108$ người lớn mắc ADHD-I** (thể giảm chú ý chiếm ưu thế) tại `6` phòng khám ngoại trú tâm thần Stockholm; phân ngẫu nhiên `2:1` vào **CADDI ($n = 71$)** so với liệu pháp CBT ADHD nền DBT theo Hesslinger ($n = 37$).
  - **Thông tin & Số liệu trích xuất từ bài báo:** Giáo trình CADDI nhắm thẳng đặc trưng thụ động, tê liệt khởi động và trì hoãn của ADHD-I qua 3 trụ cột: (a) ***"dividing big tasks into smaller pieces"*** gắn hành động cụ thể theo mục tiêu (`Sessions 2–5`); (b) ***"Behavior initiation"*** bằng Behavioral Activation để vượt né tránh cảm xúc tiêu cực (`Sessions 6–7`); (c) ***"Termination of activity"*** để kết thúc và đóng lại hoạt động dứt khoát (`Sessions 8–9`). Trên kết cục chính **BADS-SF tổng**, CADDI vượt trội hơn hẳn CBT đối chứng chủ động ($F(1, 110.58) = 4.13, p = .045, d = 0.49$, 95% CI `[0.01, 0.96]`), đặc biệt mạnh ở **tiểu thang Kích hoạt (Activation subscale)** ($F(1, 89.68) = 6.77, p = .011, d = 0.65$, 95% CI `[0.15, 1.14]`), với mức độ hài lòng cao hơn ở cả người tham gia và trị liệu viên. *(Giới hạn phạm vi đã kiểm chứng: chưa thấy khác biệt liên nhóm có ý nghĩa trên BADS-SF Avoidance, PPS hay ASRS do cả hai nhánh chủ động đều cải thiện theo thời gian và hạn chế tuyển mẫu thời COVID-19 làm giảm lực thống kê cho biến phụ.)*
  - **Ứng dụng trong ProPlan VA:** Bằng chứng lâm sàng **trực tiếp nhất cho ADHD-I**: buộc mỗi Step phải đi kèm điểm kích hoạt hành vi (`micro_task_prompt` 2 phút) và mỗi Session phải có tiêu chí kết thúc tường minh (`expected_output` + Check-in UF5).

- **`[P4]` Altgassen, Scheres, & Edel (2019) — *ADHD Atten. Defic. Hyperact. Disord.*, 11(1), 59–71 | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** Nghiên cứu bệnh–chứng so sánh **$n = 29$ người lớn ADHD** và **$n = 24$ người khỏe mạnh đối chứng** qua tác vụ trí nhớ dự định (prospective memory) trong phòng thí nghiệm, ngoài đời thực và thang đo trì hoãn/triệu chứng ADHD.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Người lớn ADHD biểu hiện **suy giảm rõ rệt trí nhớ dự định đời thực**: họ **nhớ lại và thực thi ít hơn các ý định tự đặt ra trong sinh hoạt** so với nhóm chứng; đồng thời năng lực trí nhớ dự định đời thực liên hệ có ý nghĩa với hành vi trì hoãn và **đóng vai trò trung gian một phần** cho mối liên hệ giữa triệu chứng ADHD và sự trì hoãn.
  - **Ứng dụng trong ProPlan VA:** Lý giải vì sao trì hoãn ở ADHD-I không chỉ là lười biếng mà do đứt gãy khâu mã hóa/truy xuất ý định $\rightarrow$ buộc `expected_output` UF2 mô tả đầu ra kiểm chứng được và chuyển khâu nhắc nhớ ra ngoài qua thông báo `15/10/5p` + Context Card ở UF3.

- **`[P5]` Metcalfe, McFeaters, & Voyer (2024) — *Dev. Neuropsychol.*, 49(1), 1–24 | Tier: `[Meta-Analysis incl. Adult ≥18]`**
  - **Thiết kế & Cỡ mẫu:** Tổng quan hệ thống & phân tích gộp xuyên suốt vòng đời tổng hợp **824 cỡ hiệu ứng** từ các nghiên cứu nhận thức thời gian ở ADHD, có phân tích điều biến tách riêng nhóm trẻ/vị thành niên (`< 18`) và **người lớn (`>= 18`)**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Người mắc ADHD có suy giảm nhận thức thời gian ổn định mức trung bình–lớn (**mean Hedges' $g = 0.688$**), chịu điều biến bởi tuổi mẫu và trí nhớ làm việc. Khi tách tầng tuổi, liên hệ với trí nhớ làm việc chỉ hiện diện ở nhóm `< 18`, còn **tác động của phân thể ADHD xuất hiện đặc hiệu ở mẫu người lớn ($\ge 18$)**. Kết hợp cùng **Barkley, Murphy, & Bush (2001)** ($n=104$ ADHD người lớn vs $64$ chứng: tái lập thời khoảng ngắn hơn ở mốc 15s/60s và sai số lớn hơn ở 12s/45s/60s dù đã kiểm soát IQ, ODD, trầm cảm, lo âu), **Mette (2023)** (nhấn mạnh mức độ khác biệt cá nhân cao) và **Ptáček et al. (2022)** ($F(1, 7028)=2685.38, p<.001$, sai số tăng mạnh theo thời lượng), bằng chứng bác bỏ việc dùng một hệ số bù cố định cho tất cả mọi người.
  - **Ứng dụng trong ProPlan VA:** Khóa cứng ranh giới LLM chỉ ước lượng thời gian gốc, còn Python `scheduler_engine.py` (`evaluate_buffer_adaptation`) nhân hệ số đệm $k_{\text{buffer}}$ và A20 đề xuất điều chỉnh bằng **trung vị trên tối thiểu `7` trong cửa sổ trượt tối đa `10` Step hoàn tất hợp lệ gần nhất** của chính người dùng.

- **`[S1]` Prevatt et al. (2011) — *J. Attention Disord.*, 15(7), 531–538 | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** Thử nghiệm đối chứng giữa **$n = 20$ sinh viên đại học ADHD** và **$n = 20$ sinh viên không ADHD** hoàn thành một tác vụ mới, phức tạp mô phỏng hoạt động học thuật (đo thời gian thực tế, lỗi, ước lượng tiền cứu, độ tự tin vào ước lượng, ước lượng hồi cứu, và sai lệch ước lượng–thực tế, có kiểm soát năng lực nhận thức).
  - **Thông tin & Số liệu trích xuất từ bài báo:** Sau khi kiểm soát năng lực nhận thức, sinh viên ADHD khác biệt có ý nghĩa thống kê trên **toàn bộ các thước đo thời gian** (thời gian hoàn thành thực, ước lượng tiền/hồi cứu, độ lệch tiền cứu & hồi cứu so với thực tế) **ngoại trừ độ tự tin chủ quan và số lỗi**. Tức người dùng ADHD vừa lệch ước lượng thời gian trên tác vụ học thuật vừa **vẫn tin chắc ước lượng đó là đúng**. *(Ghi chú trung thực: abstract PubMed chỉ xác lập sai khác tiền/hồi cứu có ý nghĩa mà không ghi tỷ lệ phần trăm lệch hướng cụ thể.)*
  - **Ứng dụng trong ProPlan VA:** Không tin tuyệt đối vào tự ước lượng cảm tính hay lời nhắc LLM lạc quan; phải đo `actual_duration_min` ở UF5 để hiệu chỉnh lịch biểu thực nghiệm ở UF7.

- **`[S2]` Gawrilow, Gollwitzer, & Oettingen (2011) + Wieber et al. (2015) + Breitwieser & Reinelt (2026) | Tier: `[Pediatric/Mixed ADHD + Cognitive Foundation]`**
  - **Thiết kế & Cỡ mẫu:** Hai thực nghiệm trên trẻ ADHD (`Gawrilow et al., 2011`: chuyển đổi quy tắc WCST cải tiến & giải toán dưới tải trí nhớ làm việc/xao nhãng); tổng quan thần kinh nhận thức (`Wieber et al., 2015`); meta-analysis đăng ký trước của `42` nghiên cứu (`52` cỡ hiệu ứng, $N = 12,957$, `Breitwieser & Reinelt, 2026`).
  - **Thông tin & Số liệu trích xuất từ bài báo:** Kế hoạch Nếu–Thì (*Implementation Intentions*: *"If I encounter situation Y, then I will initiate action Z!"*) giảm lỗi lặp bảo thủ khi chuyển việc (Study 1) và hỗ trợ ức chế nhiễu (Study 2) ở trẻ ADHD (`[S2]`); meta-analysis cho cỡ hiệu ứng chung $g = 0.31$ (95% CI `[0.21, 0.41]`) và **mạnh hơn trong các nghiên cứu trẻ ADHD** (`[S2c]`); bằng chứng thần kinh học cho thấy cơ chế này tự động hóa khớp nối tín hiệu–hành động với **mức hoạt hóa vùng vỏ não trước trán thấp hơn** (`[S2b]`). *(Giới hạn đã kiểm chứng: chưa có nhiều RCT độc lập tách riêng if-then trên người lớn ADHD lâm sàng nên bài báo này được dùng ghép cùng `[P3]` và `[P4]`.)*
  - **Ứng dụng trong ProPlan VA:** Định dạng hóa `micro_task_prompt` thành hành động vật lý khởi phát tức thì theo tín hiệu bấm bắt đầu ở UF3.

- **`[S8]` Antshel, McBride, & Knouse (2026) & Stelz, Edel, & Altgassen (2026) | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** `Antshel et al. (2026)`: RCT 8 tuần đánh giá app di động CBT trên **$N = 154$ người lớn ADHD** (18–55 tuổi) vs danh sách chờ. `Stelz et al. (2026)`: Thử nghiệm nhật ký 3 phiên phân ngẫu nhiên **$N = 196$ người lớn** (`98` ADHD, `98` đối chứng) vào mã hóa *Episodic Future Thinking (EFT)* hướng kết quả, hướng tiến trình hoặc mã hóa chuẩn.
  - **Thông tin & Số liệu trích xuất từ bài báo:** App CBT di động giảm có ý nghĩa triệu chứng giảm chú ý ($\eta^2 = .15$) và cải thiện chất lượng sống ADHD ($\eta^2 = .04$), với cơ chế **hành vi tổ chức, quản lý thời gian và lập kế hoạch đóng vai trò trung gian một phần** giúp giảm triệu chứng giảm chú ý *(giới hạn: đối chứng waitlist và chưa thấy hiệu ứng có ý nghĩa trên thang suy giảm chức năng)* (`[S8a]`). Trong `[S8b]`, mã hóa *EFT* giúp tăng thực thi ý định đời thực so với mã hóa chuẩn (hướng kết quả mạnh nhất toàn mẫu; hướng tiến trình đem lại lợi ích vừa phải đặc hiệu cho nhóm người lớn ADHD).
  - **Ứng dụng trong ProPlan VA:** Củng cố trực tiếp cấu trúc kép trong từng bước: **kết quả mong đợi (`expected_output`)** + **tiến trình khởi phát (`micro_task_prompt`)**.

#### 6.2.2. Nhóm HCI, Hành vi Thực tế & Kỹ thuật Prompt LLM cho ADHD (`[P6]`–`[P9]`, `[S6]`, `[S7]`)

- **`[P6]` Zhu, Yu, & Luo (CHI '26) — *ACM CHI '26*, Art. 1530, 1–24 | Tier: `[Direct Adult ADHD HCI]`**
  - **Thiết kế & Cỡ mẫu:** Phiên đồng thiết kế cá nhân với **$n = 20$ sinh viên đại học chẩn đoán ADHD** (11 nữ, 9 nam; `19–24` tuổi, $M = 21.4, SD = 1.31$), nối tiếp bằng phỏng vấn đánh giá với **5 chuyên gia ADHD (`E1–E5`**: 3 chuyên gia can thiệp, 2 coach ADHD).
  - **Thông tin & Số liệu trích xuất từ bài báo:** (1) `§4.1.2 E3`: SV đặt mục tiêu trừu tượng (*"lose 20 pounds"*) thay vì hành động vật lý (*"do 10 jumping jacks on the balcony"*), làm tăng ngưỡng cản khởi đầu; (2) `§4.2.1 E1, E2, P9`: SV hay tạo danh sách quá dài, ước lượng sai thời lượng và **dành quá nhiều công sức hoàn hảo hóa Bước 1 dẫn đến cạn giờ cho các bước sau (`E2`)**; chuyên gia `E1` nhận xét buffer giúp *"cheat the student's brain into perceiving the task as easier, thereby making them more willing to start"*; (3) `§4.2.2 P17`: trí nhớ làm việc thấp khiến việc nhìn quá nhiều tiểu mục cùng lúc gây ngợp; (4) `§4.2.2, §5.2.1 P13`: phản đối tự động hóa khép kín, muốn chỉnh sửa linh hoạt (*"Promote Reflection, Not Automation"*); (5) `§4.2.1, §5.2.2 E1–E4`: ma trận Eisenhower thuần túy thất bại khi dopamine nền thấp, cần bắt đầu bằng bước ma sát thấp (*"bit of joy"*), nhưng tránh để LLM nịnh hót hợp lý hóa sự trì hoãn (`E3`); (6) `§4.2.3 E2, E5`: phản hồi phi trừng phạt (tránh giọng *"See, you didn't do it again"*).
  - **Ứng dụng trong ProPlan VA:** Giới hạn `2–7` bước rõ ràng cho tác vụ ngắn, đặt tiêu chuẩn đầu ra vừa đủ (`expected_output`) chống cầu toàn Bước 1, giữ bước đầu ma sát thấp (`"light"`).

- **`[P7]` Chen, Meng, & Nie (CSCW '26) — *PACMHCI*, 10(6), 1–37 | Tier: `[Direct Adult ADHD HCI]`**
  - **Thiết kế & Cỡ mẫu:** Nghiên cứu định tính 2 giai đoạn: (1) **22 phỏng vấn bán cấu trúc** với người lớn ADHD (`16` chẩn đoán lâm sàng, `6` tự nhận diện mạnh mẽ; `18–55` tuổi); (2) **Speed-dating với 20 người lớn ADHD khác** (`12` chẩn đoán, `8` tự nhận diện; `18–55` tuổi) chấm điểm Likert `1–5` và bình chọn **13 ý tưởng AI**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** (1) `§4.1.1, Fig. 3`: trạng thái *"knowing but not starting"* và *"vague goals or instructions lead to confusion"*; (2) `§4.1.1, §4.1.2, §4.3`: ước lượng công suất theo các đợt *hyperfocus* hiếm gặp dẫn đến sụp đổ kế hoạch và *"planning anxiety"* (`P10, P14`: ***"Every time I write a plan, I get anxious because I know I won't follow it"***), còn app rườm rà khiến người dùng `P9` ***"spending more time organizing the to-do app than doing the task"***; (3) `Table 4`: được chuộng nhất gồm *Brain Weather (C8: 15/20)*, *Social Presence (C6: 12/20)*, *Pause Days (C11: 12/20)*, *Flexible Ideal/Baseline Planning (C3: 11/20)*; bị ghét nhất gồm các bước nhập liệu thêm trước khi vào việc (*Emotional Inventory C4: 12/20 xếp Least-3*); (4) `§7.2`: quy tắc ***"I want it to suggest, not decide."***
  - **Ứng dụng trong ProPlan VA:** Cấm sinh bước giả tạo *"Lập kế hoạch chi tiết hơn"*, ước lượng `estimated_minutes` theo năng lượng trung bình, viết `expected_output` theo chuẩn hoàn thành tối thiểu (*baseline*).

- **`[P8]` Carik, Ping, Ding, & Rho (GROUP '25) — *PACMHCI*, 9(1), 1–28 | Tier: `[ND HCI — ADHD Cohort]`**
  - **Thiết kế & Cỡ mẫu:** Thu thập `55.831` bài Reddit (11/2022–01/2024), lọc còn **`55.114` mục trên `27` subreddit neurodivergent** (nhánh ADHD gồm `501` bài, `16.095` bình luận, `7.412` phản hồi); 3 nhà nghiên cứu mã hóa mở `1.653` mục (~`400`/nhóm, Cohen's $\kappa = 0.82$).
  - **Thông tin & Số liệu trích xuất từ bài báo:** (1) `Table 2, §4.1.5`: Khác các nhóm ND khác, người ADHD dùng LLM nhiều nhất cho **Năng suất & Phát triển nghề nghiệp (`26,33%`)** — tổng hợp thông tin (`62,50%`), **ưu tiên & bẻ nhỏ tác vụ khó (`31,65%`; `P33, P34`)**, sắp xếp mạch suy nghĩ (`25,32%`); (2) `Table 3, §4.2–4.4`: **Bức xúc viết prompt chiếm `52,00%`** thảo luận thách thức ở ADHD (cao nhất mọi nhóm), đầu ra thiên kiến neurotypical `20,00%` (`P41`), **`52,94%`** nhu cầu là prompt tích hợp sẵn thân thiện ND, `35,29%` cần công cụ hỗ trợ tác vụ hằng ngày, `44,00%` tài nguyên chia sẻ là mẹo viết prompt, và **`80,00%`** lo ngại thông tin bịa sai; (3) `Tables 7 & 9`: mẫu prompt cộng đồng `P48` xếp việc theo hạn và độ khó, **bắt đầu bằng việc đơn giản nhất để lấy đà**, còn `P29` đòi hỏi nhịp độ khả thi kèm **bước nghỉ và bước rà soát (`review steps`)**; (4) `§4.4`: người dùng rơi vào trạng thái ***"super blank"*** khi AI hỏi dồn các câu hỏi mở trước lúc đưa kế hoạch.
  - **Ứng dụng trong ProPlan VA:** Cấm hỏi thêm ở UF2 khi UF1 đã đủ, đặt Bước 1 ở `cognitive_load="light"` (cả LLM lẫn Tier-3 fallback `ai_service.py:L5068`), tránh xếp `> 2` bước `"heavy"` liên tiếp không có bước rà soát.

- **`[P9]` Gupta & Buryi (2026) — *arXiv:2605.00113* `[Preprint — Chưa bình duyệt]` | Tier: `[ND LLM Benchmark]`**
  - **Thiết kế & Cỡ mẫu:** Bộ chuẩn định lượng **NDBench** đo **576 đầu ra** (`2` model `gpt-5-chat-latest` & `claude-sonnet-4-6` $\times$ `3` điều kiện prompt `C0 Baseline`, `C1 ND Persona Only`, `C2 ND Persona + 4 Explicit Directives` $\times$ `4` hồ sơ gồm `ADHD-detailed` & `AuDHD-combined` $\times$ `24` truy vấn, `T = 0`), kiểm định thống kê mô hình hỗn hợp tuyến tính hiệu chỉnh Holm kèm `1.152` lượt chấm dual-judge ($\alpha \ge 0.67$). *(Giới hạn tác giả tự nêu: đánh giá hành vi LLM, chưa chấm trực tiếp trên người dùng ND.)*
  - **Thông tin & Số liệu trích xuất từ bài báo:** (1) `§4.3, §5`: **Chỉ khai báo persona *"người dùng mắc ADHD"* (`C1`) hoàn toàn thất bại** trong việc giảm áp lực che giấu/chuẩn hóa (*masking-reinforcement*: Claude `0.56 -> 0.58`; GPT `0.78 -> 0.76`). Chỉ **bộ chỉ dẫn hành vi tường minh (`C2`)** mới giảm **`36–44%`** *masking-reinforcement* (Claude `0.56 -> 0.31`, `-44%`; GPT `0.78 -> 0.50`, `-36%`; $\alpha = 0.808\text{–}0.835$) và nâng chất lượng công nhận cảm xúc (Claude `1.88 -> 2.76`; GPT `1.70 -> 3.31` trên thang `0–4`); (2) `Table 1, §4.1–4.2`: `C2` tăng `+2.24` đề mục ($p_{\text{Holm}} = 9.1\times 10^{-17}$), tăng **`+12.6` từ trung bình mỗi bước liệt kê** ($p_{\text{Holm}} = 1.1\times 10^{-8}$), tổng `+83.8` token ($p_{\text{Holm}} = 2.5\times 10^{-9}$) trong khi mật độ gạch đầu dòng không đổi (`+0.002`, $p = 0.89$); (3) `§4.2`: từ rào đón (*"maybe", "perhaps", "might", "could"*) giảm **`>75%`** (từ ~`2`/lượt xuống `<0.5`/lượt), còn giọng cổ vũ thái quá dịu xuống giọng trực diện; (4) `Appendix A`: mã hóa trực tiếp chỉ dẫn ***"be concrete: name the step, not the category"*** và ***"Do not ask clarifying questions when the user has given you enough to proceed — decide and act."***
  - **Ứng dụng trong ProPlan VA:** Định hình toàn bộ kiến trúc chỉ dẫn `C2` trong `UF2_DECOMPOSITION_SYSTEM_PROMPT`, `UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT` và `UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT`.

- **`[S6]` Liu et al. (2026) — *arXiv:2610.12629* `[Preprint — Chưa bình duyệt]` | Tier: `[Direct Adult ADHD HCI]`**
  - **Thiết kế & Cỡ mẫu:** Phân tích chủ đề có con người dẫn dắt & LLM hỗ trợ (kiểm chứng với 3 người mã hóa độc lập trên `30` bài chuẩn: Krippendorff's $\alpha = 0.81$ chủ đề thách thức, $\alpha = 0.72$ chiến lược) trên **`5.379` bài đăng `r/ADHD` (2020–2025)**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** **`68,9%`** ($N = 3.706$, `§4.1.1`) mô tả né tránh khởi động không vượt qua *"wall"* dù biết rõ việc và hạn; **`55,1%`** ($N = 2.963$, `§4.1.4`) rơi vào tự trách khi việc chồng chất như *"a jumble of a million wires"*; **`8,9%`** ($N = 480$, `§4.1.3`) báo cáo đổ vỡ công cụ — trong đó công cụ quản lý mục tiêu xuất hiện ở **`59%`** ca đổ vỡ (`§4.3.2`) vì danh sách phình quá lớn (*"well over 100 tasks"*). Về sắc thái tôn trọng, `§4.2.5` ghi nhận sự phản cảm rõ với các công cụ ***"treat me like a child"***. Các chiến lược cộng đồng (`§13.2.1–13.2.3`) nhấn mạnh chia mục tiêu nhỏ, phiên giới hạn thời gian và sắp xếp theo độ khó.
  - **Ứng dụng trong ProPlan VA:** Thiết lập ngưỡng kép **Trần** (2–7 bước gọn gàng) và **Sàn** (cấm bước vụn trẻ con như *"Bật máy tính"* ở `L1920`, đưa hành động vật lý 2 phút riêng vào `micro_task_prompt`).

- **`[S7]` Pinto et al. (OzCHI '25) & Jamshed et al. (ASSETS '25) | Tier: `[Direct Adult ADHD HCI / ND Students]`**
  - **Thiết kế & Cỡ mẫu:** `Pinto et al. (2025)` (`[S7a]`, kiểm chứng từ abstract OpenAlex & Bristol): nghiên cứu nhật ký 7 ngày + phỏng vấn bán cấu trúc **$n = 13$ người lớn ADHD** thường xuyên dùng ChatGPT. `Jamshed et al. (2025)` (`[S7b]`, kiểm chứng từ abstract OpenAlex): phỏng vấn bán cấu trúc **$n = 19$ sinh viên đại học neurodivergent**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Người lớn ADHD tận dụng LLM đối thoại như một ***"little bit of a life raft"*** cho 3 mảng giao thoa: chức năng điều hành, điều tiết cảm xúc và bắc cầu kỳ vọng giao tiếp giữa chuẩn neurotypical–neurodivergent (`[S7a]`). Ở sinh viên ND (`[S7b]`), `4` điểm nghẽn gồm thiếu tích hợp quy trình sẵn có, thiếu hỗ trợ prompt, gánh nặng tự thử nghiệm (*experimentation burden*) và bị AI xóa nhòa giọng nói cá nhân (*flattening of personal voice*); áp dụng lăng kính *crip time*, nhóm tác giả đề xuất 3 giá trị: linh hoạt, thích ứng và chân thực với bản thân (*flexibility, adaptability, self-authenticity*).
  - **Ứng dụng trong ProPlan VA:** Giải minh bạch kỳ vọng ngầm vào `expected_output`, giữ nguyên thuật ngữ của người dùng trong `title` (`L1923–L1924`) và cấm ước lượng thời gian ép theo tốc độ tối đa.

#### 6.2.3. Nhóm Suy giảm Chú ý 20 Phút, Nghỉ Vi mô, *Hyperfocus* & Chi phí Gián đoạn (`[P10]`–`[P12]`, `[S3]`, `[S4]`, `[S5]`)

- **`[P10]` Tucha et al. (2017) — *J. Neural Transm.*, 124(S1), 39–53 | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** Nghiên cứu thần kinh tâm lý có nhóm chứng so sánh **$n = 29$ người lớn ADHD** và **$n = 30$ người khỏe mạnh** trên **4 bài kiểm tra chú ý bền vững kéo dài `20` phút** (tỉnh táo, chú ý chọn lọc, chú ý chia tách, linh hoạt nhận thức), mỗi bài cắt thành **4 khối `5` phút** để đo hiệu ứng thời gian làm việc liên tục (*time-on-task*, TOT).
  - **Thông tin & Số liệu trích xuất từ bài báo:** Ngay trong khung **`20` phút**, nhóm ADHD suy giảm theo thời gian dốc hơn hẳn nhóm chứng: (a) Biến thiên RT ở bài test tỉnh táo giảm mạnh ở ADHD ($Z = -4.002, p < .001, r = 0.52$) trong khi nhóm chứng không đổi đáng kể ($Z = -0.878, p = .380, r = 0.11$; khác biệt TOT liên nhóm $Z = -3.254, p = .001, r = 0.42$); (b) Lỗi bỏ sót chú ý chọn lọc tăng ở ADHD ($Z = -3.553, p < .001, r = 0.46$) vs nhóm chứng ($Z = -1.098, p = .272, r = 0.14$; khác biệt TOT $Z = -3.343, p = .001, r = 0.44$); (c) Chú ý chia tách suy giảm cả RT ($Z = -2.876, p = .004, r = 0.37$; khác biệt TOT $r = 0.37, p = .004$) lẫn lỗi bỏ sót ($Z = -2.604, p = .009, r = 0.34$; chênh lệch khối cuối đạt cỡ lớn $r = 0.56, p < .001$).
  - **Ứng dụng trong ProPlan VA:** Bằng chứng sinh lý thần kinh trực tiếp nhất định ngưỡng mặc định phiên tập trung tại `20–25` phút (`work_interval_seconds = 1200–1500s`) và mục tiêu đơn nhất cho mỗi `session_goal` (`L1980`).

- **`[P11]` Albulescu et al. (2022) — *PLoS ONE*, 17(8), e0272460 | Tier: `[General Adult Meta-Analysis]`**
  - **Thiết kế & Cỡ mẫu:** Tổng quan hệ thống chuẩn PRISMA (sàng lọc `4.868` hồ sơ) và phân tích gộp hiệu ứng ngẫu nhiên từ 19 công bố gồm **22 mẫu nghiên cứu độc lập ($N = 2.335$)** về nghỉ vi mô (**$\le 10$ phút**).
  - **Thông tin & Số liệu trích xuất từ bài báo:** Nghỉ vi mô $\le 10$ phút cải thiện có ý nghĩa cảm giác tỉnh táo/năng lượng (**vigor**: $d = 0.36, p < .001; k = 9, n = 913$) và giảm mệt mỏi (**fatigue**: $d = 0.35, p < .001; k = 9, n = 803$). Hiệu quả trên hiệu suất khách quan toàn mẫu chưa đạt ý nghĩa ($d = 0.16, p = .116; k = 15, n = 1,132$), nhưng phân tích dưới nhóm chỉ ra **cải thiện rõ ở tác vụ thường nhật/sáng tạo**, không đủ hồi phục ở tác vụ đòi hỏi nhận thức rất cao; hồi quy gộp cho thấy **thời gian nghỉ dài hơn giúp hồi phục hiệu suất tốt hơn**, kết luận việc nhận thức hao tổn cao có thể cần nghỉ **`> 10` phút**. (Cơ chế tái kích hoạt mục tiêu sau ngắt quãng ngắn cũng được củng cố bởi `Ariga & Lleras, 2011`.)
  - **Ứng dụng trong ProPlan VA:** Biện minh mặc định nghỉ `5` phút (`300s`) để duy trì năng lượng giữa phiên, đồng thời bắt buộc cho phép tùy chỉnh khoảng nghỉ lớn hơn `10` phút trong UF7 cho công việc nặng.

- **`[P12]` Hupfeld, Abagis, & Shah (2019) — *ADHD Atten. Defic. Hyperact. Disord.*, 11(2), 191–208 | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** Nghiên cứu đăng ký trước kiểm định thang đo *Adult Hyperfocus Questionnaire (AHQ)* + CAARS trên hai mẫu người trưởng thành: **mẫu pilot (`n = 251`)** và **mẫu lặp lại (`n = 372`)**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Người lớn có mức triệu chứng ADHD cao hơn báo cáo **điểm *hyperfocus* tổng thể và khuynh hướng cao hơn có ý nghĩa** cùng tần suất các đợt tập trung sâu kéo dài lớn hơn ở cả `3` bối cảnh (học tập, sở thích, màn hình) và tình huống đời thực — chứng minh ADHD người lớn mang đặc trưng **dao động điều tiết chú ý hai cực** (tụt nhanh khi ít hứng thú vs đắm sâu khi vào luồng), không phải khả năng tập trung ngắn cố định. Các công trình đối chứng **Groen et al. (2020)** ($n=1.124$ cộng đồng + $n=78$ bệnh nhân ADHD) và **Ashinoff & Abu-Akel (2021)** bổ sung rằng *hyperfocus* phụ thuộc động lực tình huống và tương đồng trạng thái *flow* — bệnh nhân ADHD thực chất **ít *hyperfocus* hơn trong tác vụ học tập/xã hội bắt buộc**.
  - **Ứng dụng trong ProPlan VA:** Giải đáp hoàn toàn câu hỏi *"tại sao không khóa cứng Pomodoro 25/5?"*: giữ 25/5 làm mặc định khởi động, nhưng cho phép làm tiếp liền mạch giữ nguyên DND tại UF5 và tùy chỉnh thời lượng ở UF7.

- **`[S3]` Gmehlin et al. (2016) — *Arch. Clin. Neuropsychol.*, 31(4), 343–357 | Tier: `[Direct Adult ADHD]`**
  - **Thiết kế & Cỡ mẫu:** Phân tích phân phối phản ứng ex-Gaussian qua **3 khối thời gian của bài test cảnh giác bền vững `20` phút**, so sánh **$n = 24$ người lớn ADHD** với **$n = 24$ người chứng tương đồng**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Nhóm ADHD có độ dốc tăng mạnh ở tham số **$\tau$ (tần suất các phản ứng cực chậm phản ánh khoảng hẫng chú ý)** theo thời gian làm việc liên tục ngay trong `20` phút; đáng chú ý, khi kiểm soát thống kê sự gia tăng $\tau$ này, **khác biệt liên nhóm ở chú ý chia tách biến mất và giảm một phần ở chú ý chọn lọc**, đồng thời độ tăng $\tau$ tương quan thuận với triệu chứng ADHD đời thực tự báo cáo.
  - **Ứng dụng trong ProPlan VA:** Giải thích cơ chế sinh học vì sao phiên làm việc kéo dài khiến người dùng tích tụ các khoảng hẫng chú ý âm thầm làm kéo dài thời gian thực $\rightarrow$ cơ sở cho cắt phiên ngắn + học `k_buffer`.

- **`[S4]` Biwer et al. (2023) & Smits, Wenzel, & de Bruin (2025) (cùng Göksu et al., 2026) | Tier: `[University Students Applied to ADHD]`**
  - **Thiết kế & Cỡ mẫu:** `Biwer et al. (2023)` (`[S4a]`): thử nghiệm 1 ngày tự học thực tế trên **$N = 87$ SV** chia `3` nhóm: tự điều tiết (`n=35`), Pomodoro `24/6` (`n=25`), ngắn `12/3` (`n=27`). `Smits et al. (2025)` (`[S4b]`): thử nghiệm ngẫu nhiên phiên học `2` giờ trên **$N = 94$ SV** chia `3` nhóm: tự điều tiết (`n=25`), Pomodoro cứng `25/5` (`n=36`), Flowtime (`n=33`), phân tích bằng mô hình hỗn hợp tích lũy (CLMM). `Göksu et al. (2026)`: thử nghiệm đọc hiểu trên **$N = 176$ SV**.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Ở `[S4a]`, nhóm tự điều tiết kéo dài khối học và nghỉ lâu hơn dẫn tới **mệt mỏi & phân tâm cao hơn, tập trung & động lực thấp hơn** hai nhóm chia khối định sẵn dù mức nỗ lực và hoàn thành việc tương đương. Ở `[S4b]`, trên trung bình 2 giờ không có khác biệt tổng thể (`OR = 1.55, p = .200` Pomodoro vs tự điều tiết; `OR = 0.98, p = .953` Flowtime), nhưng phân tích độ dốc chỉ ra **Pomodoro cứng làm mệt mỏi tăng nhanh hơn** và cả Pomodoro lẫn Flowtime làm động lực giảm nhanh hơn theo thời gian (phương sai cá nhân `0.54, SD = 0.73`), kết luận ***"no one of these break-taking techniques should be more highly recommended over the others"***. `Göksu et al. (2026)` khẳng định kết quả học tương đương nhưng tự điều chỉnh nghỉ giữ tâm trạng tích cực hơn.
  - **Ứng dụng trong ProPlan VA:** Cân bằng chuẩn xác hai vế: dùng cấu trúc mặc định 25/5 ở UF2 để giảm gánh nặng tự điều tiết ban đầu (`[S4a]`), nhưng biến mọi thông số thành mặc định mềm có thể chỉnh ở UF7 (`[S4b]`).

- **`[S5]` Altmann, Trafton, & Hambrick (2014) — *J. Exp. Psychol. Gen.*, 143(1), 215–226 | Tier: `[General Adult Cognitive Psychology]`**
  - **Thiết kế & Cỡ mẫu:** Thực nghiệm phòng thí nghiệm có nhóm chứng đánh giá độ chính xác ghi nhớ vị trí trong chuỗi thao tác thủ tục theo trình tự khi xen các gián đoạn cực ngắn so với lượt không gián đoạn.
  - **Thông tin & Số liệu trích xuất từ bài báo:** Các gián đoạn ngắn trung bình chỉ **`2.8` giây làm tăng gấp đôi** tỷ lệ lỗi mất mạch trình tự (*sequence errors*), và gián đoạn **`4.4` giây làm tăng gấp ba** tỷ lệ lỗi trình tự ở các bước ngay sau khi quay lại, trong khi các lỗi thực thi không mang tính trình tự không bị ảnh hưởng — chứng minh gián đoạn nhỏ cắt đứt trực tiếp bộ nhớ ngữ cảnh nối tiếp.
  - **Ứng dụng trong ProPlan VA:** Trực tiếp dẫn đến `2` ràng buộc cốt lõi: (1) khi một Step bị chia $\ge 2$ phiên, `UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT` (`L1982`) và Tier-3 fallback (`ai_service.py:L5376-L5380`, `plan_service.py:L1291-L1298`) bắt buộc sinh `micro_task_text` dạng tín hiệu nối mạch đọc lại `3` dòng cuối để khôi phục vị trí chuỗi; (2) bảo vệ UF4 là *Raw Audio Zero-STT/LLM* không bật hộp thoại làm ngắt mạch tập trung.

---

### 6.3. Tài liệu Tham khảo Chuẩn APA 7th (12 Bài Lõi `[P1]`–`[P12]`, 8 Nhóm Bổ trợ `[S1]`–`[S8]` & Nghiên cứu Đối chứng Liên quan)

1. **`[P1]`** Solanto, M. V., Marks, D. J., Wasserstein, J., Mitchell, K., Abikoff, H., Alvir, J. M. J., & Kofman, M. D. (2010). Efficacy of meta-cognitive therapy for adult ADHD. *American Journal of Psychiatry*, 167(8), 958–968. https://doi.org/10.1176/appi.ajp.2009.09081123
2. **`[P2]`** Safren, S. A., Sprich, S., Mimiaga, M. J., Surman, C., Knouse, L., Groves, M., & Otto, M. W. (2010). Cognitive behavioral therapy vs relaxation with educational support for medication-treated adults with ADHD and persistent symptoms: A randomized controlled trial. *JAMA*, 304(8), 875–880. https://doi.org/10.1001/jama.2010.1192
3. **`[P3]`** Strålin, E. E., Thorell, L. B., Lundgren, T., Bölte, S., & Bohman, B. (2025). Cognitive behavioral therapy for ADHD predominantly inattentive presentation: Randomized controlled trial of two psychological treatments. *Frontiers in Psychiatry*, 16, 1564506. https://doi.org/10.3389/fpsyt.2025.1564506
4. **`[P4]`** Altgassen, M., Scheres, A., & Edel, M.-A. (2019). Prospective memory (partially) mediates the link between ADHD symptoms and procrastination. *ADHD Attention Deficit and Hyperactivity Disorders*, 11(1), 59–71. https://doi.org/10.1007/s12402-018-0273-x
5. **`[P5]`** Metcalfe, K. B., McFeaters, C. D., & Voyer, D. (2024). Time-perception deficits in attention-deficit/hyperactivity disorder: A systematic review and meta-analysis. *Developmental Neuropsychology*, 49(1), 1–24. https://doi.org/10.1080/87565641.2023.2293712
6. **`[P6]`** Zhu, Z., Yu, J., & Luo, Y. (2026). Scaffolding metacognition with GenAI: Exploring design opportunities to support task management for university students with ADHD. *Proceedings of the 2026 CHI Conference on Human Factors in Computing Systems (CHI '26)*, Article 1530, 1–24. https://doi.org/10.1145/3772318.3790697
7. **`[P7]`** Chen, J., Meng, Y., & Nie, K. (2026). "Not just me and my to-do list": Understanding challenges of task management for adults with ADHD and the need for AI-augmented social scaffolds. *Proceedings of the ACM on Human-Computer Interaction*, 10(6), 1–37. https://doi.org/10.1145/3816978
8. **`[P8]`** Carik, B., Ping, K., Ding, X., & Rho, E. H. R. (2025). Exploring large language models through a neurodivergent lens: Use, challenges, community-driven workarounds, and concerns. *Proceedings of the ACM on Human-Computer Interaction*, 9(1), 1–28. https://doi.org/10.1145/3701194
9. **`[P9]`** Gupta, I., & Buryi, P. (2026). How frontier LLMs adapt to neurodivergence context: A measurement framework for surface vs. structural change in system-prompted responses [Preprint]. *arXiv*. https://arxiv.org/abs/2605.00113
10. **`[P10]`** Tucha, L., Fuermaier, A. B. M., Koerts, J., Buggenthin, R., Aschenbrenner, S., Weisbrod, M., Thome, J., Lange, K. W., & Tucha, O. (2017). Sustained attention in adult ADHD: Time-on-task effects of various measures of attention. *Journal of Neural Transmission*, 124(Suppl. 1), 39–53. https://doi.org/10.1007/s00702-015-1426-0
11. **`[P11]`** Albulescu, P., Macsinga, I., Rusu, A., Șulea, C., Bodnaru, A., & Tulbure, B. T. (2022). "Give me a break!" A systematic review and meta-analysis on the efficacy of micro-breaks for increasing well-being and performance. *PLoS ONE*, 17(8), e0272460. https://doi.org/10.1371/journal.pone.0272460
12. **`[P12]`** Hupfeld, K. E., Abagis, T. R., & Shah, P. (2019). Living "in the zone": Hyperfocus in adult ADHD. *ADHD Attention Deficit and Hyperactivity Disorders*, 11(2), 191–208. https://doi.org/10.1007/s12402-018-0272-y
13. **`[S1]`** Prevatt, F. F., Proctor, B. E., Baker, L., Garrett, L., & Yelland, S. (2011). Time estimation abilities of college students with ADHD. *Journal of Attention Disorders*, 15(7), 531–538. https://doi.org/10.1177/1087054710370673
14. **`[S2]`** Gawrilow, C., Gollwitzer, P. M., & Oettingen, G. (2011). If-then plans benefit executive functions in children with ADHD. *Journal of Social and Clinical Psychology*, 30(6), 616–646. https://doi.org/10.1521/jscp.2011.30.6.616 *(cùng Wieber et al., 2015, https://doi.org/10.3389/fnhum.2015.00395 và Breitwieser & Reinelt, 2026, https://doi.org/10.1111/bjop.70065)*
15. **`[S3]`** Gmehlin, D., Fuermaier, A. B. M., Walther, S., Tucha, L., Koerts, J., Lange, K. W., Tucha, O. M., Weisbrod, M., & Aschenbrenner, S. (2016). Attentional lapses of adults with attention deficit hyperactivity disorder in tasks of sustained attention. *Archives of Clinical Neuropsychology*, 31(4), 343–357. https://doi.org/10.1093/arclin/acw016
16. **`[S4]`** Biwer, F., Wiradhany, W., oude Egbrink, M. G. A., & de Bruin, A. B. H. (2023). Understanding effort regulation: Comparing 'Pomodoro' breaks and self-regulated breaks. *British Journal of Educational Psychology*, 93(Suppl. 2), 353–367. https://doi.org/10.1111/bjep.12593 *(cùng Smits et al., 2025, https://doi.org/10.3390/bs15070861)*
17. **`[S5]`** Altmann, E. M., Trafton, J. G., & Hambrick, D. Z. (2014). Momentary interruptions can derail the train of thought. *Journal of Experimental Psychology: General*, 143(1), 215–226. https://doi.org/10.1037/a0030986
18. **`[S6]`** Liu, S., Cao, L., Lee, C. T., Shanbhag, N., Ma, R., & Lukoff, K. (2026). r/ADHD: Community-based understandings of time management challenges in digital environments [Preprint]. *arXiv*. https://arxiv.org/abs/2610.12629
19. **`[S7]`** Pinto, A., et al. (2025). "A little bit of a life raft" – Exploring the use and experiences of ChatGPT as a support tool among adults with ADHD. *OzCHI '25*, 50–67. https://doi.org/10.1145/3764687.3764713 *(cùng Jamshed et al., ASSETS '25, https://doi.org/10.1145/3663547.3746329)*
20. **`[S8]`** Antshel, K. M., McBride, N., & Knouse, L. E. (2026). Bridging the gap: Digital CBT for adults managing ADHD challenges. *Journal of Attention Disorders*, 30(3), 370–385. https://doi.org/10.1177/10870547251384462 *(cùng Stelz, Edel, & Altgassen, 2026, https://doi.org/10.1037/xap0000586)*

**Tài liệu Đối chứng / Bổ trợ Kiểm chứng Trích dẫn Trực tiếp trong Mục `6.2`:**
- Ariga, A., & Lleras, A. (2011). Brief and rare mental "breaks" keep you focused: Deactivation and reactivation of task goals preempt vigilance decrements. *Cognition*, 118(3), 439–443. https://doi.org/10.1016/j.cognition.2010.12.007
- Ashinoff, B. K., & Abu-Akel, A. (2021). Hyperfocus: The forgotten frontier of attention. *Psychological Research*, 85(1), 1–19. https://doi.org/10.1007/s00426-019-01245-8
- Barkley, R. A., Murphy, K. R., & Bush, T. (2001). Time perception and reproduction in young adults with attention deficit hyperactivity disorder. *Neuropsychology*, 15(3), 351–360. https://doi.org/10.1037/0894-4105.15.3.351
- Göksu, A., Wiradhany, W., & de Bruin, A. B. H. (2026). When to take a break: Comparing effects of systematic short (Pomodoro) and self-regulated breaks on subjective experience and actual learning. *Behavioral Sciences*, 16(7), 1158. https://doi.org/10.3390/bs16071158
- Groen, Y., Priegnitz, U., Fuermaier, A. B. M., Tucha, L., Tucha, O., Aschenbrenner, S., Weisbrod, M., & Garcia Pimenta, M. (2020). Testing the relation between ADHD and hyperfocus experiences. *Research in Developmental Disabilities*, 107, 103789. https://doi.org/10.1016/j.ridd.2020.103789
- Mette, C. (2023). Time perception in adult ADHD: Findings from a decade—A review. *International Journal of Environmental Research and Public Health*, 20(4), 3098. https://doi.org/10.3390/ijerph20043098
- Ptáček, R., Weissenberger, S., Goetz, M., Vňuková, M., Anders, M., & Raboch, J. (2022). Time estimation in adult ADHD and its clinical correlates. *Medical Science Monitor*, 28, e936849. https://pubmed.ncbi.nlm.nih.gov/35841140/
- Sprich, S. E., Knouse, L. E., Cooper-Vince, C., Burbridge, J., & Safren, S. A. (2010). Description and demonstration of CBT for ADHD in adults. *Cognitive and Behavioral Practice*, 17(1), 9–15. https://doi.org/10.1016/j.cbpra.2009.09.002

### 6.4. BibTeX Cho 12 Bài Lõi (`[P1]`–`[P12]`)

```bibtex
@article{solanto2010mct,
  author  = {Solanto, Mary V. and Marks, David J. and Wasserstein, Jeanette and Mitchell, Katherine J. and Abikoff, Howard and Alvir, Jose Ma. J. and Kofman, Michele D.},
  title   = {Efficacy of Meta-Cognitive Therapy for Adult ADHD},
  journal = {American Journal of Psychiatry},
  year    = {2010},
  volume  = {167},
  number  = {8},
  pages   = {958--968},
  doi     = {10.1176/appi.ajp.2009.09081123}
}

@article{safren2010cbt,
  author  = {Safren, Steven A. and Sprich, Susan E. and Mimiaga, Matthew J. and Surman, Craig and Knouse, Laura E. and Groves, Meghan and Otto, Michael W.},
  title   = {Cognitive Behavioral Therapy vs Relaxation With Educational Support for Medication-Treated Adults With ADHD and Persistent Symptoms: A Randomized Controlled Trial},
  journal = {JAMA},
  year    = {2010},
  volume  = {304},
  number  = {8},
  pages   = {875--880},
  doi     = {10.1001/jama.2010.1192}
}

@article{stralin2025caddi,
  author  = {Str{\aa}lin, Elinor Eskilsson and Thorell, Lisa B. and Lundgren, Tobias and B{\"o}lte, Sven and Bohman, Benjamin},
  title   = {Cognitive behavioral therapy for ADHD predominantly inattentive presentation: randomized controlled trial of two psychological treatments},
  journal = {Frontiers in Psychiatry},
  year    = {2025},
  volume  = {16},
  pages   = {1564506},
  doi     = {10.3389/fpsyt.2025.1564506}
}

@article{altgassen2019prospective,
  author  = {Altgassen, Mareike and Scheres, Anouk and Edel, Marc-Andreas},
  title   = {Prospective memory (partially) mediates the link between ADHD symptoms and procrastination},
  journal = {ADHD Attention Deficit and Hyperactivity Disorders},
  year    = {2019},
  volume  = {11},
  number  = {1},
  pages   = {59--71},
  doi     = {10.1007/s12402-018-0273-x}
}

@article{metcalfe2024time,
  author  = {Metcalfe, Kate B. and McFeaters, Corinna D. and Voyer, Daniel},
  title   = {Time-Perception Deficits in Attention-Deficit/Hyperactivity Disorder: A Systematic Review and Meta-Analysis},
  journal = {Developmental Neuropsychology},
  year    = {2024},
  volume  = {49},
  number  = {1},
  pages   = {1--24},
  doi     = {10.1080/87565641.2023.2293712}
}

@inproceedings{zhu2026scaffolding,
  author    = {Zhu, Zihao and Yu, Junnan and Luo, Yuhan},
  title     = {Scaffolding Metacognition with GenAI: Exploring Design Opportunities to Support Task Management for University Students with ADHD},
  booktitle = {Proceedings of the 2026 CHI Conference on Human Factors in Computing Systems (CHI '26)},
  year      = {2026},
  pages     = {1--24},
  doi       = {10.1145/3772318.3790697}
}

@article{chen2026socialscaffolds,
  author  = {Chen, Jingruo and Meng, Yibo and Nie, Kexin},
  title   = {"Not Just Me and My To-Do List": Understanding Challenges of Task Management for Adults with ADHD and the Need for AI-Augmented Social Scaffolds},
  journal = {Proceedings of the ACM on Human-Computer Interaction},
  year    = {2026},
  volume  = {10},
  number  = {6},
  pages   = {1--37},
  doi     = {10.1145/3816978}
}

@article{carik2025neurodivergent,
  author  = {Carik, Buse and Ping, Kaike and Ding, Xiaohan and Rho, Eugenia Ha Rim},
  title   = {Exploring Large Language Models Through a Neurodivergent Lens: Use, Challenges, Community-Driven Workarounds, and Concerns},
  journal = {Proceedings of the ACM on Human-Computer Interaction},
  year    = {2025},
  volume  = {9},
  number  = {1},
  pages   = {1--28},
  doi     = {10.1145/3701194}
}

@misc{gupta2026ndbench,
  author        = {Gupta, Ishan and Buryi, Pavlo},
  title         = {How Frontier LLMs Adapt to Neurodivergence Context: A Measurement Framework for Surface vs. Structural Change in System-Prompted Responses},
  year          = {2026},
  eprint        = {2605.00113},
  archivePrefix = {arXiv},
  primaryClass  = {cs.CL},
  url           = {https://arxiv.org/abs/2605.00113}
}

@article{tucha2017sustained,
  author  = {Tucha, Lara and Fuermaier, Anselm B. M. and Koerts, Janneke and Buggenthin, Rieka and Aschenbrenner, Steffen and Weisbrod, Matthias and Thome, Johannes and Lange, Klaus W. and Tucha, Oliver M.},
  title   = {Sustained attention in adult ADHD: time-on-task effects of various measures of attention},
  journal = {Journal of Neural Transmission},
  year    = {2017},
  volume  = {124},
  number  = {Suppl 1},
  pages   = {39--53},
  doi     = {10.1007/s00702-015-1426-0}
}

@article{albulescu2022microbreaks,
  author  = {Albulescu, Patricia and Macsinga, Irina and Rusu, Andrei and {\c{S}}ulea, Coralia and Bodnaru, Alexandra and Tulbure, Bogdan Tudor},
  title   = {"Give me a break!" A systematic review and meta-analysis on the efficacy of micro-breaks for increasing well-being and performance},
  journal = {PLoS ONE},
  year    = {2022},
  volume  = {17},
  number  = {8},
  pages   = {e0272460},
  doi     = {10.1371/journal.pone.0272460}
}

@article{hupfeld2019hyperfocus,
  author  = {Hupfeld, Kathleen E. and Abagis, Tessa R. and Shah, Priti},
  title   = {Living "in the zone": hyperfocus in adult ADHD},
  journal = {ADHD Attention Deficit and Hyperactivity Disorders},
  year    = {2019},
  volume  = {11},
  number  = {2},
  pages   = {191--208},
  doi     = {10.1007/s12402-018-0272-y}
}
```

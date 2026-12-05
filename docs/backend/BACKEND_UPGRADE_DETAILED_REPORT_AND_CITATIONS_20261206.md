# Báo cáo Chi tiết Nâng cấp Backend Theo 20 Bài báo Khoa học ADHD-I, Vá Lỗi E2E & Kiểm chứng Toàn trình

> **Ngày cập nhật:** 2026-12-06 | **Nhánh đích:** `origin/backend` (`f53b66d..6feab64`) & `feat/backend-papers-and-e2e-fixes-20261205` (`b630895`)
> **Phạm vi thực tế:** `8` file thay đổi (`+1,426 / -122` dòng), `0` thay đổi `mobile/`, `0` migration Alembic mới (`20261124_01`), `0` lệch hợp đồng W4-02 (`W4-02: artifacts up to date.`)

---

## 1. Tổng quan Điều hành & Phạm vi Đợt Nâng cấp (`f53b66d..6feab64`)

### 1.1. Bối cảnh & Chiến lược Nhánh
Đợt nâng cấp được phát triển trên nhánh sạch tách từ `origin/dev@db9c2a2` (nhánh có cây mã nguồn `backend/` giống nhau từng byte với `origin/backend@f53b66d`, SHA cây `f0eaaf6e91a5246a5d378443c248e283dabe6bf2`), **không** merge nhánh thử nghiệm cũ `origin/codex/uf1-contextual-planning@2a0795d` để tránh kéo lệch hợp đồng/schema. Từ nhánh cũ đó, nhóm chỉ chọn lọc 2 quy tắc prompt sạch cho UF1 (quy tắc `scope` 2 chiều và khóa 4 canonical `field_path`). Sau khi hoàn tất 4 vòng kiểm chứng và kiểm toán 3 subagent độc lập, toàn bộ các commit backend đã được cherry-pick sạch (`0` conflict) lên `origin/backend@f53b66d` để giữ nhánh `backend` hoàn toàn thuần backend (`0` file `mobile/` hay `docs/` thừa từ `dev`).

### 1.2. Chuỗi 4 Commit Đã Tích hợp Lên `origin/backend`

| Thứ tự | Commit SHA (`backend`) | Commit nguồn (`feat`) | Nội dung chính | Tệp ảnh hưởng |
| :---: | :--- | :--- | :--- | :--- |
| 1 | `e5fcdc0` | `3d355a5` | `fix(ci): use a YAML block for the Alembic check` (sửa dấu `: ` trong YAML scalar gây lỗi parse CI) | [`.github/workflows/backend-ci.yml`](../../.github/workflows/backend-ci.yml#L48-L50) |
| 2 | `459e08f` | `fc92f78` | `feat(backend): align UF2 prompts with ADHD-I evidence and fix UF1/UF6 E2E bugs` (`BP-01`..`BP-08` + 16 tests) | `5` file `backend/app/services/*.py` + `test_backend_papers_and_e2e_fixes_20261205.py` |
| 3 | `6b0809a` | `3e043eb` | `fix(uf1): harden deadline alias canonicalization and UF7 test offline isolation` (vá 2 edge case P2 + cô lập offline UF7 + 1 test) | [`draft_service.py`](../../backend/app/services/draft_service.py), [`test_backend_papers_and_e2e_fixes_20261205.py`](../../backend/tests/test_backend_papers_and_e2e_fixes_20261205.py) |
| 4 | `6feab64` | `b630895` | `test(ai): relax circuit-breaker timing threshold to prevent CI jitter flake` (`0.1s -> 0.5s`) | [`test_ai_service.py`](../../backend/tests/test_ai_service.py#L1802) |

Tổng diff trên `f53b66d..6feab64` (`8 files changed, +1,426 / -122`):
- `.github/workflows/backend-ci.yml` (`+2 / -1`)
- `backend/app/services/ai_service.py` (`103` ±)
- `backend/app/services/draft_service.py` (`184` ±)
- `backend/app/services/plan_service.py` (`15` ±)
- `backend/app/services/reschedule_service.py` (`81` ±)
- `backend/app/services/settings_service.py` (`20` ±)
- `backend/tests/test_ai_service.py` (`+1 / -1`)
- `backend/tests/test_backend_papers_and_e2e_fixes_20261205.py` (`+1,140`, `17` tests)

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

Tuân thủ kiến trúc Hybrid cốt lõi của ProPlan VA, LLM **không** tự cộng trừ ngày giờ, **không** tự chia phiên `Session`, và **không** nhân hệ số đệm $k_{\text{buffer}}$. **Metcalfe et al. (`[P5]`)** ($g = 0.688$, 824 cỡ hiệu ứng) và **Prevatt et al. (`[S1]`)** chứng minh người trưởng thành ADHD có sai lệch nhận thức thời gian mang tính cá nhân hóa rất cao nhưng mức tự tin chủ quan không giảm; do đó LLM chỉ ước lượng ở mức năng lượng trung bình bền vững và xuất cấu trúc ngữ nghĩa theo chỉ dẫn hành vi (`[P6]`–`[P9]`), còn `scheduler_engine.py` nắm 100% phép toán thời gian và $k_{\text{buffer}}$ học từ Moving Average 7–10 phiên gần nhất.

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
     - Bổ sung `_canonical_uf1_issue_field_path` ([`L1220-L1241`](../../backend/app/services/draft_service.py#L1220-L1241)) và `_summary_change_canonical_root` (`L1244-L1245`, đưa `availability_ref` về root `"availability"`): dải tiền tố `"summary."`, bảo toàn `"availability_ref.revision"` cho xung đột phiên bản (`SOURCE_CHANGED`), phân tách riêng `"goal"` với `"content" -> "description"`, ánh xạ `deadline` / `deadline_at` / `finish_by_at` / `time_constraint.*` $\rightarrow$ `"time_constraint"`, và quy mọi alias giờ rảnh (`free_time_slots`, `structured_free_windows`, `availability.*`) qua `_is_availability_clarification_issue` về `"availability"`.
     - Đồng bộ toàn diện trong `_analyze_draft_impl` (`active_keys` carry-over, `pending_fields`, `review_pending_fields`, `ai_field_roots`, `has_ai_avail`) và `patch_draft` ([`L2663-L2780`](../../backend/app/services/draft_service.py#L2663-L2780)): sử dụng `reviewed_canonical_roots` & `reviewed_summary_fields` để xóa sạch blocker cũ trên `free_time_slots`/`structured_free_windows` khi user patch `availability` (hoặc `availability_ref`), đồng thời **không bao giờ** cho `free_time_slots` làm bẩn `field_sources` và vẫn bắt buộc đi qua `_evaluate_summary_for_user(...)` nên không lọt dữ liệu rỗng/sai ngày.
2. **Bản vá gia cố P2 từ Audit trước Push (`6b0809a`):**
   - Tại [`L1230-L1241`](../../backend/app/services/draft_service.py#L1230-L1241): Đưa điều kiện `deadline` / `deadline_at` / `finish_by_at` / `time_constraint.*` lên **trước** `_is_availability_clarification_issue`, chặn nguy cơ `AI_AMBIGUOUS_TIME` có từ `"khung giờ"`/`"giờ rảnh"` trên `field_path="deadline"` bị map nhầm sang `"availability"`.
   - Tại [`L4092-L4093`](../../backend/app/services/draft_service.py#L4092-L4093): Đổi `is_avail_issue = _is_availability_clarification_issue(item, ...)` thành `is_avail_issue = canonical_fp == "availability"` để xử lý nhất quán cả các issue có tiền tố `"summary."` khi `avail_bypass_issues = True`.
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

#### B. Chỉnh sửa Kế hoạch Tự nhiên ([`UF2_CANDIDATE_ADJUSTMENT_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1968))
Đồng bộ yêu cầu chuẩn `C2` vào nhánh thêm/tách bước (`add_steps` & `split_steps`): `title` gọi tên hành động cụ thể ($\le 12$ từ), `expected_output` đủ tốt kiểm chứng được, `micro_task_prompt` 2 phút trực diện không rào đón (`[P6, P7, P9]`).

#### C. UF2 Nhịp 1B: [`UF2_SESSION_ENRICHMENT_SYSTEM_PROMPT`](../../backend/app/services/ai_service.py#L1972-L1984) (`Steps -> Sessions`)
Tinh gọn từ `1,462` xuống `1,446` ký tự ($\le 2,200$), chuẩn hóa 3 nguyên tắc cho Step tách $\ge 2$ phiên:
1. **`session_goal` đơn mục tiêu (`L1980`):** Chỉ chọn đúng 1 phần việc vừa khít trong `work_minutes` phút, tránh nhồi nhiều mục tiêu gây phân tán trong phiên 20–25 phút — **Tucha et al. (`[P10]`)** ($r=0.42\text{–}0.52$ ngay trong 20 phút), **Gmehlin et al. (`[S3]`)**, **Safren (`[P2]`)**, **Albulescu (`[P11]`)**.
2. **`expected_output` thực tế (`L1981`):** Là 1 điểm dừng kiểm chứng được cho phiên, hội tụ dần về đầu ra của Step ở mức thực tế không cầu toàn, hỗ trợ bước kết thúc hoạt động tường minh ở UF5 — **Strålin (`[P3]`)**, **Altgassen (`[P4]`)**, **Chen (`[P7]`)**.
3. **`micro_task_text` nối mạch (`L1982`):** Cấm từ rào đón (**`[P9]`**); từ `session_index >= 2` bắt buộc viết thành tín hiệu nối mạch *(mở lại đúng file/vị trí dở, đọc 3 dòng cuối phần trước và làm tiếp ngay)* để triệt tiêu chi phí mất ngữ cảnh — **Altmann, Trafton, & Hambrick (`[S5]`)** (gián đoạn `2.8`–`4.4` giây làm tăng gấp `2`–`3` lần lỗi mất mạch trình tự bước).

#### D. Đồng bộ Tier-3 Python Fallback ([`ai_service.py`](../../backend/app/services/ai_service.py#L5068), [`plan_service.py`](../../backend/app/services/plan_service.py#L1291-L1298))
- `_fallback_decompose_task` (`ai_service.py:L5068`): gán `cognitive_load="light" if idx == 0 else "medium"` thay vì gán `"medium"` cho Bước 1 (`[P6, P8]`).
- `_fallback_enrich_split_sessions` (`ai_service.py:L5376-L5380`) và `_fallback_continuation_micro` (`plan_service.py:L1291-L1298`): sinh cue *"Mở lại tài liệu đang làm dở của '{title_prefix}', xem nhanh 3 dòng cuối phần trước và làm tiếp phần {i}/{n}."* với cắt độ dài động `max_title = max(20, min(120, 300 - len(prefix_txt) - len(suffix_txt)))` — đảm bảo phần hậu tố cue nối mạch `"làm tiếp phần {i}/{n}"` không bao giờ bị xén mất khi `step_title` dài tối đa `255` ký tự (`[S5]`).

---

### 3.3. Nhóm UF6/UF7 — Vá `BUG-06` Layer A ([`reschedule_service.py`](../../backend/app/services/reschedule_service.py), [`settings_service.py`](../../backend/app/services/settings_service.py), [`ai_service.py`](../../backend/app/services/ai_service.py#L5762-L5768))

- **Vấn đề `BUG-06` Layer A:** Khi đổi cài đặt UF7 (như `40p -> 25p`) mà các phiên đã chốt không có phiên nào thay đổi (`sessions_to_move == []`, `sessions_to_add == []`, `sessions_to_cancel == []`, `steps_to_add == []`), UF6 trước đây vẫn phát câu giải thích mặc định *"Mình đã tính lại phương án... / sắp xếp lại các phiên..."*.
- **Giải pháp (`BP-07`, `BP-08`):**
  - Thêm `_has_schedule_diff(changes)` (`reschedule_service.py:L137-L144`) và nhánh copy mới `"setting_changed_no_schedule_diff"` (`ai_service.py:L5762-L5768`) với thông điệp trung thực, giữ giọng Guilt-free đồng hành (*"Các phiên đã xếp hiện tại đều phù hợp với cài đặt mới nên không cần thay đổi giờ; bạn có thể áp dụng để lưu nhịp làm việc mới cho các phiên tiếp theo."*).
  - Thêm `_call_uf6_explanation_and_tier(...)` (`reschedule_service.py:L184-L200`) dùng `inspect.signature` để kiểm tham số `has_schedule_diff`, bảo toàn tương thích 100% với các unit-test monkeypatch 2 tham số cũ (không nuốt `TypeError`).
  - Mở rộng `preview_settings_change_context` trả về 5-tuple kèm `_has_schedule_diff(changes)` (`L4221-L4250`), cập nhật đủ 2/2 điểm gọi trong `settings_service.py` (`apply_settings_change` `L1017-L1090` và `respond_to_suggestion` `L1999-L2060`) và đồng bộ cả `_build_normal_proposal_plan`, `create_proposal`, `generate_settings_change_empathy`, `create_settings_change_proposal` (kèm guard đối chiếu `precomputed_has_schedule_diff == actual_has_schedule_diff`), và `rebuild_proposal`.

---

### 3.4. Nhóm CI, 17 Test Hồi quy Mới & Vá Flake ([`.github/workflows/backend-ci.yml`](../../.github/workflows/backend-ci.yml#L48-L50), [`test_backend_papers_and_e2e_fixes_20261205.py`](../../backend/tests/test_backend_papers_and_e2e_fixes_20261205.py), [`test_ai_service.py`](../../backend/tests/test_ai_service.py#L1802))

- **CI YAML Fix (`e5fcdc0`):** Cherry-pick sửa lỗi block scalar `run: |` tại `.github/workflows/backend-ci.yml:48-50` để bước kiểm tra `alembic heads` trên GitHub Actions không lỗi cú pháp YAML.
- **Test Timing Flake (`6feab64`):** Trong khi chạy toàn bộ suite 1,452 test (`0.135s < 0.1s`), `test_circuit_breaker_all_providers_open_returns_tier3_immediately` (`tests/test_ai_service.py:L1802`) dính biến động GC/CPU dù nhánh `OPEN` ở `ai_service.py:L2703-L2707` thoát thực tế trong `0.00ms–16.00ms` (nhanh gấp >280× so với `AI_UF1_TIMEOUT_SECONDS = 4.5s`). Đã nới ngưỡng thành `self.assertLess(elapsed, 0.5)` (giữ nguyên `assert_not_awaited()` cho cả Gemini & Groq).
- **17 Test Hồi quy Mới (`test_backend_papers_and_e2e_fixes_20261205.py`):**

| Nhóm | Tên hàm test | Mục tiêu kiểm chứng |
| :--- | :--- | :--- |
| **BP-01** | `test_bp01_analyze_draft_canonicalizes_free_time_slots_and_dedupes_availability_question` | Chuẩn hóa `free_time_slots` / `structured_free_windows` $\rightarrow$ `availability`, khử trùng lặp câu hỏi rảnh |
| **BP-01** | `test_bp01_analyze_draft_legacy_carryover_canonicalizes_active_keys_and_resolves` | Mang chuyển `active_keys` phiên trước và tự giải quyết blocker khi user bổ sung giờ |
| **BP-01** | `test_bp01_goal_review_issue_preserved_and_not_cleared_by_description_patch` | Bảo toàn `goal` review issue, không bị xóa nhầm khi patch `description` |
| **BP-01 (P2)** | `test_bp01_deadline_alias_and_summary_prefixed_avail_canonicalization` | Ưu tiên `deadline` $\rightarrow$ `time_constraint` và `summary.free_time_slots` $\rightarrow$ `availability` |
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

*(Trong `_make_uf7_client_env` của tệp test này, `reschedule_service.ai_service` cũng được cô lập về bản offline không key để tránh chạm cấu hình `.env` cục bộ.)*

---

## 4. Kết quả Kiểm chứng Toàn diện (`[VERIFIED]`)

### 4.1. Static Analysis, Hợp đồng API & Kiểm toán Đa Tầng

| Cổng kiểm chứng | Phạm vi / Commit | Kết quả trực tiếp |
| :--- | :--- | :--- |
| **Static Hygiene (`diff --check`, `ruff`, `ty`)** | Trước & sau mỗi commit đến `6feab64` | Exit `0`, `All checks passed!` |
| **Schema & Contracts (`alembic heads`, `export_w4_contracts --check`)** | Đến `6b0809a` / `6feab64` | `20261124_01 (head)` & `W4-02: artifacts up to date.` |
| **Targeted 24 Suites (Subagent 3 `48eaab5f` trên `fc92f78`)** | 24 file test UF1/UF2/UF6/UF7/Contracts/Hardening | **`433 passed, 0 failed, 0 skipped, 48 subtests passed`** (`270.25s`) |
| **Targeted 8 Suites sau vá P2 (`3e043eb`, `task-19897`)** | Contracts, `test_backend_papers_...`, restart, UF1, UF6, UF7 | **`141 passed in 38.20s`** (`0` failed) |
| **Parity Cherry-Pick (`6b0809a`)** | Contract + `test_backend_papers_...` trên `origin/backend` | **`23 passed in 7.42s`** (`0` failed) |
| **Sửa Flake Timing (`6feab64`, `task-19945`)** | Toàn bộ `tests/test_ai_service.py` | **`60 passed, 1 warning, 48 subtests passed in 8.90s`** (`0` failed) |
| **Stage 4 Gatekeeper (`9f8127a2`) & Pre-Push (`a5ab0ec0`)** | Bảo mật & cây thư mục | **`PASS (GO)`** — `0 P0`, `0 P1`, `0` secret leak, `HEAD:backend` trùng từng byte |

### 4.2. Full Backend Pytest Suite
- Trên bản `6b0809a`: **`1,451 passed, 4 skipped, 48 subtests passed in 311.83s`**, với duy nhất 1 timing flake tại `tests/test_ai_service.py::TestAIService::test_circuit_breaker_all_providers_open_returns_tier3_immediately` (`0.135s < 0.1s`), đã được khắc phục ở commit cuối **`6feab64`** và xác minh **`60/60 PASS`**.
- Trên bản `fc92f78` (`task-19542` / `task-19593`): **`1,450 passed, 4 skipped, 48 subtests passed`**; ca `test_live_planning_restart.py` khi tách riêng với `NO_PROXY=127.0.0.1,localhost` (tránh `HTTP_PROXY` chặn loopback `127.0.0.1`) đạt **`1 passed in 6.71s`**.

### 4.3. Benchmark 30 Voice Thật trên Docker Desktop PostgreSQL 16 (`Gate 3A`)
Chạy trên Docker PG16 `proactive_bench_papers_20261205` (`alembic` `20261124_01`), `CALENDAR_PROVIDER_MODE="fake"`, `reference_now = 2026-11-24T10:00:00+07:00`, gồm **`28` voice người thật (`HUMAN_VOICE_28`)** và **`2` voice TTS (`EDGE_TTS_AUDIO`: `S01`, `S02`)**:

- **STT `200 OK`:** **`29 / 30`** qua `elevenlabs` (`1,841.8ms`–`4,190.7ms`). `T32` gặp `504 STT_TIMEOUT` ngoài mạng ở lượt sạch cuối (`task-19748`; ở lượt `task-19728` trước đó 6 phút, `T32` qua ElevenLabs $\rightarrow$ `BUG-02` unlock $\rightarrow$ UF2 `201`).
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
| `T32` | `HUMAN_VOICE_28` | `504` (`STT_TIMEOUT`) | — | — | — | skip (`STT_TIMEOUT`) | *(Timeout ElevenLabs ở lượt cuối; lượt `task-19728` đạt `201`)* |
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
| **Tại sao LLM không tự tính giờ và cộng buffer `k_buffer`?** | **Metcalfe et al. (`[P5]`, $g=0.688$)** & **Prevatt et al. (`[S1]`)** cho thấy sai lệch ước lượng thời gian mang tính cá nhân hóa mạnh theo từng người, nên Python `scheduler_engine.py` nắm 100% phép toán lịch và học `k_buffer` theo Moving Average 7–10 phiên gần nhất. |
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

### 6.2. Tài liệu Tham khảo Chuẩn APA 7th (12 Bài Lõi `[P1]`–`[P12]` + 8 Nhóm Bổ trợ `[S1]`–`[S8]`)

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

### 6.3. BibTeX Cho 12 Bài Lõi (`[P1]`–`[P12]`)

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
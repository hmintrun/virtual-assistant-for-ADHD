# Nghiên cứu & Đặc tả Kỹ thuật Issue #99: Tách hệ số tốc độ cá nhân `c_pace(g)` khỏi hệ số đệm `k_buffer` (FB22)

**Ngày:** 2026-12-10  
**Phạm vi:** Backend Planning / UF2 / UF7 (`adaptation.py`, `durations.py`, `scheduler_engine.py`)  
**Issue liên quan:** `#99` — *Backend (UF2/UF7): Tách hệ số tốc độ cá nhân c_pace(g) khỏi hệ số đệm k_buffer (FB22)*

---

## 1. Động lực & Vấn đề của mô hình cũ

Trong kiến trúc A20 trước đây (`evaluate_buffer_adaptation`), toàn bộ độ lệch giữa thời lượng làm việc thực tế `actual_work_seconds` và ước lượng gốc `estimated_base_seconds` được nén vào **một hệ số vô hướng duy nhất** `k_buffer ∈ [1.0, 2.0]`. Mô hình gộp chung này tạo ra 3 giới hạn thực tế:

1. **Xung đột đa nhóm nhận thức:** Một người dùng có thể giải thuật toán/code (`analytical`) chậm hơn dự kiến 30–40% nhưng làm việc vặt/lặp (`routine`) nhanh hơn 15–25%. Một `k_buffer` dùng chung khiến nhóm nặng bị lố giờ liên tục, còn nhóm nhẹ bị cấp dư thời gian.
2. **Không cho phép rút ngắn (< 1.0):** `k_buffer` bị khóa trong `[1.0, 2.0]` để đóng vai trò đệm an toàn; do đó không thể phản ánh tốc độ làm nhanh hơn dự kiến ở các bước quen tay.
3. **Nhầm lẫn "tốc độ trung bình" với "độ bất định an toàn":** Khi người dùng đã chọn `k_buffer = 1.2` làm đệm phòng rủi ro, việc tăng `k_buffer` lên để bù độ lệch tốc độ làm mất ý nghĩa trực giác của cài đặt bảo vệ trong UF7.

---

## 2. Mô hình Toán học & Tách vai trò (`c_pace(g)` vs `k_buffer`)

### 2.1. Công thức tính thời lượng làm việc dự kiến

Giữ nguyên `Step.estimated_base_seconds` (ước lượng chuẩn trung lập của Step), phân tách thời lượng thành hai lớp trực giao:

$$W_{\text{planned}}(s) = \left\lceil \text{estimated\_base\_seconds}(s) \times c_{\text{pace}}(g(s)) \times k_{\text{buffer}} \right\rceil$$

Trong đó:
- $g(s) \in \{\text{analytical}, \text{writing\_synthesis}, \text{creative\_open}, \text{routine}, \text{general}\}$: nhóm nhận thức chuẩn hóa của Step (`classify_cognitive_group`).
- $c_{\text{pace}}(g) \in [0.75, 1.50]$: hệ số tốc độ cá nhân kỳ vọng cho nhóm $g$, bước làm tròn `0.05` (`ROUND_HALF_UP`). Mặc định `pace_multiplier = 1.0` giữ tương thích ngược 100% cho các caller cũ.
- $k_{\text{buffer}} \in [1.00, 2.00]$: hệ số đệm dự phòng cho **phần dư bất định** sau khi đã chuẩn hóa theo $c_{\text{pace}}(g)$, luôn ưu tiên 100% giá trị người dùng cài (`k_user`).

---

## 3. Phân tích & Giảm thiểu 4 Rủi ro Thiết kế

| Rủi ro | Cơ chế phát sinh | Biện pháp kỹ thuật triển khai |
| :--- | :--- | :--- |
| **1. Nhân đôi (Double-counting)** | Cả `c_pace(g)` và `k_buffer` cùng học trực tiếp trên tỷ số thô `actual / base`, khiến hệ số nhân tích tụ `1.25 * 1.25 = 1.56`. | `evaluate_pace_and_buffer` tính `c_pace(g)` trước, sau đó đánh giá `k_buffer` **chỉ trên phần dư đã tách tốc độ**: $r_{\text{res}, i} = \frac{\text{actual}_i}{\text{base}_i \cdot c_{\text{pace}}(g_i)}$. Dùng P75 nội suy của phần dư đã chặn ngoại lai để thử nghiệm biên dự phòng. Trung vị phần dư đo độ lệch điển hình; P75 còn phản ánh các lượt chậm. Chỉ đưa ra gợi ý khi qua ngưỡng và cooldown. |
| **2. Khởi đầu lạnh (Cold-start)** | Khi nhóm $g$ mới có `0..3` mẫu, trung vị mẫu biến động mạnh theo 1–2 phiên ngẫu nhiên. | Áp dụng **Empirical Bayes shrinkage**: $c_{\text{raw}}(g) = w_g \cdot \tilde{r}_g + (1 - w_g) \cdot c_{\text{prior}}$ với $w_g = \frac{n_g}{n_g + k_{\text{shrink}}}$ ($k_{\text{shrink}} = 5.0$). Tại $n_g = 0$ dùng `1.0` với miền mặc định, kể cả khi đã có mẫu của nhóm khác; $n_g = 3 \Rightarrow w_g = 0.375$; $n_g = 7 \Rightarrow w_g = 0.583$; $n_g = 10$ (cửa sổ trượt) $\Rightarrow w_g = 0.667$. Với nhóm có mẫu, `prior` chỉ dùng tâm toàn cục khi tổng mẫu sạch `>= 5`. |
| **3. Nhiễu ước lượng AI & Quên tắt timer** | Một phiên quên tắt timer (`actual / base >= 2.5x`, hoặc `forgotten_timer=True`) hay một Step LLM ước lượng lệch mạnh làm vọt hệ số. | Giữ bộ lọc A20 (`status="completed"`, `scope_modified=False`, `actual_source in ("timer_proxy", "self_report")`, khử trùng/xung đột `step_id`), đồng thời **loại ngoại lai** `forgotten_timer=True` hoặc tỷ số $> 2.50$ (`outlier_ratio_cutoff=2.50`, ghi vết tại `excluded_outlier_refs`), và **Winsorize** các tỷ số còn lại vào $[0.65, 1.85]$ trước khi lấy trung vị. |
| **4. Minh bạch nhận thức (W3C COGA)** | Người dùng ADHD mất tin tưởng nếu thời lượng thay đổi khó hiểu hoặc mang cảm giác bị đánh giá chậm chạp. | Trả về object `estimation_basis` giải thích bằng ngôn ngữ dễ hiểu (`plain_language_summary`), công thức minh bạch (`formula`), số lượng mẫu từng nhóm (`sample_count`), trọng số shrinkage, và cờ `user_override_respected=True` khẳng định không bao giờ âm thầm ghi đè `k_user`. |

---

## 4. Kết quả Mô phỏng Thực nghiệm (`test_issue99_pace_and_buffer.py`)

Chạy mô phỏng có seed cố định (`seed=20261210`, `n_steps=180`, 170 mẫu thực thi sạch + 10 mẫu quên tắt timer ở mức `3.2x` trên 3 nhóm nhận thức `analytical=1.40x`, `writing_synthesis=1.15x`, `routine=0.75x`, `±8%` nhiễu ngẫu nhiên, khởi điểm `k_buffer=1.35` và áp dụng gợi ý A20 hợp lệ sau cooldown 7 ngày):

| Chỉ số đo | Mô hình cũ (gộp `k_buffer`) | Mô hình mới (`c_pace(g)` + `k_buffer`) | Mức cải thiện |
| :--- | :---: | :---: | :--- |
| **MAE ước lượng điểm** ($\|\text{base}\cdot c_{\text{pace}} - \text{actual}\|/\text{base}$ vs gốc) | `0.2651` (26.51%) | `0.1031` (10.31%) | Giảm **61.1%** sai số ước lượng |
| **MAE kế hoạch** ($\|\text{planned} - \text{actual}\|/\text{base}$) | `0.2391` (23.91%) | `0.1388` (13.88%) | Giảm **41.9%** sai số kế hoạch |
| **Tỷ lệ lố giờ (Overrun rate)** | `0.5588` (55.88%) | `0.1529` (15.29%) | Giảm **40.59 điểm %** |
| **Số gợi ý `k_buffer` hợp lệ** | `1` (`k: 1.35 -> 1.1`) | `1` (`k: 1.35 -> 1.1`) | Ổn định, không spam |
| **`c_pace(g)` hội tụ cuối kỳ** | không phân biệt nhóm | `analytical=1.30`, `writing_synthesis=1.10`, `routine=0.85` | Phản ánh đúng độ khó nhóm |

---

## 5. Tích hợp UF2 và UF7

UF2 xếp lịch, kiểm tra khả thi và lưu ảnh chụp `estimation_basis` khi chốt. UF7 dùng P75 của phần dư và lưu cơ sở của gợi ý khi tạo. Các DTO cũ nhận null và lịch đã chốt trước migration dùng pace 1.0. Các dự đoán mới có thể học từ lịch sử hợp lệ của Step cũ.

- `calculate_buffered_work(..., pace_multiplier=1.0)` và `prepare_step_durations(..., pace_multiplier=1.0)` bảo toàn hành vi của caller hiện tại khi không truyền hệ số pace.
- `evaluate_buffer_adaptation` giữ nguyên chữ ký & ngữ nghĩa Pilot A20 cho mọi caller/test hiện có; `evaluate_pace_and_buffer`, `classify_cognitive_group`, và `COGNITIVE_GROUPS` được export qua `scheduler_engine.py` để tích hợp an toàn ở luồng UF2/UF7.

Phân loại ưu tiên metadata nhóm hợp lệ. Với văn bản, dùng từ khóa nguyên từ xuất hiện đầu tiên để các từ con như `test` trong `contest` không đổi nhóm.

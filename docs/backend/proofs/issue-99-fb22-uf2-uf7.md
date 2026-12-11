# Minh chứng FB22 cho issue #99

UF2 tính thời lượng làm việc bằng `ceil(base_seconds × c_pace(g) × k_user)`. UF7 lấy P75 của `actual / (base_seconds × c_pace(g))` để gợi ý mức dự phòng. Ước lượng gốc và mức dự phòng có hiệu lực vẫn được lưu riêng. Nhịp đã dùng được lưu khi chốt để UF5 và UF6 quy đổi thời lượng nhất quán.

## Benchmark trước và sau

Mô phỏng dùng seed `20261210`, 180 Step mỗi hồ sơ, 170 mẫu được chấm trong mỗi lượt, với nhiễu ±8% và 10 lần timer ghi thành 3,2 lần ước lượng gốc. Cả hai phương án dùng cùng đầu vào theo thứ tự thời gian và bắt đầu với `k=1.35`. Dự đoán chỉ dùng lịch sử đã có trước Step đang được chấm. MAE là trung bình của `abs(planned_seconds − actual_seconds) / base_seconds`. Overrun là tỷ lệ `actual_seconds > planned_seconds`.

Bốn lượt đầu giả lập người dùng chấp nhận gợi ý. A20 tính trung vị tỷ số thô. FB22 dùng đúng các hàm tính thời lượng và gợi ý ở backend. Lượt riêng giả lập người dùng luôn từ chối kèm phản hồi làm phiền và giữ nguyên cài đặt. Số lượt gợi ý trong lượt này là chỉ số thay thế cho mức độ gây phiền, đo trong 60 ngày với cooldown 14 ngày.

| Hồ sơ (phân tích / viết / lặp lại) | MAE A20 → FB22 | Overrun A20 → FB22 | Gợi ý khi chấp nhận A20 → FB22 | Gợi ý khi từ chối A20 → FB22 |
| --- | ---: | ---: | ---: | ---: |
| Khác biệt theo nhóm (1,40 / 1,15 / 0,75) | 23,91% → 13,87% | 55,88% → 15,29% | 1 → 1 | 4 → 5 |
| Chủ yếu lâu hơn ước lượng (1,65 / 1,30 / 1,00) | 23,58% → 13,76% | 44,12% → 20,00% | 0 → 1 | 0 → 4 |
| Chủ yếu nhanh hơn ước lượng (1,15 / 0,90 / 0,70) | 18,96% → 12,06% | 31,76% → 11,76% | 1 → 1 | 5 → 5 |
| Các nhóm gần nhau (1,10 / 1,05 / 1,00) | 7,90% → 7,03% | 20,59% → 22,94% | 1 → 1 | 5 → 5 |
| Trung bình hoặc tổng lượt | **18,59% → 11,68%** | **38,09% → 17,50%** | **3 → 4** | **14 → 19** |

Kịch bản các nhóm gần nhau dùng ít đệm hơn sau khi chấp nhận gợi ý. MAE giảm và tỷ lệ vượt giờ tăng 2,35 điểm phần trăm. Khi luôn từ chối, số lượt gợi ý tăng ở hai hồ sơ. Cooldown vẫn giới hạn tối đa 5 lượt trong 60 ngày mô phỏng. Kết quả này đo trên dữ liệu tổng hợp, chưa có phản hồi trực tiếp từ người dùng.

## Đầu vào và kết quả API

Bài test HTTP dùng một bước “Debug API” có thời lượng gốc 1.200 giây (20 phút), lịch sử cùng nhóm với tỷ số thực tế/gốc 1,40, mức dự phòng hiệu lực 1,20. Mỗi hàng có thêm một Step đổi phạm vi và một bản ghi timer 3,2 lần. Hai mẫu này bị loại. Một tài khoản khác có 10 bước cùng nhóm và không ảnh hưởng dự đoán.

| Số mẫu hợp lệ trong lịch sử | `sample_count` dùng cho nhóm | `shrinkage_weight` | `pace_multiplier` | `buffer_multiplier` | Làm chính đã xếp | Dự phòng trong tổng |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 0 | 0,0000 | 1,00 | 1,20 | 1.440 giây (24 phút) | 240 giây |
| 3 | 3 | 0,3750 | 1,15 | 1,20 | 1.656 giây (27,6 phút) | 276 giây |
| 7 | 7 | 0,5833 | 1,35 | 1,20 | 1.944 giây (32,4 phút) | 324 giây |
| 15 | 10 | 0,6667 | 1,35 | 1,20 | 1.944 giây (32,4 phút) | 324 giây |

Các giá trị trong `estimation_basis` tương ứng với nhóm `analytical`, `outlier_excluded_count=1` và `user_override_respected=true`. Khi chuyển sang “Dọn inbox”, nhóm `routine` có 0 mẫu ở cả bốn hàng và vẫn dùng pace 1,00. Sau chốt, đọc lại Task trả đúng cơ sở ước lượng. Thay mức dự phòng từ 1,20 lên 1,40 giữ nguyên pace 1,35, chờ duyệt UF6 và xếp đúng **2.268 giây** sau khi duyệt.

UF7 với 6 mẫu tỷ số 1,00 và 4 mẫu 1,55 trả `pace_by_group.routine=1.0`, `residual_p75=1.55`, gợi ý 1,55. Hai lần đọc trả cùng gợi ý và cài đặt thủ công vẫn là 1,30. Với 10 mẫu tỷ số 1,60 cùng nhóm, UF7 ghi nhận tốc độ trong ước lượng và không tạo gợi ý đệm bổ sung ở mức hiện hành 1,20.

## Tương thích và văn bản giải thích

- SQLite nâng từ revision `20261211_01` lên head với Step đã có từ trước. Giá trị cũ giữ nguyên và snapshot để trống tương ứng pace 1,00. Downgrade giữ lại Step.
- PostgreSQL 16 tạm trên localhost chạy Alembic đến head và qua 4 ca HTTP UF7 về biên 7 mẫu, cửa sổ 10, cooldown và duyệt gợi ý qua UF6.
- `plain_language_summary` dùng câu ngắn như “Ước lượng dựa trên 7 bước tương tự bạn đã làm. Lịch dùng mức dự phòng trong cài đặt của bạn.” Công thức và các hệ số nằm trong các trường riêng. Rà soát văn bản dựa trên mục 4.4 của [W3C COGA](https://www.w3.org/TR/coga-usable/#use-clear-and-understandable-content).
- Mẫu gốc của LLM được giữ để truy vết. Lọc ngoại lai, Winsorize và shrinkage giảm ảnh hưởng của ước lượng gốc bị lệch. Kết quả lịch sử phản ánh sai lệch quan sát được theo nhóm nên vẫn có thể bao gồm thiên lệch của ước lượng gốc.

## Chạy lại

Từ `backend/`:

```powershell
python -m pytest tests/test_issue99_pace_and_buffer.py -q -s
python -m pytest tests/test_issue99_fb22_api.py tests/test_issue96_uf2_decomposition_reuse.py tests/test_issue97_partial_step_and_buffer.py -q
python -m scripts.export_w4_contracts --check
```

Để lặp lại phép thử PostgreSQL, đặt `DATABASE_URL` và `PROACTIVE_TEST_PG_URL` về cùng một DB thử nghiệm trống. Chạy `python -m alembic upgrade 20261211_01`, `python -m alembic upgrade head` rồi chạy:

```powershell
python -m pytest tests/test_w4_12b_a20_qa_handoff.py -k "boundary_below or sliding_window or cooldown_boundary or response_409" -q
```

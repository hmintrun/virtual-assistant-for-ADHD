## UF6 xử lý ngày dời phiên và tính quỹ giờ trong khoảng yêu cầu

Refs #168

- Từ chối ngày đã qua, ngày sai hoặc thứ và ngày mâu thuẫn khi người dùng yêu cầu dời lịch. Giữ cách dời tự động khi không nêu mốc.
- Tìm phiên đích trong ngày địa phương đã chọn, kể cả trước 09:00. Các phiên nối tiếp vẫn có thể dời sang ngày khác theo #74.
- Với một phiên, giới hạn cả quỹ giờ và gợi ý trong ngày đã yêu cầu, đến hạn chót nếu hạn đến sớm hơn. Phân biệt thời gian làm với độ dài khung gồm nghỉ.

### Benchmark độ đúng

Cùng bộ `tests/test_issue168_requested_window.py` trên backend gốc `6c1ee45` và bản sửa. Thử HTTP tại chỗ qua ASGI, SQLite tạm, lịch mô phỏng, không gọi nhà cung cấp AI. Mỗi ca tạo lại dữ liệu. Cố định 00:15 ngày 13/12/2026 ở Asia/Ho_Chi_Minh. Phiên gốc 09:00–09:35 ngày 15/12, hạn 20:00 ngày 16/12. Lịch cơ sở có 120 phút rảnh ngày 15 và ba khung 15 phút ngày 16. Ca đối chứng sáng sớm thêm 07:00–08:00. Đây là phép đo độ đúng, thời gian chạy pytest còn phụ thuộc môi trường.

| Nhóm | Trước | Sau |
|---|---:|---:|
| Ngày đã qua hoặc không có thật | 0/6 | 6/6 |
| Ngày trống, giờ rời rạc, sát hạn | 0/4 | 4/4 |
| Dời đúng giờ, giữ giờ gốc, tự động khi không nêu ngày | 3/3 | 3/3 |
| Sáng sớm hôm nay hoặc ngày mai | 0/3 | 3/3 |
| Ngày trống nhưng ngày sau có chỗ | 0/1 | 1/1 |
| **Tổng** | **3/17 (17,6%)** | **17/17 (100%)** |

| Yêu cầu trong issue | Trước | Sau |
|---|---|---|
| giờ sang ngày 16 tháng 12 năm 2006 | Có thể chốt 09:30 ngày 15/12/2026 | HTTP 422, yêu cầu chọn lại ngày |
| Dời sang ngày mai | HTTP 409, báo lịch đã đúng giờ | HTTP 201, không thể chốt, 0 giây rảnh ngày 14 |
| Dời sang 16/12/2026 | 9.900 giây rảnh | 2.700 giây rảnh, khung dài nhất 900, cần liên tục 2.100 kể cả 300 giây nghỉ, thiếu 0 giây làm |
| Dời sang 19:55 ngày 16/12/2026 | 9.900 giây rảnh | 0 giây rảnh, thiếu 1.800 giây làm, vượt hạn |

Mỗi lần POST thành công đều kiểm tra GET trả lại cùng `feasibility` và `proposed_changes`. Sau mọi yêu cầu đều kiểm tra giờ, trạng thái cùng phiên bản của phiên gốc trong cơ sở dữ liệu.

### Chạy lại

Từ `backend`, dùng cùng file kiểm thử trên từng phiên bản.

```sh
uv run pytest -q tests/test_issue168_requested_window.py -k "not date_only_noop_before_nine"
uv run pytest -q tests/test_issue168_requested_window.py tests/test_issue74_uf6_reschedule_edge_cases.py tests/test_uf6_feasibility_budget.py tests/test_temporal_parser.py tests/test_open_backend_issues.py tests/test_w310_uf6_reschedule.py tests/test_uf2_layer3_layer4.py::test_u2_be_18_se_04_05_expand_horizon_ai_decompose_enrich_and_calendar_outbox
```

Ngoài 17 ca đối chứng, kiểm tra riêng trường hợp “Dời sang mai” khi phiên đã nằm trong khung 08:00–08:40 ngày mai. Kết quả đúng là HTTP 409 do lịch không thay đổi. Ca tích hợp Calendar chọn ngày kế tiếp phiên gốc để luôn tạo thay đổi thực sự và kiểm tra cả ngày được dời lẫn thông tin sự kiện.

# Backend UF6 và Calendar · #139, #147, #143

Đối chiếu mã gốc `backend@039512e` và bản sửa trên cùng bộ dữ liệu tự tạo. FastAPI chạy trong tiến trình, SQLite trong bộ nhớ, provider Calendar giả. Không dùng dữ liệu tài khoản người dùng. Các kết quả dưới đây dùng để kiểm hợp đồng Backend và làm đầu vào cho Mobile #144, #148, #138.

## UF6 · #139 và #147

Chạy xếp lại tự động với giờ mong muốn để trống, đồng hồ cố định lúc 16:48 ngày 12/12/2026 tại Việt Nam. Mỗi dòng dùng dữ liệu độc lập.

| Trường hợp | Thiếu trước → sau (giây) | Kết quả bản sửa |
|---|---:|---|
| 35 phút trong 2 khe 20 + 20 phút | 1 → 0 | `FRAGMENTED_FREE_SLOTS`, cần 2.100 giây liền mạch, dài nhất 1.200 giây |
| 35 phút 1 giây trong khe 35 phút | 1 → 1 | Thiếu thật 1 giây |
| 35 phút 59 giây trong khe 35 phút | 59 → 59 | Thiếu thật 59 giây |
| 35 phút trong khe 35 phút | 0 → 0 | Xếp được, có thể duyệt |
| 2 phiên 25 phút trong một khe 50 phút | 900 → 0 | `INTER_SESSION_GAP`. Sau khi xếp phiên đầu và dành 15 phút nghỉ, khe còn 10 phút |
| Phiên 18:00–18:35, rảnh đến 18:40 | 1.500 → 0 | `EARLIEST_START`. Chính sách dời tự động tìm từ 18:30, còn 10 phút |
| 2 phiên 35 phút trong hai khe 20 phút | 2 → 1.800 | Thiếu tối thiểu 30 phút làm việc, đồng thời vướng khe vụn ở cả hai phiên |
| 441 phút làm việc, hai ngày mỗi ngày rảnh 140 phút, hạn sau 21 ngày | 9.660 → 9.660 | Gợi ý 521 → 5.730 giây/ngày |
| Cùng hai ngày, hạn 20:56 ngày 13/12 | 9.660 → 9.660 | Gợi ý giữ 5.730 giây/ngày |

**Quyền duyệt.** Dùng `status` và `confirmable`. Khi không có khe vừa phiên, thiếu hụt có thể bằng 0. Test HTTP kiểm tra POST tạo, GET đọc lại và POST duyệt bị từ chối với `409 PLAN_NOT_CONFIRMABLE`. Phiên gốc giữ nguyên giờ và revision.

**Khối lượng.** `required_seconds` là giây làm việc đã có đệm của phạm vi cần xếp, khớp phần khối lượng của `breakdown.summary_lines`. Nghỉ nội bộ và khoảng cách giữa phiên được xét riêng. `blocking_details[]` gắn mã lý do với task, bước, phiên và mốc thời gian nếu có. Các proposal cũ vẫn đọc được khi thiếu trường mới.

**Gợi ý.** 161 phút làm việc còn thiếu, mỗi 25 phút nghỉ 5 phút, có 6 lần nghỉ. Tổng cần mở thêm 191 phút. Với `suggestion_day_count=2`, mức trung bình là 95 phút 30 giây/ngày. Cửa sổ cũ 21 × 24 giờ bắt đầu từ 16:48 chạm 22 ngày lịch, dẫn tới 521 giây/ngày. API mới đếm ngày địa phương có khung rảnh khai báo còn hiệu lực trong phạm vi yêu cầu. Một ngày có nhiều khe chỉ tính một lần. Khi không có ngày áp dụng hoặc nhiều task có quỹ giờ riêng, gợi ý theo ngày có thể là `null`.

**Kiểm tra HTTP #147.** Cả hai hạn đều tạo được phương án chờ với POST 201. GET 200 đọc lại cùng nội dung khả thi. Trên bản sửa, cả hai trả `required_seconds=26460`, `net_available_seconds=16800`, `deficit_seconds=9660`, `suggestion_day_count=2`, `suggested_extra_free_seconds_per_day=5730` và `confirmable=false`. Việc tính giờ chạy bằng Python. Phần câu động viên trong lần thử HTTP dùng mẫu dự phòng.

Ca 441 phút dùng một phiên tổng hợp để kiểm tra phép chia, với `earliest_feasible_end_at=null` ở cả hai hạn. Mốc 20:56 là đầu vào hạn của ca đối chứng. Chưa có payload Render để kết luận về mốc khôi phục trên thiết bị.

## Nguồn khung giờ của bản nháp · #143

**Đối chứng trước và sau.** Khi chọn A, đổi riêng lịch ghi rồi đổi lịch đọc sang B, số gợi ý 19:00–20:00 ở cả hai phiên bản đều là 1 → 1 → 0. Bản gốc không có trường chỉ ra xung đột trên nháp. Bản sửa với client gửi nguồn trả đúng một cảnh báo `CALENDAR_BUSY` cho khung đã chọn từ A. Đổi riêng lịch ghi trả mảng rỗng. Cả hai phiên bản giữ `summary_revision=1` và các khoảng giờ đã lưu.

1. Từ `GET /calendar/connections/{id}/free-slot-suggestions`, lấy `slots[i].selection` đúng khung đã chọn. Bản thân gợi ý không thay đổi nháp.
2. Khi lưu bằng `POST /drafts`, gửi `calendar_selections` ở cấp ngoài cùng, kèm `summary.availability.date_overrides` đúng ngày và giờ. Với `PATCH /drafts/{id}`, gửi danh sách đầy đủ ở `changes.calendar_selections` cùng `changes.summary.availability`. Mảng rỗng xóa liên kết nguồn, bỏ trường giữ lại những khung vẫn khớp.
3. Khi trở lại nháp sau khi đổi nguồn, gọi `GET /drafts/{id}`. Dùng `availability_reviews[]` để hiển thị theo khung. Trạng thái `unverified` cần thông báo chưa kiểm tra được. Một mảng rỗng không chứng minh mọi khung đều rảnh.

| Thao tác qua HTTP | Kết quả |
|---|---|
| Lịch A rảnh 19:00–20:00, thay riêng lịch ghi | Không gọi lấy sự kiện khi đọc lại, danh sách cảnh báo trống |
| Đổi sang B bận kín hoặc bận 1 phút cuối | Đúng một khung có `conflict` / `CALENDAR_BUSY`. Giờ nhập tay không bị gán nguồn. Revision nháp 1 → 1 |
| Sự kiện trong suốt hoặc bắt đầu đúng lúc khung kết thúc | `valid` / `AVAILABLE` |
| Calendar lỗi | `unverified` / `CALENDAR_UNAVAILABLE`. Vẫn đọc được nháp |
| Đổi nguồn lần nữa trong khi chờ lịch | `unverified` / `SOURCE_CHANGED` |
| Sửa tiêu đề, sau đó sửa tay khung giờ | Sửa tiêu đề giữ nguồn. Thay khung giờ loại nguồn cũ |
| Liên kết kết nối không thuộc tài khoản hoặc cặp giờ không khớp | HTTP 422 |
| Nháp cũ chỉ có dữ liệu giờ | Vẫn đọc được, không suy đoán nguồn từ giờ trùng nhau |

Đây là cảnh báo khi mở lại bản nháp. Không chỉnh lịch đã chốt. Mobile cần gửi phần `selection` để có thể nhận cảnh báo ở những lần tải sau.

## Chạy lại từ thư mục backend

```powershell
$env:ENVIRONMENT = 'testing'
$env:AUTH_MODE = 'dev_user'
$env:CALENDAR_PROVIDER_MODE = 'fake'
uv run pytest -q tests/test_uf6_feasibility_budget.py tests/test_issue143_calendar_review.py
uv run python -m scripts.export_w4_contracts --check
uv run ruff check app tests
uv run ty check app
```

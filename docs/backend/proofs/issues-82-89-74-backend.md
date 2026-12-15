# Benchmark Backend cho #82, #89 và #74

So sánh cùng bộ test trên backend gốc `897afce` và nhánh sửa. Môi trường là FastAPI, SQLite tạm, đồng hồ xác định và Calendar giả. Thời gian dưới đây đo trong tiến trình test. Các ca kiểm lịch không đi qua mạng hoặc provider giọng nói.

## #82 — Tính khả thi và giải thích sau thay đổi giờ rảnh

UF2 giữ nội dung Candidate cũ để hiển thị, đồng thời trả `not_checked` và `SOURCE_CHANGED` khi nguồn đã đổi. UF6 trả `conflict`, `confirmable=false` và thay lời giải thích cũ ở proposal chờ duyệt đã lỗi thời. Lịch chính thức giữ nguyên trong lúc xem đề xuất.

| Đầu vào | Trước | Sau |
| --- | --- | --- |
| Vừa mở phương án, 10 phút rảnh, revision 1/1 | Thiếu 26 phút (`1560s`) | Thiếu 26 phút, giữ nguyên revision |
| Tăng lên 20 phút, revision 2/2 | Thiếu 16 phút (`960s`) | Thiếu 16 phút |
| Tăng lên 90 phút, revision 3/3 | Khả thi, thiếu 0 phút | Khả thi, thiếu 0 phút |
| Sửa bằng revision cũ | `409 REVISION_CONFLICT` | `409`, trạng thái hiện hành vẫn khả thi |
| Hạ giờ rảnh sau khi đã có Candidate khả thi, tải Candidate cũ | `stale=true`, vẫn báo `feasible` và thiếu 0 phút | `stale=true`, `not_checked`, thiếu hụt `null`. Câu trả về yêu cầu tính lại theo dữ liệu hiện tại |
| UF6 tải proposal sau khi Task đổi revision | `stale=true`, vẫn `confirmable=true`, lời giải thích cũ báo lịch phù hợp | `conflict`, `confirmable=false`, thiếu hụt `null`. Câu trả về yêu cầu tính lại và báo lịch cũ giữ nguyên |
| Thêm khung sau deadline | Thiếu 16 phút | Thiếu 16 phút |
| Task khác đã chốt chiếm phần khung mới | Thiếu 31 phút trước và sau khi thêm khung | Thiếu 31 phút, phiên của Task khác giữ nguyên giờ và revision |

Trường hợp giờ rảnh thay đổi giữ bộ bước và thời lượng gốc 1.800 giây, tương thích với #96. Các kịch bản này xác minh JSON và câu giải thích từ Backend. Phát âm thanh khi mở màn hình và sau lưu cần kiểm thử tích hợp trên Mobile.

## #89 — Check-in cuối phiên và dữ liệu Home

GET Run lấy Run và final Check-in bằng một truy vấn để dùng chung ảnh chụp DB. Trigger kiểm thử thực hiện PUT thật trên request riêng ngay khi request GET đã đọc Run. Bản gốc tiếp tục đọc Check-in sau PUT. Bản sửa đã nhận cả hai hàng từ cùng một truy vấn trước khi PUT ghi.

| Thao tác | Trước | Sau |
| --- | --- | --- |
| GET trước khi trả lời | `awaiting_checkin / open` | `awaiting_checkin / open` |
| GET xen giữa lúc PUT hoàn thành | `awaiting_checkin / answered` | `awaiting_checkin / open` từ cùng ảnh chụp trước PUT |
| Tải lại sau PUT | `closed / answered` | `closed / answered` |
| Gửi lại cùng Idempotency-Key | Revision phản hồi vẫn 1 | Revision phản hồi vẫn 1 |
| GET active sau khi Run đóng | `data=null` | `data=null` |
| Check-in của Run khác chưa trả lời | `awaiting_checkin / open` | `awaiting_checkin / open` |
| Hoàn thành phiên với `step_completed=false`, `task_completed=false` | Step và Task chưa hoàn thành | Step và Task chưa hoàn thành |

| Chỉ số cục bộ | Trước | Sau |
| --- | ---: | ---: |
| PUT submit | 52,93 ms | 54,55 ms |
| GET tải lại, p50 của 10 lượt | 6,09 ms | 5,96 ms |
| GET tải lại, lớn nhất trong 10 lượt | 6,48 ms | 7,71 ms |

Các lượt đo dưới 300 ms. Bộ hồi quy UF5 có ca hết hạn `no_respond` ở 300 giây rồi trả lời muộn, cùng ca Step chốt một phần ở #97. Có thể nhận ảnh chụp cũ nếu GET bắt đầu trước khi submit xong. Hai trạng thái trong cùng một response khớp với nhau nên Mobile có cơ sở đối chiếu revision.

## #74 — Mốc dời lịch và báo không có thay đổi

Dùng fixture lịch ở múi giờ Việt Nam. Giờ tính là 08:00 ngày 10/12/2026, phiên mục tiêu hiện tại 08:15–08:45, hạn 10:00. Task khác giữ phiên 11:00–11:30. Mỗi ca chạy planner 10 lượt.

| Yêu cầu có ngày rõ ràng | Trước | Sau | p50 trước → sau |
| --- | --- | --- | ---: |
| 07:30 | Báo lịch đã ở đúng giờ yêu cầu | `422 VALIDATION_ERROR` tại `request_text`, yêu cầu mốc sau hiện tại ít nhất 2 phút | 11,38 → 11,14 ms |
| 08:15 | Báo không có thay đổi | Báo không có thay đổi | 11,52 → 12,46 ms |
| 08:20 | 08:15–08:45 → 08:20–08:50 | 08:15–08:45 → 08:20–08:50 | 11,52 → 12,27 ms |
| 09:30 | 08:15–08:45 → 09:30–10:00 | 08:15–08:45 → 09:30–10:00 | 11,66 → 13,86 ms |

Trong tập đo này, báo không đổi sai ở yêu cầu khác lịch giảm từ **1/3 xuống 0/3**. Ca trùng giờ thực sự vẫn trả no-op. Độ trễ planner tối đa trên bản sửa là **91,51 ms**. Bộ hồi quy #113 tiếp tục kiểm cascade nhiều phiên, giữ Task khác cố định, daily cap, cancel-only và đổi giờ sát deadline.

Nút đổi giờ thủ công trên Mobile hiện gọi settings API với payload giờ rảnh. Để đề xuất dời một phiên cụ thể, luồng Mobile cần gửi `POST /api/v1/proposals` với `manual_edits.session_moves`.

## Chạy lại

Từ thư mục `backend` trên hai checkout, dùng cùng file test.

```powershell
$env:CALENDAR_PROVIDER_MODE = 'fake'
python -m pytest -q -s tests/test_open_backend_issues.py
python -m pytest -q tests/test_issue74_uf6_reschedule_edge_cases.py tests/test_issue96_uf2_decomposition_reuse.py tests/test_w05_execution_checkin.py tests/test_issue97_partial_step_and_buffer.py
```

Kết quả đối chiếu với file test mới là **4 đạt, 4 thất bại trên bản gốc** và **8 đạt sau sửa**.

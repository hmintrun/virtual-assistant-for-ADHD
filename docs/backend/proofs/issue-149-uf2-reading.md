# #149 · UF2 giữ số trang khi giải thích thời lượng

So sánh ngày 12/12/2026 giữa `backend@521a46b` và bản sửa trong PR. [CSV 79 bước](issue-149-uf2-reading.csv) ghi riêng câu Gemini, câu UF2 trả về và kết quả chạy lại câu gốc qua bộ lọc mới. Tất cả đề đều tự tạo.

## Kết quả Gemini thật

| Chỉ số | Trước | Sau |
| --- | ---: | ---: |
| Lượt có phản hồi Gemini hợp lệ | 10/10 | 10/10 |
| Giữ nguyên câu của Gemini, tất cả bước | 21/41 (51,2%) | 33/38 (86,8%) |
| Câu thay thế của Python | 20/41 | 5/38 |
| Giữ nguyên câu Gemini có số trang phần con | 0/15 | 24/28 |
| Vẫn có đúng số trang phần con sau lọc, kể cả câu thay thế | 0/15 | 28/28 |
| Đủ khoảng trang liên tiếp ngay trong tiêu đề các bước đọc | 2/8 | 8/8 |
| Câu sau lọc dài 1–160 ký tự | 41/41 | 38/38 |
| Trung vị thời gian gọi UF2, giây | 2,797 | 2,211 |

Bốn lý do đọc bị thay ở bản mới đều nêu tốc độ theo phút mỗi trang. Theo #90, nếu lý do nêu thời gian thì phải khớp thời lượng gốc của cả bước. Cả bốn câu thay thế vẫn giữ số trang. Một lý do kiến trúc lặp lại tiêu đề và thiếu thông tin bổ sung.

### Kết quả từng lượt

Các cột phút là tổng thời lượng gốc trước cá nhân hóa và đệm. Cột giữ câu đếm số lý do cuối giống nguyên văn Gemini trên tổng số bước.

| ID | Đề | Phút trước → sau | Giữ câu trước → sau |
| --- | --- | ---: | ---: |
| plain1 | Đọc sách 50 trang | 160 → 76 | 0/4 → 3/4 |
| notes1 | Đọc sách 50 trang và ghi chú các ý chính | 150 → 100 | 4/4 → 2/3 |
| split | Đọc sách 50 trang, yêu cầu chia 5 chặng | 150 → 75 | 0/5 → 5/5 |
| range | Đọc từ trang 11 đến trang 40 của sách | 90 → 45 | 0/2 → 2/3 |
| odd | Đọc sách 23 trang | 150 → 45 | 4/4 → 3/3 |
| summary | Đọc và tóm tắt 30 trang sách | 205 → 105 | 3/5 → 4/4 |
| slides | Thiết kế 20 slide cho bài thuyết trình | 255 → 200 | 5/5 → 4/4 |
| none | Phác thảo kiến trúc ứng dụng đặt vé | 210 → 175 | 3/4 → 4/5 |
| plain2 | Lặp plain1 | 160 → 75 | 0/4 → 3/3 |
| notes2 | Lặp notes1 | 135 → 120 | 2/4 → 3/4 |

### Tách tác động bộ lọc khỏi thay đổi prompt

Phát lại đúng 41 bước cũ qua bộ lọc mới, giữ nguyên tiêu đề, đầu ra, phút gốc và đề. Số câu được giữ nguyên tăng từ **21 lên 35**. Riêng 15 câu có số trang phần con, **14/15** giữ nguyên và **15/15** giữ số trang. Câu còn lại quá gần tiêu đề. Bộ lọc cũ làm mất số ở cả 15.

Ở bước thứ hai của `split`, Gemini bản cũ viết “Đọc tiếp 10 trang tiếp theo để duy trì mạch nội dung”. UF2 cũ thay bằng câu kết thúc ở “từ trang đến trang”. Phát lại qua bản mới giữ nguyên câu. Lượt Gemini mới viết “Đọc 10 trang tiếp theo theo đúng mạch nội dung.”, được giữ nguyên ở bước 11–20, 15 phút.

Trên bộ cố định 5 bước từ trang 1 đến trang 50, dùng lý do “Cần đọc kỹ 10 trang để nắm mạch lập luận và nhận ra ý chính.” rồi chủ động bỏ lý do để kiểm tra câu thay thế. Số bước giữ nguyên lý do và số câu dự phòng giữ “10 trang” đều từ **0/5 lên 5/5**. [Kiểm thử hồi quy](../../../backend/tests/test_issue149_uf2_reading_rationale.py) gồm cả khoảng đảo chiều, vượt biên, khác đơn vị, thiếu phạm vi, số viết bằng chữ và lý do có dấu.

## Phương pháp và giới hạn

- Mỗi bản chạy lần lượt 10 đề trên `gemini-3.5-flash-lite`, mức LOW. Dùng `AIService.decompose_task` với `task_title=scope` theo bảng, tập trung 25 phút, dự án 1 ngày, 3 giờ rảnh, các giá trị khác mặc định. Riêng `split` dùng tiêu đề của plain1 và `user_step_proposal` là “Chia thành 5 chặng liền nhau, ghi rõ phạm vi trang trong tiêu đề”.
- Trong trình đo, gọi thẳng `_call_gemini_structured` với prompt và schema mà UF2 chuyển tới `_execute_hedged_structured`, giới hạn 35 giây. Tắt đua nhà cung cấp để chỉ đo Gemini. Giữ bước xác thực schema, hiệu chỉnh độ phức tạp và lọc của ứng dụng. Không tính phản hồi dự phòng Python là Gemini. Bảng dùng lượt gốc và lượt cuối sau khi rút prompt còn 3.081 ký tự, loại các lần thử prompt trung gian.
- Trong CSV, `call_seconds` xuất hiện một lần mỗi lượt, `patch_reasoning` lưu câu chia đoạn ở lượt sau. `child_pages` là số N trong “N trang” của lý do gốc khi N nhỏ hơn tổng số trang được giao. Kiểm tra N bằng độ dài khoảng ở từng tiêu đề mới. Độ phủ yêu cầu nối các khoảng trang trong tiêu đề theo thứ tự ra đúng dãy trang của đề, không trùng, không khuyết. Bước viết tóm tắt riêng không thêm trang đọc. Thiếu khoảng trong tiêu đề không chứng minh thực tế bỏ sót trang.
- Với từng dòng CSV, có thể kiểm tra `replay_on_patch` bằng `sanitize_uf2_estimation_rationale(gemini_rationale, title=title, expected_output=expected_output, estimated_base_seconds=60 * base_minutes, grounding=(task, task, "", proposal))`. Dùng đề trong bảng, proposal rỗng trừ `split`.
- Đây là ước lượng từ mẫu nhỏ, chưa đo thời gian người dùng đọc thực tế hay khả năng xếp đủ lịch trên thiết bị. Nhịp đọc là giả định, Gemini có thể làm tròn khác phép nhân. Ví dụ 23 trang ra 45 phút dù đề xuất nhịp 1,5 phút/trang. Thời gian gọi phụ thuộc mạng và mô hình. Các ca đối chứng kiểm tra việc giữ lý do, không đặt mục tiêu rút ngắn thời lượng.

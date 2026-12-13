## UF2 giữ số thứ tự chương trong lý do ước lượng

Refs #160

Phân biệt “3 chương” với “chương 3”. Đọc các số viết bằng chữ, chữ số và danh sách dùng chung từ “chương”. Đối chiếu với phạm vi người dùng đã xác nhận và ưu tiên các chương nêu rõ ở tiêu đề bước. Khi không có căn cứ, dùng tiêu đề nguyên nghĩa hoặc mô tả thao tác thay cho đoạn trích thiếu số. Giữ nguyên phép tính thời lượng.

### Benchmark trước và sau

Cùng `tests/test_issue160_uf2_chapter_rationale.py` trên bộ lọc gốc và bản sửa. Mã lọc gốc ở `6c1ee45` và `35faacb` giống nhau. Đầu ra mô hình được cố định để đo riêng bộ lọc, không gọi Gemini thật. Ca tích hợp dùng FastAPI qua ASGI và SQLite tạm. Mỗi ca chỉ đạt khi thỏa tất cả điều kiện, bao gồm ý nghĩa câu sau khi bỏ thông tin thiếu căn cứ.

| Nhóm | Trước | Sau |
|---|---:|---:|
| Số chương, chữ viết, danh sách, khoảng, lý do có căn cứ | 0/17 | 17/17 |
| Ngoài phạm vi, không có dữ kiện, mâu thuẫn hoặc số không liên quan | 0/15 | 15/15 |
| Đối chứng đọc 10 trong 50 trang của #149 | 1/1 | 1/1 |
| Cụm thiếu sẵn số chương và trường hợp có cả chương lẫn trang | 0/2 | 2/2 |
| Tạo và đọc lại phương án qua API | 0/1 | 1/1 |
| **Tổng** | **1/36 (2,8%)** | **36/36 (100%)** |

### Đối chiếu API và giao diện

Dùng tóm tắt đã xác nhận “Làm slide báo cáo ba chương” và ba bước mẫu. Kiểm tra POST `/api/v1/drafts/{draft_id}/candidates` rồi GET `/api/v1/candidates/{candidate_id}` giữ nguyên các bước. Nạp JSON của mỗi bản qua `PlanCandidateModel.fromJson` vào `CandidateReviewScreen` trên mobile `707e95c`, đối chiếu từng `estimation_rationale` với nội dung Text được dựng.

- Cả hai lượt widget đều khớp 3/3 câu với API. Ở bản gốc, giao diện hiển thị lại đúng lỗi đã có trong API.
- Bước 2 trước sửa kết thúc bằng “Các slide chi tiết cho chương và chương”. Sau sửa là “Các slide chi tiết cho chương 2 và chương 3”.
- Cả hai giữ 35 phút gốc và 7 phút đệm ở bước 2, tổng phương án 96 phút.

Ảnh từ Flutter widget test với dữ liệu mẫu. Lần đối chiếu này chưa chạy lại trên điện thoại hay Render.

| Trước | Sau |
|---|---|
| ![Trước khi sửa](issue-160-before.png) | ![Sau khi sửa](issue-160-after.png) |

### Chạy lại backend

Từ thư mục `backend`, dùng cùng file kiểm thử trên từng phiên bản. Bộ hồi quy mở rộng đạt 142/142 ca.

```sh
uv run pytest -q tests/test_issue160_uf2_chapter_rationale.py
uv run pytest -q tests/test_issue160_uf2_chapter_rationale.py tests/test_issue149_uf2_reading_rationale.py tests/test_issue90_uf2_rationale.py tests/test_issue96_uf2_decomposition_reuse.py tests/test_local_planning_regressions.py
```

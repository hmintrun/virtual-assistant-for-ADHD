## UF2 giữ lý do ước lượng đủ nghĩa khi bỏ số lượng thiếu căn cứ

Refs #174

Phạm vi “Ôn 3 chương đầu môn Giải tích” xác nhận chương 1, nhưng không xác nhận 5 bài tập. Khi Gemini nêu 5 bài, UF2 phải viết lại lý do. Trước đây, bộ lọc bỏ riêng số 5 trong trích dẫn đầu ra và để lại “Hoàn thành tối thiểu bài tập”.

Bản sửa bỏ trích dẫn nếu việc xóa số lượng hay thời lượng sẽ làm cụm giới hạn mất nghĩa. Sau đó UF2 thử tiêu đề bước, cuối cùng dùng mô tả thao tác nếu cả hai nguồn đều không an toàn. Giữ nguyên số lượng hợp lệ. Phạm vi thay đổi chỉ gồm lý do ước lượng, không sửa nội dung bước hay thời gian gốc.

**Phát lại bước 2 của đề math2 từ #160**, 45 phút gốc ở cả hai bản.

| Phiên bản | Lý do trả về |
|---|---|
| Trước | Ước lượng theo công lập lời giải và kiểm tra cách làm cho đầu ra “Hoàn thành tối thiểu bài tập tính giới hạn cơ bản”. |
| Sau | Ước lượng theo công lập lời giải và kiểm tra cách làm cho đầu ra “Giải bài tập mẫu Chương 1”. |

## Benchmark Gemini thật ngày 13/12/2026

[CSV đối chiếu 82 bước mới và 1 bước gốc](issue-174-uf2-qualifiers.csv) gồm đề bài, đề nghị chia bước, tiêu đề, đầu ra, phút gốc và ba cột lý do. `origin` là phiên bản đã gọi Gemini. `before` và `after` thể hiện kết quả của hai bộ lọc trên **cùng một phản hồi**. Dòng `archive160` là mẫu lịch sử và được tính riêng.

| Chỉ số ghép cặp | Trước (693b8b3) | Sau |
|---|---:|---:|
| Lý do còn “tối thiểu bài tập” hoặc “ít nhất bài tập” trên 30 bước của nhóm bài tập chưa xác nhận số lượng | 5/30 | **0/30** |
| Lý do đúng ở 5 bước từng bị cụt trong mẫu mới | 0/5 | 5/5 |
| Bước qua kiểm tra độ dài 1–160 ký tự | 82/82 | 82/82 |
| Test riêng cho #174 | 5/20 | **20/20** |

Chính xác 5 lý do thay đổi trong 82 bước mới. Cả năm câu mới dùng tiêu đề bước và không đưa lại số chưa xác nhận. 77 lý do khác giống hệt, gồm cả 9 bước từ đề có yêu cầu số bài tập bằng chữ hoặc chữ số.

### Hồi quy

- **#149**. Hai bản trả cùng 23/23 lý do trong 6 lượt đọc sách 50 trang. Các khoảng trong tiêu đề phủ đủ trang 1–50 theo thứ tự, không trùng hay thiếu. Lý do từng bước có đúng số trang hoặc khoảng trang. Phát lại [79 bước đã lưu của #149](issue-149-uf2-reading.csv), 79/79 kết quả trùng nhau và khớp mốc sau #149, gồm 40 bước thuộc các đề 50 trang.
- **#160**. Cả 14/14 lý do từ các đề slide không đổi, giữ đúng số chương ở 8/8 lý do gốc có nêu số thứ tự. Trên 80 bước Gemini lưu từ đợt #160, chỉ ca gốc của #174 thay đổi. 22/22 lý do có số thứ tự chương vẫn giữ đúng các số này.
- **Kết hợp**. Hai đề kết hợp chương và trang có 6 bước, cả 6 lý do không đổi và có đúng số trang. Cả hai phương án phủ đủ trang 1–50.

### Phương pháp và giới hạn

Mỗi phiên bản chạy 12 đề tự tạo qua `AIService.decompose_task`, đặt tiêu đề bằng phạm vi, tập trung 25 phút, dự án 1 ngày và 3 giờ rảnh. Đề gồm 4 trường hợp bài tập chưa ấn định số lượng, 2 trường hợp có số lượng, 3 lượt đọc 50 trang, 2 lượt về chương và 1 lượt kết hợp. Một số đề yêu cầu Gemini tự đề xuất số lượng để tăng khả năng tái hiện. Mẫu này không ước tính tần suất lỗi khi sử dụng thực tế.

Dùng `gemini-3.5-flash-lite` mức LOW với prompt và schema UF2, gọi riêng Gemini tối đa 35 giây, giữ hiệu chỉnh và bộ lọc ứng dụng. Ở bản trước có 2 lỗi HTTP 503, gọi lại thành công. Ở bản sau cả 12 lượt đều thành công ngay. Chỉ lấy 24 phản hồi Gemini hợp lệ, loại mọi lần chuyển nhà cung cấp hoặc dùng kết quả dự phòng.

Phát lại 24 phản hồi qua cả hai bản, kiểm tra prompt khớp và bản đã gọi thật tái tạo được nguyên kết quả. Không thay đổi trường nào trong bước ngoài lý do. Khi gọi độc lập, đề chia 5 chặng trả 100 và 75 phút. Phát lại từng phản hồi cho kết quả 100 → 100 và 75 → 75 phút. Chênh lệch giữa hai lần sinh không phản ánh tác động của bộ lọc.

Để kiểm tra từng dòng CSV, gọi `sanitize_uf2_estimation_rationale` với `gemini`, `title`, `expected_output`, `estimated_base_seconds=60 * base_minutes`, và `grounding=(task, task, "", proposal)`. Đã xác minh cách này tái tạo đúng 83/83 lý do của từng phiên bản. Khi chạy đầy đủ, UF2 còn hiệu chỉnh độ phức tạp trước bước lọc. Benchmark chạy cục bộ ở tầng dịch vụ.

### Kiểm thử

Chạy từ thư mục `backend`. Bộ hồi quy mở rộng đạt 162/162 ca, Ruff, Ty và kiểm tra hợp đồng W4 đều đạt.

```sh
uv run pytest -q tests/test_issue174_uf2_quantity_qualifiers.py
uv run pytest -q tests/test_issue174_uf2_quantity_qualifiers.py tests/test_issue160_uf2_chapter_rationale.py tests/test_issue149_uf2_reading_rationale.py tests/test_issue90_uf2_rationale.py tests/test_issue96_uf2_decomposition_reuse.py tests/test_local_planning_regressions.py
```

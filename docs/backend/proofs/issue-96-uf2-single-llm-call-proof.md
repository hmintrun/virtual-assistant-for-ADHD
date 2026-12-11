# Minh chứng #96 · UF2 giữ bản phân rã khi đổi nguồn xếp lịch

Baseline từ `main2` trên `origin/backend@dffdaec`. Bản sau chạy FastAPI trên SQLite cô lập, Calendar giả lập và cấu hình provider hiện có cho L1–L4. Các số đo bên dưới là thời gian API trong tiến trình trên máy phát triển, không đại diện SLA trên Render.

| Kịch bản | Gọi phân rã trước → sau | Gọi enrich preview trước → sau | Thêm giờ rảnh trước → sau (ms) | Phút gốc các lượt sau sửa |
| --- | ---: | ---: | ---: | --- |
| L1 · Gửi email xin nghỉ | 2 → 1 | 0 → 0 | 2790.04 → 52.37 | 20 → 20 |
| L2 · Ôn 3 chương và làm 20 câu trắc nghiệm (B) | 2 → 1 | 0 → 0 | 3308.26 → 47.86 | 160 → 160 |
| L3 · Báo cáo 10 trang, 15 slide và luyện trình bày (A/C) | 2 → 1 | 1 → 0 | 7854.27 → 53.79 | 210 → 195 → 195 |
| L4 · Đồ án dài 21 ngày | 3 → 2 | 2 → 0 | 1998.54 → 48.11 | 840 → 840 → 660 |

- Case C đo `PATCH` 51.60 → 46.16 ms. Bản sau giữ 45 phút do người dùng chỉnh: `True`.
- `apply-deadline` (S04) mất 46.30 ms, gọi phân rã và enrich đều 0.
- Hai yêu cầu đồng thời (S10) đều HTTP 201, gọi phân rã 1 lần.
- S01 thay đổi giờ rảnh qua ba lượt, S02 đổi hạn, S05 bắt đầu với 0 phút rảnh, S06 nâng cấp fallback chưa chỉnh, S07 đổi phạm vi, S08 ép phân rã mới, S09 giữ tập bước đã chọn, S11 loại giờ rảnh khỏi prompt và S12 xác nhận metadata.
- Việc hết thiếu giờ vẫn phụ thuộc vào ngân sách thực tế. Giữ thời lượng gốc ngăn việc tự phồng ước lượng trong lần xếp lại.

## Đầu ra thực tế của bốn kịch bản

Bảng ghi các trường đã lưu của từng bước. Trạng thái dùng lại được đọc từ phản hồi Candidate. Các lượt giữ nguyên toàn bộ bước được ghi gọn theo vòng để dễ đối chiếu.

### L1 · Gửi email xin nghỉ

**round1** · Tier `tier_1_gemini` · reuse `False`

| Bước | Phút gốc | Cơ sở ước lượng | Micro-task |
| --- | ---: | --- | --- |
| Soạn thảo nội dung email xin nghỉ phép | 20 | Dựa trên dung lượng 1 email ngắn gọn và rõ lý do. | Mở ứng dụng email, bấm Soạn thư mới và điền tên quản lý vào ô Người nhận. |

**round2** · Tier `tier_1_gemini` · reuse `True`

Giữ nguyên toàn bộ nội dung bảng ở lượt trước.


### L2 · Ôn 3 chương và làm 20 câu trắc nghiệm (B)

**round1** · Tier `tier_1_gemini` · reuse `False`

| Bước | Phút gốc | Cơ sở ước lượng | Micro-task |
| --- | ---: | --- | --- |
| Ôn tập cốt lõi Chương 1 và Chương 2 mạng máy tính | 45 | Mỗi chương cần khoảng 20 phút đọc lướt và tóm tắt nhanh. | Mở vở hoặc slide Chương 1 và viết tiêu đề Chương 1 lên giấy. |
| Ôn tập cốt lõi Chương 3 mạng máy tính | 40 | Chương 3 có lượng kiến thức kỹ thuật cần thời gian tập trung vừa phải. | Mở slide Chương 3 và đọc lướt mục lục chính. |
| Làm 20 câu trắc nghiệm ôn tập mạng máy tính | 40 | Tính trung bình mỗi câu trắc nghiệm mất khoảng 2 phút suy nghĩ và chọn. | Mở đề trắc nghiệm và khoanh đáp án cho câu hỏi đầu tiên. |
| Đối chiếu đáp án và rà soát lỗi sai trắc nghiệm | 35 | Thời gian đọc đáp án và rút kinh nghiệm cho từng câu sai. | Mở bảng đáp án và so sánh với kết quả của câu số 1. |

**round2** · Tier `tier_1_gemini` · reuse `True`

Giữ nguyên toàn bộ nội dung bảng ở lượt trước.


### L3 · Báo cáo 10 trang, 15 slide và luyện trình bày (A/C)

**round1** · Tier `tier_1_gemini` · reuse `False`

| Bước | Phút gốc | Cơ sở ước lượng | Micro-task |
| --- | ---: | --- | --- |
| Soạn cấu trúc và viết nháp 5 trang đầu báo cáo | 60 | Trung bình 12 phút mỗi trang cho phần nội dung nền tảng. | Mở file Word trống, lưu tên và gõ sẵn 3 mục lớn. |
| Viết nốt 5 trang cuối và kết luận báo cáo | 60 | Viết kết quả và kết luận đòi hỏi tập trung cao độ. | Mở file báo cáo, đọc lại trang thứ 5 và gõ tiêu đề trang thứ 6. |
| Thiết kế nội dung 15 slide thuyết trình | 60 | Khoảng 4 phút cho mỗi slide từ nội dung báo cáo có sẵn. | Mở phần mềm làm slide, tạo sẵn 15 trang trắng. |
| Luyện tập thuyết trình toàn bộ slide | 30 | 2 lần duyệt tổng thể nội dung slide. | Mở slide đầu tiên và đọc to phần mở đầu. |

**after_patch** · Tier `tier_1_gemini` · reuse `False`

| Bước | Phút gốc | Cơ sở ước lượng | Micro-task |
| --- | ---: | --- | --- |
| Soạn cấu trúc và viết nháp 5 trang đầu báo cáo | 45 | Thời lượng do bạn chỉnh sửa. | Mở file Word trống, lưu tên và gõ sẵn 3 mục lớn. |
| Viết nốt 5 trang cuối và kết luận báo cáo | 60 | Viết kết quả và kết luận đòi hỏi tập trung cao độ. | Mở file báo cáo, đọc lại trang thứ 5 và gõ tiêu đề trang thứ 6. |
| Thiết kế nội dung 15 slide thuyết trình | 60 | Khoảng 4 phút cho mỗi slide từ nội dung báo cáo có sẵn. | Mở phần mềm làm slide, tạo sẵn 15 trang trắng. |
| Luyện tập thuyết trình toàn bộ slide | 30 | 2 lần duyệt tổng thể nội dung slide. | Mở slide đầu tiên và đọc to phần mở đầu. |

**round2** · Tier `tier_1_gemini` · reuse `True`

Giữ nguyên toàn bộ nội dung bảng ở lượt trước.


### L4 · Đồ án dài 21 ngày

**round1** · Tier `tier_1_gemini` · reuse `False`

| Bước | Phút gốc | Cơ sở ước lượng | Micro-task |
| --- | ---: | --- | --- |
| Thu thập và tổng hợp tài liệu tham khảo cốt lõi | 90 | Thời gian đọc lướt và lọc 10-15 nguồn tài liệu chính. | Mở một tài liệu PDF tham khảo đầu tiên và đánh dấu 2 đoạn quan trọng. |
| Thiết lập môi trường và chạy thử nghiệm cơ bản | 120 | Cài đặt công cụ và xác thực luồng chạy thực nghiệm tối thiểu. | Tạo thư mục dự án trên máy và mở trình soạn thảo code. |
| Viết Chương 1 và Chương 2: Tổng quan và Cơ sở lý thuyết | 180 | Soạn thảo văn phong học thuật cho khoảng 10 trang tài liệu. | Gõ tiêu đề Chương 1 và viết đoạn mở đầu 50 chữ. |
| Viết Chương 3: Phương pháp và Kết quả thực nghiệm | 240 | Phân tích số liệu thực nghiệm và trình bày 15 trang nội dung kỹ thuật. | Dán các bảng biểu đồ kết nghiệm vừa chạy vào tệp bản thảo. |
| Viết Chương 4: Kết luận và Hướng phát triển | 90 | Đúc kết vấn đề và viết 5 trang tổng kết. | Liệt kê 3 kết luận chính đạt được vào file nháp. |
| Rà soát tổng thể và chuẩn bị slide bảo vệ thử | 120 | Kiểm tra lỗi chính tả toàn bộ khóa luận và làm slide tóm tắt. | Mở file trang bìa khóa luận và kiểm tra mục lục. |

**round2_add_avail** · Tier `tier_1_gemini` · reuse `True`

Giữ nguyên toàn bộ nội dung bảng ở lượt trước.

**round3_scope_change** · Tier `tier_1_gemini` · reuse `False`

| Bước | Phút gốc | Cơ sở ước lượng | Micro-task |
| --- | ---: | --- | --- |
| Thu thập và tổng hợp tài liệu chương 1 | 90 | Dựa trên khối lượng đọc và trích xuất khoảng 10-15 tài liệu chính | Mở thư mục khóa luận, tạo file word mới và đặt tên file |
| Viết nháp nội dung chương tổng quan | 180 | Thời gian viết và trau chuốt cấu trúc lý thuyết cốt lõi | Mở file word khóa luận và gõ câu mở đầu cho phần lý thuyết nền |
| Xác định và mô tả phương pháp nghiên cứu | 120 | Xây dựng rõ ràng khung phương pháp thực hiện cho chương 2 | Viết tên phương pháp nghiên cứu chính lên dòng đầu tiên của trang mới |
| Viết nháp nội dung chương phương pháp | 180 | Diễn giải chi tiết quy trình và cách thức thực hiện phương pháp | Mở phần phương pháp và viết gạch đầu dòng cho ý đầu tiên |
| Đọc soát và chỉnh sửa toàn bộ 2 chương | 90 | Thời gian rà soát ngữ pháp và tính liên kết của 2 chương | Mở trang đầu tiên của bản thảo và đọc lướt qua đoạn 1 |

## Tương thích

Metadata nằm trong JSON `plan_candidates.feasibility`. Alembic giữ head `20261124_01`. Khi bản nháp sắp đổi revision, backend lưu fingerprint lên candidate cũ khớp revision và đề xuất chia bước từ bản nháp trước khi sửa. Đổi deadline sau nâng cấp giữ nguyên bước 35 phút đã chỉnh tay và tổng số lần gọi phân rã là 1. Đổi phạm vi vẫn sinh lại bước.

Trong một tiến trình API, hai yêu cầu `force_redecompose=true` giống nhau chạy chồng thời gian đều trả 201 và dùng chung 1 lần phân rã. Yêu cầu force gửi sau khi cả hai hoàn tất phân rã mới. Ruff, Ty, OpenAPI và 275 test hồi quy UF1/UF2/Calendar đạt sau khi ghép với backend có #124.

Preview dùng Python cho hướng dẫn phiên. Với phương án nhiều phiên chưa chỉnh, lúc chốt có thể gửi tối đa một batch enrich. Kiểm thử giữ nguồn lịch và revision trước khi tạo Task, đồng thời kiểm tra phát lại cùng khóa không gọi enrich lần hai.

# Issue #90 — Minh chứng Backend UF2

Ngày chạy 10/12/2026. Mốc trước là `dffdaec006d9db78141b729033f0fe32457de600` từ `origin/backend`. Bản sau là thay đổi Issue #90 trên nhánh `hmintrun/issue90-be-sol`. [Yêu cầu minh chứng của reviewer](https://github.com/hmintrun/virtual-assistant-for-ADHD/issues/90#issuecomment-7575723256)

## Nguyên nhân và thay đổi

- Prompt trước chỉ có một dòng về cơ sở định lượng. Schema chấp nhận null và cắt chuỗi ở ký tự thứ 180. Kết quả có thể lặp tiêu đề, tự chia số trang hoặc nêu số phút theo từng đơn vị thay cho thời lượng gốc cả bước.
- Prompt yêu cầu một câu tiếng Việt tối đa 160 ký tự cho mọi bước. UF2 kiểm tra lại sau khi hiệu chỉnh thời lượng và thay câu không đạt bằng diễn giải công sức dựa trên đầu ra. Số lượng phải có căn cứ từ đầu vào đã xác nhận, vì tiêu đề và đầu ra do AI đề xuất cũng có thể chứa số mới.
- Chỉnh bằng ngôn ngữ tự nhiên áp dụng cùng quy tắc cho bước thêm, tách và gộp. Python tính toàn bộ thời gian đệm và kiểm tra lịch. Đọc lại snapshot cũ có thể bổ sung trường đệm và lý do bị thiếu.

## Benchmark trước và sau

Chạy 8 đề tự soạn qua `AIService.decompose_task` trên mỗi phiên bản, cùng đầu vào `task_title=scope`, `total_project_days=21`, `total_free_hours=20`, nhịp tập trung 25 phút. Cả hai đợt đều có 8/8 kết quả từ `gemini-3.5-flash-lite` (Tier 1). Cấu hình nhà cung cấp được nạp trong tiến trình.

Cột **Có cơ sở** chấm theo cùng một bộ quy tắc hậu kiểm UF2 cho hai phiên bản. Câu cần có từ nội dung liên quan đến bước/đầu ra, bổ sung thông tin ngoài tiêu đề, không nhắc đệm và chỉ dùng số lượng có căn cứ. **Khớp số liệu** tính câu có nội dung, trong đó thời lượng nếu được nêu phải đúng thời lượng gốc, và đơn vị/số lượng phải có trong đề. Cột cuối cho biết số câu thực sự nhắc thời lượng để đọc đúng tỷ lệ này.

| Phiên bản | Bước | Có cơ sở, không lặp tiêu đề | Có câu và ≤160 ký tự | Khớp số liệu | Câu có nêu thời lượng |
| --- | ---: | ---: | ---: | ---: | ---: |
| Trước, kết quả UF2 | 36 | 24/36 (66.7%) | 36/36 (100.0%) | 28/36 (77.8%) | 15 |
| Sau, phản hồi Gemini | 30 | 30/30 (100.0%) | 30/30 (100.0%) | 30/30 (100.0%) | 0 |
| Sau, kết quả UF2 | 30 | 30/30 (100.0%) | 30/30 (100.0%) | 30/30 (100.0%) | 0 |
| Trước, dữ liệu kiểm thử cố định | 17 | 7/17 (41.2%) | 16/17 (94.1%) | 11/17 (64.7%) | 5 |
| Sau, cùng dữ liệu kiểm thử cố định | 17 | 17/17 (100.0%) | 17/17 (100.0%) | 17/17 (100.0%) | 0 |

Python điều chỉnh 0 câu trong mẫu Gemini sau thay đổi. Trung vị của `decompose_task` trong hai lượt live lần lượt là 3.29s và 2.67s. Kết quả live có thể thay đổi giữa các lần gọi. Lượt replay cùng 17 bước từ 8 bộ dữ liệu kiểm thử dùng để cô lập tác động của hậu kiểm.

Hậu kiểm dựa trên từ ngữ, số lượng và một số cụm dữ kiện cần có căn cứ. Những cụm số mơ hồ có thể khiến một câu được viết lại. Hai câu ở bước 4 và 6 của đề 5 vẫn gần mô tả việc khi đọc tay, dù qua quy tắc từ vựng. Benchmark đo cách giải thích trên 8 đề, chưa đo độ chính xác của thời lượng theo công việc thực tế.

### Đầu vào và đầu ra nguyên văn

Cột cuối ghi theo thứ tự `estimated_base_seconds` / `buffer_multiplier` / `buffered_work_seconds` / `buffer_extra_seconds`. Các giá trị tính từ thời lượng gốc bằng bộ tính đệm của backend với hệ số 1,2. Cột lý do sau xử lý dùng “Giữ nguyên” khi nội dung giống nguyên văn phản hồi Gemini.

#### Đề 1

> Viết báo cáo đồ án xử lý dữ liệu 10 trang, làm 15 slide và luyện thuyết trình.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Tập hợp tài liệu và lập cấu trúc chi tiết cho 10 trang báo cáo | Bộ khung mục lục từ chương 1 đến kết luận và danh mục số liệu cần dùng. | 45 | Cần 45 phút để sắp xếp lại các phần nội dung chính của đồ án. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Trước 2 | Viết phần Mở đầu và Cơ sở lý thuyết | Hoàn thành 3 trang đầu tiên gồm đặt vấn đề và cơ sở lý thuyết. | 90 | Viết khoảng 3 trang nội dung lý thuyết và bối cảnh trong 90 phút. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Trước 3 | Viết nội dung Phương pháp xử lý dữ liệu và Kết quả | Hoàn thành 5 trang tiếp theo trình bày phương pháp, biểu đồ và kết quả phân tích. | 120 | Mô tả chi tiết kỹ thuật và kết quả xử lý dữ liệu trong 5 trang. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 4 | Viết phần Kết luận, Tài liệu tham khảo và rà soát báo cáo | Hoàn chỉnh toàn bộ 10 trang báo cáo đúng định dạng. | 60 | 60 phút để viết 2 trang cuối và soát tổng thể văn bản. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Trước 5 | Lên cấu trúc và chọn nội dung cho 15 slide thuyết trình | Bản phác thảo tiêu đề của 15 slide trên PowerPoint. | 45 | Phân chia nội dung cốt lõi từ báo cáo sang slide trong 45 phút. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Trước 6 | Thiết kế nội dung và hình ảnh cho 15 slide | Hoàn thiện chữ, biểu đồ và bố cục cho toàn bộ 15 slide. | 120 | Cần khoảng 120 phút để điền và tinh chỉnh nội dung 15 slide. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 7 | Luyện tập thuyết trình toàn bộ nội dung slide | Thực hiện thành thạo bài thuyết trình trong thời gian cho phép. | 60 | 60 phút luyện đọc và điều chỉnh nhịp độ thuyết trình. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 1 | Tổng hợp kết quả xử lý dữ liệu và phác thảo cấu trúc báo cáo | Đề cương chi tiết và danh sách biểu đồ cần đưa vào báo cáo. | 30 | Cần đối chiếu kết quả xử lý dữ liệu để sắp xếp cấu trúc logic cho đề cương. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Sau 2 | Soạn nội dung phần mở đầu và phương pháp | Hoàn thành phần giới thiệu và mô tả phương pháp xử lý dữ liệu. | 60 | Cần diễn giải quy trình xử lý dữ liệu thành văn bản rõ ràng. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 3 | Soạn nội dung kết quả và thảo luận cho báo cáo | Trình bày các kết quả chính và nhận định chuyên môn. | 90 | Cần phân tích các số liệu để viết phần kết quả và thảo luận. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Sau 4 | Hoàn thiện và định dạng toàn bộ báo cáo 10 trang | Bản thảo báo cáo hoàn chỉnh đạt độ dài 10 trang. | 60 | Cần rà soát và tinh chỉnh câu chữ để hoàn tất báo cáo 10 trang. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 5 | Thiết kế bố cục và nội dung cho 15 slide | Bộ slide trình bày tóm tắt toàn bộ nội dung. | 90 | Cần cô đọng thông tin từ báo cáo thành 15 slide súc tích. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Sau 6 | Luyện tập thuyết trình và kiểm tra thời gian | Bản nháp bài nói khớp với thời lượng cho phép. | 45 | Cần luyện đọc và chỉnh nhịp điệu cho toàn bộ slide. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |

#### Đề 2

> Thiết kế kiến trúc backend và triển khai API xác thực cho đồ án tốt nghiệp.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Vẽ sơ đồ kiến trúc hệ thống và luồng dữ liệu | Sơ đồ kiến trúc tổng quan dạng hình ảnh hoặc file vẽ cấu trúc các module backend và database. | 90 | Cần 90 phút để phác thảo các module chính và luồng xử lý cơ bản. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Trước 2 | Thiết kế cấu trúc cơ sở dữ liệu và các bảng | Bản mô tả schema database gồm các bảng User, Role, và các trường cơ bản. | 120 | Thời gian phân tích quan hệ thực thể và định nghĩa kiểu dữ liệu. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 3 | Khởi tạo dự án backend và cấu hình kết nối database | Dự án chạy được ở môi trường local và kết nối thành công tới database. | 60 | Thời gian tạo khung dự án và thiết lập file cấu hình môi trường. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Trước 4 | Triển khai mô hình kết nối và các entity cơ bản | Code định nghĩa các Model/Entity tương ứng với bảng User và Role. | 90 | Ánh xạ các trường dữ liệu từ thiết kế vào mã nguồn code. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Trước 5 | Viết logic API đăng ký tài khoản (Register) | Endpoint đăng ký hoạt động, mã hóa mật khẩu thành công và lưu vào DB. | 120 | Bao gồm việc xử lý validate dữ liệu đầu vào và mã hóa mật khẩu. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 6 | Viết logic API đăng nhập và sinh JWT (Login) | Endpoint đăng nhập trả về chuỗi JWT token hợp lệ khi thông tin chính xác. | 120 | Xử lý xác thực thông tin và tạo token định danh. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 7 | Tạo Middleware kiểm tra xác thực token | Middleware chặn các request thiếu hoặc sai token và cho phép request hợp lệ đi tiếp. | 90 | Cấu hình cơ chế bảo vệ các route cần đăng nhập. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Trước 8 | Kiểm thử toàn bộ API xác thực bằng Postman | Bộ collection Postman kiểm tra thành công các luồng Register, Login và Protected Route. | 60 | Thời gian test các trường hợp thành công và lỗi của API. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 1 | Xác định mô hình kiến trúc backend và sơ đồ thực thể | Sơ đồ kiến trúc tổng quan và danh sách các bảng cơ sở dữ liệu chính cho đồ án. | 120 | Cần liệt kê các thực thể dữ liệu cơ bản và vẽ sơ đồ tổng quan cho hệ thống. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Sau 2 | Lựa chọn công nghệ và thiết lập cấu trúc thư mục dự án | Bộ khung mã nguồn backend đã được khởi tạo và cấu hình các gói thư viện cơ bản. | 120 | Cần cấu hình môi trường phát triển và chuẩn bị cấu trúc thư mục chuẩn. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Sau 3 | Xây dựng mô hình dữ liệu người dùng và kết nối cơ sở dữ liệu | Mã nguồn kết nối database thành công và model người dùng hoàn chỉnh. | 180 | Cần viết mã kết nối cơ sở dữ liệu và thiết lập schema cho bảng người dùng. | Giữ nguyên | 10800 / 1,2 / 12960 / 2160 |
| Sau 4 | Triển khai logic đăng ký và mã hóa mật khẩu | API đăng ký tài khoản hoạt động và lưu mật khẩu đã được băm an toàn. | 180 | Cần xử lý logic kiểm tra dữ liệu đầu vào và áp dụng thuật toán mã hóa mật khẩu. | Giữ nguyên | 10800 / 1,2 / 12960 / 2160 |
| Sau 5 | Triển khai logic đăng nhập và phát hành token xác thực | API đăng nhập trả về token xác thực hợp lệ khi thông tin chính xác. | 180 | Cần thiết lập cơ chế sinh và quản lý token xác thực cho người dùng. | Giữ nguyên | 10800 / 1,2 / 12960 / 2160 |
| Sau 6 | Kiểm thử các API xác thực bằng công cụ | Bộ test API đăng ký và đăng nhập chạy thành công không có lỗi. | 120 | Cần gửi các kịch bản kiểm thử mẫu để xác nhận tính đúng đắn của API. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |

#### Đề 3

> Ôn thi xác suất thống kê, giải 3 đề thi cũ và lập sổ tay lỗi sai.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Ôn tập lý thuyết cốt lõi và làm thử đề thi thứ nhất | Hoàn thành giải đề thi thứ nhất và ghi nhận điểm số ban đầu. | 45 | Dành 45 phút đọc lại công thức trọng tâm và làm đề đầu tiên. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Trước 2 | Giải đề thi thứ hai và bắt đầu lập sổ tay lỗi sai | Hoàn thành đề thi thứ hai và ghi lại các lỗi sai vào sổ tay. | 50 | Dành 50 phút giải đề thứ hai và phân tích các câu làm sai. | Giữ nguyên | 3000 / 1,2 / 3600 / 600 |
| Trước 3 | Giải đề thi thứ ba và hoàn thiện sổ tay lỗi sai | Hoàn thành đề thi cuối cùng và bổ sung toàn bộ lỗi sai vào sổ tay để ôn tập. | 50 | Dành 50 phút giải đề thứ ba và tổng hợp hoàn thiện sổ tay. | Giữ nguyên | 3000 / 1,2 / 3600 / 600 |
| Sau 1 | Ôn tập lý thuyết cốt lõi và hệ thống công thức xác suất thống kê | Bản tổng hợp các định định lý và công thức trọng tâm phục vụ giải đề. | 35 | Tổng hợp lý thuyết và hệ thống công thức cốt lõi để chuẩn bị nền tảng giải đề. | Giữ nguyên | 2100 / 1,2 / 2520 / 420 |
| Sau 2 | Giải 3 đề thi cũ và đối chiếu đáp án chi tiết | 3 đề thi cũ đã được giải xong kèm phần đối chiếu đáp án cụ thể. | 60 | Giải quyết trọn vẹn 3 đề thi cũ và đối chiếu đáp án để tìm ra điểm chưa chính xác. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 3 | Lập sổ tay lỗi sai và hệ thống hóa cách khắc phục | Cuốn sổ tay tổng hợp các lỗi sai thường gặp cùng cách khắc phục. | 30 | Tổng hợp các lỗi sai từ quá trình giải đề vào sổ tay để ôn tập hiệu quả. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |

#### Đề 4

> Chuẩn bị chiến dịch ra mắt cà phê rang, lên lịch nội dung, viết bài và soạn email quảng bá.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Lên khung lịch đăng bài và xác định thông điệp cốt lõi cho cà phê rang | Bảng lịch nội dung sơ bộ gồm 3-5 chủ đề chính và ngày đăng cụ thể trên Excel hoặc Notion. | 30 | Dựa trên số lượng kênh và chủ đề cần định hình cơ bản trong 30 phút. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Trước 2 | Viết nội dung bài đăng giới thiệu sản phẩm cà phê rang | Bản nháp hoàn chỉnh cho 2 bài đăng mạng xã hội nêu bật hương vị và điểm khác biệt. | 45 | Thời gian viết và tinh chỉnh 2 bài đăng hoàn chỉnh ở mức vừa phải. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Trước 3 | Soạn nội dung email quảng bá chiến dịch ra mắt | Bản nháp email hoàn chỉnh gồm tiêu đề, lời chào, nội dung giới thiệu và lời kêu gọi hành động. | 45 | Thời gian tập trung cấu trúc và soạn thảo một email quảng bá chuẩn. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Sau 1 | Lên lịch nội dung cho chiến dịch ra mắt | Khung thời gian và danh sách chủ đề bài đăng được sắp xếp theo tuần | 30 | Xác định các mốc thời gian và chủ đề cốt lõi để hoàn thành khung lịch nội dung | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Sau 2 | Viết bài nội dung mạng xã hội | Nội dung hoàn chỉnh các bài đăng cho chiến dịch ra mắt | 45 | Soạn thảo thông điệp quảng bá sản phẩm cà phê rang bám sát lịch nội dung đã lập | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Sau 3 | Soạn email quảng bá | Bản nháp email giới thiệu chiến dịch gửi tới danh sách khách hàng | 35 | Viết và hoàn thiện nội dung email kêu gọi hành động dựa trên thông điệp sản phẩm | Giữ nguyên | 2100 / 1,2 / 2520 / 420 |

#### Đề 5

> Phân tích bộ dữ liệu khảo sát cho luận văn, mô tả cách làm sạch và trình bày giới hạn của kết quả.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Kiểm tra cấu trúc file dữ liệu và liệt kê các biến cần phân tích | Danh sách các biến chính và tóm tắt nhanh kiểu dữ liệu của từng biến. | 60 | Dành thời gian rà soát sơ bộ tệp dữ liệu lớn. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Trước 2 | Xử lý dữ liệu thiếu và loại bỏ các bản ghi không hợp lệ | Bảng dữ liệu đã được lọc sạch các giá trị lỗi và dòng nhiễu. | 90 | Thao tác lọc và làm sạch đòi hỏi tập trung kiểm tra chi tiết. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Trước 3 | Chạy thống kê mô tả cơ bản cho toàn bộ biến trong khảo sát | Bảng số liệu thống kê mô tả gồm tần số, phần trăm và giá trị trung bình. | 120 | Tính toán và tổng hợp số liệu cho toàn bộ bộ hỏi. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 4 | Thực hiện phân tích kiểm định giả thuyết hoặc tương quan chính | Kết quả các giá trị kiểm định thống kê được trích xuất ra file nháp. | 150 | Thực hiện các phép kiểm định chuyên sâu phục vụ luận văn. | Giữ nguyên | 9000 / 1,2 / 10800 / 1800 |
| Trước 5 | Viết phần mô tả phương pháp làm sạch và tổng hợp kết quả chính | Bản thảo nội dung mô tả quy trình làm sạch dữ liệu và bảng kết quả. | 120 | Diễn giải số liệu thô thành văn bản khoa học. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Trước 6 | Phân tích và trình bày các giới hạn của kết quả nghiên cứu | Đoạn văn hoàn chỉnh nêu rõ ít nhất 3 điểm hạn chế của phương pháp và dữ liệu. | 90 | Suy ngẫm và viết phần đánh giá khách quan cuối bài. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Sau 1 | Tải và kiểm tra cấu trúc sơ bộ bộ dữ liệu khảo sát | Bản ghi chú về số lượng biến, định dạng dữ liệu và các lỗi thô ban đầu. | 60 | Cần kiểm tra sơ bộ cấu trúc và định dạng biến để nắm tổng quan tệp dữ liệu thô. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 2 | Xử lý dữ liệu khuyết thiếu và lọc bỏ các phản hồi không hợp lệ | Danh sách các dòng dữ liệu đã được làm sạch và ghi chú tiêu chí loại bỏ. | 90 | Cần rà soát từng biến để xử lý các giá trị khuyết thiếu theo đúng tiêu chuẩn làm sạch. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Sau 3 | Thực hiện thống kê mô tả cho các biến quan trọng trong khảo sát | Bảng tổng hợp các chỉ số trung bình, độ lệch chuẩn và phân phối tần suất. | 120 | Cần chạy lệnh thống kê và tổng hợp các chỉ số đặc trưng để phục vụ phân tích. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Sau 4 | Chạy kiểm định và phân tích sâu các giả thuyết nghiên cứu | Bảng kết quả kiểm định thống kê và các hệ số quan hệ chính. | 120 | Cần thực hiện các phép kiểm định để thu thập kết quả phục vụ cho phần luận văn. | Giữ nguyên | 7200 / 1,2 / 8640 / 1440 |
| Sau 5 | Soạn thảo nội dung mô tả quy trình làm sạch và xử lý dữ liệu | Đoạn văn hoàn chỉnh mô tả các bước đã thực hiện để làm sạch tập dữ liệu. | 90 | Cần diễn giải lại toàn bộ quy trình đã thực thành văn bản rõ ràng, mạch lạc. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |
| Sau 6 | Tổng hợp kết quả phân tích và trình bày các giới hạn của nghiên cứu | Phần thảo luận hoàn chỉnh gồm kết quả chính và danh sách các điểm hạn chế. | 90 | Cần tổng hợp kết quả đạt được và chỉ ra các điểm hạn chế khách quan của khảo sát. | Giữ nguyên | 5400 / 1,2 / 6480 / 1080 |

#### Đề 6

> Chuẩn bị workshop lập trình, làm 8 bài tập thực hành và dựng môi trường demo có thể chạy lại.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Thiết lập cấu trúc thư mục dự án và chọn framework demo | Có sẵn khung thư mục dự án trống và file cấu hình ban đầu. | 30 | Thời gian chọn công nghệ và tạo khung cơ bản. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Trước 2 | Giải quyết và hoàn thành 8 bài tập thực hành cốt lõi | 8 file code bài tập chạy đúng kết quả yêu cầu. | 60 | Trung bình 7-8 phút cho mỗi bài tập lập trình. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Trước 3 | Kiểm thử và đóng gói môi trường chạy lại demo | Tài liệu hướng dẫn chạy lại kèm kịch bản demo hoàn chỉnh. | 40 | Thời gian kiểm tra chạy lại toàn bộ môi trường từ đầu. | Giữ nguyên | 2400 / 1,2 / 2880 / 480 |
| Sau 1 | Thiết kế nội dung và hoàn thành 8 bài tập thực hành | Danh sách 8 bài tập thực hành kèm lời giải hoàn chỉnh phục vụ cho workshop | 60 | Cần soạn nội dung và viết lời giải chi tiết để hoàn thành 8 bài tập thực hành. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |
| Sau 2 | Dựng môi trường demo và kiểm thử khả năng chạy lại | Môi trường demo hoàn thiện có thể chạy lại mượt mà không phát sinh lỗi | 60 | Cần thiết lập cấu hình và kiểm tra mã nguồn để đảm bảo môi trường demo chạy lại thành công. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |

#### Đề 7

> Tổ chức triển lãm ảnh, chọn ảnh, xây bố cục trưng bày và lên phương án ánh sáng.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Lọc và chọn sơ bộ bộ ảnh trưng bày triển lãm | Danh sách file ảnh được chọn lưu chung vào một thư mục riêng | 30 | Dành 30 phút rà soát và gom nhóm ảnh cơ bản | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Trước 2 | Xây dựng sơ đồ bố cục trưng bày các bức ảnh đã chọn | Sơ đồ hoặc bản phác thảo vị trí từng bức ảnh trên khu vực triển lãm | 45 | Mất khoảng 45 phút để sắp xếp vị trí và mạch câu chuyện ảnh | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Trước 3 | Lên phương án chiếu sáng chi tiết cho không gian trưng bày | Bản ghi chú mô tả vị trí và góc chiếu đèn cho từng khu vực ảnh | 45 | 45 phút để cân nhắc góc chiếu và cường độ ánh sáng phù hợp | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Sau 1 | Lọc và chọn bộ ảnh hoàn chỉnh cho triển lãm | Danh sách các bức ảnh được chọn và phân loại theo chủ đề | 45 | Cần xem xét toàn bộ các file ảnh để lựa chọn ra những tác phẩm phù hợp với chủ đề trưng bày. | Giữ nguyên | 2700 / 1,2 / 3240 / 540 |
| Sau 2 | Xây dựng bố cục không gian và phương án ánh sáng | Sơ đồ bố trí vị trí treo ảnh kèm ghi chú thiết kế ánh sáng | 60 | Cần tính toán vị trí treo và hướng ánh sáng cho từng khu vực trưng bày. | Giữ nguyên | 3600 / 1,2 / 4320 / 720 |

#### Đề 8

> Lập dự toán cho chuyến thực địa, đối chiếu chi phí di chuyển, lưu trú và vật tư với ngân sách.

| Bản / bước | `title` | `expected_output` | `estimated_minutes` | `estimation_rationale` từ Gemini | Lý do UF2 sau xử lý | Gốc / k / Có đệm / Đệm |
| --- | --- | --- | ---: | --- | --- | --- |
| Trước 1 | Tổng hợp danh mục chi phí di chuyển và lưu trú | Danh sách các khoản chi dự kiến cho di chuyển và chỗ ở ghi nhận vào bảng tính. | 30 | Liệt kê nhanh các mục cơ bản dựa trên kế hoạch chuyến đi trước đó. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Trước 2 | Ước tính chi phí vật tư và trang thiết bị | Bảng tổng hợp chi phí vật tư cần thiết kèm đơn giá tạm tính. | 40 | Tra cứu và tính toán số lượng vật tư theo thời gian thực địa. | Giữ nguyên | 2400 / 1,2 / 2880 / 480 |
| Trước 3 | Đối chiếu tổng chi phí với hạn mức ngân sách | Báo cáo chênh lệch giữa tổng dự toán và ngân sách cho phép, hoàn thiện bảng. | 35 | Kiểm tra số liệu tổng cộng và ghi chú các khoản cần điều chỉnh nếu vượt ngân sách. | Giữ nguyên | 2100 / 1,2 / 2520 / 420 |
| Sau 1 | Thu thập và liệt kê chi phí di chuyển, lưu trú và vật tư | Danh sách các khoản chi phí di chuyển, lưu trú và vật tư được ghi nhận đầy đủ. | 30 | Cần liệt kê các khoản chi phí di chuyển, lưu trú và vật tư vào bảng tính để có cơ sở đối chiếu. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |
| Sau 2 | Đối chiếu tổng chi phí với hạn mức ngân sách | Bảng tổng hợp chênh lệch giữa tổng chi phí dự kiến và hạn mức ngân sách cho phép. | 30 | Cần đối chiếu tổng chi phí di chuyển, lưu trú và vật tư với ngân sách để tìm ra các khoản cần điều chỉnh. | Giữ nguyên | 1800 / 1,2 / 2160 / 360 |

### Kiểm tra bằng dữ liệu cố định

Các dòng dưới đây dùng kết quả phân rã do bộ kiểm thử cung cấp cho cả hai phiên bản, gồm câu null, nhắc đệm, số phút trái với thời lượng gốc và số lượng bịa. Bảng ghi các câu được Python dựng lại.

| Tình huống | Trước | Sau |
| --- | --- | --- |
| Làm slide (60 phút) | Dành 60 phút để làm slide. | Ước lượng theo công chọn nội dung và cân đối bố cục cho đầu ra “Bộ 15 slide có bố cục nhất quán”. |
| Luyện thuyết trình (45 phút) | `null` | Ước lượng theo công tập thử và chỉnh chỗ chuyển ý cho đầu ra “Lời trình bày đã tập thử và chuyển ý mạch lạc”. |
| Phác thảo kiến trúc backend (75 phút) | Cần so sánh và ghi lại 4 module trong tài liệu kiến trúc. | Ước lượng theo công chọn ý, viết và đọc lại nội dung cho đầu ra “Tài liệu phân ranh giới các thành phần”. |
| Triển khai API xác thực (90 phút) | 45 phút để kiểm tra đầu vào và xử lý luồng đăng nhập. | Ước lượng theo công chạy thử và rà kết quả cho đầu ra “Luồng đăng nhập trả kết quả kiểm thử được”. |
| Tổng hợp lỗi sai (55 phút) | Cần nhiều thời gian vì bước này khó. | Ước lượng theo công phân loại lỗi và ghi dấu hiệu nhận biết cho đầu ra “Sổ tay có dạng lỗi và cách nhận biết”. |
| Lập lịch nội dung (75 phút) | Cần 75 phút gồm thêm 20% thời gian đệm cho lịch đăng. | Ước lượng theo công chia chủ đề theo kênh và rà thứ tự đăng cho đầu ra “Lịch đăng theo chủ đề và kênh”. |
| Làm sạch dữ liệu khảo sát (100 phút) | Cần xử lý mười hai cột còn thiếu trước khi lưu nhật ký. | Ước lượng theo công sắp xếp thông tin và rà tính nhất quán cho đầu ra “Bảng dữ liệu sạch và nhật ký thay đổi”. |
| Dựng môi trường demo (60 phút) | Thời lượng để thực hiện bước tiếp theo. | Ước lượng theo công chạy thử và rà kết quả cho đầu ra “Hướng dẫn môi trường đã chạy thử từ đầu”. |
| Chọn ảnh (75 phút) | Cần 2 giờ để so sánh các nhóm ảnh trước khi chốt thứ tự trưng bày. | Ước lượng theo công đối chiếu ảnh với chủ đề và sắp thứ tự cho đầu ra “Danh sách ảnh theo chủ đề và thứ tự”. |
| Lập bảng dự toán (90 phút) | Ước lượng 90 phút để lập bảng dự toán. | Ước lượng theo công sắp xếp thông tin và rà tính nhất quán cho đầu ra “Bảng có phương án di chuyển, lưu trú và vật tư”. |

## Kiểm tra phối hợp Issue #96 và phân tách thời gian đệm

Kiểm thử HTTP chạy với SQLite tạm và dữ liệu tổng hợp. PATCH đổi bước báo cáo từ 90 thành 70 phút. API trả nguyên văn `Thời lượng do bạn chỉnh sửa.` cho bước đó, và giữ hai câu dưới đây ở bước còn lại sau PATCH, tái sử dụng Candidate và áp mốc hạn chót mới.

| Bước sau PATCH | Lý do nguyên văn | Gốc (giây) | Hệ số | Có đệm (giây) | Đệm (giây) |
| --- | --- | ---: | ---: | ---: | ---: |
| Viết báo cáo | Thời lượng do bạn chỉnh sửa. | 4200 | 1,2 | 5040 | 840 |
| Làm slide | Cần rút ý chính và cân đối biểu đồ để bộ 15 slide dễ theo dõi. | 3600 | 1,2 | 4320 | 720 |
| Luyện thuyết trình | Cần tập thử các chỗ chuyển ý để lời trình bày liền mạch. | 2700 | 1,2 | 3240 | 540 |

Cùng bộ đầu ra được thử với hạn 9 giờ (đủ chỗ xếp) và 1 giờ (có `unscheduled_step_keys`). API trả đầy đủ bộ trường thời lượng trong cả hai trường hợp. Bổ sung kiểm thử thao tác ngôn ngữ tự nhiên thêm/tách/gộp bước và snapshot thiếu dữ liệu.

Một lượt gọi Gemini thật cho luồng chỉnh ngôn ngữ tự nhiên cũng trả Step “Soát chú thích biểu đồ”, 30 phút, kèm trường `estimation_rationale` qua schema nội bộ. Kiểm thử thao tác ghi và xếp lịch sử dụng fixture riêng để kiểm soát chính xác thời lượng, dữ liệu thiếu và câu mâu thuẫn.

Đối chiếu với commit gốc bằng `git diff --exit-code dffdaec -- backend/app/services/planning/adaptation.py backend/app/services/settings_service.py backend/app/services/planning/durations.py mobile` trả mã 0. Kết quả xác nhận phần học ước lượng/buffer của FB22, bộ tính đệm và Mobile giữ nguyên theo phạm vi được giao.

## Kết quả kiểm thử

Chạy từ thư mục `backend` với Python 3.12 của virtualenv dự án.

```powershell
& 'D:/HCMUS/CT/Project/backend/.venv/Scripts/python.exe' -m pytest -q tests/test_issue90_uf2_rationale.py
$issue90Tests = Get-ChildItem tests -File | Where-Object { $_.Name -match '^test_.*(?:uf2|plan|candidate)|^test_(?:deadline_calendar_recovery|confirm_partial|ai_service|backend_papers_and_e2e_fixes_20261205)\.py$' } | ForEach-Object { 'tests/' + $_.Name }
& 'D:/HCMUS/CT/Project/backend/.venv/Scripts/python.exe' -m pytest -q @issue90Tests
```

Tệp Issue #90 có 29 kiểm thử đạt. Bộ 16 tệp hồi quy có 447 kiểm thử và 48 subtest đạt, 0 thất bại. Ba cảnh báo đến từ Starlette TestClient và bộ tuần tự hóa dữ liệu Availability cũ. Ruff, ty và `git diff --check` đều đạt.

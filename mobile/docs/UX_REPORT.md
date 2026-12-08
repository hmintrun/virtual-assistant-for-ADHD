# Báo cáo UX/QA trên Samsung A52 — ProPlan VA

**Ngày lập:** 07/12/2026  
**Trạng thái:** Báo cáo từ một phiên quan sát; đề xuất cần nhóm duyệt trước khi sửa mã nguồn.  
**Bằng chứng chính:** [Xem video quay màn hình trên Google Drive](https://drive.google.com/file/d/1RxDW9QsONiSTdJNcqKONOjI7P4n1cYno/view?usp=drive_link) (`Screen_Recording_20261207_103925.mp4`).  
**Thiết bị:** Samsung A52 (theo người kiểm thử); video ở giao diện Dark mode. Phiên bản Android 14/ One UI 6.1 và mã build APK v3.

**Tư liệu khi bàn giao:** Bốn ảnh chụp bên dưới đã được đặt trong `mobile/docs/assets/ux-report-20261207/`; commit và push **cả báo cáo lẫn thư mục ảnh** để nhóm xem trực tiếp trên GitHub. Video được liên kết từ Google Drive ở trên. Khi mở bằng trình duyệt chưa đăng nhập, Drive yêu cầu đăng nhập; cần bảo đảm từng thành viên có quyền xem file trước khi bàn giao.

## 1. Phạm vi

Video ghi nhận hành trình **Nhập việc (Voice/Text) → Tóm tắt/Cần bổ sung → Kế hoạch đề xuất/Điều chỉnh → Lưu phương án chưa chốt → Home → Lịch → Nhật ký → Tài khoản → quay lại kế hoạch**. Video **không** chứng minh đã kiểm thử Google Calendar thật, phiên Focus, UF4, check-in UF5, đổi lịch UF6, cài đặt UF7, offline, Doze Mode, cỡ chữ 1.3×/2.0× hoặc hiệu năng 60 FPS.

## 2. Timeline bằng chứng

| Thời điểm gần đúng | Màn/luồng | Điều nhìn thấy | Giới hạn kết luận |
| --- | --- | --- | --- |
| 00:00–00:20 | `Việc mới` / Voice UF1 | Mic là điểm nhấn chính. Sau thử nói, hiện “File âm thanh không đọc được. Bạn thử ghi âm lại hoặc gõ chữ nhé.” | Chứng minh luồng Voice thất bại ở lần quay này; nguyên nhân do đang quay màn hình nên mic không cho 2 ứng dụng cùng sử dụng |
| 00:38–00:49 | `Việc mới` / Text UF1 | Người kiểm thử chuyển sang gõ; bàn phím chiếm phần lớn nửa dưới. Sau đó hiện màn chờ “AI đang phân tích và gom thông tin”. | Không đo được thời gian xử lý AI chính xác từ các khung hình. |
| 01:04–01:29 | `Tóm tắt công việc` | Nhập phạm vi; khối “Cần bổ sung” hiển thị nhiều câu hỏi dài, gợi ý khung giờ, nút “Bỏ qua · Dùng mặc định”. Sau khi có giờ rảnh, nút “Tạo phương án” xuất hiện. | Câu hỏi được gom cùng màn đúng ý UF1, nhưng mật độ chữ cao. Video không chứng minh nút “Bỏ qua” đã được bấm. |
| 01:34–01:50 | `Kế hoạch đề xuất` → `Điều chỉnh kế hoạch` | Báo thiếu **24 phút** trước hạn; ba lựa chọn: nới hạn, thêm giờ rảnh, giảm phạm vi; CTA “Mở mục cần sửa”. | Không đủ dữ liệu để kiểm chứng phép tính lịch. |
| 02:04–02:12 | `Phương án chưa chốt` → Home | Phương án ở trạng thái nháp; Home hiện thẻ “Ôn tập ielts” và CTA “Làm tiếp bản nháp”. | Đây là đường phục hồi ngữ cảnh tốt |
| 02:19–02:55 | Lịch, Nhật ký, Tài khoản | Lịch có lưới tháng; Nhật ký hiện nhiều chỉ số và vật phẩm khóa; Tài khoản hiện “Tài khoản phát triển”, Google Calendar “Chưa liên kết”. | Không coi việc chưa liên kết Calendar là lỗi của sản phẩm trên bản build phát triển. |
| 03:04–03:29 | Quay lại kế hoạch | Bước đầu tiên có đầu ra, micro-task 2 phút và thời lượng phiên đề xuất. Các màn sau còn hiển thị **72 phút** và **132 phút** ở các trạng thái khác nhau. | Cần phân biệt “phút còn thiếu”, “phút chưa xếp lịch” và phiên bản kế hoạch; chưa kết luận thuật toán sai. |

## 3. Phát hiện và phương án thay đổi

Ảnh trong từng mục chỉ minh họa chi tiết được nêu ở chú thích. Các mục không có ảnh riêng dựa trên mốc video hoặc phản hồi của người kiểm thử; không xem ảnh của một phương án khác là bằng chứng cho cùng phép tính/lần thao tác.

### UX-01 — Khối “Cần bổ sung” nhiều câu dài trên màn hẹp (P1)

**Bằng chứng:** 01:19–01:26. Nhiều câu hỏi xuất hiện cùng một thẻ trong khi bàn phím mở; người dùng phải nhớ mỗi câu ứng với vị trí sửa nào. Đây là **một vòng hỏi gộp** đúng nghiệp vụ, nhưng cách trình bày tăng tải đọc.

**Ảnh bổ sung — thông tin giờ rảnh xuất hiện cả ở ô nhập lẫn khối “Cần bổ sung”:**

<a href="assets/ux-report-20261207/summary_missing_info.jpg"><img src="assets/ux-report-20261207/summary_missing_info.jpg" alt="Tóm tắt công việc có ô chọn giờ rảnh và khối Cần bổ sung lặp câu hỏi về giờ rảnh" width="320"></a>

**Phản hồi người kiểm thử:** Khối “Cần bổ sung” nằm dưới các ô nhập làm họ phải cuộn xuống rồi nhập lại thông tin giờ rảnh đã có thể thêm ở phía trên. Họ nêu hai cách: **PA1** giữ các ô thông tin, đưa phần còn thiếu lên đầu và sửa ngay ở ô thiếu; **PA2** chỉ hiện khối cần bổ sung, chuyển các ô khác vào mục thông tin công việc. Họ cũng báo đã bổ sung nội dung muốn ôn nhưng app không nhận; cần tái hiện trước khi kết luận do giao diện hay do xử lý dữ liệu.

**Đề xuất:** Thử **PA1** trước vì vẫn cho thấy đủ bốn trường bắt buộc trong cùng một vòng xác nhận UF1: **Nội dung, Phạm vi, Giờ rảnh, Hạn chót**. Mỗi dòng ghi giá trị hiện có hoặc “Cần bổ sung”, kèm hành động sửa ngay cạnh; phần nhắc ở đầu chỉ liệt kê mục thiếu và đưa người dùng tới đúng ô, không thêm một ô “Nhập thông tin còn thiếu” chung ở cuối. **PA2** là biến thể để thử nếu PA1 vẫn dài trên A52. Đặt các giải thích dài sau mục “Vì sao cần thông tin này?”. Sau khi điền, cập nhật dòng tương ứng tại chỗ, không lặp lại câu hỏi đã giải quyết. Nút dưới cùng là **“Tạo phương án từ thông tin này”** khi đủ dữ liệu, hoặc **“Lưu nháp, bổ sung sau”** khi chưa đủ.

**Tiêu chí nghiệm thu:** Có thể thấy ngay thông tin nào còn thiếu; không mất dữ liệu khi mở bàn phím/chuyển app; nút chính không bị che ở 320–430dp và cỡ chữ 1.0×/1.3×/2.0×. Vẫn chỉ có một vòng hỏi gộp UF1.

### UX-02 — CTA “Mở mục cần sửa” thiếu đích đến cụ thể (P1)

**Bằng chứng:** 01:49, màn `Điều chỉnh kế hoạch` đã có ba lựa chọn nhưng nút cuối màn vẫn mang nhãn chung. Màn này nằm trong [`uf2_screens.dart`](../lib/screens/uf2_screens.dart).

**Đề xuất:** Đổi nhãn CTA theo lựa chọn hiện tại:

| Lựa chọn | Nhãn nút đề xuất |
| --- | --- |
| Nới hạn chót | “Chọn hạn chót mới” |
| Bổ sung giờ rảnh | “Thêm giờ rảnh trước hạn” |
| Giảm phạm vi | “Sửa đầu ra cần làm” |

Sau khi sửa, quay lại **cùng phương án** và cho thấy kết quả tính lại: “Đủ thời gian” hoặc “Còn thiếu X phút”. Thuật toán Python tính lại; không để LLM ước lượng phút hay tự dời việc khác.

**Tiêu chí nghiệm thu:** Trước khi bấm, người dùng dự đoán đúng màn kế tiếp; sau khi sửa, biết phương án đã khả thi chưa và lịch chính thức chỉ thay đổi sau khi xác nhận.

### UX-03 — Các con số thời gian cần ngữ cảnh và nguồn tính (P1, cần điều tra)

**Bằng chứng:** 01:34 hiển thị thiếu 24 phút; 02:04 có “cần thêm ít nhất 72 phút”; 03:20 có thiếu 132 phút. Chúng xuất hiện sau các thao tác/phiên bản phương án khác nhau, nên **chưa đủ căn cứ gọi là lỗi tính toán**.

**Phản hồi người kiểm thử:** Có lần app báo thiếu **90 phút**, họ thêm **2 giờ** mà vẫn thấy báo thiếu. Chưa có bản ghi đủ trạng thái trước/sau để biết hai giờ mới có nằm trước deadline, trùng lịch bận, bị trừ buffer/nghỉ hay được áp vào cùng phiên bản kế hoạch.

**Đề xuất:** Trên mỗi thẻ, ghi rõ đó là **phút công việc còn chưa xếp lịch** hay **phút thiếu trước hạn chót**. Khi số thay đổi, cho biết “Đã tính lại theo giờ hiện tại” hoặc “Sau khi bạn đổi phạm vi/giờ rảnh”. Khi QA tái hiện, ghi `candidate_id`/revision, thời điểm tính, `T_req`, `T_free`, `deficit_minutes` để so sánh cùng một phiên bản; không đưa các giá trị kỹ thuật này lên UI người dùng.

**Tiêu chí nghiệm thu:** Với cùng dữ kiện và cùng thời điểm, các màn dùng cùng một định nghĩa; khi tính lại, lý do đổi số được diễn đạt ngắn gọn, không tạo ấn tượng app tự đổi lịch. Ca “thiếu 90 phút, thêm 120 phút” phải có log đầu vào/đầu ra và giải thích được kết quả bằng lịch bận, hạn chót, buffer, thời gian nghỉ và bước làm tròn; nếu không giải thích được thì mở bug tính lịch riêng.

### UX-04 — Home có đường quay lại nháp tốt, nên ưu tiên hơn phần trang trí khi đang dở (P1, giả thuyết UX)

**Bằng chứng:** 02:11, nút **“Làm tiếp bản nháp”** xuất hiện rõ; phần cảnh Melbel ở đầu màn chiếm nhiều chiều cao. Video chưa kiểm tra người dùng quay lại sau cuộc gọi hoặc ngày hôm sau.

**Đề xuất:** Giữ thẻ nháp; khi có nháp/phiên sắp bắt đầu, thu gọn cảnh minh họa để thẻ hành động hiện sớm. Thêm một câu phục hồi ngữ cảnh cụ thể, ví dụ **“Bạn đang lập kế hoạch Ôn tập IELTS. Còn cần chọn giờ rảnh.”** Giữ Melbel, màu và nét Finch của Home.

**Tiêu chí nghiệm thu:** Sau khi đóng/mở app hoặc chuyển app, người dùng chỉ ra được việc đang dở và bước kế tiếp mà không cần mở nhiều tab; không xuất hiện pop-up bất ngờ.

### UX-05 — Nhật ký hiển thị nhiều chỉ số/phần thưởng cùng lúc (P1, có phản hồi trực tiếp)

**Bằng chứng:** 02:27–02:35 có `0/3`, `0/30`, “Còn 3 ngày mở chuỗi” và lưới 12 vật phẩm khóa. Video không cho biết những con số này có gây áp lực cho người kiểm thử hay không.

**Ảnh bổ sung — mật độ thẻ ở Nhật ký trên A52:**

<a href="assets/ux-report-20261207/journal_overview.jpg"><img src="assets/ux-report-20261207/journal_overview.jpg" alt="Nhật ký gồm chỉ số tiến độ, nhịp tuần, thẻ mở chuỗi và tủ đồ Melbel" width="320"></a>

**Phản hồi người kiểm thử:** Nhật ký “quá nhiều thông tin, bị rối”. Họ muốn bỏ thẻ **“Còn 3 ngày mở chuỗi”** và thẻ **“Tủ đồ Melbel”** khỏi màn mặc định; chỉ để lối vào **Huy chương** và **Tủ đồ** ở cuối, đưa hai thẻ nội dung phía dưới lên trước các lối vào này.

**Đề xuất để thử:** Ưu tiên một tiến độ gần nhất và hai thẻ nội dung chính ở đầu; dùng hai lối vào có **icon + nhãn chữ** “Huy chương” và “Tủ đồ” ở cuối. Màn bộ sưu tập/tủ đồ vẫn giữ nội dung chi tiết sau khi mở. Bỏ thẻ đếm ngược mở chuỗi khỏi mặt chính, dùng lời nhắc trung tính khi lỡ nhịp và giữ **Streak Freeze**; không xóa sạch chuỗi về 0. Xác nhận với người kiểm thử chính xác “hai thẻ ở dưới” là thẻ nào trước khi chốt thứ tự. Cho người dùng kiểm soát việc hiện thẻ Nhật ký trên Home như hiện có.

**Tiêu chí nghiệm thu:** Người dùng tìm thấy thành tựu muốn xem nhưng cũng dễ bỏ qua phần thưởng để trở lại việc chính. Kiểm chứng bằng phỏng vấn ngắn, không suy đoán cảm xúc từ một bản quay màn hình.

### UX-06 — Quyền thiết bị thiếu đường quay lại cài đặt (P1, phản hồi người kiểm thử)

**Phản hồi người kiểm thử:** Lần đầu app hỏi quyền và có lựa chọn để sau, nhưng khi muốn cấp quyền về sau họ không tìm thấy mục tương ứng trong Cài đặt. Video chỉ lướt qua màn Tài khoản; chưa kiểm chứng mọi ngả điều hướng tới cài đặt quyền.

**Đề xuất:** Trong **Tài khoản → Cài đặt trợ lý → Quyền thiết bị**, hiển thị trạng thái thực của từng quyền app dùng (micro, thông báo, DND, báo thức chính xác nếu áp dụng) và nút **“Mở cài đặt quyền trên điện thoại”** hoặc hành động cấp quyền phù hợp Android. Ghi ngắn vì sao quyền cần cho Voice/nhắc lịch. Nếu người dùng chọn “Để sau”, app vẫn chỉ ra đường quay lại này. Thay đổi quyền/cài đặt không làm đổi phiên Focus đang chạy theo UF7.

**Tiêu chí nghiệm thu:** Trên A52, từ chối từng quyền lúc đầu rồi tìm và cấp lại được từ app; quay về app thấy trạng thái cập nhật; app không hiển thị quyền “đã bật” khi Android vẫn từ chối.

### UX-07 — Sửa giờ rảnh khó nhận ra cách xóa, gợi ý chiếm chỗ (P1, phản hồi người kiểm thử)

**Phản hồi người kiểm thử:** Họ thấy **“+ Thêm khung giờ”** nhưng không nhận ra cách trừ/xóa một khung; bốn khung giờ gợi ý trong màn chỉnh là thừa. Đối chiếu [`task_summary_screen.dart`](../lib/screens/task_summary_screen.dart): các slot đã thêm có chip xóa và có nút **“Xóa giờ rảnh”** cho toàn bộ. Vấn đề đã thấy là **khả năng nhận ra/xác định phạm vi thao tác**, chưa phải chứng cứ code thiếu chức năng xóa.

**Đề xuất:** Mỗi giờ rảnh đã chọn hiển thị thành một dòng/chip có nút **“Xóa khung [giờ]”** rõ ràng, có Undo 5 giây; đổi nút xóa tất cả thành **“Xóa tất cả giờ rảnh”** và phân biệt với xóa một slot. Chỉ hiện gợi ý giờ khi chưa có slot hoặc khi người dùng mở **“Xem giờ gợi ý”**, không đẩy bốn lựa chọn lên đầu màn chỉnh. Sau khi xóa/thêm, cập nhật tóm tắt và tính lại tính khả thi bằng Python.

**Tiêu chí nghiệm thu:** Người thử thêm hai slot rồi xóa đúng một slot trong một lần tìm; biết nút nào xóa tất cả, có thể Hoàn tác; dữ liệu giờ rảnh còn lại giữ nguyên.

### UX-08 — Màn nhập việc và màn phương án có nhiều khung/nút cùng cấp (P1, phản hồi người kiểm thử)

**Phản hồi người kiểm thử:** Muốn **dời biểu tượng bàn phím sang ngay bên cạnh nút Voice**, bỏ chữ **“Gõ phím”** vì cho rằng biểu tượng đã đủ dễ hiểu; bỏ thẻ “Gợi ý nhanh” và chỉ giữ một dòng ví dụ như **“Ví dụ: Viết báo cáo trước 18:00 ngày mai”**. Ở màn phương án, họ muốn hai lối tùy chỉnh gọn trong một mục **“Tùy chỉnh”** và giảm các khung viền không cần nhấn mạnh.

**Ảnh bổ sung — người kiểm thử đánh dấu vị trí muốn dời biểu tượng bàn phím:**

<a href="assets/ux-report-20261207/task_entry_keyboard_feedback.jpg"><img src="assets/ux-report-20261207/task_entry_keyboard_feedback.jpg" alt="Màn Việc mới được đánh dấu bằng nét đỏ, chỉ vị trí đề xuất dời biểu tượng bàn phím cạnh nút Voice" width="320"></a>

**Ảnh bổ sung — hai nút tùy chỉnh nằm riêng dưới các khối của màn Kế hoạch đề xuất:**

<a href="assets/ux-report-20261207/plan_customization_controls.jpg"><img src="assets/ux-report-20261207/plan_customization_controls.jpg" alt="Màn Kế hoạch đề xuất có hai nút Tùy chỉnh theo ý tôi và Tùy chỉnh bằng giọng nói nằm dưới các khối nội dung" width="320"></a>

**Đối chiếu:** [`task_entry_screen.dart`](../lib/screens/task_entry_screen.dart) đang có nhãn “Gõ phím” và khối “Dùng câu mẫu”; [`candidate_review_screen.dart`](../lib/screens/candidate_review_screen.dart) có hai chip “Tùy chỉnh theo ý tôi” / “Tùy chỉnh bằng giọng nói”. Đây là đề xuất về thứ bậc thị giác, chưa có đo đạc để quyết định bỏ toàn bộ khung.

**Đề xuất:** Trên màn nhập, đặt **Nói** và **Gõ** cạnh nhau, dùng biểu tượng kèm nhãn ngắn dễ hiểu; giữ một ví dụ một dòng, cho mở thêm ví dụ khi cần để vẫn hỗ trợ người bị tê liệt khởi đầu. Không dùng biểu tượng bàn phím trơ nếu người dùng TalkBack/cỡ chữ lớn không hiểu hành động. Trên màn phương án, gom hai cách tùy chỉnh dưới một mục **“Tùy chỉnh kế hoạch”** với lựa chọn **“Sửa từng bước”** và **“Sửa bằng giọng nói”**; dùng khoảng trắng và đường phân cách cho nội dung thường, giữ thẻ nổi cho trạng thái thiếu thời gian và CTA chính. Thử trên A52 ở cả Light/Dark, không để quá 3–5 hành động chính cùng nổi bật.

**Tiêu chí nghiệm thu:** Người thử tìm được đường nhập chữ và hai cách tùy chỉnh trong một lần nhìn; ví dụ đầu vào vẫn dễ thấy; TalkBack đọc được nhãn; màn không mất ranh giới giữa trạng thái kế hoạch, bước đầu tiên và hành động xác nhận.

### UX-09 — Cần lựa chọn giữ giờ rảnh hiện tại khi kế hoạch thiếu thời gian (P1, phản hồi người kiểm thử)

**Phản hồi người kiểm thử:** Muốn được **giữ khung giờ hiện tại**, dù app đề xuất thêm giờ tối thiểu; app nên ưu tiên giới hạn thời gian họ đã chọn.

**Đề xuất:** Trên màn thiếu thời gian, thêm lựa chọn **“Giữ giờ rảnh hiện tại”**. Khi chọn, giữ nguyên giờ rảnh và **lưu phương án chưa chốt/nháp**, nêu ngắn “Còn thiếu X phút trước hạn; bạn có thể đổi hạn hoặc giảm phạm vi sau”. Không tự chốt một lịch bất khả thi, tự lấp thêm giờ hoặc dời Task đã chốt khác. Nếu người dùng chọn sửa phạm vi/hạn, Python tính lại rồi cho xác nhận lịch mới theo UF2; nếu rời app, giữ trạng thái chưa chốt.

**Tiêu chí nghiệm thu:** Giữ giờ rảnh không đổi dữ kiện đầu vào, không ghi Focus Session lên Calendar, không thay lịch chính thức; khi mở lại, bản chưa chốt và số phút thiếu vẫn rõ ràng.

## 4. Cơ sở nghiên cứu và nguyên tắc thiết kế

Các nghiên cứu dưới đây mô tả **xu hướng ở nhóm**, không chứng minh rằng một bố cục cụ thể sẽ phù hợp cho mọi cá nhân. Các phương án sắp xếp lại màn hình cần kiểm chứng trực tiếp với người dùng mục tiêu; phản hồi Google Docs là bằng chứng từ **một** người kiểm thử.

| Bằng chứng | Hệ quả thiết kế cần thử |
| --- | --- |
| [NIMH: ADHD ở người lớn](https://www.nimh.nih.gov/health/publications/adhd-what-you-need-to-know) nêu khó khăn thường gặp về quản lý thời gian, lập kế hoạch, tổ chức. [Nghiên cứu prospective memory](https://pubmed.ncbi.nlm.nih.gov/23484020/) ghi nhận khó khăn nổi bật ở khâu lập kế hoạch trong nhóm 45 người lớn ADHD so với nhóm đối chứng. | Hiện **việc tiếp theo**, micro-task 2 phút, mốc hạn rõ ràng; phục hồi ngữ cảnh sau gián đoạn. |
| [Tổng quan về cảm nhận thời gian](https://pubmed.ncbi.nlm.nih.gov/38145491/) ghi nhận khác biệt ở mức nhóm, có biến thiên theo tuổi/đặc điểm cá nhân. | Kiểm tra người dùng có hiểu “còn bao lâu”, “thiếu bao nhiêu phút” và vì sao số thay đổi; không mặc định ai cũng cần thêm cảnh báo. |
| [Phân tích tổng hợp về điều hòa cảm xúc](https://pubmed.ncbi.nlm.nih.gov/32164655/) ghi nhận khác biệt ở người lớn ADHD. | Dùng câu chữ không phán xét khi thiếu thời gian/lỡ nhịp; thử mức áp lực của bảng thành tích với người thật. |
| [W3C COGA](https://www.w3.org/TR/coga-usable/) khuyến nghị nhãn rõ, hạn chế gián đoạn, hỗ trợ sửa lỗi/Undo và tránh làm mất dữ liệu khi người dùng tạm dừng. | Ưu tiên CTA mô tả đích đến, lưu nháp, đường quay lại và ít điểm tương tác chính mỗi màn. |

## 5. Flow UX đề xuất

```text
Thêm việc
  → Chọn Nói hoặc Gõ (hai đường vào rõ ràng)
  → Nếu Voice lỗi: thử nhận diện trên điện thoại / gõ, giữ dữ liệu cũ
  → Tóm tắt bốn thông tin: đưa mục thiếu lên đầu, sửa ngay tại dòng liên quan
  → Thiếu dữ kiện: Lưu nháp, bổ sung sau
  → Đủ dữ kiện: Xác nhận thông tin → AI gợi ý bước đầu + Python xếp phiên
  → Thiếu thời gian: chọn nới hạn / thêm giờ rảnh / giảm phạm vi / giữ giờ hiện tại và lưu bản chưa chốt
  → Nếu sửa dữ kiện: xem lại số phút và lịch mới; nếu giữ giờ, giữ số phút thiếu và trạng thái chưa chốt
  → Chốt lịch hoặc lưu phương án chưa chốt
  → Home ưu tiên nút làm tiếp và một câu nhắc ngữ cảnh
```

Flow này là đề xuất giao diện/điều hướng, **không** cho phép đi tắt bước xác nhận dữ kiện hay phê duyệt lịch.

## 6. Kế hoạch kiểm chứng sau khi sửa

### Kiểm thử chức năng trên A52

1. Voice: ghi âm hợp lệ, im lặng, tệp không hỗ trợ, từ chối quyền mic, mất mạng; xác nhận fallback và giữ dữ liệu.
2. UF1: nhập việc thiếu từng nhóm thông tin; thử “Lưu nháp”; đóng/mở app; xác nhận không có giá trị bắt buộc nào được app tự đoán. Kiểm tra một vòng hỏi gộp.
3. UF1 bổ sung: nhập rõ “phần muốn ôn”, quan sát tóm tắt sau xử lý; thêm hai khung giờ rảnh, xóa một khung rồi Hoàn tác; xác nhận phần hỏi thêm không yêu cầu nhập lại giờ đã chọn.
4. UF2: dùng cùng một việc không khả thi; ghi giá trị đầu vào và `deficit_minutes` trước/sau mỗi chỉnh sửa, gồm ca thiếu 90 phút rồi thêm 120 phút; thử giữ giờ hiện tại. Kiểm tra Task khác và Google Calendar không bị đổi khi còn bản nháp; xác định nguồn thay đổi của mỗi số phút.
5. Quyền thiết bị: từ chối micro/thông báo/DND lúc đầu, tìm đường cấp lại trong Cài đặt trợ lý, quay về app và kiểm tra trạng thái thực. Không gián đoạn phiên Focus đang chạy khi đổi cài đặt.
6. UX trên máy thật: màn hẹp 320–430dp, cỡ chữ 1.0×/1.3×/2.0×, Light/Dark, bàn phím mở, thao tác một tay, CTA tối thiểu 48dp; kiểm tra chữ tiếng Việt không tràn, nút chính không bị che. Dùng TalkBack để kiểm tra icon Nói/Gõ, Huy chương/Tủ đồ và cách tùy chỉnh.
7. Chạy tiếp checklist [WEEK3_ANDROID_QA.md](../WEEK3_ANDROID_QA.md) cho UF3–UF7, báo thức/Doze, offline và Google Calendar trên bản QA đủ cấu hình. Video hiện tại chưa bao phủ các mục này.

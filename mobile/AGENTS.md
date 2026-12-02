# ProPlan VA — Hướng dẫn UI/UX và bàn giao cho teammate / agent mobile

Tài liệu này dành cho teammate và agent tiếp tục cải tiến UI/UX Flutter trong `mobile/`. Mục tiêu là hoàn thiện một ứng dụng thống nhất, dịu mắt, ít gây quá tải cho người dùng **ADHD-I**, trong đó **bố cục UI toàn app phải giống ứng dụng Finch nhất có thể**, lấy **tỉ lệ – bố cục – chất liệu của Trang chủ (`Hôm nay`)** làm chuẩn đo `1:1`, kết hợp bảng màu **Tím Lavender – Vàng Mật Ong (Light/Dark)** và hệ nhân vật **Melbel 2D**.

---

## 1. Đọc trước khi sửa

1. Đọc [quy tắc repository](../AGENTS.md), `../DEVELOPER.md` (nếu có) và [Project.md](../Project.md), đặc biệt **§5.1, §5.2, §7 và §9.2**.
2. Đọc [tài liệu bàn giao 03/12/2026](docs/HANDOFF_20261203.md) và [hướng dẫn nhận code & build](docs/TEAMMATE_BUILD_GUIDE.md) để nắm bối cảnh chỉnh sửa mới nhất (Issue #26), phần việc cho KC / Kai và cách chạy build chuẩn.
3. Đọc kỹ [đặc tả tỉ lệ & hệ thống thị giác Trang chủ](docs/HOME_VISUAL_SYSTEM.md), rồi mở xem `lib/screens/home_screen.dart` và chạy Trang chủ hiện tại trước khi chỉnh màn khác.
4. Tài liệu này bổ sung quy chuẩn UI/UX; **không tự thay thế** luật nghiệp vụ, phạm vi trách nhiệm hoặc hợp đồng API UF1–UF7. Nếu phát hiện xung đột giữa yêu cầu UI và API/spec, nêu rõ cho người giao việc trước khi đổi logic.
5. Mọi đường dẫn trong tài liệu này tính từ `mobile/` (dùng đường dẫn tương đối trong repo). Không phụ thuộc đường dẫn máy cá nhân (ổ đĩa cục bộ, thư mục tải về, ảnh clipboard, lịch sử chat hoặc skill chỉ cài cục bộ).
6. Chạy `git status --short` trước khi sửa; **giữ nguyên mọi thay đổi đang có** của team. Tài liệu Markdown không thay thế source code — bên nhận cần có đủ bộ source `lib/`, `test/`, `pubspec.yaml`, font và asset đồng bộ.

---

## 2. Phong cách & nguyên tắc bố cục (chuẩn Finch lấy Trang chủ làm gốc)

**Bố cục UI toàn ứng dụng phải giống Finch nhất có thể**, trong đó **Trang chủ (`HomeScreen`) là mẫu chuẩn duy nhất về tỉ lệ, lề, thứ bậc chữ, nhịp khoảng cách, bo góc, nút và độ nổi.** Khi chuyển từ Trang chủ sang bất kỳ màn nào khác, người dùng phải cảm thấy đang ở cùng một ứng dụng kiểu Finch (nhịp thoáng, thẻ bo tròn gom nhóm gọn, hành động rõ ràng, ít chữ gây ngợp) — chỉ dùng chung màu là chưa đủ. Đối với nhóm màn Lịch/Voice và chuẩn bị phiên vừa khôi phục theo GitHub `HEAD`, vẫn giữ ranh giới đã duyệt trừ khi team yêu cầu thay đổi cụ thể.

### Quy tắc sắp xếp & mật độ nội dung

- **Trật tự thị giác chuẩn trên mỗi màn:** `Header -> Thông tin chính -> Nội dung / Thao tác -> Hành động tiếp theo`.
- **Nhóm thông tin liên quan:** đặt chung trong một `MelbelCard` hoặc `MelbelGroupedListCard` (ngăn bằng `MelbelFlatDivider`), không tách mỗi dòng thành một thẻ rời nếu chúng cùng thuộc một nhóm. Khoảng cách trong nhóm (`12 dp`) luôn nhỏ hơn khoảng cách giữa các nhóm (`16 dp`).
- **Căn lề thống nhất:** cạnh thẻ, tiêu đề section và nội dung bám cùng hệ `MelbelLayout.pageInsets(context)` (`16 dp` trên điện thoại, `20 dp` khi `>= 600 dp`, tối đa `430 dp`). Không căn giữa toàn bộ màn theo kiểu poster.
- **Màn ít nội dung:** gom thành các nhóm gọn, đặt nút hành động ngay sát nội dung liên quan, giữ khoảng thở có chủ đích. **Tuyệt đối không phóng to Melbel, micro hoặc thẻ chỉ để lấp chỗ trống**, và không bịa thêm dữ liệu demo/chỉ số giả.
- **Màn nhiều nội dung:** cho phép cuộn dọc tự nhiên, **không thu nhỏ cỡ chữ/icon/nút** hay cố định chiều cao hộp chữ để nhét vừa một khung hình.
- **Phân biệt rõ nút bấm và đồ trang trí:** object bấm được phải có tín hiệu nhất quán (nền thẻ/nút `MelbelCard`/`PrimaryCta`/`SecondaryCta`/`MelbelIconObjectButton`, nhãn ngắn, trạng thái hover/pressed hoặc `Control` chuẩn); họa tiết nền/sao/mây dùng tương phản nhẹ và bọc `IgnorePointer`.

### Bảng minh họa đã duyệt theo vai trò màn

| Màn | Minh họa bắt buộc & tỉ lệ | Lưu ý quan trọng |
| --- | --- | --- |
| Splash khi mở app | **Logo** `assets/branding/app_logo.png` (`MelbelSplashScreen`) | Giữ hiệu ứng xuất hiện và chạm để bỏ qua; không thay logo bằng ảnh mèo |
| Màn đăng nhập (`LoginScreen`) | `MelbelMascot(width: 108, height: 96, showBackdrop: false)` | Mèo không nền/đệm/vầng trăng; dùng `MelbelChatBubble` tail top bên dưới |
| Thiết lập → Giao diện (`SetupFlowScreen` bước 0) | `MelbelCushionAvatar` (`width: ~40%` cột, clamp `112–160 dp`) | Mèo + vầng trăng + lá Tím–Vàng + đệm; **không vẽ khung cảnh căn phòng** |
| Trang chủ (`HomeScreen`) | `MelbelHabitatBanner` (`AspectRatio 630/333`) | Nơi **duy nhất** hiển thị cảnh căn phòng ngày/đêm (`room_day_bg.jpg` / `room_night_bg.jpg`) và Melbel tương tác |
| Lịch (`CalendarScreen`) | Melbel ló đầu (`peeking`) ở đỉnh thẻ lịch + vầng sáng & lá Tím–Vàng | Ngày hôm nay/đã giữ nhịp/khiên dùng `MelbelPawPainter`; **chữ số ngày giữ nguyên vị trí** khi chọn/hover/đổi Sáng–Tối |
| Các màn chức năng khác | `MelbelMascot`, `MelbelChatBlock`, `MelbelSectionBanner`, `MelbelContextScene` | Tái sử dụng pose & component có sẵn làm điểm nhấn gọn (`44–82 dp` ở màn chức năng, `<= 220×140` ở empty/loading); không lặp một hero khổng lồ ở đầu mọi màn |

---

## 3. Nguồn chuẩn trong code & bộ thành phần dùng chung

| Thành phần | Đường dẫn tính từ `mobile/` | Ký hiệu / Vai trò |
| --- | --- | --- |
| Màu sắc & bảng chữ | `lib/core/theme.dart` | `MelbelTheme`, `MelbelPalette`, `MelbelFinchColors`, `MelbelColors`, `context.melbel` |
| Thông số tỉ lệ & lề | `lib/core/responsive_layout.dart` | `MelbelMetrics`, `MelbelLayout` |
| Đặc tả đối chiếu Trang chủ | `docs/HOME_VISUAL_SYSTEM.md` | Thông số đo `1:1` từng khối từ `HomeScreen` |
| Bàn giao & đầu việc KC / Kai | `docs/HANDOFF_20261203.md` | Tóm tắt Issue #26 và chi tiết task KC & Kai |
| Hướng dẫn build & test | `docs/TEAMMATE_BUILD_GUIDE.md` | Môi trường Flutter 3.47.8, APK QA, Web preview |
| Bộ widget dùng chung | `lib/widgets/melbel_ui.dart` | `MelbelAppBar`, `MelbelThemeTogglePill`, `MelbelMascot`, `MelbelSectionHeader`, `MelbelCard`, `MelbelGroupedListCard`, `MelbelListRow`, `MelbelFlatRow`, `MelbelFlatDivider`, `MelbelDisclosure`, `PrimaryCta`, `SecondaryCta`, `MelbelChatBlock`, `MelbelChatBubble`, `MelbelSectionBanner`, `MelbelStickerBadge`, `MelbelIconObjectButton`, `MelbelMorphSegmentedControl`, `MelbelFloatingNavBar`, `MelbelStatusPill`, `PlanningStageHeader` |
| Cảnh căn phòng Home | `lib/widgets/melbel_habitat_banner.dart` | `MelbelHabitatBanner` (căn phòng ngày/đêm + streak strip `_HabitatRhythmFooter`) |
| Cảnh ngữ cảnh & composer | `lib/widgets/melbel_context_scene.dart` | `MelbelContextScene` (`book`, `calendar`, `inbox`), `MelbelVoiceComposerCard` |
| Huy hiệu chuỗi & tủ đồ | `lib/widgets/streak_widgets.dart` | `MelbelPawPainter`, `MelbelStreakSheet`, `MelbelStreakPill`, `MelbelStreakIntroCard` |
| UI phiên tập trung | `lib/widgets/focus_stage_widgets.dart`, `lib/widgets/countdown_timer_widget.dart` | Đồng hồ, vòng tiến trình, điều khiển phiên tập trung 1-Step UI |
| Bộ tài sản (assets) | `pubspec.yaml`, `assets/` | `assets/branding/app_logo.png`, `assets/melbel_svg/` (13 SVG), `assets/melbel_outfits/` (12 SVG), `assets/scenes/` (2 JPG), `assets/audio/melbel_meow.ogg`, `assets/fonts/BeVietnamPro-*.ttf` |

### Quy tắc tái sử dụng & chỉnh component chung

- **Ưu tiên dùng lại component có sẵn** trong `lib/widgets/melbel_ui.dart`; không tự vẽ lại Card/AppBar/Button riêng ở một màn. Xem bảng ánh xạ chi tiết trong `docs/HOME_VISUAL_SYSTEM.md` §5.
- Khi sửa một widget dùng chung (`PrimaryCta`, `MelbelCard`, `MelbelAppBar`, `MelbelSectionBanner`, `MelbelChatBubble`...), phải kiểm tra tất cả màn đang gọi nó ở cả Sáng/Tối và cỡ chữ `2.0x`.
- Giữ font **`Be Vietnam Pro`** (400/500/600/700) đồng bộ cho toàn app; giữ `MelbelFinchColors.specShadow` cho đổ bóng và tự tắt bóng (`const []`) khi `MediaQuery.highContrastOf(context) == true`.
- Lấy màu từ `MelbelFinchColors.*(isDark)` hoặc `context.melbel.*` (xem bảng màu Light/Dark/High-Contrast đầy đủ trong `docs/HOME_VISUAL_SYSTEM.md` §4). **Không** rải hex xanh lá/xanh dương cũ vào nền, nút hay lá trang trí.

---

## 4. Danh mục màn hình hiện tại & ranh giới khi cải tiến

### Thanh điều hướng gốc (`lib/screens/main_shell_screen.dart` & `lib/main.dart`)

`MainShellScreen` giữ `MelbelFloatingNavBar` cố định cho **5 nút đối xứng**: `0: Hôm nay` (`HomeScreen`), `1: Lịch` (`CalendarScreen`), **`2: Thêm việc`** (CTA chính tô đậm nằm chính giữa, đẩy sang `TaskEntryScreen`), `3: Nhật ký` (`MelbelJournalTab` — hiển thị chuỗi tập trung & bật/tắt `Hiện thẻ ở Trang chủ`), và `4: Tài khoản` (`AccountScreen`). Các nút `Thêm việc` dư thừa trên Trang chủ & Lịch được ẩn khi nhúng trong shell để thống nhất một điểm vào chính giữa. **Không thêm bottom nav bar đầy đủ 5 tab vào màn Loading/Review hoặc màn chi tiết**; riêng `FocusScreen` ở chặng `active`/`breakTime` dùng thanh điều khiển ghim đáy gọn (`Trang chủ`, `Suy nghĩ`, `Kết thúc`).

### Phân loại các màn trong `lib/screens/`

1. **Nhóm đã chuẩn hóa theo hệ Home (giữ làm chuẩn tham chiếu):**
   - `HomeScreen` (`home_screen.dart`), `AccountScreen` & `HelpScreen` (`support_screens.dart`), `SettingsScreen` (`settings_screen.dart`), `ThoughtInboxScreen` & `FocusScreen` (`focus_screen.dart`), `MelbelStreakSheet` (`streak_widgets.dart`), `MelbelSplashScreen` (`splash_screen.dart`), `LoginScreen` & `SetupFlowScreen` (`onboarding_screens.dart`), `CalendarConnectScreen` (`calendar_connect_screen.dart`), `CandidateReviewScreen` (`candidate_review_screen.dart`), `DraftSavedScreen` (`drafts_screen.dart`), `ScheduleReviewScreen` (`schedule_review_screen.dart`), `TaskReadyScreen` (`task_ready_screen.dart`), `TaskSummaryScreen` / `TimeConflictScreen` (`task_summary_screen.dart`), `DecompositionChoiceScreen` / `PlanOverviewScreen` / `FeasibilityScreen` / `ExtendTimeScreen` (`uf2_screens.dart`).
2. **Nhóm màn hình Lịch, Voice & Chuẩn bị phiên vừa khôi phục theo bố cục GitHub (`HEAD`):**
   - `CalendarScreen` (`lib/screens/calendar_screen.dart`)
   - `TaskEntryScreen` (`lib/screens/task_entry_screen.dart`)
   - `CalendarVoiceQuestionScreen` (`lib/screens/support_screens.dart`)
   - `GoogleCalendarScreen` (`lib/screens/google_calendar_screen.dart`)
   - `ScheduleComparisonScreen` (`lib/screens/focus_review_screens.dart`)
   - Các màn chuẩn bị trước phiên của `FocusScreen` (`FocusStage.reminder` / `ready` / `microTask` / `lockPreview` / `lateStart` trong `lib/screens/focus_screen.dart`)
   - **Lưu ý khi chỉnh các màn đã khôi phục này:** nhóm đã chủ ý giữ lại hình học/bố cục chức năng từ bản GitHub `HEAD`, kết hợp với bảng màu Tím – Vàng Light/Dark và `MelbelMascot` tương tác (`pet()`). Teammate chỉ tinh chỉnh khoảng cách, tương phản, chữ dễ hiểu hoặc lỗi tràn nếu có; **không tự ý thay đổi cấu trúc/luồng sang bố cục khác** khi chưa có yêu cầu rõ ràng.

### Quy tắc riêng từng nhóm màn chức năng

- **Lịch:** lịch tháng là nội dung chính; Melbel ló nhỏ phía trên thẻ; `Google Calendar` & `Đổi lịch` cùng kích thước action card ngay bên dưới.
- **Chuẩn bị & chạy phiên (`FocusScreen`, `FocusRestScreen`):** đồng hồ/timer là trọng tâm (1-Step UI), tên việc + tùy chọn khởi động + nút bắt đầu thành nhóm liên tục; không chèn đồ trang trí lấn đồng hồ.
- **Thêm việc / Hỏi lịch:** giữ nút micro dễ bấm, ô nhập và đường dự phòng gõ chữ nằm gần nhau, giữ nguyên logic STT 2 tầng và fallback trên thiết bị.
- **Hộp suy nghĩ (`ThoughtInboxScreen`):** ưu tiên vùng ghi nhanh + danh sách gọn với badge đổi màu xoay vòng; minh họa `boxPeek` nhỏ gọn.
- **Cá nhân (`AccountScreen`) / Cài đặt / Trợ giúp:** `AccountScreen` chỉ giữ nhóm gọn (`Hộp suy nghĩ`, `Google Calendar`, `Cài đặt trợ lý`, `Giao diện`, `Thiết lập ban đầu`, `Trợ giúp & Hướng dẫn`, không lặp lại `Chuỗi ngày` hay `Trạng thái kết nối`); dùng chung `MelbelSectionHeader` + `MelbelGroupedListCard` + `MelbelListRow` (chiều cao tối thiểu `56 dp`, badge `38 dp`, chevron phải).
- **Nhật ký (`MelbelJournalTab` ở tab `3`):** hiển thị chuỗi tập trung, tủ đồ Melbel và nút bật/tắt `Hiện thẻ ở Trang chủ` (`!streak.introDismissed`, liên kết trực tiếp với thẻ streak trên `MelbelHabitatBanner`).
- **Kết nối / Điều chỉnh lịch:** trạng thái hiện tại, giải thích ngắn (1–2 dòng) và nút hành động chính/phụ đặt gần nhau, có xác nhận người dùng trước khi đổi lịch.

---

## 5. Quy tắc trải nghiệm ADHD-I & Khả năng truy cập (HIG / COGA)

- Giới hạn **3–5 thành phần tương tác chính** và **1 mục tiêu rõ** ở mỗi khung nhìn; gom chi tiết phụ bằng `MelbelDisclosure` — **không xóa chức năng hoặc field bắt buộc** để làm màn trông trống hơn.
- Tiếng Việt ngắn gọn, tích cực, không phán xét; nhãn nút nói rõ hành động + thời lượng khi phù hợp (ví dụ: `Bắt đầu · 45p`). Tránh đoạn văn giải thích dài (> 2 dòng).
- **UF1:** chỉ hỏi trường thực sự thiếu qua hợp đồng `clarification_issues` & `can_plan`; giữ nguyên deadline, giờ rảnh, draft đang gõ và không bắt nhập lại dữ liệu AI đã tách.
- **UF3 & UF4:** UF3 chỉ làm nổi bật bước/phiên đang chạy, hết timer không tự đóng phiên; UF4 chỉ thu/lưu raw audio trong phiên tập trung, giữ đúng ngưỡng retry/fallback theo `../Project.md`.
- **Trạng thái thật & an toàn thao tác:** giữ nguyên loading shimmer, snackbar hoàn tác (Undo) khi xóa/bỏ qua, thông báo lỗi kèm nút `Thử lại`, trạng thái quyền Android/OAuth thật (không dựng dialog giả hoặc tự gán đã cấp quyền).
- **Chạm, số & phóng to chữ:**
  - Mọi nút và vùng bấm đạt tối thiểu `44×44 dp` trên iOS / `48×48 dp` trên Android.
  - Mọi giờ, thời lượng, tỷ lệ (`5 / 7`, `08:00 – 08:15`, timer) dùng `FontFeature.tabularFigures()` để không rung số khi cập nhật.
  - Màu sắc **không bao giờ là tín hiệu duy nhất** (luôn đi kèm icon, nhãn hoặc đường viền dashed/solid ở calendar paw). Hỗ trợ đủ `TextScaler` `1.0`, `1.3`, `2.0` và `MediaQuery.highContrastOf(context)`.

---

## 6. Chuyển động & Quy chuẩn nghệ thuật Melbel (Art Direction)

### Đặc tả nhân vật Melbel (bắt buộc giữ đồng nhất)

- **Hình dáng chuẩn:** mèo đen mập **full đen `#18181B`**, đầu liền thân mượt, hai tai tam giác bo mềm, mắt tròn trắng/đen (`neutral`) hoặc nét trắng cong (`happy`: `^ ^`, `sleepy`: `u u`), râu trắng 2 bên.
- **Quy định nghiêm ngặt về chi tiết:** **KHÔNG thêm mũi, miệng**, và **KHÔNG thêm hai oval chân màu xám `#302E36` hay nét kẽ ngón** lên Melbel (các biến thể đứng/ngồi dùng viền đáy thân mượt hoặc đúng 2 bàn chân đen khối liền `#18181B` như bản `HEAD`).
- **Tương tác `pet()`:** luôn dùng `MelbelMascot` (mặc định `interactive: true`) để trang nào cũng hỗ trợ chạm/vuốt nẩy nhẹ + lấp lánh + rung xúc giác + tiếng `assets/audio/melbel_meow.ogg`. Không thay bằng `SvgPicture.asset` tĩnh làm mất animation.

### Danh mục asset đã chốt (~`0.66 MB` / `676 KB` tổng thư mục `assets/`)

- **6 pose chính (`MelbelPose` enum) tương ứng 13 tệp trong `assets/melbel_svg/`:**
  - `sitting`: `cat_light_neutral.svg`, `cat_light_happy.svg`, `cat_light_sleepy.svg`
  - `peeking`: `cat_pose_peeking_neutral.svg`, `cat_pose_peeking_happy.svg`
  - `boxPeek`: `cat_pose_box_neutral.svg`, `cat_pose_box_happy.svg`
  - `perched`: `cat_pose_perched_neutral.svg`, `cat_pose_perched_happy.svg`
  - `curiousRight`: `cat_pose_curious_neutral.svg`, `cat_pose_curious_happy.svg`
  - `proudScarf`: `cat_pose_scarf_neutral.svg`, `cat_pose_scarf_happy.svg`
- **12 trang phục mở khóa theo chuỗi tháng:** `assets/melbel_outfits/outfit_01.svg` đến `outfit_12.svg` (tự ghép lên `MelbelMascot` qua `outfitMonth` / `StreakProvider.equippedOutfitMonth`).
- **Phối màu Dark Mode & họa tiết đi kèm:**
  - Trong Dark mode, giữ mèo đen `#18181B` và tạo tách nền bằng **vầng sáng tròn `#A797C4`** (`MelbelMascot.darkBackdropColor` khi `showBackdrop: true`, dùng `#FFF8E2` ở Light) kết hợp lớp rim nhẹ tích hợp sẵn trong `MelbelMascot`. Không đổi màu thân mèo sang trắng.
  - Họa tiết lá, mây, sao ở `CustomPainter` (`MelbelSectionBanner`, `MelbelCushionAvatar`, `_CalendarPeekerBackdropPainter`) chỉ dùng dải **Tím – Vàng**, không dùng xanh lá.
- **Hiệu năng 60 FPS:** ưu tiên `AnimatedOpacity`, `AnimatedAlign`, `Transform`/`Scale`, bọc `RepaintBoundary` quanh `CustomPaint` & animation, tôn trọng `MediaQuery.disableAnimationsOf(context)`, luôn `dispose()` mọi `AnimationController` và `Timer`. Tránh loop vô tận phô trương gây phân tâm người ADHD-I.

---

## 7. Bảo toàn API, phạm vi công việc & lỗi thực tế cần tránh

### Ranh giới ownership & bảo mật

- Task chỉnh UI chỉ sửa trong `mobile/lib/screens/`, `mobile/lib/widgets/`, `mobile/lib/core/theme.dart`, `mobile/lib/core/responsive_layout.dart`, `mobile/assets/`, `mobile/test/`.
- **Không tự sửa `backend/`**, database schema, auth flow, scheduler logic, provider state contract hoặc payload API (trừ trường hợp bug rõ ràng được người giao việc duyệt riêng).
- **Bảo toàn UF1–UF7 bindings:** giữ nguyên key, `TextEditingController`, callback, trạng thái `isApiBusy` / disabled, đường dẫn điều hướng (`/home`, `/calendar`, `/google-calendar`, `/settings`, `/thoughts`, `/schedule-change`, `/help`, `/account`).
- **Không hardcode** token, secret, `ownerId` cá nhân; không đưa `.env`, `.db`, log có token hay file `.apk` dư thừa vào git ngoài yêu cầu release cụ thể. Không tự `git reset`, `git commit`, `git push` hoặc `git merge` khi chưa được yêu cầu.

### Các lỗi thực tế đã gặp trong repo (tuyệt đối tránh tái phạm)

1. **Lá trang trí bị sót màu xanh lá:** quên đổi `Paint` trong `_MelbelSectionBannerPainter`, `_MelbelCushionAvatarPainter` hoặc `_CalendarPeekerBackdropPainter` từ xanh sage (`#8FA379`/`#AEC096`) sang Tím – Vàng.
2. **Melbel hóa "4 chân" hoặc bị loang xám:** ghép thêm `<ellipse fill="#302E36"/>` vào SVG đã có chân đen ở path thân dưới.
3. **Tràn `RenderFlex` ở màn hẹp `320 dp` + `TextScaler.linear(2.0)`:** đặt `Text` trực tiếp trong `Row(mainAxisSize: MainAxisSize.min)` mà không bọc `Flexible(..., overflow: TextOverflow.ellipsis)` (như `senderLabel` trong `MelbelChatBubble` hoặc tiêu đề badge).
4. **Test `scrollUntilVisible(...).hitTestable()` trượt giả trên `ListView`:** `ListView` dựng trước các widget nằm trong vùng `cacheExtent` ngoài màn hình nên `scrollUntilVisible(finder)` kết thúc khi chưa cuộn tới; cần `await tester.ensureVisible(finder); await tester.pumpAndSettle();` trước khi `.hitTestable()`.
5. **Chạy nhiều lệnh `dart`/`flutter` song song trên Windows:** dễ xung đột lock cache pub/build và hỏng kết quả — **chỉ chạy tuần tự từng lệnh một**, và chỉ chạy `dart analyze` trên các file/thư mục liên quan hoặc `flutter analyze` gọn.
6. **Test trên trình duyệt thấy UI cũ dù đã sửa code:** khi phục vụ từ `mobile/build/web`, refresh thường không biên dịch lại Dart; phải chạy lại `flutter build web` và phục vụ với header `Cache-Control: no-store`.

---

## 8. Quy trình thực hiện, đối chiếu 1:1 với Home & nghiệm thu

1. **Khảo sát trước khi sửa:** mở `HomeScreen` + `docs/HOME_VISUAL_SYSTEM.md`, xác định nhóm màn cần sửa, component chung bị ảnh hưởng và liệt kê phạm vi giữ nguyên vs thay đổi.
2. **Sửa từ gốc dùng chung trước:** nếu thiếu token hoặc pattern lặp >= 2 màn, chuẩn hóa vào `MelbelMetrics`/`MelbelTheme`/`lib/widgets/melbel_ui.dart` thay vì copy-paste widget ở từng màn.
3. **Kiểm tra tĩnh & test tự động (chạy tuần tự từng lệnh tại `mobile/`):**

```sh
flutter analyze
flutter test test/melbel_ui_polish_test.dart test/planning_reference_layout_test.dart test/ui_revolution_v2_test.dart test/workshop_feedback_fixes_test.dart
flutter test --reporter compact
```

- Không làm yếu assertion trong test chỉ để pass nhanh; chỉ cập nhật kỳ vọng text/widget khi hành vi giao diện đó được người giao việc yêu cầu thay đổi rõ ràng. (Mốc hiện tại trước khi bàn giao: toàn bộ suite `mobile/test/` gồm 39 tệp test, `333/333` test đạt.)

4. **Kiểm tra trực quan 1:1 đặt cạnh Trang chủ (`HomeScreen`):**
   - Chụp ảnh cùng kích thước hiển thị (ví dụ viewport điện thoại chuẩn) ở **cả Light Mode và Dark Mode**, đặt từng màn đã sửa cạnh `HomeScreen` để đối chiếu 6 tiêu chí:
     1. Tiêu đề AppBar & nhóm nút phải có cùng chiều cao `56 dp`, cỡ `24 dp` và lề `16 dp` không?
     2. Card, nút `PrimaryCta`/`SecondaryCta`, sticker badge `38–40 dp` và icon có đồng nhất bo góc `20/16 dp`, bóng mềm `specShadow` và thứ bậc chữ không?
     3. Nhịp khoảng cách `12 dp` (nội bộ) / `16 dp` (liên nhóm) và căn lề trái/phải có thẳng hàng với Home không?
     4. Màn có bị thừa minh họa khổng lồ, khoảng trống vô nghĩa hay đặt mỗi dòng vào một thẻ riêng không?
     5. Melbel có giữ đúng dáng full đen, có vầng sáng/tương phản tốt trong Dark mode và bấm/vuốt vẫn `pet()` được không?
     6. Khi đổi sang `320 dp`, `1.3x`–`2.0x` font scale, tên việc dài hoặc mở bàn phím ảo, mọi thao tác chính có không bị tràn (`RenderFlex overflow`) hay bị che mất?

5. **Demo web local tham khảo (chỉ dùng khi backend team đang chạy):**

```sh
flutter build web --pwa-strategy=none --dart-define=API_BASE_URL=http://127.0.0.1:8001/api/v1 --dart-define=AUTH_MODE=dev_user
```

(Hoặc `flutter run -d chrome --web-port=8080 ...`; lưu ý `8001` và `dev_user` chỉ dùng cho demo local, trên thiết bị Android thật `127.0.0.1` là chính điện thoại nên cần IP máy/endpoint của team.)

6. **Báo cáo bàn giao trung thực:** nêu rõ file/màn đã sửa, ảnh chụp đối chiếu trước/sau với Trang chủ, kết quả chính xác của `analyze`/`test` đã chạy **sau lần sửa cuối**, và phân biệt rõ phần chỉ chạy mock/widget test vs phần đã kiểm tra trên thiết bị Android thật, quyền hệ thống (mic, báo thức, DND) và Google OAuth thật.

---

## 9. Bắt đầu trên máy teammate & Prompt giao việc cho agent

### Checklist nhận source cho teammate

- Lấy đúng branch/commit bao gồm **đồng bộ** `mobile/lib/`, `mobile/assets/`, `mobile/pubspec.yaml` và `mobile/test/`; kiểm tra `git status --short` để không sót các tệp `.svg` trong `assets/melbel_svg/`, `assets/melbel_outfits/` hay `assets/scenes/` chưa commit.
- Không copy riêng `mobile/build/web/` để phát triển tiếp; chạy `flutter pub get` (không tự `flutter pub upgrade`) rồi chạy kiểm tra nhanh theo §8.

### Prompt mẫu gửi cho agent tiếp quản UI

```text
Hãy tiếp tục cải tiến UI/UX Flutter cho ProPlan VA trong thư mục mobile/.

1. Bắt buộc đọc theo thứ tự:
   - AGENTS.md ở root repo, DEVELOPER.md (nếu có), và Project.md (§5.1, §5.2, §7, §9.2)
   - mobile/AGENTS.md (toàn bộ) và mobile/docs/HOME_VISUAL_SYSTEM.md
   - mobile/lib/screens/home_screen.dart và mobile/lib/widgets/melbel_ui.dart

2. Quy chuẩn thiết kế & ranh giới bắt buộc:
   - Bám **bố cục UI giống Finch nhất có thể**, đồng thời lấy HomeScreen hiện tại làm chuẩn 1:1 về lề (16dp), bề rộng đọc (<=430dp), AppBar (56dp / chữ 24dp), thứ bậc chữ Be Vietnam Pro, bo góc thẻ (20dp / mini 18dp), nút CTA (cao >=48dp, bo 16dp), nhịp 12dp/16dp, và bảng màu Tím Lavender – Vàng Mật Ong (Light & Dark).
   - Ưu tiên tái sử dụng component trong melbel_ui.dart (MelbelSectionHeader, MelbelGroupedListCard, MelbelListRow, PrimaryCta, SecondaryCta, MelbelChatBlock, MelbelSectionBanner); không tạo thêm biến thể tự phát hay chèn cảnh phòng Home sang màn khác.
   - Giữ ranh giới đã duyệt cho Splash (app_logo.png), Login (mèo không nền), Setup bước 0 (MelbelCushionAvatar), và giữ nguyên cấu trúc 5 màn Lịch/Voice đã khôi phục theo GitHub HEAD trừ khi tôi yêu cầu đổi bố cục cụ thể.
   - Nhân vật Melbel giữ nguyên dáng full đen #18181B, không thêm mũi/miệng hay bàn chân xám #302E36, giữ tương tác pet() và vầng sáng #A797C4 khi ở Dark mode; mọi lá/sao trang trí dùng tông Tím–Vàng (cấm màu xanh lá).
   - Bảo toàn toàn bộ API UF1–UF7, provider state, fallback mic/text, loading/error/undo và backend/ (không sửa backend).

3. Trước khi báo xong:
   - Chạy tuần tự từng lệnh: flutter analyze, bộ test UI (melbel_ui_polish_test, planning_reference_layout_test, ui_revolution_v2_test, workshop_feedback_fixes_test) và full flutter test.
   - Chụp ảnh đối chiếu 1:1 cạnh HomeScreen ở cả Light & Dark mode, kiểm tra 320dp và text scale 2.0x.
   - Báo cáo rõ file đã sửa, kết quả test thực tế, và nêu trung thực phần chưa test trên Android/OAuth thật. Không tự commit/push nếu tôi chưa yêu cầu.
```

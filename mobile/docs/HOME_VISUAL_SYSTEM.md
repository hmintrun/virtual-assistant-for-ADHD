# Hệ giao diện lấy Trang chủ (`Hôm nay`) làm chuẩn

Tài liệu đặc tả **tỉ lệ, nhịp khoảng cách, thang chữ, bảng màu, độ nổi và component dùng chung** được đo trực tiếp từ `HomeScreen` hiện hành (thiết kế theo **bố cục giống Finch nhất có thể**, chuyển thể sang bảng màu **Tím Lavender – Vàng Mật Ong** và nhân vật **Melbel 2D**) để mọi màn hình, báo cáo UX và bản cài tiến đều bám chung một chuẩn thị giác.

- **Nguồn token màu & chữ:** `lib/core/theme.dart` (`MelbelTheme`, `MelbelPalette`, `MelbelFinchColors`, `MelbelColors`, `context.melbel`)
- **Nguồn kích thước & lề:** `lib/core/responsive_layout.dart` (`MelbelMetrics`, `MelbelLayout`)
- **Kho component chuẩn:** `lib/widgets/melbel_ui.dart`, `lib/widgets/melbel_habitat_banner.dart`, `lib/widgets/melbel_context_scene.dart`, `lib/widgets/streak_widgets.dart`

> Nguyên tắc code: luôn gọi token từ `MelbelMetrics`, `MelbelLayout`, `MelbelFinchColors`, `context.melbel` và `Theme.of(context).textTheme` thay vì hardcode lại số hoặc mã màu ở từng màn hình.

---

## 1. Cấu trúc dọc & tỉ lệ đo chuẩn từ Trang chủ (`HomeScreen`)

Khung nội dung rộng tối đa `430 dp` (`MelbelLayout.maxContentWidth = 430`). Trên màn hình rộng hơn (`maxWidth > 446 dp`), `lib/main.dart` tự đóng khung `430 dp` ở chính giữa trên nền viền `#E9E2D4` (Light) / `#0F0C15` (Dark).

```text
+-------------------------------------------------------+  <- Nền canvas: bg (#F3E7FC / #251C33)
| Hôm nay                     [ ☀️ | 🌙 ]   (?)         |  <- Header strip: minHeight 48dp (AppBar chuẩn: 56dp), lề ngang 16dp
+-------------------------------------------------------+
|  [Cửa sổ]          (Chào bạn!)                        |  <- MelbelHabitatBanner: AspectRatio 630/333 (~1.89:1) (CHỈ Home dùng)
|     (Đệm)        [  Melbel  ]      [Sách/Cây/Len]    |     Melbel (0.312w x 0.558h) ở left 0.382w, top 0.389h
+-------------------------------------------------------+
|  [🐾]  Chuỗi 5 ngày                         5 / 7  >  |  <- Streak card: radius 20dp, minH 64dp, pad 12dp, lề ngang 16dp
|        [================--------]                     |     Track cao 10dp (radius 5dp), vàng gold (#F5B923 / #DDB661)
+-------------------------------------------------------+
|  📅 Phiên hôm nay                               (💡)   |  <- Section header: minH 44dp, icon 18dp, chữ 16/24 w700, chip Hộp suy nghĩ
+-------------------------------------------------------+
|  [✨]  08:00 – 08:15                            ...   |  <- Hero card: radius 20dp, pad (12,16,12,8), sticker 40x40dp
|        Đọc lý thuyết & tóm tắt                        |     Time 12/16 w700 (tabularFigures) -> 2dp -> Title 16/24 w700
|        Môn học / Tên việc                             |     -> 2dp -> Subtitle 13/18 w500 -> 12dp -> PrimaryCta
|        [            ▶ Bắt đầu · 45p            ]      |     PrimaryCta: cao 40–48dp, minHit 44–48dp, radius 16dp
+-------------------------------------------------------+
|  CÒN LẠI HÔM NAY  -------------------------  ^        |  <- Collapsible divider: minH 48dp, label 12/16 w700, line 1dp
|  [📘]  Tổng hợp mạng Bayes               [  ▶  ]      |  <- Item gọn: radius 18dp, pad (12,8,8,8), sticker 40x40dp, play tile 40x40dp
|        08:30 · 45p                                    |     Khoảng cách giữa các item: 12dp
+-------------------------------------------------------+
| ( [🏠 Hôm nay]  📅 Lịch  [⊕ Thêm việc]  📖 Nhật ký  👤 TK ) | <- MelbelFloatingNavBar 5 tab: center CTA tím đậm + pill vàng #FFF0C8/#594424
+-------------------------------------------------------+
```

---

## 2. Bảng thông số kích thước chuẩn (`MelbelMetrics` & `MelbelLayout`)

Các màn chức năng phải bám chung các thông số ở cỡ chữ `1.0x`, tuyệt đối không đặt chiều cao cứng cho vùng chứa text để còn co giãn ở `1.3x` / `2.0x`.

| Thành phần | Token / Helper | Giá trị chuẩn (`1.0x`) | Ghi chú co giãn & chạm |
| --- | --- | --- | --- |
| Lề trang điện thoại | `MelbelLayout.pageGutter(context)` | `16 dp` (`width < 600`), `20 dp` (`>= 600`) | Dùng `MelbelLayout.pageInsets(context)` |
| Khoảng cách trang trên/dưới | `MelbelMetrics.pageTop` / `pageBottom` | `16 dp` trên, `28 dp` dưới | Giữ thoáng khi cuộn tới đáy |
| Chiều rộng cột đọc tối đa | `MelbelLayout.maxContentWidth` | `430 dp` | Tự canh giữa trên tablet / web |
| Chiều cao `MelbelAppBar` | `MelbelMetrics.headerHeight` | `56 dp` | `topOverlay` trên Home: `minHeight: 48 dp` |
| Nút tròn trên AppBar | `MelbelMetrics.headerActionSize` | Hiển thị `40 × 40 dp` | Vùng chạm ngoài tối thiểu `44 × 48 dp` |
| Toggle Sáng / Tối | `MelbelThemeTogglePill` | Hộp `88 × 40 dp`, pill `40 × 32 dp`, trượt `240 ms` | Vùng chạm tối thiểu `88 × 48 dp` |
| Tiêu đề section | `MelbelSectionHeader` | `minHeight: 44 dp`, padding `(2, 6, 2, 8)` | Icon `18 dp`, khoảng cách chữ `8 dp` |
| Bo góc & padding Card chính | `cardRadius` / `cardPadding` | Bo `20 dp`, padding `16 dp` | Hero card Home: padding `(12, 16, 12, 8)` |
| Bo góc Card nhỏ / phụ | `MelbelMetrics.miniCardRadius` | Bo `18 dp` | Item "Còn lại hôm nay": pad `(12, 8, 8, 8)` |
| Padding gọn bên trong | `MelbelMetrics.compactPadding` | `12 dp` | Dùng cho input, footer chip, ô nhỏ |
| Nhịp khoảng cách | `itemGap` / `sectionGap` | `12 dp` cùng nhóm / `16 dp` giữa nhóm | Trong một card tách item bằng divider thay vì lồng hộp |
| Hàng danh sách | `rowMinHeight` / `rowBadgeSize` | Cao tối thiểu `56 dp`, badge `38 × 38 dp` | Dùng `MelbelListRow` trong `MelbelGroupedListCard` |
| Ngăn cách trong thẻ nhóm | `MelbelFlatDivider` | Dày `1 dp`, `indent: 64 dp` (khớp badge) | Dùng `context.melbel.hairline` |
| Nút chính / phụ (`CTA`) | `primaryButtonHeight` / `buttonRadius` | Cao `48 dp` (`40–44 dp` khi nằm trong thẻ dày), bo `16 dp` | `minHitHeight >= 44–48 dp`, bọc `Flexible` cho text dài |
| Ô nhập liệu (`TextField`) | `MelbelMetrics.inputRadius` | Bo `16 dp`, padding `(16, 12)` | Lấy từ `ThemeData.inputDecorationTheme` |
| Thanh điều hướng đáy | `MelbelFloatingNavBar` | Padding ngoài `(10, 6, 10, 8)`, bo `24 dp`, 5 tab (`minH: 58 dp`) | Icon `21–22 dp`, label `11 dp`, center `Thêm việc` tô đậm `primary`, active pill bo `20 dp` |
| Tỉ lệ minh họa | `mascotWidth/Height` · `sceneWidth/Height` | `112 × 102 dp` (chat) · `220 × 140 dp` (scene lớn) | Co theo chiều rộng ở màn `320 dp`; màn thưa không phóng to vượt trần |

---

## 3. Thang chữ (`Be Vietnam Pro`, `MelbelTheme`)

Font đóng gói duy nhất là **`Be Vietnam Pro`** (`assets/fonts/BeVietnamPro-{Regular,Medium,SemiBold,Bold}.ttf`, weights `400/500/600/700`). Không tự đổi font riêng cho một màn hoặc ép `fontSize` nhỏ lại để né overflow.

| Vai trò chữ | TextStyle trong `Theme.of(context).textTheme` | Cỡ / Line-height | Weight | Cách dùng chuẩn |
| --- | --- | --- | --- | --- |
| Tiêu đề màn lớn | `headlineMedium` | Theme mặc định (`height: 1.25`) | `700` | Tên app ở Login / tiêu đề chào lớn |
| Tiêu đề trang (AppBar / Home) | `headlineSmall` | `24 dp / 32 dp` (`-0.3` tracking) | `700` | `Hôm nay`, tiêu đề các trang phụ (`>20` ký tự AppBar tự hạ `20 dp`) |
| Tiêu đề khối lớn | `titleLarge` | `20 dp` (`height: 1.3`, `-0.25`) | `700` | Trạng thái trống lớn, modal sheet header |
| Tiêu đề card / section | `titleMedium` | `16 dp / 24 dp` | `700` | Tiêu đề `MelbelSectionHeader`, tiêu đề phiên hero, chữ nút CTA |
| Tiêu đề hàng gọn | `titleSmall` | `14 dp / 20 dp` | `700` | Tiêu đề item `Còn lại hôm nay`, tiêu đề cài đặt phụ |
| Nội dung chính | `bodyLarge` / `bodyMedium` | `16 dp` (`height: 1.5`) | `400` | Nội dung giải thích ngắn, nhập liệu, tin nhắn Melbel |
| Chữ phụ / chú thích | `bodySmall` | `13 dp` (`height: 1.5`) | `400` | Subtitle, mô tả phụ dùng màu `onSurfaceVariant` / `secondary` |
| Nhãn nút nhỏ / pill | `labelLarge` | `14 dp` (`0.1` tracking) | `700` | Pill bước, `TextButton`, chip lọc |
| Eyebrow / chỉ số | `labelMedium` | `12 dp / 16 dp` (`0.5` tracking) | `700` | Giờ `08:00 – 08:15`, tỷ số `5 / 7`, nhãn `CÒN LẠI HÔM NAY` (`FontFeature.tabularFigures()`) |
| Chú thích siêu nhỏ | `labelSmall` | `12 dp / 16 dp` | `400–600` | Bottom nav label (`12 dp`), thời lượng phụ (`08:30 · 45p`) |

---

## 4. Bảng màu & độ nổi chuẩn (`MelbelFinchColors` & `MelbelPalette`)

Mọi bề mặt tuân theo hệ **Tím Lavender – Vàng Mật Ong (Day / Night)**. Tránh rải mã hex thủ công trong widget; ưu tiên `MelbelFinchColors.*(isDark)` hoặc `context.melbel.*`.

| Vai trò | Token | Light Mode (`isDark = false`) | Dark Mode (`isDark = true`) | High Contrast Override |
| --- | --- | --- | --- | --- |
| Nền trang | `bg` / `palette.background` | `#F3E7FC` | `#251C33` | Giữ nguyên |
| Nền tường / header | `wall` | `#EFDEFC` | `#30213E` | Giữ nguyên |
| Bề mặt thẻ | `surface` / `palette.surface` | `#FFFCF6` | `#35283F` | Thêm viền `controlOutline` `1.5 dp` |
| Bề mặt nổi / sheet | `palette.elevatedSurface` | `#FFFCF6` | `#43324F` | Thêm viền `controlOutline` |
| Bề mặt dịu / input | `palette.mutedSurface` | `#EDE1F5` | `#3D2D4B` | Thêm viền `controlOutline` `1.2 dp` |
| Bề mặt tím nhẹ | `soft` / `palette.sageSoft` | `#E8DAFA` | `#49335F` | — |
| Bề mặt đang chọn | `palette.selectedSurface` | `#E3CFF8` | `#4F365F` | — |
| Chữ chính | `text` / `palette.onSurface` | `#321344` | `#F4EDF9` (`#F4F1FA` palette) | — |
| Chữ phụ | `secondary` / `palette.onSurfaceVariant` | `#705582` | `#C5B3D6` | Light HC: `#4A4456` / Dark HC: `#D6CFE3` |
| Nhấn Tím chính (CTA) | `primary` / `palette.sage` | `#7040CB` | `#D0ACF5` | Light HC: `#5635AD` / Dark HC: `#E4CEFF` |
| Chữ trên CTA | `onPrimary` / `palette.onSage` | `#FFFFFF` (`#FFFCF6` palette) | `#28153D` (`#251C33` palette) | — |
| Chữ tím nhấn | `palette.accentInk` | `#5A239B` | `#E4CEFF` | Light HC: `#492B96` / Dark HC: `#D0C0FA` |
| Vàng nhấn (Streak/Moon) | `gold` / `palette.amber` | `#F5B923` (`#D9AE48` palette) | `#DDB661` (`#DDB657` palette) | Dark HC: `#E6C36A` |
| Vàng nền (Nav pill/gợi ý) | `goldSoft` / `palette.amberSoft` | `#FFF0C8` (`#FFF2D5` palette) | `#594424` | — |
| Chữ trên vàng nền | `onGold` / `palette.amberInk` | `#7A4B08` (`#7D590E` palette) | `#FFE09A` (`#EBC76D` palette) | — |
| Rãnh thanh tiến độ | `track` | `#E5DDE9` | `#241D30` | Dùng `controlOutline` alpha `0.3` |
| Viền / đường kẻ | `line` / `palette.hairline` | `#D4C2E2` / `rgba(30,26,38,0.06)` | `#665174` / `rgba(255,255,255,0.08)` | Light HC: `#8F82A6` / Dark HC: `#80749B` |
| Bóng đổ thẻ chuẩn | `MelbelFinchColors.specShadow()` | `Color(0x1A000000)`, `(0, 2)`, blur `4` | Tương tự | **Tắt hoàn toàn** (`const []`) khi High Contrast |
| Sticker badge xoay vòng | `MelbelFinchColors.stickerPair(i)` | Chẵn: `(soft, primary)` · Lẻ: `(goldSoft, onGold)` | Tự đồng bộ sáng/tối | — |
| Cảnh báo / Hoàn thành | `softError` / `success` | `#B84A47` / `#3E7A5F` (nền dịu đi kèm) | `#DF7F7B` / `#7BC4A1` | Chỉ dùng cho trạng thái semantic, **không** dùng làm màu trang trí lá |

> **Cảnh báo đồng bộ màu:** Các `CustomPainter` minh họa (lá, sao, mây, paw) **bắt buộc dùng dải Tím – Vàng** (`#7D62B8`/`#9E84DB`, `#D6AE48`/`#F0C652`), tuyệt đối không dùng xanh lá (`#8FA379`, `#AEC096`) hay xanh dương lạc tông.

---

## 5. Ánh xạ vai trò minh họa & bảng chọn Component dùng chung

### Tỉ lệ minh họa theo vai trò màn hình

| Nhóm màn hình | Tỉ lệ hình ảnh | Component / Pose khuyên dùng | Điều cấm |
| --- | --- | --- | --- |
| Trang chủ (`HomeScreen`) | Khung phòng rộng `630:333`, Melbel làm nhân vật chính | `MelbelHabitatBanner` | Không copy khung phòng sang các màn khác |
| Màn ít nội dung / chức năng | Melbel gọn nhẹ (`44–82 dp`) làm điểm nhấn cạnh tiêu đề hoặc banner | `MelbelMascot`, `MelbelChatBlock`, `MelbelSectionBanner`, `MelbelContextScene` (`max 82×64` trong composer) | Không phóng to mèo/micro ra giữa vùng trống chỉ để lấp chỗ |
| Trạng thái trống / Onboarding / Loading | Cỡ vừa `112 × 102 dp` – `220 × 140 dp` | `MelbelCushionAvatar` (Setup step 0), `MelbelContextScene`, `MelbelMascot(showBackdrop: false)` (Login) | Không lạm dụng minh họa đẩy nút chính ra khỏi màn hình đầu tiên |

### Bảng chọn Component (`lib/widgets/melbel_ui.dart` & `melbel_context_scene.dart`)

| Nhu cầu UI | Dùng component có sẵn | Không tự viết lại |
| --- | --- | --- |
| AppBar có nút back + `?` + avatar mèo | `MelbelAppBar` | Tự tạo `AppBar` với padding/cỡ chữ khác |
| Tiêu đề một nhóm nội dung + nút `+`/`💡` | `MelbelSectionHeader` | `Text` thô với font size/padding tùy ý |
| Thẻ thông tin đơn lẻ (hero, ghi chú, trạng thái) | `MelbelCard(flatSpecShadow: true)` | `Container` tự chọn bo góc `12`/`28`/shadow riêng |
| Danh sách 2–6 dòng liên quan (Cài đặt, Tài khoản, Lịch ngày) | `MelbelGroupedListCard` + `MelbelListRow` / `MelbelFlatRow` | Đặt mỗi dòng trong một `MelbelCard` rời |
| Mục ẩn/hiện chi tiết nâng cao | `MelbelDisclosure` | Đổ 5–8 ô cấu hình mở sẵn cùng lúc |
| Chuyển đổi 2–3 chế độ (Ví dụ: Sáng/Tối/Tự động) | `MelbelMorphSegmentedControl<T>` | `SegmentedButton` mặc định khác bo góc |
| Hành động chính duy nhất trên thẻ/màn | `PrimaryCta` | `ElevatedButton` không chuẩn hóa min hit height |
| Hành động phụ / thoát nhẹ | `SecondaryCta` | Hai nút `PrimaryCta` cạnh nhau |
| Sticker icon đầu dòng | `MelbelStickerBadge` + `MelbelFinchColors.stickerPair(index)` | Chấm màu/icon đơn điệu thiếu nền |
| Nhắc nhở / hội thoại từ trợ lý | `MelbelChatBlock` (có `MelbelMascot` vuốt được) | Ảnh mèo tĩnh mất tương tác `pet()` |
| Banner ngang gọn có Melbel ló bên phải | `MelbelSectionBanner(art: MelbelSectionArt.happyMelbel)` | Banner chữ thuần hoặc lá xanh lá cũ |

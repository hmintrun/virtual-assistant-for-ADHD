# Hướng dẫn Nhận Code, Chạy Test & Build cho Teammate (`mobile/`)

Tài liệu này hướng dẫn KC, Kai và các thành viên nhận bộ source `mobile/` hiện tại, cài môi trường, chạy kiểm tra tự động và build thử lên Android / Web một cách đồng nhất.

---

## 1. Môi trường chuẩn đã kiểm chứng

- **Flutter SDK:** `3.47.8` (channel `stable`) · **Dart SDK:** `3.13.7`
- **Java / Android Gradle:** `Java 17` (`sourceCompatibility = JavaVersion.VERSION_17`, `isCoreLibraryDesugaringEnabled = true` trong [`android/app/build.gradle.kts`](../android/app/build.gradle.kts))
- **Application ID Android:** `com.proplan.proplan_va`
- **Android SDK & `adb`:** Android SDK Platform-Tools để cài APK / `adb reverse` qua USB
- **Python Backend local (tuỳ chọn nếu không trỏ server chung):** Python `3.12` + `backend/.venv`

Kiểm tra nhanh máy bạn trước khi bắt đầu:

```powershell
flutter --version
adb version
```

---

## 2. Nhận code & đồng bộ asset qua Git

```powershell
git fetch origin
git switch mobile
git pull origin mobile
git status --short
```

*(Nếu `git` báo trùng tên với thư mục `mobile/`, dùng `git switch mobile` hoặc `git checkout mobile --` không dùng — `git switch mobile` luôn mở đúng nhánh.)*

Sau khi pull xong, kiểm tra nhanh có đủ các thư mục tài sản & tài liệu mới:
- `mobile/AGENTS.md`
- `mobile/docs/HOME_VISUAL_SYSTEM.md`
- `mobile/docs/HANDOFF_20261203.md`
- `mobile/docs/TEAMMATE_BUILD_GUIDE.md`
- `mobile/assets/melbel_svg/` (`13` tệp SVG)
- `mobile/assets/melbel_outfits/` (`12` tệp SVG)
- `mobile/assets/scenes/` (`room_day_bg.jpg`, `room_night_bg.jpg`)

> **Không copy riêng thư mục `mobile/build/web/` để phát triển tiếp.** Luôn làm việc từ source `mobile/lib/`, `mobile/assets/`, `mobile/pubspec.yaml`, `mobile/test/`.

---

## 3. Cài dependency & chạy kiểm tra chuẩn (Windows: chạy tuần tự từng lệnh)

> **Quy tắc bắt buộc trên Windows:** Chỉ chạy **MỘT** lệnh `dart`/`flutter` tại một thời điểm. Chạy song song dễ gây kẹt file lock trong `.dart_tool/` hoặc Gradle.

```powershell
Set-Location mobile
flutter pub get
dart analyze
flutter test --reporter compact
```

Mốc chuẩn cần thấy sau khi cài xong:
- `dart analyze`: **thoát code `0`**, **0 error**, **0 warning** (có thể hiện `57` lint `info` sẵn có).
- `flutter test --reporter compact`: **333/333 test đạt** trên **39 tệp `*_test.dart`**.

*(Chạy nhanh nhóm test UI & Issue #26 trước khi sửa sâu)*:

```powershell
flutter test test/issue26_feedback_fixes_test.dart test/melbel_ui_polish_test.dart test/planning_reference_layout_test.dart test/ui_revolution_v2_test.dart test/workshop_feedback_fixes_test.dart --reporter compact
```

---

## 4. Khởi động Backend local để test luồng thật (khi chưa dùng server chung)

### Cách 1 — Dùng script demo có sẵn (`cổng 8011`)
Tại `mobile/` (yêu cầu đã cài sẵn `backend/.venv`):

```powershell
.\Start-UfOutputDemo.ps1
```

### Cách 2 — Chạy Uvicorn dev (`cổng 8000` hoặc `8001`)
Tại `backend/` (xem mẫu biến môi trường trong `backend/.env.example`):

```powershell
$env:ENVIRONMENT = "development"
$env:AUTH_MODE = "dev_user"
$env:DATABASE_URL = "sqlite+aiosqlite:///./proplan_dev.db"
.\.venv\Scripts\uvicorn app.main:app --host 127.0.0.1 --port 8000
```

> **Tuyệt đối không** commit `.env`, API key hoặc file `*.db` lên git.

---

## 5. Build & chạy ứng dụng Android / Web

Các cờ `--dart-define` mà `mobile/lib/` đang đọc:
- `API_BASE_URL`: URL API Backend (mặc định nếu bỏ trống: Android `http://10.0.2.2:8000/api/v1`, Web/Desktop `http://127.0.0.1:8000/api/v1`).
- `AUTH_MODE=dev_user`: Bật đăng nhập nhanh chế độ phát triển.
- `GOOGLE_SERVER_CLIENT_ID`: Server Client ID khi build bản Google Sign-In/Calendar thật trên Android.
- `GOOGLE_CLIENT_ID`: Web Client ID khi thử Google Sign-In trên Web.

### 5.1. Chạy Debug trên máy Android thật qua USB (`dev_user`)
1. Bật **Gỡ lỗi USB (USB Debugging)** trên điện thoại, cắm cáp và kiểm tra:
   ```powershell
   adb devices
   adb reverse tcp:8000 tcp:8000
   ```
   *(Nếu Backend chạy cổng `8011` từ `Start-UfOutputDemo.ps1`, chạy `adb reverse tcp:8000 tcp:8011` hoặc truyền thẳng `--dart-define=API_BASE_URL=http://127.0.0.1:8011/api/v1` + `adb reverse tcp:8011 tcp:8011`.)*
2. Tại `mobile/`, chạy:
   ```powershell
   flutter run --dart-define=AUTH_MODE=dev_user --dart-define=API_BASE_URL=http://127.0.0.1:8000/api/v1
   ```
   *(Dùng `--profile` nếu cần đo hiệu năng mượt 60fps bằng DevTools trên máy thật.)*

### 5.2. Chạy Debug trên Android Emulator
```powershell
flutter run --dart-define=AUTH_MODE=dev_user --dart-define=API_BASE_URL=http://10.0.2.2:8000/api/v1
```

### 5.3. Build Release APK QA (`dev_user`) & cài qua `adb`
```powershell
Set-Location mobile
flutter build apk --release --dart-define=AUTH_MODE=dev_user --dart-define=API_BASE_URL=http://127.0.0.1:8000/api/v1
Get-FileHash -Algorithm SHA256 build\app\outputs\flutter-apk\app-release.apk
adb install -r build\app\outputs\flutter-apk\app-release.apk
```
*(Gỡ bản cài cũ bằng `adb uninstall com.proplan.proplan_va` trước nếu gặp lỗi khác chữ ký APK.)*

### 5.4. Build Release APK dùng Google Sign-In & Calendar thật
Cần cấu hình Backend HTTPS, Google OAuth, package `com.proplan.proplan_va` và SHA-1 chứng chỉ ký APK trước khi build:

```powershell
Set-Location mobile
flutter build apk --release --dart-define=API_BASE_URL=<api-https>/api/v1 --dart-define=GOOGLE_SERVER_CLIENT_ID=<google-server-client-id>
```

> Lưu ý: Hiện tại `buildTypes.release` trong [`android/app/build.gradle.kts`](../android/app/build.gradle.kts) đang ký tạm bằng `signingConfigs.getByName("debug")` để test nội bộ.

### 5.5. Build & xem nhanh Web preview trên Chrome
```powershell
Set-Location mobile
flutter build web --pwa-strategy=none --dart-define=AUTH_MODE=dev_user --dart-define=API_BASE_URL=http://127.0.0.1:8001/api/v1
```
Hoặc chạy dev server trực tiếp:
```powershell
flutter run -d chrome --web-port=8080 --dart-define=AUTH_MODE=dev_user --dart-define=API_BASE_URL=http://127.0.0.1:8001/api/v1
```

---

## 6. Khắc phục lỗi thường gặp

1. **`Waiting for another flutter command to release the startup lock` hoặc lỗi cache lock trên Windows:**
   - Đảm bảo không chạy 2 lệnh `flutter`/`dart` cùng lúc. Nếu kẹt tiến trình cũ, đóng terminal treo rồi chạy lại `flutter clean` -> `flutter pub get`.
2. **Sửa code rồi nhưng mở lại bản `build/web` vẫn thấy giao diện cũ:**
   - Trình duyệt cache `main.dart.js`. Luôn chạy lại `flutter build web --pwa-strategy=none ...` và phục vụ với header `Cache-Control: no-store` hoặc hard-reload với query `?v=<timestamp>`.
3. **`adb` không nhận trong PowerShell:**
   - Dùng đường dẫn đầy đủ `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe` hoặc thêm `platform-tools` vào `PATH`.
4. **Kai thêm class Kotlin / BroadcastReceiver / MethodChannel mới nhưng bản `--release` bị lỗi runtime:**
   - `buildTypes.release` đang bật `isMinifyEnabled = true` và `isShrinkResources = true`. Kiểm tra thêm rule giữ class cần thiết vào [`android/app/proguard-rules.pro`](../android/app/proguard-rules.pro) và test cả bản `flutter build apk --release` ngoài bản debug.
5. **Lỗi asset thiếu hình Melbel / trang phục:**
   - Kiểm tra lại `pubspec.yaml` có đủ `assets/branding/`, `assets/melbel_svg/`, `assets/melbel_outfits/`, `assets/scenes/`, `assets/audio/`, `assets/fonts/` rồi chạy lại `flutter pub get`.

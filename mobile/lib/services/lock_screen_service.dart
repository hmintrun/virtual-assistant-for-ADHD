import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Hiện phiên tập trung trên màn khóa Android (UF3/UF5).
///
/// - Lúc phiên chạy: [setVisible] `true` → bấm nút nguồn thấy ngay 1-Step UI
///   (timer, bước hiện tại, nút "Cất suy nghĩ") mà KHÔNG gỡ màn khóa — muốn mở
///   app khác vẫn phải mở khóa như thường.
/// - Chuông hết phiên tự bật thêm `turnScreenOn` ở phía native (MainActivity).
/// - Kết thúc phiên / quá hạn Check-in / mở lại app không còn phiên: [setVisible]
///   `false` để app không bao giờ dính màn khóa ngoài phiên.
///
/// Mọi lỗi native đều bị nuốt: thiếu tính năng này không được làm hỏng timer.
class LockScreenService {
  LockScreenService._();
  static final LockScreenService instance = LockScreenService._();

  static const MethodChannel _channel = MethodChannel('proplan/device_state');
  static const String _pinningPrefKey = 'focus_screen_pinning_enabled';

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> isPinningEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_pinningPrefKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setPinningEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_pinningPrefKey, enabled);
    } catch (_) {}
    if (!enabled) {
      await stopFocusPinning();
    }
  }

  /// [expiresAt]: sau mốc này native tự tắt cờ khi Activity hiện lại, phòng
  /// trường hợp app còn chạy ngầm lúc báo thức nền trả DND (không gọi được Dart UI).
  /// [turnScreenOn]: bật sáng màn hình + giữ sáng tạm thời (vd. vừa hết phiên).
  Future<bool> setVisible(
    bool visible, {
    DateTime? expiresAt,
    bool turnScreenOn = false,
  }) async {
    if (!_isAndroid) return false;
    try {
      await _channel.invokeMethod<bool>('setLockScreenVisible', {
        'visible': visible,
        'turnScreenOn': visible && turnScreenOn,
        if (visible && expiresAt != null)
          'expiresAtMs': expiresAt.millisecondsSinceEpoch,
      });
      return visible;
    } catch (_) {
      return false;
    }
  }

  /// Android 14+ cần user bật tay "Thông báo toàn màn hình" trong Cài đặt.
  /// Android < 14 luôn `true`. Trả `null` nếu không đọc được.
  Future<bool?> canUseFullScreenIntent() async {
    if (!_isAndroid) return null;
    try {
      return await _channel.invokeMethod<bool>('canUseFullScreenIntent');
    } catch (_) {
      return null;
    }
  }

  /// Ghim ứng dụng trong phiên tập trung (Android Screen Pinning / LockTask)
  /// để người dùng không chuyển sang app gây xao nhãng cho đến khi dừng phiên.
  Future<bool> startFocusPinning({DateTime? expiresAt}) async {
    if (!_isAndroid) return false;
    if (!await isPinningEnabled()) return false;
    try {
      return await _channel.invokeMethod<bool>('startFocusLockTask', {
            if (expiresAt != null)
              'expiresAtMs': expiresAt.millisecondsSinceEpoch,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Tắt ghim màn hình khi kết thúc phiên, nghỉ giải lao, hoặc khôi phục app.
  Future<bool> stopFocusPinning() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('stopFocusLockTask') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isFocusPinningActive() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isFocusLockTaskActive') ??
          false;
    } catch (_) {
      return false;
    }
  }
}

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// [expiresAt]: sau mốc này native tự tắt cờ khi Activity hiện lại, phòng
  /// trường hợp app còn chạy ngầm lúc báo thức nền trả DND (không gọi được Dart UI).
  Future<bool> setVisible(bool visible, {DateTime? expiresAt}) async {
    if (!_isAndroid) return false;
    try {
      await _channel.invokeMethod<bool>('setLockScreenVisible', {
        'visible': visible,
        // Bật sáng màn hình chỉ dành cho chuông (do native tự bật khi chuông mở app).
        'turnScreenOn': false,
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
}

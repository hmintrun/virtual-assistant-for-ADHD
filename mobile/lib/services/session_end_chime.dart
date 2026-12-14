import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

/// Chuông hết phiên khi app đang mở (#203).
///
/// Khi app ở màn hình, thông báo hết phiên bị hủy ngay lúc mở màn check-in
/// nên tiếng chuông của hệ thống bị cắt. Dịch vụ này nhờ Android phát một
/// tiếng chuông ngắn trên kênh báo thức (`USAGE_ALARM`), vì chế độ Không làm
/// phiền của phiên chỉ cho báo thức kêu (kênh media bị tắt tiếng).
class SessionEndChime {
  SessionEndChime._([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('proplan/session_chime');

  @visibleForTesting
  SessionEndChime.withChannel(MethodChannel channel) : this._(channel);

  static final SessionEndChime instance = SessionEndChime._();

  /// Đường dẫn khai báo trong pubspec (`assets/audio/`).
  static const String asset = 'assets/audio/melbel_session_end.ogg';

  /// Tiếng chuông dài khoảng 2,4 giây; cộng thời gian khởi tạo/thoát bộ đệm
  /// âm thanh để không bị timeout trả `false` khi vừa phát xong (#203).
  static const Duration maxWait = Duration(milliseconds: 4200);

  /// Chỉ rung chuông khi phiên vừa hết giờ, không phát lại khi mở app sau.
  static const Duration freshWindow = Duration(seconds: 15);

  final MethodChannel _channel;
  String? _lastRunId;
  Completer<bool>? _interruption;

  /// Có nên rung chuông cho lượt hết giờ này không.
  static bool shouldRing({
    required DateTime? naturalEndAt,
    required DateTime now,
  }) {
    if (naturalEndAt == null) return false;
    final age = now.difference(naturalEndAt);
    return !age.isNegative && age <= freshWindow;
  }

  /// Phát chuông một lần cho [runId] và chờ tới khi phát xong (tối đa
  /// [maxWait]). Trả về `true` nếu chuông đã kêu hết. Lỗi âm thanh không
  /// chặn màn check-in.
  Future<bool> ring({required String runId}) async {
    if (_lastRunId == runId) return false;
    _lastRunId = runId;
    _interruption?.complete(false);
    final interrupted = _interruption = Completer<bool>();
    try {
      final done = await Future.any<bool?>([
        _channel.invokeMethod<bool>('ring', {'asset': asset, 'runId': runId}),
        interrupted.future,
      ]).timeout(maxWait);
      return done ?? false;
    } on TimeoutException {
      if (identical(_interruption, interrupted)) await stop(runId: runId);
      return false;
    } catch (_) {
      // MissingPluginException trong test, iOS hoặc máy không phát được.
      return false;
    } finally {
      if (identical(_interruption, interrupted)) _interruption = null;
    }
  }

  /// Dừng chuông (vd. người dùng bấm Nói ngay khi chuông đang kêu).
  Future<void> stop({String? runId}) async {
    if (runId != null &&
        _lastRunId != null &&
        _lastRunId != runId &&
        _interruption != null) {
      return;
    }
    if (runId != null) _lastRunId = runId;
    _interruption?.complete(false);
    _interruption = null;
    try {
      await _channel
          .invokeMethod<bool>('stop', {'runId': runId ?? _lastRunId}).timeout(
              const Duration(milliseconds: 300));
    } catch (_) {}
  }
}

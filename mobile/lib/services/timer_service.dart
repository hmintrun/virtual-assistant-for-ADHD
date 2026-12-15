import 'dart:async';

import 'package:flutter/foundation.dart';

/// Trừu tượng hóa đồng hồ thời gian thực để hỗ trợ kiểm thử đơn vị với đồng hồ giả.
abstract class Clock {
  const Clock();
  DateTime now();
}

/// Triển khai đồng hồ thời gian thực mặc định dùng cho ứng dụng production.
class SystemClock extends Clock {
  const SystemClock();

  @override
  DateTime now() => DateTime.now();
}

/// Đồng hồ giả định cho phép tua thời gian mà không phải chờ đợi trong unit test.
class FakeClock extends Clock {
  FakeClock([DateTime? initialTime])
      : _currentTime = initialTime ?? DateTime(2026, 11, 7, 9, 0, 0);

  DateTime _currentTime;

  @override
  DateTime now() => _currentTime;

  void setTime(DateTime time) {
    _currentTime = time;
  }

  void advance(Duration duration) {
    _currentTime = _currentTime.add(duration);
  }
}

/// Service đếm giờ phiên tập trung sử dụng Checkpoint tuyệt đối (Anti-Drift Clock).
///
/// Cơ chế Checkpoint: Thay vì đếm lùi biến số `count--` qua timer callback của Dart
/// (vốn sẽ bị trôi và dừng khi Android rơi vào Doze Mode hoặc app vào Background),
/// service lưu `endsAt` tuyệt đối và mỗi lần hiển thị lấy `endsAt - clock.now()`.
class FocusTimerService extends ChangeNotifier {
  FocusTimerService({Clock? clock}) : _clock = clock ?? const SystemClock();

  final Clock _clock;
  Timer? _ticker;
  DateTime? _endsAt;
  int _durationSeconds = 0;
  bool _isRunning = false;
  bool _isPaused = false;
  bool _isCompleted = false;
  Duration _pausedRemaining = Duration.zero;

  DateTime? get endsAt => _endsAt;
  int get durationSeconds => _durationSeconds;
  bool get isRunning => _isRunning;
  bool get isPaused => _isPaused;
  bool get isCompleted => _isCompleted;
  Clock get clock => _clock;

  int get remainingSeconds {
    if (_isCompleted) return 0;
    final target = _endsAt;
    if (!_isRunning || target == null) return _durationSeconds;
    final left = _isPaused ? _pausedRemaining : target.difference(_clock.now());
    if (left <= Duration.zero) return 0;
    return (left.inMicroseconds / Duration.microsecondsPerSecond)
        .ceil()
        .clamp(0, _durationSeconds);
  }

  int get elapsedSeconds {
    if (_durationSeconds <= 0) return 0;
    if (_isCompleted) return _durationSeconds;
    return (_durationSeconds - remainingSeconds).clamp(0, _durationSeconds);
  }

  double get progress {
    if (_durationSeconds <= 0) return 0.0;
    if (_isCompleted) return 1.0;
    return (1.0 - remainingSeconds / _durationSeconds).clamp(0.0, 1.0).toDouble();
  }

  VoidCallback? onElapsed;
  VoidCallback? onTick;

  void start(int seconds, {DateTime? deadline}) {
    _durationSeconds = seconds < 1 ? 1 : seconds;
    _isPaused = false;
    _isCompleted = false;
    _pausedRemaining = Duration.zero;
    _endsAt = deadline ?? _clock.now().add(Duration(seconds: _durationSeconds));
    _isRunning = true;
    _scheduleTick();
    notifyListeners();
  }

  // Đếm tới mốc tuyệt đối. Nếu chỉ kiểm tra mỗi giây kể từ lúc start(),
  // hạn lẻ giây có thể đã qua gần một giây trước khi chuông được gọi.
  void _scheduleTick() {
    _ticker?.cancel();
    final micros = _endsAt!.difference(_clock.now()).inMicroseconds;
    final delay = micros.clamp(0, Duration.microsecondsPerSecond);
    // Dart Timer dùng mili giây. Làm tròn lên để không kết thúc sớm.
    _ticker = Timer(Duration(milliseconds: (delay + 999) ~/ 1000), tick);
  }

  /// Cập nhật đồng hồ tại lần hẹn hoặc khi gọi thủ công với FakeClock.
  void tick() {
    if (!_isRunning || _isPaused || _isCompleted) return;
    if (remainingSeconds == 0) {
      _ticker?.cancel();
      _isRunning = false;
      _isCompleted = true;
      notifyListeners();
      onTick?.call();
      onElapsed?.call();
      return;
    }
    _scheduleTick();
    notifyListeners();
    onTick?.call();
  }

  void pause() {
    if (!_isRunning || _isPaused || _isCompleted) return;
    final left = _endsAt!.difference(_clock.now());
    _pausedRemaining = left.isNegative ? Duration.zero : left;
    _isPaused = true;
    _ticker?.cancel();
    notifyListeners();
  }

  void resume() {
    if (!_isRunning || !_isPaused || _isCompleted) return;
    _endsAt = _clock.now().add(_pausedRemaining);
    _isPaused = false;
    _pausedRemaining = Duration.zero;
    _scheduleTick();
    notifyListeners();
  }

  void restore(DateTime deadline, int originalDurationSeconds) {
    if (!deadline.isAfter(_clock.now())) {
      _ticker?.cancel();
      _durationSeconds = originalDurationSeconds;
      _isPaused = false;
      _pausedRemaining = Duration.zero;
      _endsAt = deadline;
      _isRunning = false;
      _isCompleted = true;
      notifyListeners();
      onElapsed?.call();
      return;
    }
    start(originalDurationSeconds, deadline: deadline);
  }

  void restorePaused(DateTime deadline, int originalDurationSeconds) {
    final left = deadline.difference(_clock.now());
    _durationSeconds = originalDurationSeconds;
    _endsAt = deadline;
    _isPaused = true;
    _isRunning = true;
    _isCompleted = left <= Duration.zero;
    _pausedRemaining = _isCompleted ? Duration.zero : left;
    _ticker?.cancel();
    notifyListeners();
  }

  void stop() {
    _ticker?.cancel();
    _ticker = null;
    _isRunning = false;
    _isPaused = false;
    _isCompleted = false;
    _endsAt = null;
    _durationSeconds = 0;
    _pausedRemaining = Duration.zero;
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}

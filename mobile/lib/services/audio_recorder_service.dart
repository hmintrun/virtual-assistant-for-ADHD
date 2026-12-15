// Service thu âm thô (UF4: Raw Audio) vào bộ nhớ thiết bị, hỗ trợ retry 3 lần và fallback.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'voice_endpointing.dart';
import 'voice_playback_service.dart';

/// Kết quả một lần "Cất suy nghĩ" đã lưu thành công.
class ThoughtRecording {
  const ThoughtRecording({
    required this.path,
    required this.duration,
    required this.sizeBytes,
  });

  final String path;
  final Duration duration;
  final int sizeBytes;
}

/// Lỗi thu/lưu. [message] là microcopy tiếng Việt, hiển thị được cho user.
class RecorderException implements Exception {
  const RecorderException(
    this.message, {
    this.countsAsFailure = true,
    this.errorCode = 'MIC_WRITE_FAILED',
  });

  final String message;

  /// false = không tính vào bộ đếm 3 lần (ví dụ: lỡ chạm quá ngắn).
  final bool countsAsFailure;

  /// Mã lỗi chuẩn hóa gửi telemetry không PII (`^[A-Z0-9_]{2,64}$`).
  final String errorCode;

  @override
  String toString() => message;
}

/// record 5.x serializes start, cancel and dispose on each recorder. Never
/// block a retry on a queued cancel. Dispose stays queued on the old instance
/// so even a late native start is cleaned up without touching the retry.
Future<bool> cancelFailedRecording(AudioRecorder recorder) async {
  try {
    await recorder.cancel().timeout(const Duration(milliseconds: 150));
    return true;
  } catch (_) {
    unawaited(Future<void>.sync(recorder.dispose).catchError((_) {}));
    return false;
  }
}

/// Lỗi đóng luồng trạng thái/âm lượng không được giữ mic, khóa giọng đọc
/// hoặc làm mất một tệp âm thanh mà bộ thu native vẫn lưu được.
Future<void> cancelRecorderSubscription(
  StreamSubscription<Object?>? subscription,
) async {
  if (subscription == null) return;
  try {
    await subscription.cancel().timeout(const Duration(milliseconds: 150));
  } catch (_) {}
}

/// Thu âm thô cho UF4 "Cất suy nghĩ".
///
/// Quy tắc bất biến (AGENTS.md 2.2 — UF4):
/// - CHỈ thu và lưu file âm thanh thô. KHÔNG gọi STT, KHÔNG gọi LLM ở đây.
/// - Không đụng tới timer UF3 (service này không biết gì về timer).
/// - Lỗi thu/lưu: tối đa 3 lần → UI mở ô nhập chữ ([shouldFallbackToText]).
class AudioRecorderService {
  AudioRecorderService._() : _recorder = AudioRecorder();
  AudioRecorderService.taskEntry() : _recorder = AudioRecorder();
  @visibleForTesting
  AudioRecorderService.withRecorder(this._recorder);
  static final AudioRecorderService instance = AudioRecorderService._();

  static const int maxFailures = 3;

  /// Ngắn hơn mức này coi là lỡ chạm, không phải một suy nghĩ.
  static const Duration minDuration = Duration(milliseconds: 600);

  /// Giới hạn mặc định; sẽ thay bằng giá trị capabilities từ Backend.
  static const Duration defaultMaxDuration = Duration(minutes: 2);

  /// Bộ thu native không khởi động xong trong mức này thì coi là lỗi bật mic.
  static const Duration startTimeout = kVoiceStartTimeout;

  AudioRecorder _recorder;
  bool _finalizing = false;
  Future<ThoughtRecording>? _finalization;
  int _captureTurn = 0;
  bool _starting = false;
  bool _disposed = false;
  bool _recordingActivityCounted = false;
  Future<void>? _cancellation;

  String? _currentPath;
  DateTime? _startedAt;
  Timer? _maxDurationTimer;
  StreamSubscription<RecordState>? _stateSub;
  int _failedAttempts = 0;

  void _markRecordingActive(bool active) {
    if (active == _recordingActivityCounted) return;
    _recordingActivityCounted = active;
    if (active) {
      VoicePlaybackService.beginRecordingActivity();
    } else {
      VoicePlaybackService.endRecordingActivity();
    }
  }

  /// Gọi khi bản thu tự dừng vì chạm giới hạn thời lượng.
  void Function(ThoughtRecording recording)? onAutoStopped;
  void Function(RecorderException error)? onAutoStopFailed;

  bool get isRecording => _currentPath != null;
  int get failedAttempts => _failedAttempts;
  bool get shouldFallbackToText => _failedAttempts >= maxFailures;

  Stream<double>? _amplitudeDb;

  /// Mức âm lượng hiện tại (dBFS) trong lúc thu. Chỉ đọc số liệu, không đổi
  /// cấu hình thu (vẫn không xin audio focus theo RISK-04); phần tự dừng khi
  /// im lặng do nơi gọi (Hộp suy nghĩ, Cất suy nghĩ) tự xử lý.
  ///
  /// Gọi lại mỗi lần thu: `record` 5.x trả về CÙNG một stream một-người-nghe
  /// cho mọi lần gọi và chỉ bật lại bộ đếm đo âm khi được gọi. Lần thu thứ hai
  /// mà `listen` lại stream gốc sẽ lỗi "already been listened to" và mất tự
  /// dừng, nên chỉ bọc broadcast một lần rồi dùng lại.
  Stream<double> amplitudeDb({
    Duration interval = const Duration(milliseconds: 200),
  }) {
    final raw = _recorder.onAmplitudeChanged(interval);
    if (raw.isBroadcast) return raw.map((amp) => amp.current);
    // Không pause nguồn khi không ai nghe: mẫu giữa hai lần thu bị bỏ, không
    // dồn lại thành mẫu cũ cho lần thu sau.
    return _amplitudeDb ??=
        raw.map((amp) => amp.current).asBroadcastStream();
  }

  /// Bật lọc ồn + tự cân âm lượng cho lần thu kế tiếp. Hộp suy nghĩ (#92) bật
  /// để nhận ra lúc người dùng ngừng nói; nút "Cất suy nghĩ" trong phiên giữ
  /// nguyên cấu hình cũ. Không đụng audio focus (vẫn [AudioInterruptionMode.none]).
  bool voiceEnhancement = false;

  /// Kiểm tra (và trên Android: hỏi) quyền micro.
  Future<bool> hasPermission() => _recorder.hasPermission();

  /// Bắt đầu thu (khi user bấm nút "Cất suy nghĩ").
  Future<void> start({Duration maxDuration = defaultMaxDuration}) async {
    if (_disposed) {
      throw const RecorderException('Bộ thu đã đóng.', countsAsFailure: false);
    }
    if (isRecording) return;
    if (_starting || _finalizing) {
      throw const RecorderException(
        'Micro đang bận, chạm lại sau một chút nhé.',
        countsAsFailure: false,
        errorCode: 'MIC_BUSY',
      );
    }
    _starting = true;
    final turn = ++_captureTurn;
    String? path;
    var started = false;
    try {
      // Chờ hủy xong để lệnh cancel cũ không đóng lượt vừa mở trên cùng mic.
      final releasing = _cancellation;
      if (releasing != null) await releasing;
      if (VoicePlaybackService.hasAudibleOutput) {
        await VoicePlaybackService.stopAny();
      }
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.', countsAsFailure: false);
      }
      if (!await hasPermission().timeout(kVoicePermissionPromptTimeout)) {
        throw const RecorderException(
          'Chưa có quyền dùng micro.',
          errorCode: 'MIC_PERMISSION_DENIED',
        );
      }
      try {
        if (await _recorder.isRecording().timeout(startTimeout)) {
          await _cancelNative();
        }
      } on UnimplementedError {
        // Test fake không cài isRecording().
      }
      path = await _newRecordingPath();
      if (VoicePlaybackService.hasAudibleOutput && turn == _captureTurn) {
        await VoicePlaybackService.stopAny();
      }
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.', countsAsFailure: false);
      }
      started = true;
      _markRecordingActive(true);
      await _recorder.start(
        RecordConfig(
          encoder: AudioEncoder.aacLc,
          sampleRate: 16000,
          numChannels: 1,
          bitRate: 32000,
          autoGain: voiceEnhancement,
          echoCancel: voiceEnhancement,
          noiseSuppress: voiceEnhancement,
          // Không xin audio focus, không tự pause khi có âm thanh khác (chuông
          // hết phiên) → không mất nửa sau của suy nghĩ, chuông vẫn kêu đúng giờ.
          audioInterruption: AudioInterruptionMode.none,
          androidConfig: const AndroidRecordConfig(manageBluetooth: false),
        ),
        path: path,
      ).timeout(startTimeout);
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.', countsAsFailure: false);
      }
      try {
        final active = await _recorder.isRecording().timeout(startTimeout);
        if (!active) {
          throw const RecorderException(
            'Chưa bắt đầu thu được.',
            errorCode: 'MIC_START_FAILED',
          );
        }
      } on UnimplementedError {
        // Test fake không cài isRecording().
      }
      await cancelRecorderSubscription(_stateSub);
      _stateSub = null;
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.', countsAsFailure: false);
      }
      _currentPath = path;
      _startedAt = DateTime.now();
      try {
        _stateSub = _recorder.onStateChanged().listen(
          (state) {
            if (state == RecordState.stop &&
                turn == _captureTurn &&
                isRecording &&
                !_finalizing) {
              unawaited(_autoStop());
            }
          },
          onError: (Object _, StackTrace __) {
            if (turn == _captureTurn && isRecording && !_finalizing) {
              unawaited(_autoStop());
            }
          },
        );
      } on UnimplementedError {
        // Test fake không cài onStateChanged().
      }
      _maxDurationTimer = Timer(maxDuration, _autoStop);
    } catch (error) {
      final cleanup = cancelRecorderSubscription(_stateSub);
      _stateSub = null;
      _maxDurationTimer?.cancel();
      _maxDurationTimer = null;
      _currentPath = null;
      _startedAt = null;
      try {
        if (started) await _cancelNative();
      } finally {
        _markRecordingActive(false);
        await cleanup;
        if (path != null) await _deleteIfExists(path);
      }
      throw _recordFailure(
        error,
        fallback: 'Chưa bắt đầu thu được.',
        errorCode: 'MIC_START_FAILED',
      );
    } finally {
      _starting = false;
    }
  }

  Future<void> _cancelNative() async {
    if (await cancelFailedRecording(_recorder) || _disposed) return;
    _recorder = AudioRecorder();
    _amplitudeDb = null;
  }

  /// Dừng và kiểm tra file (khi user NHẢ nút). Chỉ trả về khi file đã lưu
  /// thật sự — lúc đó UI mới được báo "Đã cất". Gọi đồng thời với auto-stop
  /// dùng chung một lượt đóng tệp.
  Future<ThoughtRecording> stopAndFinalize() => _finalization ??=
      _finalizeRecording().whenComplete(() => _finalization = null);

  Future<ThoughtRecording> _finalizeRecording() async {
    final expectedPath = _currentPath;
    final startedAt = _startedAt;
    final turn = _captureTurn;
    if (_finalizing || expectedPath == null || startedAt == null) {
      throw const RecorderException(
        'Không có bản thu nào đang chạy.',
        countsAsFailure: false,
      );
    }
    _finalizing = true;
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;
    _currentPath = null;
    _startedAt = null;
    final cleanup = cancelRecorderSubscription(_stateSub);
    _stateSub = null;

    try {
      final path = await _recorder.stop().timeout(startTimeout) ?? expectedPath;
      final duration = DateTime.now().difference(startedAt);
      await cleanup;
      if (_disposed || turn != _captureTurn) {
        await _deleteIfExists(path);
        await _deleteIfExists(expectedPath);
        throw const RecorderException(
          'Đã dừng thu âm.',
          countsAsFailure: false,
        );
      }
      if (duration < minDuration) {
        await _deleteIfExists(path);
        throw const RecorderException(
          'Bản ghi quá ngắn. Nói lâu hơn một chút nhé.',
          countsAsFailure: false,
          errorCode: 'MIC_TOO_SHORT',
        );
      }
      final file = File(path);
      if (!await file.exists()) {
        throw const RecorderException(
          'Chưa lưu được tệp ghi âm.',
          errorCode: 'AUDIO_FILE_MISSING',
        );
      }
      final size = await file.length();
      if (size == 0) {
        await _deleteIfExists(path);
        throw const RecorderException(
          'Tệp ghi âm bị rỗng.',
          errorCode: 'AUDIO_FILE_EMPTY',
        );
      }
      _failedAttempts = 0;
      return ThoughtRecording(path: path, duration: duration, sizeBytes: size);
    } catch (error) {
      if (error is! RecorderException) await _cancelNative();
      await _deleteIfExists(expectedPath);
      throw _recordFailure(
        error,
        fallback: 'Chưa lưu được tệp ghi âm.',
        errorCode: 'MIC_WRITE_FAILED',
      );
    } finally {
      _markRecordingActive(false);
      _finalizing = false;
    }
  }

  /// Hủy bản đang thu và xóa file dở. Không tính là lỗi.
  Future<void> cancel() {
    ++_captureTurn;
    return _cancellation ??=
        _cancelRecording().whenComplete(() => _cancellation = null);
  }

  Future<void> _cancelRecording() async {
    final path = _currentPath;
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;
    _currentPath = null;
    _startedAt = null;
    final cleanup = cancelRecorderSubscription(_stateSub);
    _stateSub = null;
    if (path == null) return cleanup;
    try {
      await _cancelNative();
    } finally {
      _markRecordingActive(false);
      await cleanup;
      await _deleteIfExists(path);
    }
  }

  /// Xóa file của một suy nghĩ đã cất (dùng cho Undo / xóa trong Hộp nháp).
  Future<void> deleteRecording(String path) => _deleteIfExists(path);

  /// Dọn an toàn các file `thought_*.m4a` rỗng (0 byte) quá [emptyFileMaxAge]
  /// bị kẹt lại sau lỗi ghi âm/tắt app đột ngột. Không chạm tới file có nội
  /// dung của người dùng hay tài khoản khác.
  static Future<int> cleanupStaleRecordings({
    Duration emptyFileMaxAge = const Duration(hours: 1),
    Directory? directoryOverride,
    DateTime? nowOverride,
  }) async {
    if (kIsWeb && directoryOverride == null) return 0;
    try {
      final folder = directoryOverride ??
          Directory('${(await getApplicationDocumentsDirectory()).path}/thoughts');
      if (!await folder.exists()) return 0;
      final cutoff = (nowOverride ?? DateTime.now()).subtract(emptyFileMaxAge);
      var deleted = 0;
      await for (final entity in folder.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.path.split(RegExp(r'[/\\]')).last;
        if (!name.startsWith('thought_') || !name.endsWith('.m4a')) continue;
        try {
          final stat = await entity.stat();
          if (stat.size == 0 && stat.modified.isBefore(cutoff)) {
            await entity.delete();
            deleted++;
          }
        } catch (_) {
          // Bỏ qua file đang mở hoặc không xóa được.
        }
      }
      return deleted;
    } catch (_) {
      return 0;
    }
  }

  /// Gọi khi user đã chuyển sang nhập chữ hoặc bắt đầu phiên mới.
  void resetFailures() => _failedAttempts = 0;

  Future<void> dispose() async {
    _disposed = true;
    await cancel();
    await _recorder.dispose();
  }

  Future<void> _autoStop() async {
    if (!isRecording || _finalizing) return;
    final turn = _captureTurn;
    try {
      final recording = await stopAndFinalize();
      if (_disposed || turn != _captureTurn) {
        await _deleteIfExists(recording.path);
        return;
      }
      onAutoStopped?.call(recording);
    } on RecorderException catch (error) {
      if (!_disposed && turn == _captureTurn) {
        onAutoStopFailed?.call(error);
      }
    }
  }

  RecorderException _recordFailure(
    Object error, {
    required String fallback,
    String errorCode = 'MIC_WRITE_FAILED',
  }) {
    final exception = error is RecorderException
        ? error
        : RecorderException(fallback, errorCode: errorCode);
    if (exception.countsAsFailure) _failedAttempts++;
    return exception;
  }

  Future<String> _newRecordingPath() async {
    final documents = await getApplicationDocumentsDirectory();
    final folder = Directory('${documents.path}/thoughts');
    await folder.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    return '${folder.path}/thought_$stamp.m4a';
  }

  Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Không xóa được thì bỏ qua; không làm hỏng luồng chính.
    }
  }
}

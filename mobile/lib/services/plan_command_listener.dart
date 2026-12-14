import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import 'audio_recorder_service.dart';
import 'voice_service.dart';
import 'voice_two_tier_service.dart';

/// Nghe lệnh giọng nói ngắn ở màn Tóm tắt / Kế hoạch đề xuất ("chốt", "dời bước 2 sang tối mai").
/// Tách interface để test giả lập câu nói, không cần mic thật.
abstract class PlanCommandListener {
  /// Thông báo trạng thái nội bộ (ví dụ: đang gửi audio lên máy chủ STT).
  ValueListenable<String?>? get statusNotice => null;

  /// Đang trong pha chuyển lời sau khi dừng thu; chạm thêm lần nữa sẽ không hủy ngang.
  bool get isProcessing => false;

  /// Chọn bộ nghe mặc định theo nền tảng: Android (khi đã có phiên API) dùng
  /// 2 tầng (thu `.m4a` → Backend STT → dự phòng `speech_to_text`); Web/Desktop
  /// hoặc chế độ chưa đăng nhập dùng trực tiếp trên máy.
  static PlanCommandListener createDefault() {
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        ApiSession.current != null) {
      return TwoTierPlanCommandListener();
    }
    return OnDevicePlanCommandListener();
  }

  /// Trả false nếu không bật được mic/nhận diện tiếng Việt.
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  });

  /// Kết thúc lượt do người dùng muốn xử lý câu vừa nói.
  Future<void> stop();

  /// Bỏ lượt hiện tại, ưu tiên hủy ở tầng nhận diện để tránh kết quả cuối.
  Future<void> cancel() => stop();

  Future<void> dispose();
}

/// Nhận diện trên máy (`speech_to_text`): hiện chữ ngay khi nói, im 4s tự
/// dừng, không tốn lượt STT của Backend.
class OnDevicePlanCommandListener extends PlanCommandListener {
  OnDevicePlanCommandListener({OnDeviceSpeechService? speech})
      : _speech = speech ?? OnDeviceSpeechService();

  final OnDeviceSpeechService _speech;

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) =>
      _speech.start(
        onWords: onWords,
        onError: onError,
        // Chỉ onWords với isFinal mới xác nhận một lệnh.
        onDone: onDone,
      );

  @override
  Future<void> stop() {
    // Hủy callback native đến trễ. Màn hình đã giữ lời nghe được lúc chạm.
    return _speech.cancel();
  }

  @override
  Future<void> cancel() => _speech.cancel();

  @override
  Future<void> dispose() => _speech.dispose();
}

/// Bộ nghe lệnh 2 tầng cho Android (TN-05):
/// - Tầng 1: Thu `.m4a` bằng [Uf1VoiceRecorderService] → gửi [TwoTierSttService]
///   (`/voice/transcriptions`: Gemini → Groq), khắc phục máy Android lỗi `speech_to_text`.
/// - Tầng 2: Tự chuyển sang [OnDeviceSpeechService] nếu micro thu không mở được
///   hoặc máy chủ STT vừa báo sự cố hạ tầng (ghi nhớ 60s cho lượt kế tiếp).
class TwoTierPlanCommandListener extends PlanCommandListener {
  TwoTierPlanCommandListener({
    Uf1VoiceRecorderService? recorder,
    TwoTierSttService? stt,
    OnDeviceSpeechService? fallbackSpeech,
    String Function()? recordingIdFactory,
    Duration maxDuration = const Duration(seconds: 30),
    DateTime Function()? clock,
  })  : _recorder = recorder,
        _stt = stt,
        _fallbackSpeech = fallbackSpeech,
        _recordingIdFactory = recordingIdFactory ??
            (() => ApiClient.newIdempotencyKey('plan_cmd')),
        _maxDuration = maxDuration,
        _clock = clock ?? DateTime.now;

  static const Duration _fallbackRememberWindow = Duration(seconds: 60);

  Uf1VoiceRecorderService? _recorder;
  TwoTierSttService? _stt;
  OnDeviceSpeechService? _fallbackSpeech;
  final String Function() _recordingIdFactory;
  final Duration _maxDuration;
  final DateTime Function() _clock;

  final ValueNotifier<String?> _statusNotice = ValueNotifier<String?>(null);
  bool _isProcessing = false;
  bool _usingFallback = false;
  bool _disposed = false;
  bool _starting = false;
  bool _turnFinished = false;
  int _turn = 0;
  DateTime? _preferOnDeviceUntil;
  Future<void>? _activeTranscription;

  void Function(String words, bool isFinal)? _onWords;
  void Function(String message)? _onError;
  void Function()? _onDone;

  @override
  ValueListenable<String?> get statusNotice => _statusNotice;

  @override
  bool get isProcessing => _isProcessing;

  void _emitWords(int turn, String words, bool isFinal) {
    if (turn != _turn || _disposed || _turnFinished) return;
    if (isFinal) _turnFinished = true;
    _onWords?.call(words, isFinal);
  }

  void _emitError(int turn, String message) {
    if (turn != _turn || _disposed || _turnFinished) return;
    _turnFinished = true;
    _onError?.call(message);
  }

  void _emitDone(int turn) {
    if (turn != _turn || _disposed || _turnFinished) return;
    _turnFinished = true;
    _onDone?.call();
  }

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async {
    if (_disposed || _starting || (!_usingFallback && _recorder?.isRecording == true)) {
      return false;
    }
    final turn = ++_turn;
    _turnFinished = false;
    _starting = true;
    _stt?.cancel();
    _activeTranscription = null;
    _setProcessing(false, null);
    if (_usingFallback) {
      _usingFallback = false;
      await _fallbackSpeech?.cancel().catchError((_) {});
      if (turn != _turn || _disposed) {
        _starting = false;
        return false;
      }
    }
    _onWords = onWords;
    _onError = onError;
    _onDone = onDone;

    try {
      if (_preferOnDeviceUntil != null &&
          _clock().isBefore(_preferOnDeviceUntil!)) {
        return await _startFallback(turn);
      }

      final recorder = _recorder ??= Uf1VoiceRecorderService();
      _stt ??= TwoTierSttService.fromVoiceService(VoiceTranscriptionService());

      try {
        await recorder.start(maxDuration: _maxDuration);
        if (turn != _turn || _disposed) {
          await recorder.cancel().catchError((_) {});
          return false;
        }
        // Chỉ gắn callback tự dừng sau khi lượt thu mới bắt đầu thành công,
        // tránh MIC_BUSY làm cướp callback từ lượt cũ đang đóng file.
        recorder.onAutoStopped = (recording) {
          unawaited(_transcribeRecording(recording, turn));
        };
        recorder.onAutoStopFailed = (error) {
          _emitError(turn, _friendlyRecorderMessage(error));
        };
        return true;
      } on RecorderException catch (error) {
        if (turn != _turn || _disposed) return false;
        if (Uf1VoiceRecorderService.shouldKeepServerVoice(error)) {
          if (error.errorCode == 'MIC_PERMISSION_DENIED') {
            _emitError(turn, error.message);
          }
          return false;
        }
        return await _startFallback(turn);
      } catch (_) {
        if (turn != _turn || _disposed) return false;
        return await _startFallback(turn);
      }
    } finally {
      if (turn == _turn) _starting = false;
    }
  }

  Future<bool> _startFallback(int turn) async {
    if (turn != _turn || _disposed) return false;
    _usingFallback = true;
    final speech = _fallbackSpeech ??= OnDeviceSpeechService();
    var started = false;
    try {
      started = await speech.start(
        onWords: (words, isFinal) => _emitWords(turn, words, isFinal),
        onError: (message) {
          if (turn == _turn) _preferOnDeviceUntil = null;
          _emitError(turn, message);
        },
        onDone: () => _emitDone(turn),
      );
      return started && turn == _turn && !_disposed;
    } finally {
      // Không ghim người dùng vào bộ nhận diện thiết bị đang hỏng suốt 60s.
      if (!started && turn == _turn) {
        _preferOnDeviceUntil = null;
        _turnFinished = true;
      }
    }
  }

  @override
  Future<void> stop() async {
    if (_disposed) return;
    final turn = _turn;
    if (_usingFallback) {
      _turnFinished = true;
      await _fallbackSpeech?.cancel();
      return;
    }
    final inFlight = _activeTranscription;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final recorder = _recorder;
    if (recorder == null) {
      if (_starting) await cancel();
      return;
    }
    if (!recorder.isRecording && !recorder.isFinalizing) {
      // Còn đang chờ mở mic (start chưa xong) → hủy hẳn lượt, không để mic bật ngầm.
      if (_starting || recorder.isStarting) {
        await cancel();
      }
      return;
    }
    try {
      final recording = await recorder.stopAndFinalize();
      await _transcribeRecording(recording, turn);
    } on RecorderException catch (error) {
      _emitError(turn, _friendlyRecorderMessage(error));
    } catch (_) {
      _emitError(
        turn,
        'Chưa xử lý được đoạn ghi âm. Bấm Chỉnh sửa để nói lại hoặc sửa trực tiếp.',
      );
    }
  }

  Future<void> _transcribeRecording(ThoughtRecording recording, int turn) {
    if (turn != _turn || _disposed || _turnFinished) {
      unawaited(_safeDelete(recording.path));
      return Future<void>.value();
    }
    final existing = _activeTranscription;
    if (existing != null) return existing;

    late final Future<void> future;
    future = () async {
      _setProcessing(true, 'Đang chuyển giọng nói thành chữ…');
      try {
        final stt = _stt ??=
            TwoTierSttService.fromVoiceService(VoiceTranscriptionService());
        final result = await stt.transcribeTwoTier(
          recording.path,
          recordingId: _recordingIdFactory(),
        );
        if (turn != _turn || _disposed) return;
        final words = result.text.trim();
        // Lệnh này có thể chốt hoặc thay đổi lịch ngay. Không chuyển bản chép
        // thiếu chắc chắn thành kết quả cuối hoặc câu sửa dở dang.
        if (words.isEmpty || result.lowConfidence) {
          _emitError(
            turn,
            'Chưa nghe rõ câu nói. Bấm Chỉnh sửa để nói lại hoặc sửa trực tiếp.',
          );
          return;
        }
        _preferOnDeviceUntil = null;
        _emitWords(turn, words, true);
      } on SttCancelled {
        // Bị hủy do đóng màn / đi nền / lượt mới → bỏ qua yên lặng.
      } on SttNeedsOnDeviceFallback {
        if (turn != _turn || _disposed) return;
        _preferOnDeviceUntil = _clock().add(_fallbackRememberWindow);
        _emitError(
          turn,
          'Máy chủ chưa nghe được. Bấm Chỉnh sửa để nói lại bằng nhận diện trên máy.',
        );
      } on ApiException catch (error) {
        if (turn != _turn || _disposed) return;
        if (error.code == 'NO_SPEECH_DETECTED') {
          _emitError(
            turn,
            'Chưa nghe rõ câu nói. Bấm Chỉnh sửa để nói lại hoặc sửa trực tiếp.',
          );
        } else {
          _emitError(turn, error.message);
        }
      } catch (_) {
        _emitError(
          turn,
          'Chưa xử lý được giọng nói. Bấm Chỉnh sửa để nói lại hoặc sửa trực tiếp.',
        );
      } finally {
        await _safeDelete(recording.path);
        if (turn == _turn) _setProcessing(false, null);
        if (identical(_activeTranscription, future)) _activeTranscription = null;
      }
    }();

    _activeTranscription = future;
    return future;
  }

  String _friendlyRecorderMessage(RecorderException error) {
    switch (error.errorCode) {
      case 'MIC_TOO_SHORT':
        return 'Bạn nói hơi nhanh. Giữ thêm một nhịp rồi thử lại nhé.';
      case 'MIC_NO_SPEECH':
        return 'Chưa nghe thấy bạn nói. Bấm Chỉnh sửa để nói lại hoặc sửa trực tiếp.';
      default:
        return error.message;
    }
  }

  void _setProcessing(bool processing, String? notice) {
    _isProcessing = processing;
    if (!_disposed && _statusNotice.value != notice) {
      _statusNotice.value = notice;
    }
  }

  Future<void> _safeDelete(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Bỏ qua lỗi xóa tệp tạm.
    } catch (_) {}
  }

  @override
  Future<void> cancel() async {
    _turn++;
    _starting = false;
    _turnFinished = true;
    _onWords = null;
    _onError = null;
    _onDone = null;
    final transcription = _activeTranscription;
    _stt?.cancel();
    _activeTranscription = null;
    _setProcessing(false, null);
    try {
      if (_usingFallback) {
        _usingFallback = false;
        await _fallbackSpeech?.cancel();
      } else {
        await _recorder?.cancel();
      }
    } finally {
      // STT hủy bằng tín hiệu riêng. Chờ khối finally xóa tệp của lượt này
      // trước khi báo hủy xong, kể cả khi máy chủ chưa trả kết quả.
      await transcription;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await cancel();
    await _recorder?.dispose();
    await _fallbackSpeech?.dispose();
    _statusNotice.dispose();
  }
}

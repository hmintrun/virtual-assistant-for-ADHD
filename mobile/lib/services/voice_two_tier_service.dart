// STT hai tầng cho UF1 / Hộp nháp UF4 / UF5 (MOB-05, W4-10).
//
// Tầng 1: gửi file ghi âm lên Backend `/voice/transcriptions` (Gemini Transcribe
//          → Groq Whisper phía server).
// Tầng 2: khi Backend không dùng được (mất mạng, quá giờ, 5xx, 429, STT_*),
//          báo UI mở nghe trực tiếp bằng `speech_to_text` trên máy
//          ([OnDeviceSpeechService]). Lưu ý `speech_to_text` KHÔNG chép được file
//          đã ghi — nó chỉ nghe mic trực tiếp, nên tầng 2 là "nói lại một lần".
//
// Tách file riêng (không sửa `voice_service.dart`) để không đụng phần UF1 voice
// đang làm song song ở nhánh `feat/mobile-uf1-voice-upgrade`; hàm gọi Backend
// được truyền vào nên dùng được với cả `transcribeM4a` hiện tại lẫn
// `transcribeM4aWithMetadata` của nhánh đó.
import 'dart:async';

import 'package:dio/dio.dart';

import '../core/api_client.dart';
import 'voice_service.dart';

/// Kết quả chép lời từ Backend.
class TwoTierTranscript {
  const TwoTierTranscript({
    required this.text,
    this.lowConfidence = false,
    this.checkInHint,
  });

  final String text;

  /// Backend báo độ tin cậy thấp → UI nên cho người dùng xem/sửa chữ.
  final bool lowConfidence;

  /// Gợi ý tiến độ check-in UF5 (chỉ có khi `lowConfidence == false`).
  final CheckInVoiceHint? checkInHint;
}

/// Backend không chép được → UI chuyển sang nghe trực tiếp trên máy.
class SttNeedsOnDeviceFallback implements Exception {
  const SttNeedsOnDeviceFallback(this.reason);

  /// `timeout`, `network`, `STT_UNAVAILABLE`, `STT_RATE_LIMITED`, `http_503`...
  final String reason;

  /// Câu hiển thị cho người dùng (không đổ lỗi, nói rõ việc cần làm).
  String get userMessage =>
      'Máy chủ chưa nghe được. Bạn nói lại một lần, máy sẽ tự ghi chữ.';

  @override
  String toString() => 'SttNeedsOnDeviceFallback($reason)';
}

/// Người dùng đã hủy (bấm Hủy / rời màn hình) trong lúc chờ Backend.
class SttCancelled implements Exception {
  const SttCancelled();
}

/// Hàm gọi Backend chép 1 file ghi âm.
typedef BackendTranscribe = Future<TwoTierTranscript> Function(
  String path, {
  required String recordingId,
  String? thoughtId,
});

/// Hàm gọi Backend chép 1 file ghi âm có hỗ trợ [CancelToken].
typedef CancelableBackendTranscribe = Future<TwoTierTranscript> Function(
  String path, {
  required String recordingId,
  String? thoughtId,
  CancelToken? cancelToken,
});

class TwoTierSttService {
  TwoTierSttService({
    required BackendTranscribe backend,
    CancelableBackendTranscribe? cancelableBackend,
    this.timeout = const Duration(seconds: 45),
  })  : _backend = backend,
        _cancelableBackend = cancelableBackend;

  /// Dùng [VoiceTranscriptionService] hiện có làm tầng 1.
  factory TwoTierSttService.fromVoiceService(
    VoiceTranscriptionService voice, {
    Duration timeout = const Duration(seconds: 45),
  }) {
    Future<TwoTierTranscript> run(
      String path, {
      required String recordingId,
      String? thoughtId,
      CancelToken? cancelToken,
    }) async {
      try {
        final result = await voice.transcribeM4aWithMetadata(
          path,
          recordingId: recordingId,
          thoughtId: thoughtId,
          cancelToken: cancelToken,
        );
        return TwoTierTranscript(
          text: result.text,
          lowConfidence: result.lowConfidence,
          checkInHint: result.lowConfidence ? null : result.checkInHint,
        );
      } on ApiException catch (error) {
        // transcribeM4a báo chữ rỗng bằng ApiException không mã → gắn mã
        // NO_SPEECH_DETECTED để không bị hiểu nhầm là mất mạng.
        if (error.code == null &&
            error.statusCode == null &&
            error.message == 'Chưa nhận được giọng nói.') {
          throw ApiException(error.message, code: 'NO_SPEECH_DETECTED');
        }
        rethrow;
      }
    }

    return TwoTierSttService(
      timeout: timeout,
      backend: (path, {required recordingId, thoughtId}) =>
          run(path, recordingId: recordingId, thoughtId: thoughtId),
      cancelableBackend: run,
    );
  }

  /// Ngân sách chờ Backend. Backend tự fallback Gemini → Groq trong ~12s nên
  /// 45s là trần an toàn (cần `receiveTimeout` của Dio ≥ mốc này — MOB-02).
  final Duration timeout;

  final BackendTranscribe _backend;
  final CancelableBackendTranscribe? _cancelableBackend;
  int _generation = 0;
  Completer<void>? _cancelSignal;
  CancelToken? _activeCancelToken;

  /// Mã lỗi Backend nên chuyển sang nghe trên máy (lỗi hạ tầng, không phải
  /// lỗi của audio). Lỗi audio như `NO_SPEECH_DETECTED`, `AUDIO_TOO_LARGE`,
  /// `UNSUPPORTED_AUDIO` vẫn ném nguyên [ApiException] để UI nhờ ghi âm lại.
  static const Set<String> fallbackCodes = {
    'STT_UNAVAILABLE',
    'STT_RATE_LIMITED',
    'STT_TIMEOUT',
    'STT_PROVIDER_ERROR',
    'RATE_LIMITED',
    'INTERNAL_ERROR',
    'SERVICE_UNAVAILABLE',
    'BAD_GATEWAY',
    'GATEWAY_TIMEOUT',
  };

  /// Chép file [path].
  ///
  /// - Thành công → [TwoTierTranscript].
  /// - Lỗi hạ tầng → ném [SttNeedsOnDeviceFallback] (UI mở nghe trên máy).
  /// - Lỗi audio/xác thực → ném nguyên [ApiException].
  /// - Bị [cancel] → ném [SttCancelled] ngay, không treo chờ Backend.
  Future<TwoTierTranscript> transcribeTwoTier(
    String path, {
    required String recordingId,
    String? thoughtId,
  }) async {
    final prevSignal = _cancelSignal;
    if (prevSignal != null && !prevSignal.isCompleted) prevSignal.complete();
    final prevToken = _activeCancelToken;
    if (prevToken != null && !prevToken.isCancelled) {
      prevToken.cancel('stt_superseded');
    }

    final generation = ++_generation;
    final cancelSignal = Completer<void>();
    _cancelSignal = cancelSignal;
    final cancelToken = CancelToken();
    _activeCancelToken = cancelToken;

    final request = Future<TwoTierTranscript>.sync(() {
      final cancelable = _cancelableBackend;
      if (cancelable != null) {
        return cancelable(
          path,
          recordingId: recordingId,
          thoughtId: thoughtId,
          cancelToken: cancelToken,
        );
      }
      return _backend(path, recordingId: recordingId, thoughtId: thoughtId);
    });
    final timeoutSignal = Completer<TwoTierTranscript?>();
    final timeoutTimer = Timer(timeout, () {
      if (!cancelToken.isCancelled) cancelToken.cancel('stt_timeout');
      if (!timeoutSignal.isCompleted) {
        timeoutSignal.completeError(
          TimeoutException('STT quá thời gian chờ.', timeout),
        );
      }
    });
    // Không để lỗi của request/timeout bị bỏ rơi khi người dùng đã hủy hoặc đã xong.
    unawaited(request.then((_) {}, onError: (_) {}));
    unawaited(timeoutSignal.future.then((_) {}, onError: (_) {}));

    try {
      final result = await Future.any<TwoTierTranscript?>([
        request,
        timeoutSignal.future,
        cancelSignal.future.then((_) => null),
      ]);
      if (result == null || generation != _generation) {
        throw const SttCancelled();
      }
      if (result.text.trim().isEmpty) {
        throw const ApiException(
          'Chưa nhận được giọng nói.',
          code: 'NO_SPEECH_DETECTED',
        );
      }
      return result;
    } on SttCancelled {
      rethrow;
    } catch (error) {
      if (generation != _generation) throw const SttCancelled();
      if ((error is ApiException && error.code == 'REQUEST_CANCELLED') ||
          (error is DioException && error.type == DioExceptionType.cancel)) {
        throw const SttCancelled();
      }
      final reason = fallbackReason(error);
      if (reason != null) throw SttNeedsOnDeviceFallback(reason);
      rethrow;
    } finally {
      timeoutTimer.cancel();
      if (identical(_cancelSignal, cancelSignal)) _cancelSignal = null;
      if (identical(_activeCancelToken, cancelToken)) _activeCancelToken = null;
    }
  }

  /// Hủy lượt đang chờ: trả quyền điều khiển cho UI ngay (mic không bị treo).
  void cancel() {
    _generation++;
    final token = _activeCancelToken;
    if (token != null && !token.isCancelled) token.cancel('stt_cancelled');
    _activeCancelToken = null;
    final signal = _cancelSignal;
    if (signal != null && !signal.isCompleted) signal.complete();
    _cancelSignal = null;
  }

  /// null → không fallback (ném nguyên lỗi). Ngược lại là lý do fallback.
  static String? fallbackReason(Object error) {
    if (error is TimeoutException) return 'timeout';
    if (error is DioException && error.type == DioExceptionType.cancel) {
      return null;
    }
    if (error is! ApiException) return 'network';
    final code = error.code;
    if (code == 'REQUEST_CANCELLED') return null;
    if (code != null && fallbackCodes.contains(code)) return code;
    final status = error.statusCode;
    if (status == null) return code == null ? 'network' : null;
    if (status == 429 || status >= 500) return code ?? 'http_$status';
    return null;
  }
}

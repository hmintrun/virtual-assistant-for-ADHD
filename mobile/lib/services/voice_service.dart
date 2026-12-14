import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';

import '../core/api_client.dart';
import 'audio_recorder_service.dart';
import 'voice_endpointing.dart';
import 'voice_playback_service.dart';

export 'voice_endpointing.dart';

/// Gợi ý tiến độ từ Backend `/api/v1/voice/transcriptions` khi `purpose=uf5_checkin`.
/// Mobile chỉ dùng để điền sẵn màn xác nhận, không tự lưu check-in.
class CheckInVoiceHint {
  const CheckInVoiceHint({
    required this.sessionOutcome,
    required this.completedPercent,
    required this.remainingPercent,
    required this.remainingNote,
  });

  final String sessionOutcome;
  final int completedPercent;
  final int remainingPercent;
  final String remainingNote;

  static CheckInVoiceHint? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final outcome = (raw['session_outcome'] as String?)?.trim() ?? '';
    final completed = (raw['completed_percent'] as num?)?.toInt();
    final remaining = (raw['remaining_percent'] as num?)?.toInt();
    final note = (raw['remaining_note'] as String?)?.trim() ?? '';
    if (outcome != 'partial' ||
        completed == null ||
        remaining == null ||
        completed < 1 ||
        completed > 99 ||
        remaining < 1 ||
        remaining > 99 ||
        note.isEmpty) {
      return null;
    }
    return CheckInVoiceHint(
      sessionOutcome: outcome,
      completedPercent: completed,
      remainingPercent: remaining,
      remainingNote: note,
    );
  }
}

/// DTO kết quả phiên âm từ Backend (`/api/v1/voice/transcriptions`).
class VoiceTranscriptionResult {
  const VoiceTranscriptionResult({
    required this.text,
    this.inputSource = 'voice',
    this.lowConfidence = false,
    this.thoughtId,
    this.checkInHint,
  });

  final String text;
  final String inputSource;
  final bool lowConfidence;
  final String? thoughtId;
  final CheckInVoiceHint? checkInHint;

  factory VoiceTranscriptionResult.fromJson(Map<String, dynamic> json) {
    final lowConfidence = json['low_confidence'] == true;
    return VoiceTranscriptionResult(
      text: (json['text'] as String?)?.trim() ?? '',
      inputSource: json['input_source'] as String? ?? 'voice',
      lowConfidence: lowConfidence,
      thoughtId: json['thought_id'] as String?,
      checkInHint: lowConfidence
          ? null
          : CheckInVoiceHint.tryFromJson(json['checkin_hint']),
    );
  }
}

/// Dịch vụ thu âm chuyên biệt cho UF1 (Tách rời hoàn toàn khỏi UF4 Raw Audio
/// theo RISK-04 để UF4 giữ nguyên `AudioInterruptionMode.none`).
class Uf1VoiceRecorderService {
  Uf1VoiceRecorderService({
    AudioRecorder? recorder,
    Duration silenceTimeout = defaultSilenceTimeout,
    Duration noSpeechTimeout = kVoiceNoSpeechTimeout,
    this.startTimeout = kVoiceStartTimeout,
    Future<Directory> Function()? tempDirectoryProvider,
  })  : _recorder = recorder ?? AudioRecorder(),
        _silenceTracker = SilenceEndpointTracker(
          silenceTimeout: silenceTimeout,
          noSpeechTimeout: noSpeechTimeout,
        ),
        _tempDirectoryProvider = tempDirectoryProvider ?? getTemporaryDirectory;

  static const Duration minDuration = Duration(milliseconds: 600);
  static const Duration defaultMaxDuration = Duration(seconds: 45);
  static const Duration defaultSilenceTimeout = kVoiceSilenceTimeout;
  static const Duration amplitudeInterval = Duration(milliseconds: 100);

  /// Bộ thu native không khởi động xong trong mức này thì coi là lỗi bật mic.
  final Duration startTimeout;

  AudioRecorder _recorder;
  int _captureTurn = 0;
  bool _starting = false;
  bool _disposed = false;
  bool _recordingActivityCounted = false;
  Future<void>? _cancellation;
  final SilenceEndpointTracker _silenceTracker;
  final Future<Directory> Function() _tempDirectoryProvider;

  String? _currentPath;
  DateTime? _startedAt;
  Timer? _maxDurationTimer;
  StreamSubscription<Amplitude>? _amplitudeSub;
  StreamSubscription<RecordState>? _stateSub;
  Stream<Amplitude>? _broadcastAmplitudeStream;
  bool _finalizing = false;
  Future<ThoughtRecording>? _finalization;

  void Function(ThoughtRecording recording)? onAutoStopped;
  void Function(RecorderException error)? onAutoStopFailed;
  void Function(double db, bool hasSpeech)? onAmplitudeLevel;

  bool get isRecording => _currentPath != null;
  bool get isStarting => _starting;
  bool get isFinalizing => _finalizing;
  bool get hasDetectedSpeech => _silenceTracker.hasDetectedSpeech;

  void _markRecordingActive(bool active) {
    if (active == _recordingActivityCounted) return;
    _recordingActivityCounted = active;
    if (active) {
      VoicePlaybackService.beginRecordingActivity();
    } else {
      VoicePlaybackService.endRecordingActivity();
    }
  }

  Future<void> _closeRecorderStreams() async {
    final state = _stateSub;
    final amplitude = _amplitudeSub;
    _stateSub = null;
    _amplitudeSub = null;
    await Future.wait([
      cancelRecorderSubscription(state),
      cancelRecorderSubscription(amplitude),
    ]);
  }

  /// Các lỗi thu âm tạm thời / chưa cấp quyền micro không nên khóa người dùng sang STT trên máy.
  static bool shouldKeepServerVoice(RecorderException error) =>
      !error.countsAsFailure || error.errorCode == 'MIC_PERMISSION_DENIED';

  Future<bool> hasPermission() => _recorder.hasPermission();

  Future<void> start({Duration maxDuration = defaultMaxDuration}) async {
    if (_disposed) {
      throw const RecorderException('Bộ thu đã đóng.', countsAsFailure: false);
    }
    if (isRecording) return;
    if (_finalizing || _starting) {
      throw const RecorderException(
        'Micro đang bận, chạm lại sau một chút nhé.',
        countsAsFailure: false,
        errorCode: 'MIC_BUSY',
      );
    }
    _starting = true;
    final turn = ++_captureTurn;
    String? path;
    var nativeStarted = false;
    try {
      // Chờ hủy xong để lệnh cancel cũ không đóng lượt vừa mở trên cùng mic.
      final releasing = _cancellation;
      if (releasing != null) await releasing;
      if (VoicePlaybackService.hasAudibleOutput) {
        await VoicePlaybackService.stopAny();
      }
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.',
            countsAsFailure: false);
      }
      if (!await hasPermission().timeout(kVoicePermissionPromptTimeout)) {
        throw const RecorderException(
          'Chưa có quyền dùng micro.',
          countsAsFailure: false,
          errorCode: 'MIC_PERMISSION_DENIED',
        );
      }
      path = await _newRecordingPath();
      if (VoicePlaybackService.hasAudibleOutput && turn == _captureTurn) {
        await VoicePlaybackService.stopAny();
      }
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.',
            countsAsFailure: false);
      }
      _silenceTracker.reset();
      // Coi như đã bật trước khi chờ: nếu treo quá [startTimeout] thì nhánh
      // catch vẫn hủy bộ thu native, không để micro chạy ngầm.
      nativeStarted = true;
      _markRecordingActive(true);
      await _recorder
          .start(
            const RecordConfig(
              encoder: AudioEncoder.aacLc,
              sampleRate: 16000,
              numChannels: 1,
              bitRate: 64000,
              autoGain: true,
              echoCancel: true,
              noiseSuppress: true,
              audioInterruption: AudioInterruptionMode.pauseResume,
              androidConfig: AndroidRecordConfig(manageBluetooth: false),
            ),
            path: path,
          )
          .timeout(startTimeout);
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.',
            countsAsFailure: false);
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
        // Test fake chỉ giả lập start/stop không cài isRecording().
      }
      await _closeRecorderStreams();
      if (_disposed || turn != _captureTurn) {
        throw const RecorderException('Đã dừng thu âm.',
            countsAsFailure: false);
      }
      _currentPath = path;
      _startedAt = DateTime.now();
      try {
        _stateSub = _recorder.onStateChanged().listen(
          (state) {
            if ((state == RecordState.stop || state == RecordState.pause) &&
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
      final rawStream = _recorder.onAmplitudeChanged(amplitudeInterval);
      if (rawStream.isBroadcast) {
        _broadcastAmplitudeStream = rawStream;
      } else {
        // record-5.2.1 tạo mỗi lần gọi một wrapper _ControllerStream trỏ chung
        // StreamController single-subscription: không pause khi rảnh để tránh dồn
        // mẫu cũ của lượt 1 sang lượt 2.
        _broadcastAmplitudeStream ??= rawStream.asBroadcastStream();
      }
      final amplitudeStream = _broadcastAmplitudeStream!;
      _amplitudeSub = amplitudeStream.listen(
        (amp) {
          if (!isRecording || _finalizing || turn != _captureTurn) return;
          final now = DateTime.now();
          final shouldStopForSilence =
              _silenceTracker.onSample(amp.current, now);
          onAmplitudeLevel?.call(
              amp.current, _silenceTracker.hasDetectedSpeech);
          final elapsed =
              _startedAt == null ? Duration.zero : now.difference(_startedAt!);
          if (shouldStopForSilence || elapsed >= maxDuration) {
            unawaited(_autoStop());
          }
        },
        onError: (Object _, StackTrace __) {},
      );
      _maxDurationTimer = Timer(maxDuration, () => unawaited(_autoStop()));
    } catch (error) {
      final cleanup = _closeRecorderStreams();
      _maxDurationTimer?.cancel();
      _maxDurationTimer = null;
      _currentPath = null;
      _startedAt = null;
      _silenceTracker.reset();
      try {
        if (nativeStarted) await _cancelNative();
      } finally {
        _markRecordingActive(false);
        await cleanup;
        if (path != null) await _deleteIfExists(path);
      }
      throw error is RecorderException
          ? error
          : const RecorderException(
              'Chưa bắt đầu thu được.',
              errorCode: 'MIC_START_FAILED',
            );
    } finally {
      _starting = false;
    }
  }

  // Nút dừng và bộ phát hiện im lặng có thể chạy trong cùng một frame.
  // Cả hai phải chờ cùng một lần đóng tệp trên thiết bị.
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
    final cleanup = _closeRecorderStreams();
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
      return ThoughtRecording(path: path, duration: duration, sizeBytes: size);
    } catch (error) {
      if (error is! RecorderException) await _cancelNative();
      await _deleteIfExists(expectedPath);
      throw error is RecorderException
          ? error
          : const RecorderException(
              'Chưa lưu được tệp ghi âm.',
              errorCode: 'MIC_WRITE_FAILED',
            );
    } finally {
      _markRecordingActive(false);
      _finalizing = false;
      _silenceTracker.reset();
    }
  }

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
    _silenceTracker.reset();
    final cleanup = _closeRecorderStreams();
    if (path == null) return cleanup;
    try {
      await _cancelNative();
    } finally {
      _markRecordingActive(false);
      await cleanup;
      await _deleteIfExists(path);
    }
  }

  Future<void> _cancelNative() async {
    if (await cancelFailedRecording(_recorder) || _disposed) return;
    _recorder = AudioRecorder();
    _broadcastAmplitudeStream = null;
  }

  Future<void> deleteRecording(String path) => _deleteIfExists(path);

  Future<void> dispose() async {
    _disposed = true;
    await cancel();
    _broadcastAmplitudeStream = null;
    await _recorder.dispose();
  }

  Future<void> _autoStop() async {
    if (!isRecording || _finalizing) return;
    if (_silenceTracker.hasSamples && !_silenceTracker.hasDetectedSpeech) {
      // Bấm mic rồi không nói gì: bỏ bản thu, không gửi tệp im lặng đi nhận diện.
      // Máy không báo âm lượng (không có mẫu) thì vẫn gửi như cũ.
      final cancelling = cancel();
      final turn = _captureTurn;
      await cancelling;
      if (turn != _captureTurn) return;
      onAutoStopFailed?.call(const RecorderException(
        'Chưa nghe thấy bạn nói. Chạm mic để nói lại.',
        countsAsFailure: false,
        errorCode: 'MIC_NO_SPEECH',
      ));
      return;
    }
    final turn = _captureTurn;
    try {
      final recording = await stopAndFinalize();
      if (turn == _captureTurn && onAutoStopped != null) {
        onAutoStopped!(recording);
      } else {
        await deleteRecording(recording.path);
      }
    } on RecorderException catch (error) {
      if (turn == _captureTurn) onAutoStopFailed?.call(error);
    }
  }

  Future<String> _newRecordingPath() async {
    final tempDir = await _tempDirectoryProvider();
    final folder = Directory('${tempDir.path}/uf1_voice');
    await folder.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    return '${folder.path}/uf1_voice_$stamp.m4a';
  }

  Future<void> _deleteIfExists(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Không xóa được tệp tạm thì bỏ qua, không làm gãy luồng chính.
    }
  }

  /// Xóa các file ghi âm tạm trong `<temp>/uf1_voice/` cũ hơn [maxAge]
  /// (ví dụ do app bị tắt đột ngột trước khi UF4 kịp xử lý hoặc dọn dẹp).
  static Future<int> cleanupOrphanRecordings({
    Duration maxAge = const Duration(hours: 24),
    Directory? directoryOverride,
    DateTime? nowOverride,
  }) async {
    if (kIsWeb && directoryOverride == null) return 0;
    try {
      final Directory voiceDir;
      if (directoryOverride != null) {
        voiceDir = directoryOverride;
      } else {
        final tempDir = await getTemporaryDirectory();
        voiceDir = Directory('${tempDir.path}/uf1_voice');
      }
      if (!await voiceDir.exists()) return 0;

      final cutoff = (nowOverride ?? DateTime.now()).subtract(maxAge);
      var deleted = 0;
      await for (final entity in voiceDir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete();
            deleted += 1;
          }
        } on FileSystemException {
          // Bỏ qua file đang được giữ khóa hoặc vừa bị xóa.
        }
      }
      return deleted;
    } on MissingPluginException {
      return 0;
    } on FileSystemException {
      return 0;
    }
  }

  /// Xóa tệp ghi âm cục bộ nếu tồn tại (an toàn trên Web và thiết bị thật).
  static Future<void> deleteLocalAudioFile(String? path) async {
    if (kIsWeb || path == null || path.trim().isEmpty) return;
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Bỏ qua lỗi xóa file tạm để không làm gián đoạn luồng chính.
    }
  }
}

// speech_to_text giữ callback của lần initialize đầu tiên. Không giữ
// callback của màn đầu tiên khi người dùng đã chuyển sang màn khác.
class _SpeechChannel {
  OnDeviceSpeechService? current;
  Object? turn;
  bool pendingFinal = false;
  Future<void>? flushing;
  Future<bool>? initializing;

  void error(String message) => current?._recognitionFailed(message);
  void status(String value) {
    if (value == SpeechToText.doneStatus) {
      current?._recognitionDone();
    } else if (value == SpeechToText.notListeningStatus) {
      current?._recognitionStoppedListening();
    }
  }
}

/// Speech recognition handled by the browser or the device, with automatic
/// silence endpointing so recognition stops shortly after the user finishes
/// speaking (including web browsers that ignore native `pauseFor` in dictation).
///
/// #142: mọi bước có thể treo đều có giới hạn thời gian, để UI không kẹt ở
/// "Đang nghe…":
/// - bật mic (khởi tạo, lấy ngôn ngữ, `listen`) quá [startTimeout] → trả false;
/// - chưa nghe ra chữ nào sau [noSpeechTimeout] → tự dừng;
/// - chữ không đổi trong [silenceTimeout] → tự dừng;
/// - nghe quá [maxListen] → tự dừng (không tin hoàn toàn `listenFor` native);
/// - `stop()` native treo → hủy hẳn.
class OnDeviceSpeechService {
  OnDeviceSpeechService({
    SpeechToText? speech,
    this.silenceTimeout = kVoiceSilenceTimeout,
    this.noSpeechTimeout = kVoiceNoSpeechTimeout,
    this.startTimeout = kVoiceStartTimeout,
    this.permissionPromptTimeout = kVoicePermissionPromptTimeout,
    this.maxListen = const Duration(seconds: 45),
  }) : _speech = speech ?? SpeechToText();

  final SpeechToText _speech;
  final Duration silenceTimeout;
  final Duration noSpeechTimeout;
  final Duration startTimeout;
  final Duration permissionPromptTimeout;
  final Duration maxListen;

  late final _channel = _channels[_speech] ??= _SpeechChannel();
  bool _awaitingSpeechFinal = false;
  void Function(String words, bool isFinal)? _onWords;
  void Function(String)? _onError;
  void Function()? _onDone;
  Timer? _silenceTimer;
  Timer? _noSpeechTimer;
  Timer? _maxListenTimer;
  Timer? _postStopTimer;
  Completer<void>? _finalGraceCompleter;
  Future<void>? _finishing;
  bool _sessionActive = false;
  bool _doneFired = false;
  bool _disposed = false;
  bool _hasRecognizedSpeech = false;
  bool _speechActivityCounted = false;
  String _lastWords = '';

  /// Tăng mỗi lần bắt đầu / dừng: bước khởi động tới muộn của lượt cũ không
  /// được bật lại mic.
  int _generation = 0;

  static final _channels = Expando<_SpeechChannel>();
  bool get _ownsMic => identical(_channel.current, this);
  bool get isListening => _ownsMic && _speech.isListening;
  @visibleForTesting
  bool get hasRecognizedSpeech => _hasRecognizedSpeech;

  void _markSpeechActive(bool active) {
    if (active == _speechActivityCounted) return;
    _speechActivityCounted = active;
    if (active) {
      VoicePlaybackService.beginRecordingActivity();
    } else {
      VoicePlaybackService.endRecordingActivity();
    }
  }

  Duration get _graceDuration =>
      silenceTimeout < const Duration(seconds: 1) ||
              maxListen < const Duration(seconds: 1)
          ? const Duration(milliseconds: 10)
          : const Duration(milliseconds: 500);

  void _clearTimers() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _noSpeechTimer?.cancel();
    _noSpeechTimer = null;
    _maxListenTimer?.cancel();
    _maxListenTimer = null;
    _postStopTimer?.cancel();
    _postStopTimer = null;
  }

  void _resolveFinalGrace() {
    final c = _finalGraceCompleter;
    if (c != null && !c.isCompleted) c.complete();
  }

  void _notifyDoneOnce() {
    if (_doneFired) return;
    _doneFired = true;
    _sessionActive = false;
    _markSpeechActive(false);
    _clearTimers();
    _resolveFinalGrace();
    _onDone?.call();
  }

  /// Trả true nếu fallback sang `cancel()` (không nên chờ thêm `finalResult`).
  Future<bool> _stopNative() async {
    final owner = _channel.turn;
    _channel.pendingFinal = _channel.pendingFinal || _awaitingSpeechFinal;
    _awaitingSpeechFinal = false;
    try {
      await _speech.stop().timeout(const Duration(seconds: 1));
      return false;
    } catch (_) {
      try {
        if (_channel.turn != owner) return true;
        await _speech.cancel().timeout(const Duration(milliseconds: 500));
        if (_channel.turn == owner) _channel.pendingFinal = false;
      } catch (_) {}
      return true;
    }
  }

  /// Chạm dừng và tự dừng cùng chờ kết quả cuối có giới hạn thời gian.
  /// Không nâng bản chép tạm thành câu trả lời check-in.
  Future<void> finishListening() {
    final pending = _finishing;
    if (pending != null) return pending;
    if (!_sessionActive || !_ownsMic) return Future<void>.value();
    late final Future<void> finishing;
    finishing = _autoStop().whenComplete(() {
      if (identical(_finishing, finishing)) _finishing = null;
    });
    return _finishing = finishing;
  }

  Future<void> _autoStop() async {
    if (!_sessionActive || !_ownsMic) return;
    final generation = _generation;
    _sessionActive = false;
    _clearTimers();
    final waitGrace = _awaitingSpeechFinal;
    Completer<void>? graceWaiter;
    if (waitGrace) {
      graceWaiter = _finalGraceCompleter = Completer<void>();
    }
    var cancelledFallback = false;
    try {
      cancelledFallback = await _stopNative();
      if (_generation == generation) _markSpeechActive(false);
      if (!cancelledFallback &&
          graceWaiter != null &&
          !graceWaiter.isCompleted &&
          !_doneFired &&
          _generation == generation &&
          _ownsMic) {
        await graceWaiter.future.timeout(_graceDuration, onTimeout: () {});
      }
    } finally {
      if (identical(_finalGraceCompleter, graceWaiter)) {
        _finalGraceCompleter = null;
      }
      if (_generation == generation && _ownsMic) _notifyDoneOnce();
    }
  }

  void _recognitionStoppedListening() {
    // Trên một số máy, notListening tới trước khi Future listen hoàn tất.
    if (_doneFired || !_awaitingSpeechFinal) return;
    _postStopTimer?.cancel();
    final generation = _generation;
    _postStopTimer = Timer(_graceDuration, () {
      if (_generation == generation && _ownsMic && !_doneFired) {
        _recognitionDone();
      }
    });
  }

  void _handleSpeechResult(String words, bool isFinal) {
    final text = words.trim();
    if (text.isNotEmpty) {
      _hasRecognizedSpeech = true;
      _noSpeechTimer?.cancel();
      _noSpeechTimer = null;
    }
    if (isFinal) {
      _awaitingSpeechFinal = false;
      _channel.pendingFinal = false;
      _clearTimers();
      _sessionActive = false;
      _markSpeechActive(false);
      _doneFired = true;
      _resolveFinalGrace();
      // Nhả mic trước khi UI có thể phát giọng phản hồi ngay trong callback.
      _onWords?.call(words, true);
      return;
    }
    final generation = _generation;
    _onWords?.call(words, false);
    if (generation != _generation) return;
    // Chỉ đếm lại khi chữ thật sự đổi: có máy gửi lặp cùng một kết quả tạm
    // liên tục, nếu đếm lại mỗi lần thì không bao giờ đủ 4 giây im.
    if (text.isNotEmpty && text != _lastWords && _sessionActive) {
      _lastWords = text;
      _silenceTimer?.cancel();
      _silenceTimer = Timer(silenceTimeout, () => unawaited(finishListening()));
    }
  }

  @visibleForTesting
  void handleSpeechWordsForTest(String words, {bool isFinal = false}) {
    _handleSpeechResult(words, isFinal);
  }

  Future<bool> hasMicPermission() async {
    try {
      return await _speech.hasPermission;
    } catch (_) {
      return false;
    }
  }

  Future<void> requestAndroidPermission() async {
    if (_disposed ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      await _initialize().timeout(permissionPromptTimeout);
    } catch (error) {
      debugPrint('Could not initialize Android speech recognition: $error');
    }
  }

  void _recognitionFailed(String message) {
    if (!_awaitingSpeechFinal || _doneFired) return;
    _awaitingSpeechFinal = false;
    _clearTimers();
    _sessionActive = false;
    _markSpeechActive(false);
    _doneFired = true;
    _resolveFinalGrace();
    if (_ownsMic) {
      _channel.pendingFinal = true;
      unawaited(_flushCancelled());
    }
    _onError?.call(message);
  }

  void _recognitionDone() {
    final active = _awaitingSpeechFinal;
    _awaitingSpeechFinal = false;
    _channel.pendingFinal = false;
    if (active) _notifyDoneOnce();
  }

  Future<bool> _initialize() {
    final channel = _channel;
    final current = channel.initializing;
    if (current != null) return current;
    final pending = _speech.initialize(
      // Không để plugin tự nâng đoạn tạm thành lệnh cuối khi hết giờ.
      finalTimeout: Duration.zero,
      onError: (error) => channel.error(error.errorMsg),
      onStatus: channel.status,
    );
    channel.initializing = pending;
    return pending.whenComplete(() {
      if (identical(channel.initializing, pending)) channel.initializing = null;
    });
  }

  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
    void Function(double level)? onSoundLevel,
  }) async {
    // Ví dụ màn ghi chú vừa đóng trong khi đang đợi dừng giọng đọc.
    if (_disposed) return false;
    final previous = _channel.current;
    if (previous != null && previous._awaitingSpeechFinal) {
      previous._recognitionFailed('Lượt nghe đã được thay thế.');
      unawaited(previous.cancel());
    }
    previous?._markSpeechActive(false);
    _channel.current = this;
    final generation = ++_generation;
    _finishing = null;
    _clearTimers();
    _doneFired = false;
    _hasRecognizedSpeech = false;
    _sessionActive = false;
    _lastWords = '';
    _onWords = onWords;
    _onError = onError;
    _onDone = onDone;

    if (VoicePlaybackService.hasAudibleOutput) {
      await VoicePlaybackService.stopAny();
      if (_disposed || generation != _generation || !_ownsMic) return false;
    }

    // Lần đầu dùng, khởi tạo sẽ hiện hộp thoại xin quyền micro: cho người
    // dùng đủ thời gian bấm thay vì coi là treo.
    final granted = await hasMicPermission()
        .timeout(const Duration(seconds: 2), onTimeout: () => false);
    if (generation != _generation || !_ownsMic) return false;
    final limit = granted ? startTimeout : permissionPromptTimeout;
    final String? localeId;
    try {
      localeId = await _prepareAndListen(
        generation: generation,
        onSoundLevel: onSoundLevel,
        onError: onError,
      ).timeout(limit);
    } on TimeoutException {
      // Bật mic bị treo: bỏ lượt này, lần bấm sau khởi tạo lại từ đầu.
      if (generation != _generation || !_ownsMic) return false;
      _generation++;
      _channel.initializing = null;
      _doneFired = true;
      _clearTimers();
      _markSpeechActive(false);
      unawaited(_stopNative());
      return false;
    } catch (_) {
      if (generation != _generation || !_ownsMic) return false;
      if (!_doneFired) {
        _doneFired = true;
        _clearTimers();
        _markSpeechActive(false);
        if (_awaitingSpeechFinal) {
          _awaitingSpeechFinal = false;
          unawaited(_flushCancelled());
        }
        onError('Chưa bật được nhận diện giọng nói trên máy.');
      }
      return false;
    }
    if (localeId == null || generation != _generation || !_ownsMic) {
      return false;
    }
    if (_doneFired) return true;
    _sessionActive = true;
    if (_hasRecognizedSpeech) {
      _silenceTimer = Timer(silenceTimeout, () => unawaited(finishListening()));
    } else {
      _noSpeechTimer = Timer(noSpeechTimeout, () => unawaited(finishListening()));
    }
    _maxListenTimer = Timer(maxListen, () => unawaited(finishListening()));
    return true;
  }

  /// Trả localeId đã bật nghe, hoặc null nếu không bật được (đã báo lỗi).
  Future<String?> _prepareAndListen({
    required int generation,
    required void Function(String message) onError,
    void Function(double level)? onSoundLevel,
  }) async {
    if (!await _initialize()) return null;
    if (generation != _generation || !_ownsMic) return null;

    // speech_to_text replaces the native listener on listen(). Drain the
    // previous final result before installing a listener for this turn.
    if (_channel.pendingFinal || _channel.flushing != null) {
      await _flushCancelled();
      if (generation != _generation || !_ownsMic) return null;
    }

    // Android 13+: locales() chỉ liệt kê gói offline (và một số máy bị treo),
    // trong khi nhận diện online vi-VN vẫn chạy bình thường → luôn fallback về 'vi-VN'.
    var localeId = 'vi-VN';
    if (!kIsWeb) {
      List<LocaleName> locales = const <LocaleName>[];
      try {
        locales = await _speech.locales().timeout(const Duration(seconds: 2));
      } catch (_) {
        locales = const <LocaleName>[];
      }
      if (generation != _generation || !_ownsMic) return null;
      if (locales.isNotEmpty) {
        final vietnamese = locales.where(
          (locale) => locale.localeId.toLowerCase().startsWith('vi'),
        );
        if (vietnamese.isNotEmpty) {
          localeId = vietnamese.first.localeId;
        }
      }
    }

    if (VoicePlaybackService.hasAudibleOutput) {
      await VoicePlaybackService.stopAny();
      if (generation != _generation || !_ownsMic) return null;
    }
    final owner = Object();
    _channel.turn = owner;
    _awaitingSpeechFinal = true;
    _markSpeechActive(true);
    await _speech.listen(
      listenOptions: SpeechListenOptions(
        listenMode: ListenMode.dictation,
        partialResults: true,
        cancelOnError: false,
        localeId: localeId,
        // start() tự quản lý cả ba mốc: chưa có lời, ngừng nói và
        // thời lượng tối đa. Timer thứ hai của plugin có thể dừng lượt mới.
      ),
      onSoundLevelChange: onSoundLevel == null
          ? null
          : (level) {
              if (generation == _generation && _ownsMic) onSoundLevel(level);
            },
      onResult: (result) {
        if (generation != _generation || !_ownsMic || _doneFired) return;
        if (result.finalResult && result.recognizedWords.trim().isEmpty) {
          _recognitionFailed('Chưa nghe rõ. Bạn thử nói lại nhé.');
          return;
        }
        _handleSpeechResult(result.recognizedWords, result.finalResult);
      },
    );
    if (generation != _generation || !_ownsMic) {
      if (_channel.turn == owner) unawaited(_stopNative());
      return null;
    }
    return localeId;
  }

  Future<void> _flushCancelled() {
    return _channel.flushing ??= Future<void>.sync(_speech.cancel)
        .timeout(const Duration(seconds: 1))
        .catchError((_) {})
        .whenComplete(() {
      _channel.flushing = null;
      _channel.pendingFinal = false;
    });
  }

  Future<void> stop() {
    _generation++;
    _clearTimers();
    _sessionActive = false;
    _markSpeechActive(false);
    _doneFired = true;
    _resolveFinalGrace();
    if (!_ownsMic) return Future<void>.value();
    return _stopNative();
  }

  Future<void> cancel() {
    _generation++;
    _clearTimers();
    _sessionActive = false;
    _markSpeechActive(false);
    _doneFired = true;
    _awaitingSpeechFinal = false;
    _resolveFinalGrace();
    if (!_ownsMic) return Future<void>.value();
    _channel.current = null;
    _channel.turn = null;
    return _flushCancelled();
  }

  Future<void> dispose() {
    _disposed = true;
    return cancel();
  }
}

class VoiceTranscriptionService {
  VoiceTranscriptionService({ApiClient? api})
      : _api = api ?? ApiClient(),
        _isCheckIn = false;

  VoiceTranscriptionService.forCheckIn({ApiClient? api})
      : _api = api ?? ApiClient(),
        _isCheckIn = true;

  final ApiClient _api;
  final bool _isCheckIn;

  Future<VoiceTranscriptionResult> transcribeM4aWithMetadata(
    String path, {
    required String recordingId,
    String? thoughtId,
    CancelToken? cancelToken,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final device = prefs.getString('focus_device_id') ??
        ApiClient.newIdempotencyKey('device');
    await prefs.setString('focus_device_id', device);
    final purpose = thoughtId != null
        ? 'thought_to_draft'
        : _isCheckIn
            ? 'uf5_checkin'
            : 'uf1_input';
    final data = await _api.postData(
      '/voice/transcriptions',
      idempotencyKey: ApiClient.stableIdempotencyKey(
        'transcription',
        '$device:$purpose:$thoughtId:$recordingId',
      ),
      receiveTimeout: const Duration(seconds: 48),
      sendTimeout: const Duration(seconds: 45),
      cancelToken: cancelToken,
      data: FormData.fromMap({
        'purpose': purpose,
        'device_id': device,
        if (thoughtId != null) 'thought_id': thoughtId,
        'file': await MultipartFile.fromFile(
          path,
          filename: 'recording.m4a',
          contentType: DioMediaType('audio', 'mp4'),
        ),
      }),
    );
    final result = VoiceTranscriptionResult.fromJson(data);
    if (result.text.isEmpty) {
      throw const ApiException('Chưa nhận được giọng nói.');
    }
    return result;
  }

  Future<String> transcribeM4a(
    String path, {
    required String recordingId,
    String? thoughtId,
  }) async {
    final result = await transcribeM4aWithMetadata(
      path,
      recordingId: recordingId,
      thoughtId: thoughtId,
    );
    return result.text;
  }
}

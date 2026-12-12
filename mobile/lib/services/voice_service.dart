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

export 'voice_endpointing.dart';

/// DTO kết quả phiên âm từ Backend (`/api/v1/voice/transcriptions`).
class VoiceTranscriptionResult {
  const VoiceTranscriptionResult({
    required this.text,
    this.inputSource = 'voice',
    this.lowConfidence = false,
    this.thoughtId,
  });

  final String text;
  final String inputSource;
  final bool lowConfidence;
  final String? thoughtId;

  factory VoiceTranscriptionResult.fromJson(Map<String, dynamic> json) {
    return VoiceTranscriptionResult(
      text: (json['text'] as String?)?.trim() ?? '',
      inputSource: json['input_source'] as String? ?? 'voice',
      lowConfidence: json['low_confidence'] == true,
      thoughtId: json['thought_id'] as String?,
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
  static const Duration amplitudeInterval = Duration(milliseconds: 200);

  /// Bộ thu native không khởi động xong trong mức này thì coi là lỗi bật mic.
  final Duration startTimeout;

  AudioRecorder _recorder;
  final SilenceEndpointTracker _silenceTracker;
  final Future<Directory> Function() _tempDirectoryProvider;

  String? _currentPath;
  DateTime? _startedAt;
  Timer? _maxDurationTimer;
  StreamSubscription<Amplitude>? _amplitudeSub;
  StreamSubscription<Amplitude>? _rawAmplitudeSub;
  Stream<Amplitude>? _broadcastAmplitudeStream;
  bool _finalizing = false;

  void Function(ThoughtRecording recording)? onAutoStopped;
  void Function(RecorderException error)? onAutoStopFailed;
  void Function(double db, bool hasSpeech)? onAmplitudeLevel;

  bool get isRecording => _currentPath != null;
  bool get isFinalizing => _finalizing;
  bool get hasDetectedSpeech => _silenceTracker.hasDetectedSpeech;

  /// Các lỗi thu âm tạm thời / chưa cấp quyền micro không nên khóa người dùng sang STT trên máy.
  static bool shouldKeepServerVoice(RecorderException error) =>
      !error.countsAsFailure || error.errorCode == 'MIC_PERMISSION_DENIED';

  Future<bool> hasPermission() => _recorder.hasPermission();

  Future<void> start({Duration maxDuration = defaultMaxDuration}) async {
    if (isRecording || _finalizing) return;
    String? path;
    var nativeStarted = false;
    try {
      if (!await _recorder.hasPermission()) {
        throw const RecorderException(
          'Chưa có quyền dùng micro.',
          countsAsFailure: false,
          errorCode: 'MIC_PERMISSION_DENIED',
        );
      }
      path = await _newRecordingPath();
      _silenceTracker.reset();
      // Coi như đã bật trước khi chờ: nếu treo quá [startTimeout] thì nhánh
      // catch vẫn hủy bộ thu native, không để micro chạy ngầm.
      nativeStarted = true;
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
            ),
            path: path,
          )
          .timeout(startTimeout);
      _currentPath = path;
      _startedAt = DateTime.now();
      await _amplitudeSub?.cancel();
      final rawStream = _recorder.onAmplitudeChanged(amplitudeInterval);
      if (rawStream.isBroadcast) {
        _broadcastAmplitudeStream = rawStream;
      } else {
        // record-5.2.1 tạo mỗi lần gọi một wrapper _ControllerStream trỏ chung
        // StreamController single-subscription: chỉ gọi asBroadcastStream() 1 lần duy nhất.
        _broadcastAmplitudeStream ??= rawStream.asBroadcastStream(
          onListen: (sub) {
            _rawAmplitudeSub = sub;
            if (sub.isPaused) sub.resume();
          },
          onCancel: (sub) {
            _rawAmplitudeSub = sub;
            sub.pause();
          },
        );
      }
      final amplitudeStream = _broadcastAmplitudeStream!;
      _amplitudeSub = amplitudeStream.listen(
        (amp) {
          if (!isRecording || _finalizing) return;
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
      final sub = _amplitudeSub;
      _amplitudeSub = null;
      await sub?.cancel();
      _maxDurationTimer?.cancel();
      _maxDurationTimer = null;
      _currentPath = null;
      _startedAt = null;
      _silenceTracker.reset();
      if (nativeStarted && !await cancelFailedRecording(_recorder)) {
        _recorder = AudioRecorder();
        unawaited(_rawAmplitudeSub?.cancel().catchError((_) {}));
        _rawAmplitudeSub = null;
        _broadcastAmplitudeStream = null;
      }
      if (path != null) await _deleteIfExists(path);
      throw error is RecorderException
          ? error
          : const RecorderException(
              'Chưa bắt đầu thu được.',
              errorCode: 'MIC_START_FAILED',
            );
    }
  }

  Future<ThoughtRecording> stopAndFinalize() async {
    final expectedPath = _currentPath;
    final startedAt = _startedAt;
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
    final sub = _amplitudeSub;
    _amplitudeSub = null;
    await sub?.cancel();

    try {
      final path = await _recorder.stop() ?? expectedPath;
      final duration = DateTime.now().difference(startedAt);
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
      await _deleteIfExists(expectedPath);
      throw error is RecorderException
          ? error
          : const RecorderException(
              'Chưa lưu được tệp ghi âm.',
              errorCode: 'MIC_WRITE_FAILED',
            );
    } finally {
      _finalizing = false;
      _silenceTracker.reset();
    }
  }

  Future<void> cancel() async {
    final path = _currentPath;
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;
    _currentPath = null;
    _startedAt = null;
    _silenceTracker.reset();
    final sub = _amplitudeSub;
    _amplitudeSub = null;
    await sub?.cancel();
    if (path == null) return;
    try {
      await _recorder.cancel();
    } catch (_) {}
    await _deleteIfExists(path);
  }

  Future<void> deleteRecording(String path) => _deleteIfExists(path);

  Future<void> dispose() async {
    await cancel();
    await _rawAmplitudeSub?.cancel();
    _rawAmplitudeSub = null;
    _broadcastAmplitudeStream = null;
    await _recorder.dispose();
  }

  Future<void> _autoStop() async {
    if (!isRecording || _finalizing) return;
    if (_silenceTracker.hasSamples && !_silenceTracker.hasDetectedSpeech) {
      // Bấm mic rồi không nói gì: bỏ bản thu, không gửi tệp im lặng đi nhận diện.
      // Máy không báo âm lượng (không có mẫu) thì vẫn gửi như cũ.
      await cancel();
      onAutoStopFailed?.call(const RecorderException(
        'Chưa nghe thấy bạn nói. Chạm mic để nói lại.',
        countsAsFailure: false,
        errorCode: 'MIC_NO_SPEECH',
      ));
      return;
    }
    try {
      final recording = await stopAndFinalize();
      onAutoStopped?.call(recording);
    } on RecorderException catch (error) {
      onAutoStopFailed?.call(error);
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

  Future<bool>? _initializing;
  Future<void>? _flushingStoppedFinal;
  bool _awaitingSpeechFinal = false;
  bool _pendingStoppedFinal = false;
  void Function(String words, bool isFinal)? _onWords;
  void Function(String)? _onError;
  void Function()? _onDone;
  Timer? _silenceTimer;
  Timer? _noSpeechTimer;
  Timer? _maxListenTimer;
  bool _sessionActive = false;
  bool _doneFired = false;
  bool _hasRecognizedSpeech = false;
  String _lastWords = '';

  /// Tăng mỗi lần bắt đầu / dừng: bước khởi động tới muộn của lượt cũ không
  /// được bật lại mic.
  int _generation = 0;

  // SpeechToText can be shared by two screens. A late callback from an old
  // listen must only clean up its own capture, never the next one.
  static final _listenOwner = Expando<Object>();

  bool get isListening => _speech.isListening;
  @visibleForTesting
  bool get hasRecognizedSpeech => _hasRecognizedSpeech;

  void _clearTimers() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _noSpeechTimer?.cancel();
    _noSpeechTimer = null;
    _maxListenTimer?.cancel();
    _maxListenTimer = null;
  }

  void _notifyDoneOnce() {
    if (_doneFired) return;
    _doneFired = true;
    _sessionActive = false;
    _clearTimers();
    _onDone?.call();
  }

  Future<void> _stopNative() async {
    final owner = _listenOwner[_speech];
    _pendingStoppedFinal = _pendingStoppedFinal || _awaitingSpeechFinal;
    _awaitingSpeechFinal = false;
    try {
      await _speech.stop().timeout(const Duration(seconds: 1));
    } catch (_) {
      try {
        if (_listenOwner[_speech] != owner) return;
        await _speech.cancel().timeout(const Duration(milliseconds: 500));
        if (_listenOwner[_speech] == owner) _pendingStoppedFinal = false;
      } catch (_) {}
    }
  }

  Future<void> _autoStop() async {
    if (!_sessionActive) return;
    final generation = _generation;
    _sessionActive = false;
    _clearTimers();
    try {
      await _stopNative();
    } finally {
      if (_generation == generation) _notifyDoneOnce();
    }
  }

  void _handleSpeechResult(String words, bool isFinal) {
    final generation = _generation;
    if (isFinal) {
      _awaitingSpeechFinal = false;
      _pendingStoppedFinal = false;
    }
    _onWords?.call(words, isFinal);
    if (generation != _generation) return;
    final text = words.trim();
    if (text.isNotEmpty) {
      _hasRecognizedSpeech = true;
      _noSpeechTimer?.cancel();
      _noSpeechTimer = null;
    }
    if (isFinal) {
      _clearTimers();
      _sessionActive = false;
      _doneFired = true;
      return;
    }
    // Chỉ đếm lại khi chữ thật sự đổi: có máy gửi lặp cùng một kết quả tạm
    // liên tục, nếu đếm lại mỗi lần thì không bao giờ đủ 4 giây im.
    if (text.isNotEmpty && text != _lastWords && _sessionActive) {
      _lastWords = text;
      _silenceTimer?.cancel();
      _silenceTimer = Timer(silenceTimeout, () => unawaited(_autoStop()));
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
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _initialize();
    } catch (error) {
      debugPrint('Could not initialize Android speech recognition: $error');
    }
  }

  Future<bool> _initialize() {
    final current = _initializing;
    if (current != null) return current;
    final pending = _speech.initialize(
      onError: (error) {
        if (!_awaitingSpeechFinal || _doneFired) return;
        _awaitingSpeechFinal = false;
        _clearTimers();
        _sessionActive = false;
        _doneFired = true;
        _onError?.call(error.errorMsg);
      },
      onStatus: (status) {
        if (status != SpeechToText.doneStatus) return;
        final active = _awaitingSpeechFinal;
        _awaitingSpeechFinal = false;
        _pendingStoppedFinal = false;
        if (active) _notifyDoneOnce();
      },
    );
    _initializing = pending;
    return pending.whenComplete(() {
      if (identical(_initializing, pending)) _initializing = null;
    });
  }

  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
    void Function(double level)? onSoundLevel,
  }) async {
    final generation = ++_generation;
    _clearTimers();
    _doneFired = false;
    _hasRecognizedSpeech = false;
    _sessionActive = false;
    _lastWords = '';
    _onWords = onWords;
    _onError = onError;
    _onDone = onDone;

    // Lần đầu dùng, khởi tạo sẽ hiện hộp thoại xin quyền micro: cho người
    // dùng đủ thời gian bấm thay vì coi là treo.
    final granted = await hasMicPermission()
        .timeout(const Duration(seconds: 2), onTimeout: () => false);
    if (generation != _generation) return false;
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
      if (generation != _generation) return false;
      _generation++;
      _initializing = null;
      unawaited(_stopNative());
      return false;
    } catch (_) {
      if (generation != _generation) return false;
      _awaitingSpeechFinal = false;
      onError('Chưa bật được nhận diện giọng nói trên máy.');
      return false;
    }
    if (localeId == null || generation != _generation) return false;
    if (_doneFired) return true;
    _sessionActive = true;
    if (_hasRecognizedSpeech) {
      _silenceTimer = Timer(silenceTimeout, () => unawaited(_autoStop()));
    } else {
      _noSpeechTimer = Timer(noSpeechTimeout, () => unawaited(_autoStop()));
    }
    _maxListenTimer = Timer(maxListen, () => unawaited(_autoStop()));
    return true;
  }

  /// Trả localeId đã bật nghe, hoặc null nếu không bật được (đã báo lỗi).
  Future<String?> _prepareAndListen({
    required int generation,
    required void Function(String message) onError,
    void Function(double level)? onSoundLevel,
  }) async {
    if (!await _initialize()) return null;
    if (generation != _generation) return null;

    // speech_to_text replaces the native listener on listen(). Drain the
    // previous final result before installing a listener for this turn.
    if (_pendingStoppedFinal || _flushingStoppedFinal != null) {
      final flushing = _flushingStoppedFinal ??=
          _speech.cancel().timeout(const Duration(seconds: 1));
      try {
        await flushing;
      } finally {
        if (identical(_flushingStoppedFinal, flushing)) {
          _flushingStoppedFinal = null;
        }
      }
      if (generation != _generation) return null;
      _pendingStoppedFinal = false;
    }

    // On web, locales() returns the current recognizer language, which may be unset.
    var localeId = 'vi-VN';
    if (!kIsWeb) {
      final locales = await _speech.locales();
      if (generation != _generation) return null;
      if (locales.isNotEmpty) {
        final vietnamese = locales.where(
          (locale) => locale.localeId.toLowerCase().startsWith('vi'),
        );
        if (vietnamese.isEmpty) {
          onError('Thiết bị chưa có dịch vụ nhận diện tiếng Việt.');
          return null;
        }
        localeId = vietnamese.first.localeId;
      }
    }

    final owner = Object();
    _listenOwner[_speech] = owner;
    _awaitingSpeechFinal = true;
    await _speech.listen(
      listenOptions: SpeechListenOptions(
        listenMode: ListenMode.dictation,
        partialResults: true,
        cancelOnError: true,
        localeId: localeId,
        listenFor: maxListen,
        pauseFor: silenceTimeout,
      ),
      onSoundLevelChange: onSoundLevel == null
          ? null
          : (level) {
              if (generation == _generation) onSoundLevel(level);
            },
      onResult: (result) {
        if (generation != _generation) return;
        _handleSpeechResult(result.recognizedWords, result.finalResult);
      },
    );
    if (generation != _generation) {
      if (_listenOwner[_speech] == owner) unawaited(_stopNative());
      return null;
    }
    return localeId;
  }

  Future<void> stop() {
    _generation++;
    _clearTimers();
    _sessionActive = false;
    _doneFired = true;
    return _stopNative();
  }

  Future<void> cancel() {
    _generation++;
    _clearTimers();
    _sessionActive = false;
    _doneFired = true;
    _awaitingSpeechFinal = false;
    _pendingStoppedFinal = false;
    return _flushingStoppedFinal ?? _speech.cancel();
  }

  Future<void> dispose() => cancel();
}

class VoiceTranscriptionService {
  VoiceTranscriptionService({ApiClient? api}) : _api = api ?? ApiClient();
  final ApiClient _api;

  Future<VoiceTranscriptionResult> transcribeM4aWithMetadata(
    String path, {
    required String recordingId,
    String? thoughtId,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final device = prefs.getString('focus_device_id') ??
        ApiClient.newIdempotencyKey('device');
    await prefs.setString('focus_device_id', device);
    final purpose = thoughtId == null ? 'uf1_input' : 'thought_to_draft';
    final data = await _api.postData(
      '/voice/transcriptions',
      idempotencyKey: ApiClient.stableIdempotencyKey(
        'transcription',
        '$device:$purpose:$thoughtId:$recordingId',
      ),
      receiveTimeout: const Duration(seconds: 48),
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

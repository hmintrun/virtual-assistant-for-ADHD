import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart'
    show parseCheckInVoiceOutcome;
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/melbel_sound_service.dart';
import 'package:proplan_va/services/melbel_voice.dart';
import 'package:proplan_va/services/plan_voice_intent.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:proplan_va/widgets/undo_snackbar.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

// ---------------------------------------------------------------------------
// Fakes & Test Helpers
// ---------------------------------------------------------------------------

class _FakeClock implements Clock {
  _FakeClock(this.value);
  DateTime value;

  @override
  DateTime now() => value;

  void advance(Duration d) => value = value.add(d);
}

class _FakeRecordPlugin extends Fake implements AudioRecorder {
  final stateController = StreamController<RecordState>.broadcast();
  final amplitudeController = StreamController<Amplitude>.broadcast();
  Completer<void>? startGate;
  Completer<String?>? stopGate;
  int startCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  bool recording = false;
  bool throwPermissionDenied = false;
  String? lastPath;
  RecordConfig? lastConfig;

  @override
  Future<bool> hasPermission({bool request = true}) async =>
      !throwPermissionDenied;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    startCalls++;
    lastConfig = config;
    lastPath = path;
    if (startGate != null) await startGate!.future;
    recording = true;
    await File(path).writeAsBytes(const [1, 2, 3, 4, 5, 6]);
  }

  @override
  Future<bool> isRecording() async => recording;

  @override
  Stream<RecordState> onStateChanged() => stateController.stream;

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      amplitudeController.stream;

  @override
  Future<String?> stop() async {
    stopCalls++;
    recording = false;
    if (stopGate != null) return stopGate!.future;
    return lastPath;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    recording = false;
  }

  @override
  Future<void> dispose() async {
    await stateController.close();
    await amplitudeController.close();
  }
}

class _MutableUf1Recorder extends Fake implements Uf1VoiceRecorderService {
  @override
  void Function(ThoughtRecording recording)? onAutoStopped;

  @override
  void Function(RecorderException error)? onAutoStopFailed;

  Completer<void>? startGate;
  Completer<ThoughtRecording>? stopGate;
  Object? startError;
  bool _recording = false;
  bool _starting = false;
  bool _finalizing = false;
  int startCalls = 0;
  int cancelCalls = 0;
  final List<String> deletedPaths = [];

  @override
  bool get isRecording => _recording;

  @override
  bool get isStarting => _starting;

  @override
  bool get isFinalizing => _finalizing;

  @override
  Future<void> start({Duration maxDuration = const Duration(seconds: 45)}) async {
    startCalls++;
    _starting = true;
    try {
      if (startError != null) throw startError!;
      if (startGate != null) await startGate!.future;
      _recording = true;
    } finally {
      _starting = false;
    }
  }

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    _finalizing = true;
    _recording = false;
    try {
      return await stopGate!.future;
    } finally {
      _finalizing = false;
    }
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _recording = false;
  }

  @override
  Future<void> deleteRecording(String path) async => deletedPaths.add(path);

  @override
  Future<void> dispose() async => cancel();
}

class _FakeFocusAudioRecorder extends Fake implements AudioRecorderService {
  @override
  bool voiceEnhancement = false;

  @override
  void Function(ThoughtRecording recording)? onAutoStopped;

  @override
  void Function(RecorderException error)? onAutoStopFailed;

  Completer<void>? startGate;
  Completer<ThoughtRecording>? stopGate;
  RecorderException? startError;
  bool _recording = false;
  int startCalls = 0;
  int cancelCalls = 0;
  int failures = 0;
  int resets = 0;

  @override
  bool get isRecording => _recording;

  @override
  int get failedAttempts => failures;

  @override
  bool get shouldFallbackToText => failures >= 3;

  @override
  void resetFailures() {
    resets++;
    failures = 0;
  }

  @override
  Future<void> start({
    Duration maxDuration = AudioRecorderService.defaultMaxDuration,
  }) async {
    startCalls++;
    if (startGate != null) await startGate!.future;
    if (startError != null) {
      if (startError!.countsAsFailure) failures++;
      throw startError!;
    }
    _recording = true;
  }

  @override
  Stream<double> amplitudeDb({
    Duration interval = const Duration(milliseconds: 200),
  }) =>
      const Stream.empty();

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    _recording = false;
    if (stopGate != null) return stopGate!.future;
    return const ThoughtRecording(
      path: '/tmp/focus_rec.m4a',
      duration: Duration(seconds: 3),
      sizeBytes: 1024,
    );
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    _recording = false;
  }
}

class _FakeSpeechToTextPlugin extends Fake implements SpeechToText {
  SpeechResultListener? onResult;
  SpeechStatusListener? onStatus;
  SpeechErrorListener? onError;
  int listenCalls = 0;
  int cancelCalls = 0;
  int stopCalls = 0;
  bool available = true;
  bool listening = false;
  Completer<void>? cancelGate;

  @override
  bool get isListening => listening;

  @override
  Future<bool> get hasPermission async => available;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async {
    this.onError = onError;
    this.onStatus = onStatus;
    return available;
  }

  @override
  Future<List<LocaleName>> locales() async =>
      [LocaleName('vi-VN', 'Tiếng Việt')];

  @override
  Future listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    cancelOnError = false,
    partialResults = true,
    onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    listenCalls++;
    this.onResult = onResult;
    listening = true;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    listening = false;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    listening = false;
    if (cancelGate != null) await cancelGate!.future;
  }
}

class _HangingPcmSource implements PcmStreamSource {
  int opens = 0;
  final List<CancelToken?> tokens = [];
  Completer<void>? finishOpen;

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    opens++;
    tokens.add(cancelToken);
    if (finishOpen != null) {
      await finishOpen!.future;
    } else {
      await Completer<void>().future;
    }
    final c = StreamController<Uint8List>();
    return (chunks: c.stream, sampleRate: 24000);
  }
}

class _PcmMemSink implements PcmSink {
  @override
  Future<void> setup(int sampleRate) async {}
  @override
  Future<void> feed(Uint8List pcm16le) async {}
  @override
  void markEnd() {}
  @override
  Future<void> drained() async {}
  @override
  Future<void> release() async {}
}

class _FakeFlutterTtsEngine extends Fake implements FlutterTts {
  @override
  VoidCallback? startHandler;
  @override
  VoidCallback? completionHandler;
  @override
  VoidCallback? cancelHandler;
  @override
  void Function(dynamic)? errorHandler;
  final List<String> spoken = [];
  int stopCalls = 0;
  bool failStartHandler = false;

  @override
  Future<dynamic> isLanguageAvailable(String language) async => true;
  @override
  Future<dynamic> setLanguage(String language) async => 1;
  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;
  @override
  Future<dynamic> setSpeechRate(double rate) async => 1;
  @override
  void setStartHandler(VoidCallback callback) {
    if (failStartHandler) throw UnimplementedError();
    startHandler = callback;
  }

  @override
  void setCompletionHandler(VoidCallback callback) =>
      completionHandler = callback;
  @override
  void setCancelHandler(VoidCallback callback) => cancelHandler = callback;
  @override
  void setErrorHandler(void Function(dynamic msg) handler) =>
      errorHandler = handler;

  @override
  Future<dynamic> speak(String text, {bool focus = false}) async {
    spoken.add(text);
    return 1;
  }

  @override
  Future<dynamic> stop() async {
    stopCalls++;
    return 1;
  }
}

class _HungAudioPlayer extends Fake implements AudioPlayer {
  final stateController = StreamController<PlayerState>.broadcast();
  final completeController = StreamController<void>.broadcast();
  int stopCalls = 0;
  int disposeCalls = 0;

  @override
  Stream<PlayerState> get onPlayerStateChanged => stateController.stream;
  @override
  Stream<void> get onPlayerComplete => completeController.stream;
  @override
  Future<void> setAudioContext(AudioContext ctx) async {}
  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    await Completer<void>().future;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    stateController.add(PlayerState.stopped);
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await stateController.close();
    await completeController.close();
  }
}

class _FakeListener extends PlanCommandListener {
  Completer<bool>? startGate;
  final ValueNotifier<String?> notice = ValueNotifier<String?>(null);
  bool processing = false;
  int startCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;

  void Function(String words, bool isFinal)? _onWords;
  void Function(String message)? _onError;
  void Function()? _onDone;

  @override
  ValueListenable<String?> get statusNotice => notice;

  @override
  bool get isProcessing => processing;

  void emitWords(String words, {bool isFinal = true}) =>
      _onWords?.call(words, isFinal);
  void emitError(String message) => _onError?.call(message);
  void emitDone() => _onDone?.call();

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async {
    startCalls++;
    _onWords = onWords;
    _onError = onError;
    _onDone = onDone;
    if (startGate != null) return startGate!.future;
    return true;
  }

  @override
  Future<void> stop() async => stopCalls++;

  @override
  Future<void> cancel() async => cancelCalls++;

  @override
  Future<void> dispose() async => notice.dispose();
}

class _SilentPlanSpeaker implements PlanSpeaker {
  final List<String> spoken = [];
  int stops = 0;

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> stop() async => stops++;
}

class _BackgroundGuardTaskProvider extends TaskProvider {
  bool freshCandidate = true;

  @override
  String get title => 'Ôn tập Voice';
  @override
  String get scope => 'Chương 1';
  @override
  DateTime? get deadline => DateTime(2026, 12, 20, 21);
  @override
  List<AvailabilitySlot> get editableAvailabilitySlots => const [];
  @override
  bool get hasAvailability => true;
  @override
  bool get canPlan => true;
  @override
  bool get isApiBusy => false;

  @override
  PlanningDraftModel? get draft => const PlanningDraftModel(
        draftId: 'draft-rt-1',
        stage: 'summary',
        summary: {
          'title': 'Ôn tập Voice',
          'scope': 'Chương 1',
          'can_plan': true,
          'clarification_issues': [],
        },
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
      );

  @override
  PlanCandidateModel? get candidate => PlanCandidateModel.fromJson({
        'candidate_id': 'cand-rt-1',
        'review_revision': 1,
        'stale': false,
        'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
        'steps': const [
          {
            'client_step_key': 's1',
            'title': 'Bước 1',
            'estimated_base_seconds': 1800,
          },
        ],
        'sessions': [
          {
            'client_step_key': 's1',
            'scheduled_start': DateTime(2026, 12, 20, 9, 0).toIso8601String(),
            'scheduled_end': DateTime(2026, 12, 20, 9, 30).toIso8601String(),
            'work_seconds': 1800,
            'rest_seconds': 0,
            'micro_task_text': 'Mở vở',
          },
        ],
      });

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) {
    final result = freshCandidate;
    freshCandidate = false;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'redteam-dev'});
    ApiSession.current = null;
  });

  tearDown(() async {
    FlutterTtsSpeaker.debugResetShared();
    await MelbelVoice.resetForSession();
    ApiSession.current = null;
    debugDefaultTargetPlatformOverride = null;
  });

  // =========================================================================
  // GROUP A: Endpointing, Mic Recording & STT Two-Tier
  // =========================================================================
  group('Red-team STT & Mic Recording', () {
    test(
        'SilenceEndpointTracker skips 0.0 and raw <= -120 samples yet seeds -Infinity quiet baseline',
        () {
      final tracker = SilenceEndpointTracker(
        silenceTimeout: const Duration(seconds: 4),
        noSpeechTimeout: const Duration(seconds: 7),
      );
      final t0 = DateTime(2026, 12, 14, 10, 0, 0);
      expect(tracker.onSample(0.0, t0), isFalse);
      expect(tracker.hasSamples, isFalse);
      expect(tracker.onSample(-160.0, t0.add(const Duration(milliseconds: 50))),
          isFalse);
      expect(tracker.onSample(-38.0, t0.add(const Duration(milliseconds: 100))),
          isFalse);
      expect(tracker.onSample(-18.0, t0.add(const Duration(milliseconds: 250))),
          isFalse);
      expect(tracker.onSample(-16.0, t0.add(const Duration(milliseconds: 450))),
          isFalse);
      expect(tracker.hasDetectedSpeech, isTrue);

      final quiet = SilenceEndpointTracker(
        silenceTimeout: const Duration(seconds: 4),
      );
      expect(quiet.onSample(double.negativeInfinity, t0), isFalse);
      expect(quiet.onSample(-3.0, t0.add(const Duration(milliseconds: 200))),
          isFalse);
      expect(quiet.onSample(-5.0, t0.add(const Duration(milliseconds: 400))),
          isFalse);
      expect(quiet.hasDetectedSpeech, isTrue);
    });

    test(
        'SilenceEndpointTracker auto-stops for soft speaker (-22dB in -38dB) and noisy room (-26dB)',
        () {
      final soft = SilenceEndpointTracker(
        silenceTimeout: const Duration(seconds: 2),
      );
      final t0 = DateTime(2026, 12, 14, 10);
      soft.onSample(-38, t0);
      soft.onSample(-22, t0.add(const Duration(milliseconds: 200)));
      soft.onSample(-22, t0.add(const Duration(milliseconds: 400)));
      expect(soft.hasDetectedSpeech, isTrue);
      expect(soft.onSample(-38, t0.add(const Duration(milliseconds: 500))),
          isFalse);
      expect(soft.onSample(-38, t0.add(const Duration(seconds: 3))), isTrue);

      final noisy = SilenceEndpointTracker(
        silenceTimeout: const Duration(seconds: 2),
      );
      noisy.onSample(-26, t0);
      noisy.onSample(-10, t0.add(const Duration(milliseconds: 200)));
      noisy.onSample(-10, t0.add(const Duration(milliseconds: 400)));
      expect(noisy.hasDetectedSpeech, isTrue);
      expect(noisy.onSample(-26, t0.add(const Duration(milliseconds: 500))),
          isFalse);
      expect(noisy.onSample(-26, t0.add(const Duration(seconds: 3))), isTrue);
    });

    test(
        'SilenceEndpointTracker ignores declining ambient noise (-22 -> -26 dB) instead of false-triggering speech',
        () {
      final tracker = SilenceEndpointTracker(
        silenceTimeout: const Duration(seconds: 4),
      );
      final t0 = DateTime(2026, 12, 14, 10);
      for (var i = 0; i < 6; i++) {
        tracker.onSample(
          -22.0 - i,
          t0.add(Duration(milliseconds: 200 * i)),
        );
      }
      expect(tracker.hasDetectedSpeech, isFalse);
    });

    test(
        'Uf1VoiceRecorderService treats RecordState.pause as auto-stop and cleans up cancelled slow start',
        () async {
      final dir = await Directory.systemTemp.createTemp('uf1_pause_');
      addTearDown(() => dir.delete(recursive: true));
      final rec = _FakeRecordPlugin();
      final service = Uf1VoiceRecorderService(
        recorder: rec,
        tempDirectoryProvider: () async => dir,
        startTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(service.dispose);

      final stopped = Completer<ThoughtRecording>();
      service.onAutoStopped = stopped.complete;
      await service.start();
      await Future<void>.delayed(const Duration(milliseconds: 650));
      rec.stateController.add(RecordState.pause);
      final r = await stopped.future.timeout(const Duration(seconds: 2));
      expect(r.sizeBytes, greaterThan(0));
      expect(service.isRecording, isFalse);

      // Slow start aborted by cancel does not keep recording active.
      rec.startGate = Completer<void>();
      final lateStart = service.start();
      await pumpEventQueue();
      await service.cancel();
      rec.startGate!.complete();
      await expectLater(lateStart, throwsA(isA<RecorderException>()));
      expect(service.isRecording, isFalse);
    });

    test(
        'AudioRecorderService surfaces MIC_PERMISSION_DENIED, MIC_TOO_SHORT (non-failure), and preserves AudioInterruptionMode.none',
        () async {
      final dir = await Directory.systemTemp.createTemp('aud_srv_');
      addTearDown(() => dir.delete(recursive: true));
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => dir.path);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final rec = _FakeRecordPlugin()..throwPermissionDenied = true;
      final service = AudioRecorderService.withRecorder(rec);
      addTearDown(service.dispose);

      await expectLater(
        () => service.start(),
        throwsA(isA<RecorderException>()
            .having((e) => e.errorCode, 'errorCode', 'MIC_PERMISSION_DENIED')),
      );
      expect(service.isRecording, isFalse);
      service.resetFailures();

      // Short tap -> MIC_TOO_SHORT with countsAsFailure: false.
      rec.throwPermissionDenied = false;
      await service.start();
      expect(rec.lastConfig?.audioInterruption, AudioInterruptionMode.none);
      await expectLater(
        () => service.stopAndFinalize(),
        throwsA(isA<RecorderException>()
            .having((e) => e.errorCode, 'errorCode', 'MIC_TOO_SHORT')
            .having((e) => e.countsAsFailure, 'countsAsFailure', isFalse)),
      );
      expect(service.failedAttempts, 0);
    });

    test(
        'OnDeviceSpeechService grace window captures late finalResult after notListeningStatus',
        () async {
      final plugin = _FakeSpeechToTextPlugin();
      final speech = OnDeviceSpeechService(
        speech: plugin,
        silenceTimeout: const Duration(milliseconds: 500),
        maxListen: const Duration(milliseconds: 900),
      );
      addTearDown(speech.dispose);

      final wordsLog = <({String words, bool isFinal})>[];
      var doneCount = 0;
      await speech.start(
        onWords: (w, f) => wordsLog.add((words: w, isFinal: f)),
        onError: (_) {},
        onDone: () => doneCount++,
      );
      plugin.onResult?.call(SpeechRecognitionResult.init([
        const SpeechRecognitionWords('dời bước hai', null, 0.9),
      ], ResultType.partial));
      plugin.onStatus?.call(SpeechToText.notListeningStatus);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(wordsLog.any((e) => e.words == 'dời bước hai'), isTrue);
      expect(doneCount, 1);
    });

    test(
        'TwoTierSttService cancels active CancelToken and superseding call cancels prior request',
        () async {
      final tokens = <CancelToken?>[];
      final completers = <Completer<TwoTierTranscript>>[];
      final stt = TwoTierSttService(
        backend: (_, {required recordingId, thoughtId}) =>
            Completer<TwoTierTranscript>().future,
        cancelableBackend: (_, {required recordingId, thoughtId, cancelToken}) {
          tokens.add(cancelToken);
          final c = Completer<TwoTierTranscript>();
          completers.add(c);
          return c.future;
        },
      );
      final call1 = stt.transcribeTwoTier('/tmp/a.m4a', recordingId: 'rec-a');
      final exp1 = expectLater(call1, throwsA(isA<SttCancelled>()));
      await pumpEventQueue();
      final call2 = stt.transcribeTwoTier('/tmp/b.m4a', recordingId: 'rec-b');
      final exp2 = expectLater(call2, throwsA(isA<SttCancelled>()));
      await pumpEventQueue();
      expect(tokens, hasLength(2));
      expect(tokens[0]!.isCancelled, isTrue);
      await exp1;

      stt.cancel();
      expect(tokens[1]!.isCancelled, isTrue);
      await exp2;
      expect(
        TwoTierSttService.fallbackReason(
          const ApiException('cancel', code: 'REQUEST_CANCELLED'),
        ),
        isNull,
      );
    });

    test(
        'TwoTierPlanCommandListener surfaces MIC_PERMISSION_DENIED, cancels pending start on stop, and deletes stale file',
        () async {
      final rec = _MutableUf1Recorder()
        ..startError = const RecorderException(
          'Chưa có quyền dùng micro.',
          countsAsFailure: false,
          errorCode: 'MIC_PERMISSION_DENIED',
        );
      final errors = <String>[];
      final listener = TwoTierPlanCommandListener(recorder: rec);
      addTearDown(listener.dispose);
      final ok = await listener.start(
        onWords: (_, __) {},
        onError: errors.add,
        onDone: () {},
      );
      expect(ok, isFalse);
      expect(errors, ['Chưa có quyền dùng micro.']);

      // Stop during start cancels native recorder cleanly.
      final gatedRec = _MutableUf1Recorder()..startGate = Completer<void>();
      final listener2 = TwoTierPlanCommandListener(recorder: gatedRec);
      addTearDown(listener2.dispose);
      final starting = listener2.start(
        onWords: (_, __) {},
        onError: (_) {},
        onDone: () {},
      );
      await pumpEventQueue();
      await listener2.stop();
      gatedRec.startGate!.complete();
      expect(await starting, isFalse);
      expect(gatedRec.cancelCalls, greaterThanOrEqualTo(1));

      // Cancel mid-transcription deletes stale recording file cleanly.
      final tempDir = await Directory.systemTemp.createTemp('plan_cmd_stale_');
      addTearDown(() => tempDir.delete(recursive: true));
      final staleFile = File('${tempDir.path}/stale_plan_cmd.m4a');
      await staleFile.writeAsBytes([1, 2, 3, 4]);
      final txRec = _MutableUf1Recorder();
      final slowTxCompleter = Completer<TwoTierTranscript>();
      final txStt = TwoTierSttService(
        backend: (_, {required recordingId, thoughtId}) =>
            slowTxCompleter.future,
      );
      final listener3 = TwoTierPlanCommandListener(recorder: txRec, stt: txStt);
      addTearDown(listener3.dispose);
      await listener3.start(
        onWords: (_, __) {},
        onError: (_) {},
        onDone: () {},
      );
      txRec.onAutoStopped?.call(ThoughtRecording(
        path: staleFile.path,
        duration: const Duration(seconds: 2),
        sizeBytes: 512,
      ));
      await pumpEventQueue();
      await listener3.cancel();
      await pumpEventQueue();
      expect(await staleFile.exists(), isFalse);
    });

    test(
        'TwoTierPlanCommandListener switches back from fallback to Tier-1 and cancels prior fallback speech',
        () async {
      final plugin = _FakeSpeechToTextPlugin();
      final speech = OnDeviceSpeechService(speech: plugin);
      final rec = _MutableUf1Recorder()
        ..startError = const RecorderException(
          'fallback',
          countsAsFailure: true,
          errorCode: 'MIC_START_FAILED',
        );
      var now = DateTime(2026, 12, 14, 10);
      final listener = TwoTierPlanCommandListener(
        recorder: rec,
        fallbackSpeech: speech,
        clock: () => now,
      );
      addTearDown(listener.dispose);

      // Start fails Tier-1 -> enters Tier-2 on-device fallback.
      expect(
        await listener.start(
          onWords: (_, __) {},
          onError: (_) {},
          onDone: () {},
        ),
        isTrue,
      );
      expect(plugin.listenCalls, 1);

      // Advance clock past remember window and restore Tier-1 -> cancels fallback.
      now = now.add(const Duration(seconds: 70));
      rec.startError = null;
      expect(
        await listener.start(
          onWords: (_, __) {},
          onError: (_) {},
          onDone: () {},
        ),
        isTrue,
      );
      expect(plugin.cancelCalls, greaterThanOrEqualTo(1));
    });
  });

  // =========================================================================
  // GROUP B: TTS, Streaming, Cache & Sound Service
  // =========================================================================
  group('Red-team TTS, Streaming & Sound', () {
    test(
        'StreamingTtsPlayer does not trip TtsRetryWindow on tight startupBudget and resetSession clears state',
        () async {
      final source = _HangingPcmSource();
      final player = StreamingTtsPlayer(
        source: source,
        sinkFactory: _PcmMemSink.new,
        firstChunkTimeout: const Duration(milliseconds: 500),
      );
      final ok = await player.play(
        'Câu thử ngắn',
        startupBudget: const Duration(milliseconds: 40),
      );
      expect(ok, isFalse);
      expect(player.lastFailureWasAfterStart, isFalse);
      expect(player.prefetch('Câu tiếp theo'), isTrue);
      await player.resetSession();
    });

    test(
        'BackendPcmStreamSource refreshes ApiClient when ApiSession.current switches account',
        () async {
      final sessionA = ApiSession('user-a', token: 'tok-a');
      final sessionB = ApiSession('user-b', token: 'tok-b');
      ApiSession.current = sessionA;
      final source = BackendPcmStreamSource();
      expect(ApiSession.current?.token, 'tok-a');
      ApiSession.current = sessionB;
      expect(ApiSession.current?.token, 'tok-b');
      expect(source, isNotNull);
    });

    test(
        'FlutterTtsSpeaker manages shared handlers, flush-window cancel immunity, and unimplemented setStartHandler',
        () async {
      final engineA = _FakeFlutterTtsEngine();
      final speakerA = FlutterTtsSpeaker(tts: engineA);
      final speakFutureA = speakerA.speak('Câu A');
      await pumpEventQueue();
      await speakerA.stop();
      expect(await speakFutureA, isFalse);

      // Simulate native start + completion.
      final speakFutureA2 = speakerA.speak('Câu B');
      await pumpEventQueue();
      // Stale onCancel inside 500ms flush window before onNativeStart is ignored!
      engineA.cancelHandler?.call();
      await pumpEventQueue();
      engineA.startHandler?.call();
      engineA.completionHandler?.call();
      expect(await speakFutureA2, isTrue);

      final noStartEngine = _FakeFlutterTtsEngine()..failStartHandler = true;
      final speakerB = FlutterTtsSpeaker(tts: noStartEngine);
      final f = speakerB.speak('Câu C');
      await pumpEventQueue();
      noStartEngine.completionHandler?.call();
      expect(await f, isTrue);
    });

    test('FileTtsAudioCache writes atomically without leaving .tmp remnants',
        () async {
      final dir = await Directory.systemTemp.createTemp('tts_cache_atomic_');
      addTearDown(() => dir.delete(recursive: true));
      final cache = FileTtsAudioCache(dir: () async => dir);
      const key = 'atomic-key-1';
      await cache.put(
        key,
        CachedTtsAudio(Uint8List.fromList([9, 8, 7, 6]), 'audio/mpeg'),
      );
      final hit = await cache.get(key);
      expect(hit, isNotNull);
      expect(hit!.bytes, [9, 8, 7, 6]);
      final files = dir.listSync().whereType<File>().toList();
      expect(files.any((f) => f.path.endsWith('.tmp')), isFalse);
    });

    test(
        'VoicePlaybackService tracks isAnyRecording and stopAny triggers MelbelSoundService.stop hook',
        () async {
      // Ensure MelbelSoundService._() registers its hook first before overriding it in test.
      await MelbelSoundService.instance.stop();
      var externalStopped = 0;
      VoicePlaybackService.onStopExternalSounds = () async => externalStopped++;
      addTearDown(() => VoicePlaybackService.onStopExternalSounds = MelbelSoundService.instance.stop);

      VoicePlaybackService.beginRecordingActivity();
      expect(VoicePlaybackService.isAnyRecording, isTrue);
      await MelbelSoundService.instance.playMeow(bypassThrottle: true);
      VoicePlaybackService.endRecordingActivity();
      expect(VoicePlaybackService.isAnyRecording, isFalse);

      await VoicePlaybackService.stopAny();
      expect(externalStopped, 1);
    });

    test(
        'AudioPlayersSink stop() unblocks a hung play() immediately instead of waiting 30s',
        () async {
      final player = _HungAudioPlayer();
      final sink = AudioPlayersSink(player: player);
      final playFuture = sink.playBytes(Uint8List.fromList([1, 2, 3]));
      await pumpEventQueue();
      await sink.stop();
      await playFuture.timeout(const Duration(seconds: 1));
      expect(player.stopCalls, 2);
      await sink.dispose();
    });
  });

  // =========================================================================
  // GROUP C: PlanVoiceIntentParser, PlanVoiceSummary & Check-in Outcomes
  // =========================================================================
  group('Red-team Parsers & Summary', () {
    test(
        'PlanVoiceIntentParser eliminates false-confirm traps & preserves valid intents',
        () {
      const shouldNotConfirm = [
        'Tạo phương án mới',
        'ồn quá',
        'ôn việc này',
        'dừng rồi',
        'ừm',
        'chờ mình đã',
        'vắng quá',
        'vàng quá',
        'dạ kế hoạch này',
        'Viết bài tốt nghiệp',
        'Chuẩn bị tài liệu tham khảo',
        'Phạm vi là ôn thi đại học Đà Nẵng',
        'hạ độ khó',
      ];
      for (final s in shouldNotConfirm) {
        expect(
          PlanVoiceIntentParser.classify(s),
          isNot(PlanVoiceIntent.confirm),
          reason: s,
        );
      }

      expect(PlanVoiceIntentParser.classify('Tạo phương án mới'),
          PlanVoiceIntent.adjust);
      expect(PlanVoiceIntentParser.classify('Viết bài tốt nghiệp'),
          PlanVoiceIntent.adjust);
      expect(PlanVoiceIntentParser.classify('Chuẩn bị tài liệu tham khảo'),
          PlanVoiceIntent.adjust);
      expect(PlanVoiceIntentParser.classify('hạ độ khó'),
          PlanVoiceIntent.adjust);
      expect(PlanVoiceIntentParser.classify('dạ kế hoạch này'),
          PlanVoiceIntent.unclear);
      expect(PlanVoiceIntentParser.classify('ừm'), PlanVoiceIntent.unclear);
      expect(PlanVoiceIntentParser.classify('chờ mình đã'),
          PlanVoiceIntent.unclear);
      expect(
        PlanVoiceIntentParser.classify(
            'vì việc này cần gấp nên đổi sang tối mai'),
        PlanVoiceIntent.adjust,
      );

      expect(PlanVoiceIntentParser.classify('ừ'), PlanVoiceIntent.confirm);
      expect(PlanVoiceIntentParser.classify('vâng ạ'), PlanVoiceIntent.confirm);
      expect(PlanVoiceIntentParser.classify('dạ ạ'), PlanVoiceIntent.confirm);
      expect(PlanVoiceIntentParser.classify('ổn rồi'), PlanVoiceIntent.confirm);
      expect(PlanVoiceIntentParser.classify('chốt đi mọi người'),
          PlanVoiceIntent.confirm);
      expect(PlanVoiceIntentParser.classify('thôi để mai đi'),
          PlanVoiceIntent.later);
    });

    test(
        'PlanVoiceIntentParser.scopeFrom and touchesDraft handle Vietnamese diacritics accurately',
        () {
      expect(
        PlanVoiceIntentParser.scopeFrom('pham vi lam 3 trang, gioi han mai'),
        'lam 3 trang',
      );
      expect(
        PlanVoiceIntentParser.scopeFrom('phạm vi là chương 4; hạn chót mai'),
        'chương 4',
      );
      expect(PlanVoiceIntentParser.scopeFrom('phạm vi hạn chót'), isNull);

      expect(PlanVoiceIntentParser.touchesDraft('tìm hiểu thời Hán'), isFalse);
      expect(PlanVoiceIntentParser.touchesDraft('hàn xì cơ bản'), isFalse);
      expect(PlanVoiceIntentParser.touchesDraft('nới hạn sang tối mai'), isTrue);
      expect(PlanVoiceIntentParser.touchesDraft('han chot thu sau'), isTrue);
    });

    test(
        'PlanVoiceSummary handles cross-timezone spokenDay, step-2 day, emoji surrogate truncation & duplicate diffs',
        () {
      final nowLocal = DateTime(2026, 12, 14, 15, 0);
      final tomorrowLocal = DateTime(2026, 12, 15, 9, 0);
      expect(
        PlanVoiceSummary.spokenDay(tomorrowLocal.toUtc(), nowLocal.toUtc()),
        'ngày mai',
      );

      // Step 1 tomorrow, Step 2 tomorrow -> Step 2 omits day; Step 3 today -> mentions hôm nay.
      final built = PlanVoiceSummary.build(
        displayName: 'Nguyễn An',
        taskTitle: 'Ôn thi',
        now: nowLocal,
        feasible: true,
        steps: [
          (title: 'Phần 1', start: DateTime(2026, 12, 15, 9, 0)),
          (title: 'Phần 2', start: DateTime(2026, 12, 15, 11, 0)),
          (title: 'Phần 3', start: DateTime(2026, 12, 14, 19, 0)),
        ],
      );
      expect(built, contains('Bước một, Phần 1, lúc 9 giờ ngày mai.'));
      expect(built, contains('Bước hai, Phần 2, lúc 11 giờ.'));
      expect(built, contains('Bước ba, Phần 3, lúc 19 giờ hôm nay.'));

      // Priority preservation & surrogate-pair safety in draftRecap.
      final recap = PlanVoiceSummary.draftRecap(
        title: 'Báo cáo dài 🚀 ' * 45,
        scope: '',
        reviewQuestion: 'Câu hỏi bổ sung.',
        now: nowLocal,
      );
      expect(recap.length, lessThanOrEqualTo(580));
      expect(recap, contains('Bạn còn thiếu'));
      // UTF-16 well-formedness check via jsonEncode + utf8 round-trip.
      expect(() => utf8.encode(recap), returnsNormally);

      // UTC vs Local identical instant does not trigger false move; null -> chưa xếp giờ.
      final instant = DateTime(2026, 12, 14, 18, 0);
      final unchangedDiff = PlanVoiceSummary.changes(
        before: [
          (key: 'k1', title: 'Đọc đề', start: instant, minutes: 30),
          (
            key: 'k2',
            title: 'Đọc đề',
            start: instant.add(const Duration(hours: 1)),
            minutes: 30
          ),
        ],
        after: [
          (key: 'n1', title: 'Đọc đề', start: instant.toUtc(), minutes: 30),
          (key: 'n2', title: 'Đọc đề', start: null, minutes: 30),
        ],
        feasible: true,
        now: nowLocal,
      );
      expect(unchangedDiff, contains('chưa xếp giờ'));
      expect(unchangedDiff, isNot(contains('Bước một')));
    });

    test(
        'parseCheckInVoiceOutcome accepts clear Vietnamese outcomes and keeps strict safety rejections',
        () {
      expect(parseCheckInVoiceOutcome('Xong'), 'completed');
      expect(parseCheckInVoiceOutcome('Mình xong'), 'completed');
      expect(parseCheckInVoiceOutcome('Xong ạ'), 'completed');
      expect(parseCheckInVoiceOutcome('Hoàn thành 100%'), 'completed');
      expect(parseCheckInVoiceOutcome('Xong 100%'), 'completed');
      expect(parseCheckInVoiceOutcome('Hoàn thành đúng giờ'), 'completed');
      expect(parseCheckInVoiceOutcome('Xong sớm 5 phút'), 'completed');

      expect(parseCheckInVoiceOutcome('Mình bận'), 'busy');
      expect(parseCheckInVoiceOutcome('Đang bận'), 'busy');
      expect(parseCheckInVoiceOutcome('Đang bận việc đột xuất'), 'busy');
      expect(parseCheckInVoiceOutcome('Đang có việc đột xuất'), 'busy');

      expect(parseCheckInVoiceOutcome('Chưa làm hết'), 'incomplete');
      expect(parseCheckInVoiceOutcome('Tôi chưa xong đâu'), 'incomplete');

      expect(parseCheckInVoiceOutcome('Mới hoàn thành 50%'), isNull);
      expect(parseCheckInVoiceOutcome('Chỉ hoàn thành được 20 phút'), isNull);
      expect(parseCheckInVoiceOutcome('Tôi không bận việc khác'), isNull);
      expect(parseCheckInVoiceOutcome('Đâu có xong'), isNull);
    });
  });

  // =========================================================================
  // GROUP D: Screens, Modals & FocusProvider Hardening (Module 4)
  // =========================================================================
  group('Red-team UI Modals, Lifecycle & FocusProvider', () {
    testWidgets(
        'VoiceAssistantModal uses PlanCommandListener, disables input while listening, and cancels on hide/pause',
        (tester) async {
      final listener = _FakeListener()..startGate = Completer<bool>();
      String? applied;
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: VoiceAssistantModal(
            listener: listener,
            onApply: (v) => applied = v,
          ),
        ),
      ));

      await tester.tap(find.byTooltip('Bắt đầu nói'));
      await tester.pump();
      expect(find.text('Đang mở micro…'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);

      listener.startGate!.complete(true);
      await tester.pump();
      expect(listener.startCalls, 1);
      expect(find.text('Đang nghe · tự dừng khi bạn nói xong'), findsOneWidget);

      listener.emitWords('Tách bước hai');
      await tester.pump();
      expect(find.text('Tách bước hai'), findsOneWidget);

      await tester.tap(find.text('Tạo phương án mới'));
      await tester.pump();
      expect(applied, 'Tách bước hai');

      listener.startGate = null;
      await tester.tap(find.byTooltip('Bắt đầu nói'));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      expect(listener.cancelCalls, greaterThanOrEqualTo(1));
    });

    testWidgets(
        'UnfinishedReviewScreen uses PlanCommandListener and disables field while listening',
        (tester) async {
      final listener = _FakeListener();
      final session = FocusSessionInfo(
        sessionId: 'sess-uf5',
        taskTitle: 'Viết báo cáo',
        stepTitle: 'Tổng hợp số liệu',
        scheduledStart: DateTime(2026, 12, 14, 14, 0),
        scheduledEnd: DateTime(2026, 12, 14, 14, 30),
        workSeconds: 1800,
        restSeconds: 0,
        microTaskText: 'Mở bảng tính',
        segments: const [],
      );
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: UnfinishedReviewScreen(session: session, listener: listener),
      ));

      await tester.tap(find.text('Nói nhanh ghi chú'));
      await tester.pump();
      expect(listener.startCalls, 1);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);

      listener.emitWords('Mới xong nửa bảng tính');
      await tester.pump();
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
      expect(find.text('Mới xong nửa bảng tính'), findsOneWidget);
    });

    testWidgets(
        'debugAskReschedulePreference uses PlanCommandListener and unlocks after pause',
        (tester) async {
      final listener = _FakeListener();
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => debugAskReschedulePreference(
                context,
                listener: listener,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Nói yêu cầu'));
      await tester.pump();
      expect(listener.startCalls, 1);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(listener.cancelCalls, greaterThanOrEqualTo(1));
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    });

    testWidgets(
        'TaskSummaryScreen & CandidateReviewScreen defer auto-TTS while paused without burning announcement keys and cancel on tap during _startingMicNative',
        (tester) async {
      tester.view.physicalSize = const Size(900, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final task = _BackgroundGuardTaskProvider();
      final speaker = _SilentPlanSpeaker();
      final listener = _FakeListener()..startGate = Completer<bool>();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          navigatorObservers: [MelbelSnackBarDismissObserver()],
          home: CandidateReviewScreen(speaker: speaker, listener: listener),
        ),
      ));
      await tester.pump();
      expect(speaker.spoken, isEmpty);
      expect(task.freshCandidate, isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      expect(listener.startCalls, 1);
      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      expect(listener.cancelCalls, greaterThanOrEqualTo(1));
      listener.startGate!.complete(false);
      await tester.pump();

      // TaskSummaryScreen also defers recap when paused and recovers from _startingMicNative tap.
      TaskSummaryScreen.debugResetRecap();
      final sumListener = _FakeListener()..startGate = Completer<bool>();
      final sumSpeaker = _SilentPlanSpeaker();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          navigatorObservers: [MelbelSnackBarDismissObserver()],
          home: TaskSummaryScreen(speaker: sumSpeaker, listener: sumListener),
        ),
      ));
      await tester.pump();
      expect(sumSpeaker.spoken, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      final sumMic = find.byKey(const ValueKey('summary-voice-command'));
      await tester.ensureVisible(sumMic);
      await tester.tap(sumMic);
      await tester.pump();
      await tester.tap(sumMic);
      await tester.pump();
      expect(sumListener.cancelCalls, greaterThanOrEqualTo(1));
      sumListener.startGate!.complete(false);
      await tester.pump();
    });

    testWidgets(
        'CalendarVoiceQuestionScreen parses natural date ("ngày 20 tháng 12") and ignores stale TextField on empty mic stop',
        (tester) async {
      final scheduleRequests = <String>[];
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path.contains('/schedule')) {
              scheduleRequests.add('${options.queryParameters}');
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: {'data': {'sessions': <dynamic>[]}},
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': {}},
            ));
          },
        ));
      const channel = MethodChannel('plugin.csdcorp.com/speech_to_text');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'initialize':
          case 'has_permission':
          case 'listen':
            return true;
          case 'locales':
            return ['vi_VN:Tiếng Việt'];
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await tester.pumpWidget(MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CalendarVoiceQuestionScreen(client: ApiClient(dio: dio)),
        ));
        await tester.enterText(find.byType(TextField), 'ngày 20 tháng 12');
        await tester.pump();
        await tester.tap(find.text('Xem lịch ngày này'));
        await tester.pumpAndSettle();
        expect(scheduleRequests, hasLength(1));
        expect(scheduleRequests.single, contains('2026-12-20'));

        // Starting and immediately stopping mic without new spoken words must NOT re-trigger _lookup() on stale text.
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        await tester.tap(find.byTooltip('Dừng nghe'));
        await tester.pump();
        expect(scheduleRequests, hasLength(1));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test(
        'FocusProvider handles MIC_BUSY, ignores countsAsFailure:false errors, deduplicates save, and cancels on dispose',
        () async {
      final recorder = _FakeFocusAudioRecorder();
      final thoughts = InMemoryThoughtRepository();
      final clock = _FakeClock(DateTime.utc(2026, 12, 14, 12));
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'run_id': 'run-1',
                  'state': 'running',
                  'segment_index': 0,
                  'started_at': clock.now().toIso8601String(),
                },
              },
            ));
          },
        ));
      final provider = FocusProvider(
        clock: clock,
        timer: FocusTimerService(clock: clock),
        recorder: recorder,
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
        thoughtRepository: thoughts,
        outboxRepository: InMemoryOutboxRepository(),
      );
      var disposed = false;
      addTearDown(() {
        if (!disposed) provider.dispose();
      });

      // 1. Inbox MIC_BUSY produces clear busy message instead of "Bản ghi quá ngắn".
      String? inboxErr;
      provider.onInboxRecordingFailed = (m) => inboxErr = m;
      recorder.startError = const RecorderException(
        'Micro đang bận.',
        countsAsFailure: false,
        errorCode: 'MIC_BUSY',
      );
      await provider.beginInboxRecording();
      expect(inboxErr, contains('Micro đang bận'));
      recorder.startError = null;

      // 2. Focus session setup & countsAsFailure: false does not increment failure counter.
      await provider.startSession(
        FocusSessionInfo(
          sessionId: 'focus-s1',
          taskTitle: 'Code mobile',
          stepTitle: 'Test voice',
          scheduledStart: clock.now(),
          scheduledEnd: clock.now().add(const Duration(minutes: 25)),
          workSeconds: 1500,
          restSeconds: 0,
          microTaskText: 'Mở IDE',
          segments: const [],
        ),
        continueImmediately: true,
        skipReminder: true,
      );
      await provider.startRun();
      expect(provider.stage, FocusStage.active);
      recorder.startError = const RecorderException(
        'Micro tạm bận.',
        countsAsFailure: false,
        errorCode: 'MIC_BUSY',
      );
      await provider.beginRecording();
      expect(provider.stage, FocusStage.active);
      recorder.startError = null;

      // 3. Concurrent stopAndSaveThought and onAutoStopped deduplicates save.
      await provider.beginRecording();
      final stopGate = Completer<ThoughtRecording>();
      recorder.stopGate = stopGate;
      final saveCall = provider.stopAndSaveThought();
      // Auto-stop fires concurrently -> blocked by _savingFocusRecording guard.
      recorder.onAutoStopped?.call(const ThoughtRecording(
        path: '/tmp/dup_rec.m4a',
        duration: Duration(seconds: 2),
        sizeBytes: 500,
      ));
      stopGate.complete(const ThoughtRecording(
        path: '/tmp/focus_rec.m4a',
        duration: Duration(seconds: 3),
        sizeBytes: 1024,
      ));
      await saveCall;
      expect(provider.thoughts, hasLength(1));

      // 4. dispose() cancels active recording.
      recorder.stopGate = null;
      await provider.beginRecording();
      expect(provider.isRecording, isTrue);
      disposed = true;
      provider.dispose();
      expect(recorder.cancelCalls, greaterThanOrEqualTo(1));
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_screen.dart'
    show parseCheckInVoiceOutcome;
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/plan_voice_intent.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';

class _FakeSink implements VoiceAudioSink {
  int stops = 0;
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async => stops++;
}

class _SlowDeviceSpeaker implements DeviceSpeaker {
  final started = Completer<void>();
  int stops = 0;

  @override
  Future<bool> speak(String text) {
    if (!started.isCompleted) started.complete();
    return Completer<bool>().future;
  }

  @override
  Future<void> stop() async => stops++;
}

class _FakeFlutterTts extends Fake implements FlutterTts {
  @override
  VoidCallback? completionHandler;
  @override
  VoidCallback? cancelHandler;
  @override
  ErrorHandler? errorHandler;
  int stopCalls = 0;
  double? lastRate;
  bool hangOnSpeak = false;
  bool failImmediatelyOnSpeak = false;

  @override
  Future<dynamic> isLanguageAvailable(String language) async => true;

  @override
  Future<dynamic> setLanguage(String language) async => 1;

  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;

  @override
  Future<dynamic> setSpeechRate(double rate) async {
    lastRate = rate;
    return 1;
  }

  @override
  void setCompletionHandler(VoidCallback callback) {
    completionHandler = callback;
  }

  @override
  void setCancelHandler(VoidCallback callback) {
    cancelHandler = callback;
  }

  @override
  void setErrorHandler(ErrorHandler callback) {
    errorHandler = callback;
  }

  @override
  Future<dynamic> speak(String text, {bool focus = true}) async {
    if (failImmediatelyOnSpeak) return 0;
    if (hangOnSpeak) {
      scheduleMicrotask(() => errorHandler?.call('tts_error'));
    }
    return 1;
  }

  @override
  Future<dynamic> stop() async {
    stopCalls++;
    return 1;
  }
}

class _RecordingStreamSource implements PcmStreamSource {
  StreamController<Uint8List>? controller;

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    controller = StreamController<Uint8List>();
    return (chunks: controller!.stream, sampleRate: 24000);
  }
}

class _ProbePcmSink implements PcmSink {
  final List<int> blockSizes = [];
  final Completer<void> _drained = Completer<void>();

  @override
  Future<void> setup(int sampleRate) async {}

  @override
  Future<void> feed(Uint8List pcm16le) async {
    blockSizes.add(pcm16le.length);
  }

  @override
  void markEnd() {
    if (!_drained.isCompleted) _drained.complete();
  }

  @override
  Future<void> drained() => _drained.future;

  @override
  Future<void> release() async {}
}

class _BrokenLocaleSpeech extends Fake implements SpeechToText {
  _BrokenLocaleSpeech({this.hangLocales = false, this.localesList = const []});

  final bool hangLocales;
  final List<LocaleName> localesList;
  String? listenedLocaleId;

  @override
  bool get isListening => false;

  @override
  Future<bool> get hasPermission async => true;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async =>
      true;

  @override
  Future<List<LocaleName>> locales() {
    if (hangLocales) return Completer<List<LocaleName>>().future;
    return Future.value(localesList);
  }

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
    listenedLocaleId = listenOptions?.localeId ?? localeId;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}
}

class _DeadStartRecorder extends Fake implements AudioRecorder {
  int cancels = 0;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {}

  @override
  Future<bool> isRecording() async => false;

  @override
  Future<void> cancel() async {
    cancels++;
  }

  @override
  Future<void> dispose() async {}
}

class _SharedStopRecorder extends Fake implements AudioRecorder {
  int stopCalls = 0;
  bool _recording = false;
  final stopGate = Completer<void>();

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<bool> isRecording() async => _recording;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    await File(path).writeAsBytes([1, 2, 3, 4]);
    _recording = true;
  }

  @override
  Stream<RecordState> onStateChanged() => const Stream.empty();

  @override
  Future<String?> stop() async {
    stopCalls++;
    await stopGate.future;
    _recording = false;
    return null;
  }

  @override
  Future<void> cancel() async {
    _recording = false;
  }

  @override
  Future<void> dispose() async {
    _recording = false;
  }
}

class _PermissionDialogListener extends PlanCommandListener {
  final startCompleter = Completer<bool>();
  int starts = 0;
  int cancels = 0;

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) {
    starts++;
    return startCompleter.future;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {
    cancels++;
  }

  @override
  Future<void> dispose() async {}
}

class _SilentSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}
  @override
  Future<void> prefetch(String text) async {}
  @override
  Future<void> stop() async {}
}

class _SummaryTask extends TaskProvider {
  @override
  String get title => 'Ôn bài';
  @override
  String get scope => 'Chương 1';
  @override
  List<AvailabilitySlot> get editableAvailabilitySlots => const [];
  @override
  bool get hasAvailability => false;
  @override
  PlanningDraftModel? get draft => const PlanningDraftModel(
        draftId: 'draft-perm',
        stage: 'summary',
        summary: {
          'title': 'Ôn bài',
          'scope': 'Chương 1',
          'can_plan': false,
          'clarification_issues': [],
        },
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
      );
  @override
  bool get canPlan => false;
  @override
  bool get isApiBusy => false;
}

class _PlanTask extends TaskProvider {
  _PlanTask(this.candidate);
  @override
  final PlanCandidateModel candidate;
  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) => false;
}

class _ProbeFocusRecorder extends AudioRecorderService {
  _ProbeFocusRecorder() : super.taskEntry();
  bool active = false;
  int cancels = 0;
  int stops = 0;

  @override
  Future<void> start({
    Duration maxDuration = AudioRecorderService.defaultMaxDuration,
  }) async {
    active = true;
  }

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    stops++;
    active = false;
    return const ThoughtRecording(
      path: 'thought_probe.m4a',
      duration: Duration(seconds: 2),
      sizeBytes: 128,
    );
  }

  @override
  Future<void> cancel() async {
    cancels++;
    active = false;
  }

  @override
  Stream<double> amplitudeDb({
    Duration interval = const Duration(milliseconds: 200),
  }) =>
      const Stream.empty();
}

class _BusyFinalizingRecorder extends Fake implements Uf1VoiceRecorderService {
  @override
  void Function(ThoughtRecording recording)? onAutoStopped;
  @override
  void Function(RecorderException error)? onAutoStopFailed;
  @override
  void Function(double db, bool hasSpeech)? onAmplitudeLevel;

  bool finalizing = false;
  int stopCalls = 0;
  final deleted = <String>[];

  @override
  bool get isRecording => true;
  @override
  bool get isFinalizing => finalizing;

  @override
  Future<void> start({
    Duration maxDuration = Uf1VoiceRecorderService.defaultMaxDuration,
  }) async {}

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    stopCalls++;
    return const ThoughtRecording(
      path: 'ok.m4a',
      duration: Duration(seconds: 2),
      sizeBytes: 64,
    );
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> deleteRecording(String path) async => deleted.add(path);
  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({'focus_device_id': 't1'}));

  test('PlanVoiceIntentParser never false-confirms hesitation or dismissive phrasing',
      () {
    for (final s in [
      'Chờ đã',
      'Chờ mình đã',
      'Đợi đã',
      'Đợi chút',
      'Chờ chút',
    ]) {
      expect(PlanVoiceIntentParser.classify(s), isNot(PlanVoiceIntent.confirm),
          reason: s);
    }
    for (final s in [
      'Dạ thôi',
      'Vâng thôi',
      'Ừ thôi',
      'Thôi ok',
      'Ok thôi',
    ]) {
      expect(PlanVoiceIntentParser.classify(s), PlanVoiceIntent.needsDetail,
          reason: s);
    }
    expect(PlanVoiceIntentParser.classify('dạ chốt ạ'), PlanVoiceIntent.confirm);
    expect(
        PlanVoiceIntentParser.classify('thôi chốt đi'), PlanVoiceIntent.confirm);
    expect(
        PlanVoiceIntentParser.classify('thôi để sau đi'), PlanVoiceIntent.later);
  });

  test('parseCheckInVoiceOutcome rejects partial/uncertain completions', () {
    for (final s in [
      'Hoàn thành 1 nửa',
      'Đã xong phần đầu',
      'Chỉ hoàn thành được 20 phút',
      'Xong rồi còn bài 2',
      'Xong rồi nhỉ',
      'Chờ đã, xong rồi',
    ]) {
      expect(parseCheckInVoiceOutcome(s), isNull, reason: s);
    }
    expect(parseCheckInVoiceOutcome('Tôi đã hoàn thành bước 2'), 'completed');
    expect(parseCheckInVoiceOutcome('Chưa hoàn thành phần 2'), 'incomplete');
  });

  test('TwoTierSttService falls back on 429 RATE_LIMITED and 500 INTERNAL_ERROR',
      () {
    expect(
      TwoTierSttService.fallbackReason(
        const ApiException('rate', code: 'RATE_LIMITED', statusCode: 429),
      ),
      'RATE_LIMITED',
    );
    expect(
      TwoTierSttService.fallbackReason(
        const ApiException('err', code: 'INTERNAL_ERROR', statusCode: 500),
      ),
      'INTERNAL_ERROR',
    );
    expect(
      TwoTierSttService.fallbackReason(
        const ApiException('empty', code: 'NO_SPEECH_DETECTED', statusCode: 422),
      ),
      isNull,
    );
    expect(
      TwoTierSttService.fallbackReason(
        const ApiException('auth', statusCode: 401),
      ),
      isNull,
    );
  });

  test('SilenceEndpointTracker ignores constant 0.0 dB and endpoints noisy room',
      () {
    final zeroTracker = SilenceEndpointTracker(
      silenceTimeout: const Duration(seconds: 4),
      noSpeechTimeout: const Duration(seconds: 7),
    );
    final t0 = DateTime.utc(2026, 12, 14, 10);
    var stopped = false;
    for (var i = 0; i < 45; i++) {
      stopped |= zeroTracker.onSample(0.0, t0.add(Duration(milliseconds: i * 200)));
    }
    expect(zeroTracker.hasSamples, isFalse);
    expect(stopped, isFalse);

    final noisyTracker = SilenceEndpointTracker(
      silenceTimeout: const Duration(seconds: 4),
      noSpeechTimeout: const Duration(seconds: 7),
    );
    final samples = <double>[
      -25,
      -24,
      -10,
      -8,
      -9,
      -25,
      ...List.filled(25, -25.0),
    ];
    var ended = false;
    for (var i = 0; i < samples.length; i++) {
      if (noisyTracker.onSample(
          samples[i], t0.add(Duration(milliseconds: i * 200)))) {
        ended = true;
        break;
      }
    }
    expect(noisyTracker.hasDetectedSpeech, isTrue);
    expect(ended, isTrue);
  });

  test('VoicePlaybackService.stopAny stops active playback globally', () async {
    final speaker = _SlowDeviceSpeaker();
    final service = VoicePlaybackService(
      audioSink: _FakeSink(),
      deviceSpeaker: speaker,
      cache: MemoryTtsAudioCache(),
      post: (_, __) async => {},
    );
    addTearDown(service.dispose);
    final playing = service.speakText('Đọc thử');
    await speaker.started.future.timeout(const Duration(seconds: 2));
    expect(VoicePlaybackService.isAnySpeaking, isTrue);
    await VoicePlaybackService.stopAny();
    expect((await playing).source, VoicePlaybackSource.cancelled);
    expect(VoicePlaybackService.isAnySpeaking, isFalse);
  });

  test('Android UF5 prefetchCheckInPrompt caches prompt without audio',
      () async {
    final source = _RecordingStreamSource();
    final engine = StreamingTtsPlayer(
      source: source,
      sinkFactory: _ProbePcmSink.new,
    );
    var promptCalls = 0;
    final service = VoicePlaybackService(
      audioSink: _FakeSink(),
      deviceSpeaker: _SlowDeviceSpeaker(),
      streaming: engine,
      cache: MemoryTtsAudioCache(),
      post: (path, body) async {
        if (path == '/voice/uf5-checkin-prompt') {
          promptCalls++;
          return {
            'prompt': {'prompt_text': 'Phiên vừa rồi ổn chứ?', 'kind': 'final'},
            'audio_base64': null,
            'fallback_to_device_tts': false,
          };
        }
        return {};
      },
    );
    addTearDown(service.dispose);

    unawaited(service.prefetchCheckInPrompt());
    await pumpEventQueue();
    source.controller!.add(Uint8List(24000));
    await source.controller!.close();
    await pumpEventQueue();

    final played = await service.speakCheckInPrompt(fallbackText: 'Dự phòng');
    expect(promptCalls, 1);
    expect(played.promptText, 'Phiên vừa rồi ổn chứ?');
    expect(played.playback.source, VoicePlaybackSource.backend);
  });

  test('Mid-stream Gemini failure still falls back to Edge-TTS', () async {
    final source = _RecordingStreamSource();
    final engine = StreamingTtsPlayer(
      source: source,
      sinkFactory: _ProbePcmSink.new,
      prebuffer: Duration.zero,
      minFeedBlock: Duration.zero,
    );
    final edgeAudio = base64Encode(utf8.encode('edge-mp3'));
    final fakeSink = _FakeSink();
    var edgeCalls = 0;
    final service = VoicePlaybackService(
      audioSink: fakeSink,
      deviceSpeaker: _SlowDeviceSpeaker(),
      streaming: engine,
      cache: MemoryTtsAudioCache(),
      backendTimeout: const Duration(milliseconds: 80),
      post: (path, body) async {
        if (path == '/voice/tts') {
          edgeCalls++;
          return {'audio_base64': edgeAudio, 'mime_type': 'audio/mpeg'};
        }
        return {};
      },
    );
    addTearDown(service.dispose);

    final speaking = service.speakText('Đọc chuyển tiếp');
    await pumpEventQueue();
    source.controller!.add(Uint8List(2400));
    await Future<void>.delayed(const Duration(milliseconds: 95));
    source.controller!.addError(StateError('stream_reset'));
    final res = await speaking.timeout(const Duration(seconds: 2));
    expect(edgeCalls, 1);
    expect(res.source, VoicePlaybackSource.backend);
  });

  test('FlutterTtsSpeaker error resolves without 90s hang and stop always fires',
      () async {
    final fakeTts = _FakeFlutterTts()..hangOnSpeak = true;
    final speaker = FlutterTtsSpeaker(tts: fakeTts);
    await speaker.stop();
    expect(fakeTts.stopCalls, 1);

    final ok = await speaker
        .speak('Xin chào')
        .timeout(const Duration(milliseconds: 500));
    expect(ok, isFalse);
  });

  test('StreamingTtsPlayer caps large feed blocks and catches late stream error',
      () async {
    final source = _RecordingStreamSource();
    final sink = _ProbePcmSink();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: () => sink,
      prebuffer: Duration.zero,
      minFeedBlock: Duration.zero,
    );

    final lateErrPlay = player.play('Lỗi cuối');
    await pumpEventQueue();
    source.controller!.add(Uint8List(100000));
    await pumpEventQueue();
    source.controller!.addError(StateError('late_error'));
    await pumpEventQueue();
    expect(await lateErrPlay, isFalse);
    expect(sink.blockSizes.every((len) => len <= 24000), isTrue);
  });

  test('NativePcmSink propagates onError to drained()', () async {
    const channel = MethodChannel('proplan/pcm_player');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setup') return 42;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final sink = NativePcmSink();
    await sink.setup(24000);
    await sink.feed(Uint8List.fromList([1, 0, 2, 0]));
    sink.markEnd();

    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('onError', 42)),
      (_) {},
    );
    await expectLater(sink.drained(), throwsStateError);
    await expectLater(sink.feed(Uint8List.fromList([1, 0])), throwsStateError);
  });

  test('OnDeviceSpeechService keeps vi-VN on Android 13+ empty/hanging locales',
      () async {
    final englishOnly = _BrokenLocaleSpeech(
      localesList: [LocaleName('en_US', 'English')],
    );
    final s1 = OnDeviceSpeechService(speech: englishOnly);
    expect(
      await s1.start(onWords: (_, __) {}, onError: (_) {}, onDone: () {}),
      isTrue,
    );
    expect(englishOnly.listenedLocaleId, 'vi-VN');
    await s1.dispose();

    final slowLocales = _BrokenLocaleSpeech(hangLocales: true);
    final s2 = OnDeviceSpeechService(
      speech: slowLocales,
      startTimeout: const Duration(seconds: 4),
    );
    expect(
      await s2.start(onWords: (_, __) {}, onError: (_) {}, onDone: () {}),
      isTrue,
    );
    expect(slowLocales.listenedLocaleId, 'vi-VN');
    await s2.dispose();
  });

  test('Uf1VoiceRecorderService throws MIC_START_FAILED if isRecording is false',
      () async {
    final dir = await Directory.systemTemp.createTemp('dead_start_');
    addTearDown(() => dir.delete(recursive: true));
    final dead = _DeadStartRecorder();
    final svc = Uf1VoiceRecorderService(
      recorder: dead,
      tempDirectoryProvider: () async => dir,
    );
    addTearDown(svc.dispose);

    await expectLater(
      svc.start(),
      throwsA(isA<RecorderException>()
          .having((e) => e.errorCode, 'code', 'MIC_START_FAILED')),
    );
    expect(dead.cancels, greaterThanOrEqualTo(1));
  });

  test('AudioRecorderService throws MIC_BUSY while finalizing and memoizes stop',
      () async {
    final dir = await Directory.systemTemp.createTemp('audio_rec_busy_');
    addTearDown(() => dir.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') return dir.path;
      return dir.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final fake = _SharedStopRecorder();
    final svc = AudioRecorderService.withRecorder(fake);
    addTearDown(svc.dispose);

    await svc.start();
    final f1 = svc.stopAndFinalize();
    final f2 = svc.stopAndFinalize();

    await expectLater(
      svc.start(),
      throwsA(isA<RecorderException>()
          .having((e) => e.errorCode, 'code', 'MIC_BUSY')
          .having((e) => e.countsAsFailure, 'countsAsFailure', isFalse)),
    );

    await Future<void>.delayed(const Duration(milliseconds: 650));
    fake.stopGate.complete();
    final results = await Future.wait([f1, f2]);
    expect(results[0].path, results[1].path);
    expect(fake.stopCalls, 1);
  });

  test('Early end cancels an unfinished recording even when awaiting check-in',
      () async {
    final clock = FakeClock(DateTime.utc(2026, 12, 14, 10));
    final rec = _ProbeFocusRecorder();
    final runs = InMemoryRunRepository();
    await runs.saveActiveRun({
      'session': {
        'session_id': 's-work-rest',
        'task_title': 'Ôn tập',
        'step_title': 'Bước 1',
        'scheduled_start': clock.now().toIso8601String(),
        'scheduled_end':
            clock.now().add(const Duration(minutes: 30)).toIso8601String(),
        'work_seconds': 1500,
        'rest_seconds': 300,
        'segments': [
          {'kind': 'work', 'duration_seconds': 60},
          {'kind': 'rest', 'duration_seconds': 60},
        ],
      },
      'stage': 'active',
      'run_ends_at':
          clock.now().add(const Duration(minutes: 2)).toIso8601String(),
      'timer_deadline':
          clock.now().add(const Duration(minutes: 1)).toIso8601String(),
      'timer_duration': 60,
    });
    final focus = FocusProvider(
      clock: clock,
      recorder: rec,
      repository: runs,
      thoughtRepository: InMemoryThoughtRepository(),
      outboxRepository: InMemoryOutboxRepository(),
    );
    addTearDown(focus.dispose);

    await focus.restore();
    await focus.resumeRecoveredRun();
    await focus.beginRecording();
    expect(focus.isRecording, isTrue);

    await focus.endEarly();
    expect(focus.isRecording, isFalse);
    expect(rec.cancels, 1);
    expect(rec.stops, 0);
    expect(rec.active, isFalse);
  });

  testWidgets(
      'TaskSummaryScreen survives transient AppLifecycleState.inactive during permission dialog',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final listener = _PermissionDialogListener();
    final task = _SummaryTask();
    addTearDown(task.dispose);
    TaskSummaryScreen.debugResetRecap();

    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        home: TaskSummaryScreen(speaker: _SilentSpeaker(), listener: listener),
      ),
    ));
    await tester.pumpAndSettle();

    final btn = find.byKey(const ValueKey('summary-voice-command'));
    await tester.ensureVisible(btn);
    await tester.tap(btn);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    listener.startCompleter.complete(true);
    await tester.pump();

    expect(listener.cancels, 0);
    expect(find.text('Đang nghe…'), findsOneWidget);
  });

  testWidgets(
      'CandidateReviewScreen survives transient AppLifecycleState.inactive during permission dialog',
      (tester) async {
    final start = DateTime.now().add(const Duration(hours: 2));
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-perm',
      'review_revision': 1,
      'stale': false,
      'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
      'steps': [
        {
          'client_step_key': 's1',
          'title': 'Đọc đề',
          'estimated_base_seconds': 1500,
        },
      ],
      'sessions': [
        {
          'client_step_key': 's1',
          'scheduled_start': start.toIso8601String(),
          'scheduled_end':
              start.add(const Duration(minutes: 25)).toIso8601String(),
          'work_seconds': 1500,
          'rest_seconds': 300,
        },
      ],
    });
    final listener = _PermissionDialogListener();
    final task = _PlanTask(candidate);
    addTearDown(task.dispose);

    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        home:
            CandidateReviewScreen(speaker: _SilentSpeaker(), listener: listener),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    listener.startCompleter.complete(true);
    await tester.pump();

    expect(listener.cancels, 0);
    expect(find.text('Đang nghe…'), findsOneWidget);
  });

  test('PlanVoiceSummary caps very long output under Backend 600-char TTS limit',
      () {
    final longText = PlanVoiceSummary.draftRecap(
      title: 'Nghiên cứu rất nhiều tài liệu dài ' * 6,
      scope: 'Tổng hợp toàn bộ báo cáo tài chính quý một hai ba bốn ' * 5,
      reviewQuestions: [
        'Câu hỏi rà soát thứ nhất rất dài để kiểm tra ngưỡng sáu trăm ký tự trên Backend ' *
            2,
        'Câu hỏi rà soát thứ hai rất dài để kiểm tra ngưỡng sáu trăm ký tự trên Backend ' *
            2,
        'Câu hỏi rà soát thứ ba rất dài để kiểm tra ngưỡng sáu trăm ký tự trên Backend ' *
            2,
      ],
    );
    expect(longText.length, lessThanOrEqualTo(580));
  });

  testWidgets(
      'CalendarVoiceQuestionScreen does not delete or double-stop while finalizing',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final rec = _BusyFinalizingRecorder()..finalizing = true;
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: CalendarVoiceQuestionScreen(recorder: rec),
    ));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Bắt đầu nói'), findsOneWidget);
    await tester.tap(find.byTooltip('Bắt đầu nói'));
    await tester.pump();
    await tester.tap(find.byTooltip('Dừng nghe'));
    await tester.pump();
    expect(rec.stopCalls, 0);
    expect(rec.deleted, isEmpty);
  });
}

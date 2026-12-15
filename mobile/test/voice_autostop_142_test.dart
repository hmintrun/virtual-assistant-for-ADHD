// #142: mic không được kẹt ở "Đang nghe…" — bật mic treo, từ chối mic, lỗi
// nhận diện, đi nền khi đang nghe, và nói xong rồi im (xử lý đúng một lần).
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:record/record.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

// ---------------------------------------------------------------------------
// OnDeviceSpeechService với speech_to_text giả.
// ---------------------------------------------------------------------------

class _FakeSpeech extends Fake implements SpeechToText {
  _FakeSpeech({this.initGate, this.listenGate});

  /// Có giá trị: bước tương ứng treo tới khi completer hoàn tất.
  final Completer<void>? initGate;
  final Completer<void>? listenGate;

  int initCalls = 0;
  int listenCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  bool listening = false;
  SpeechResultListener? onResult;

  @override
  bool get isListening => listening;

  @override
  Future<bool> get hasPermission async => true;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async {
    initCalls++;
    if (initGate != null) await initGate!.future;
    return true;
  }

  @override
  Future<List<LocaleName>> locales() async => [LocaleName('vi_VN', 'Việt')];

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
    if (listenCalls == 1 && listenGate != null) await listenGate!.future;
    listening = true;
  }

  void partial(String words) => onResult?.call(SpeechRecognitionResult(
        [SpeechRecognitionWords(words, null, 0.9)],
        ResultType.partial.value,
      ));

  @override
  Future<void> stop() async {
    stopCalls++;
    listening = false;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    listening = false;
  }
}

// ---------------------------------------------------------------------------
// Màn Tóm tắt công việc (UF1) và Kế hoạch đề xuất (UF2).
// ---------------------------------------------------------------------------

/// Mic giả điều khiển được: treo khi bật, trả false, báo lỗi, gửi chữ, xong.
class _ScriptedListener extends PlanCommandListener {
  _ScriptedListener({this.hangOnStart = false, this.startResult = true});

  final bool hangOnStart;
  final bool startResult;
  int starts = 0;
  int stops = 0;
  void Function(String words, bool isFinal)? _onWords;
  void Function(String message)? _onError;
  void Function()? _onDone;
  final _hang = Completer<bool>();

  void words(String text, {bool isFinal = false}) =>
      _onWords?.call(text, isFinal);
  void error() => _onError?.call('error_no_match');
  void done() => _onDone?.call();

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) {
    starts++;
    _onWords = onWords;
    _onError = onError;
    _onDone = onDone;
    if (hangOnStart && starts == 1) return _hang.future;
    return Future.value(startResult);
  }

  @override
  Future<void> stop() async => stops++;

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
  final List<String> messages = [];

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
        draftId: 'draft-142',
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

  @override
  Future<void> submitClarification(String message) async {
    messages.add(message);
  }
}

class _PlanTask extends TaskProvider {
  _PlanTask(this.candidate);

  @override
  PlanCandidateModel candidate;

  final List<String> instructions = [];

  @override
  Future<void> adjustCandidateByInstruction(String instruction) async {
    instructions.add(instruction);
  }

  @override
  Future<void> confirmCandidateOnBackend({bool allowPartial = false}) async {
    throw const ApiException('giả lập: không chuyển màn');
  }

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) => false;
}

PlanCandidateModel _candidate() {
  final start = DateTime.now().add(const Duration(hours: 2));
  return PlanCandidateModel.fromJson({
    'candidate_id': 'cand-142',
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
}

/// Mô tả một màn có nút "Chỉnh sửa" bằng giọng nói.
class _VoiceScreen {
  const _VoiceScreen(this.name, this.buttonKey, this.open, this.handled);

  final String name;
  final String buttonKey;
  final Future<TaskProvider> Function(
      WidgetTester tester, PlanCommandListener listener) open;

  /// Các câu nói màn đã gửi đi xử lý.
  final List<String> Function(TaskProvider task) handled;
}

Future<void> _pumpScreen(
    WidgetTester tester, TaskProvider task, Widget screen) async {
  tester.view.physicalSize = const Size(900, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(task.dispose);
  await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
    value: task,
    child: MaterialApp(home: screen),
  ));
  await tester.pumpAndSettle();
}

final _screens = [
  _VoiceScreen(
    'Tóm tắt công việc (UF1)',
    'summary-voice-command',
    (tester, listener) async {
      final task = _SummaryTask();
      TaskSummaryScreen.debugResetRecap();
      await _pumpScreen(
        tester,
        task,
        TaskSummaryScreen(speaker: _SilentSpeaker(), listener: listener),
      );
      return task;
    },
    (task) => (task as _SummaryTask).messages,
  ),
  _VoiceScreen(
    'Kế hoạch đề xuất (UF2)',
    'plan-voice-command',
    (tester, listener) async {
      final task = _PlanTask(_candidate());
      await _pumpScreen(
        tester,
        task,
        CandidateReviewScreen(speaker: _SilentSpeaker(), listener: listener),
      );
      return task;
    },
    (task) => (task as _PlanTask).instructions,
  ),
];

Future<void> _tapMic(WidgetTester tester, String key) async {
  final button = find.byKey(ValueKey(key));
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pump();
}

class _PendingPlatform extends Fake implements RecordPlatform {
  final gate = Completer<void>();
  final startCalled = Completer<void>();

  @override
  Future<void> create(String recorderId) async {}
  @override
  Stream<RecordState> onStateChanged(String recorderId) => const Stream.empty();
  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      true;
  @override
  Future<void> start(String recorderId, RecordConfig config,
      {required String path}) async {
    if (!startCalled.isCompleted) {
      firstId = recorderId;
      startCalled.complete();
      await gate.future;
    } else {
      retryId = recorderId;
    }
  }

  String? firstId;
  String? retryId;
  final canceled = <String>[];
  @override
  Future<void> dispose(String recorderId) async {}
  @override
  Future<void> cancel(String recorderId) async {
    canceled.add(recorderId);
  }
}

void main() {
  test('immediate speech should not be discarded as silence', () {
    final initial = DateTime.utc(2026, 12, 12);
    final samples = <double>[-21, -22, -20, -25, -19, -28, -24, -27, -20, -23];
    for (final withQuietSample in [true, false]) {
      final tracker =
          SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
      int? endpoint;
      final data = <double>[
        if (withQuietSample) -60,
        ...samples,
        ...List.filled(40, -65.0)
      ];
      for (int k = 0; k < data.length; k++) {
        if (tracker.onSample(
            data[k], initial.add(Duration(milliseconds: k * 200)))) {
          endpoint = k * 200;
          break;
        }
      }
      expect(tracker.hasDetectedSpeech, isTrue);
      expect(endpoint, isNotNull);
    }
  });

  test('late listen A must not stop active retry B', () async {
    final gate = Completer<void>();
    final speech = _FakeSpeech(listenGate: gate);
    final svc = OnDeviceSpeechService(
        speech: speech, startTimeout: const Duration(milliseconds: 100));
    Future<bool> begin() =>
        svc.start(onWords: (_, __) {}, onDone: () {}, onError: (_) {});
    expect(await begin(), isFalse);
    expect(await begin(), isTrue);
    final stops = speech.stopCalls;
    expect(speech.listening, isTrue);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final stillListening = speech.listening;
    await svc.dispose();
    expect(stillListening, isTrue);
    expect(speech.stopCalls, stops);
  });
  for (final s in _screens) {
    testWidgets('stale 32s timer must not stop active retry B: ${s.name}',
        (tester) async {
      final l = _ScriptedListener(hangOnStart: true);
      await s.open(tester, l);
      await _tapMic(tester, s.buttonKey);
      await tester.pump(const Duration(seconds: 30));
      await _tapMic(tester, s.buttonKey);
      await tester.pumpAndSettle();
      await _tapMic(tester, s.buttonKey);
      expect(l.starts, 2);
      final stops = l.stops;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(l.stops, stops);
    });
  }

  test('steady high background without speech is not a voice', () {
    final tracker =
        SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
    for (var n = 0; n < 40; n++) {
      tracker.onSample(
          -22, DateTime.utc(2026).add(Duration(milliseconds: n * 200)));
    }
    expect(tracker.hasDetectedSpeech, isFalse);
  });

  test(
      'record 5.x: stalled native start releases UI and retry before the original call returns',
      () async {
    final old = RecordPlatform.instance;
    final platform = _PendingPlatform();
    RecordPlatform.instance = platform;
    addTearDown(() {
      RecordPlatform.instance = old;
    });
    final dir = await Directory.systemTemp.createTemp('uf1_142_');
    addTearDown(() => dir.delete(recursive: true));
    final svc = Uf1VoiceRecorderService(
        startTimeout: const Duration(milliseconds: 100),
        tempDirectoryProvider: () async => dir);
    addTearDown(svc.dispose);
    addTearDown(() {
      if (!platform.gate.isCompleted) platform.gate.complete();
    });
    await expectLater(
        svc.start().timeout(const Duration(seconds: 2)),
        throwsA(isA<RecorderException>()
            .having((e) => e.errorCode, 'code', 'MIC_START_FAILED')));
    expect(svc.isRecording, isFalse);
    expect(platform.startCalled.isCompleted, isTrue);
    await svc.start().timeout(const Duration(seconds: 2));
    expect(svc.isRecording, isTrue);
    expect(platform.retryId, isNotNull);
    expect(platform.retryId, isNot(platform.firstId));
    platform.gate.complete();
    await pumpEventQueue();
    expect(platform.canceled, [platform.firstId]);
    expect(svc.isRecording, isTrue);
  });

  group('OnDeviceSpeechService (#142)', () {
    test('khởi tạo nhận diện treo → start trả false sau startTimeout',
        () async {
      final gate = Completer<void>();
      final speech = _FakeSpeech(initGate: gate);
      final service = OnDeviceSpeechService(
        speech: speech,
        startTimeout: const Duration(milliseconds: 80),
      );
      final started = await service
          .start(onWords: (_, __) {}, onError: (_) {}, onDone: () {})
          .timeout(const Duration(seconds: 2));
      expect(started, isFalse);
      expect(speech.listenCalls, 0);

      // Khởi tạo xong muộn: lượt cũ đã bỏ, không bật nghe ngầm.
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(speech.listenCalls, 0);
      expect(speech.listening, isFalse);
    });

    test('listen treo rồi mới bật xong → tự tắt, không nghe ngầm', () async {
      final gate = Completer<void>();
      final speech = _FakeSpeech(listenGate: gate);
      final service = OnDeviceSpeechService(
        speech: speech,
        startTimeout: const Duration(milliseconds: 80),
      );
      var doneCount = 0;
      final started = await service.start(
          onWords: (_, __) {}, onError: (_) {}, onDone: () => doneCount++);
      expect(started, isFalse);
      final stopsAfterTimeout = speech.stopCalls;

      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(speech.stopCalls, greaterThan(stopsAfterTimeout));
      expect(speech.listening, isFalse);
      expect(doneCount, 0);
    });

    test('lượt sau khi bị treo vẫn bật được bình thường', () async {
      final gate = Completer<void>();
      final speech = _FakeSpeech(initGate: gate);
      final service = OnDeviceSpeechService(
        speech: speech,
        startTimeout: const Duration(milliseconds: 80),
      );
      expect(
          await service.start(
              onWords: (_, __) {}, onError: (_) {}, onDone: () {}),
          isFalse);
      gate.complete();
      expect(
          await service.start(
              onWords: (_, __) {}, onError: (_) {}, onDone: () {}),
          isTrue);
      expect(speech.listening, isTrue);
      await service.stop();
    });

    test('kết quả tạm lặp cùng một chữ không làm lùi giờ tự dừng', () async {
      final speech = _FakeSpeech();
      final service = OnDeviceSpeechService(
        speech: speech,
        silenceTimeout: const Duration(milliseconds: 120),
        noSpeechTimeout: const Duration(seconds: 5),
        autoStopOnSilence: true,
      );
      var doneCount = 0;
      expect(
          await service.start(
              onWords: (_, __) {}, onError: (_) {}, onDone: () => doneCount++),
          isTrue);
      speech.partial('đổi tên bước đầu');
      for (var i = 0; i < 4; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        speech.partial('đổi tên bước đầu');
      }
      // 160ms sau chữ cuối cùng đổi: đã quá 120ms im.
      expect(doneCount, 1);
      expect(speech.stopCalls, 1);
    });

    test('nghe quá maxListen → tự dừng dù vẫn có chữ mới', () async {
      final speech = _FakeSpeech();
      final service = OnDeviceSpeechService(
        speech: speech,
        silenceTimeout: const Duration(seconds: 5),
        maxListen: const Duration(milliseconds: 150),
      );
      var doneCount = 0;
      await service.start(
          onWords: (_, __) {}, onError: (_) {}, onDone: () => doneCount++);
      for (var i = 0; i < 5; i++) {
        speech.partial('câu $i');
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(doneCount, 1);
    });

    test('mặc định dùng mốc chung: 4s im, 7s chưa nói, 5s bật mic', () {
      final service = OnDeviceSpeechService(speech: _FakeSpeech());
      expect(service.silenceTimeout, const Duration(seconds: 4));
      expect(service.noSpeechTimeout, const Duration(seconds: 7));
      expect(service.startTimeout, const Duration(seconds: 5));
    });
  });

  for (final screen in _screens) {
    group('${screen.name}: mic không kẹt "Đang nghe…" (#142)', () {
      testWidgets('bật mic không trả lời → tự thoát và báo bấm lại',
          (tester) async {
        final listener = _ScriptedListener(hangOnStart: true);
        final task = await screen.open(tester, listener);
        await _tapMic(tester, screen.buttonKey);
        expect(find.text('Đang mở mic…'), findsOneWidget);
        expect(find.text('Đang nghe…'), findsNothing);

        await tester.pump(const Duration(seconds: 15));
        await tester.pump(kVoicePermissionPromptTimeout);
        await tester.pump();

        expect(find.text('Đang nghe…'), findsNothing);
        expect(find.text('Đang mở mic…'), findsNothing);
        expect(find.text(planVoiceMicUnavailableMessage), findsOneWidget);
        expect(listener.stops, greaterThanOrEqualTo(1));
        expect(screen.handled(task), isEmpty);
        await tester.pumpAndSettle(const Duration(seconds: 5));
      });

      testWidgets('từ chối mic (start trả false) → thoát ngay', (tester) async {
        final listener = _ScriptedListener(startResult: false);
        final task = await screen.open(tester, listener);
        await _tapMic(tester, screen.buttonKey);
        await tester.pump();
        expect(find.text('Đang nghe…'), findsNothing);
        expect(find.text(planVoiceMicUnavailableMessage), findsOneWidget);
        expect(screen.handled(task), isEmpty);
        await tester.pumpAndSettle(const Duration(seconds: 5));
      });

      testWidgets('nhận diện báo lỗi (im từ đầu) → thoát, không gửi gì',
          (tester) async {
        final listener = _ScriptedListener();
        final task = await screen.open(tester, listener);
        await _tapMic(tester, screen.buttonKey);
        listener.error();
        await tester.pumpAndSettle();
        expect(find.text('Đang nghe…'), findsNothing);
        expect(screen.handled(task), isEmpty);
      });

      testWidgets('nói rồi im (dịch vụ báo xong) → xử lý câu nói đúng một lần',
          (tester) async {
        final listener = _ScriptedListener();
        final task = await screen.open(tester, listener);
        await _tapMic(tester, screen.buttonKey);
        listener.words('dời bước 1 sang ngày mai');
        await tester.pump();
        listener.done();
        // Kết quả cuối và "xong" tới muộn lần nữa: bỏ qua.
        listener.words('dời bước 1 sang ngày mai', isFinal: true);
        listener.done();
        await tester.pumpAndSettle();
        expect(find.text('Đang nghe…'), findsNothing);
        expect(screen.handled(task), hasLength(1));
      });

      testWidgets('đi nền khi đang nghe → tắt mic, câu tới muộn bị bỏ',
          (tester) async {
        final listener = _ScriptedListener();
        final task = await screen.open(tester, listener);
        await _tapMic(tester, screen.buttonKey);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(find.text('Đang nghe…'), findsNothing);
        expect(listener.stops, greaterThanOrEqualTo(1));
        listener.words('dời bước 1 sang ngày mai', isFinal: true);
        listener.done();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
        expect(screen.handled(task), isEmpty);
      });
    });
  }
}

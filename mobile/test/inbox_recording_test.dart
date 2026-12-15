import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_endpointing.dart';
import 'package:record/record.dart';

class _OfflineAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<List<int>>? requestStream, Future<void>? cancelFuture) async {
    throw DioException(
      requestOptions: options,
      type: DioExceptionType.connectionError,
      message: 'Offline',
    );
  }

  @override
  void close({bool force = false}) {}
}

class _TestClock implements Clock {
  _TestClock(this.nowTime);
  DateTime nowTime;

  @override
  DateTime now() => nowTime;

  void advance(Duration d) => nowTime = nowTime.add(d);
}

/// Bộ thu giả cho #92: điều khiển được âm lượng và lỗi khi bắt đầu.
class _FakeRecorder extends AudioRecorderService {
  _FakeRecorder({this.startError}) : super.taskEntry();

  RecorderException? startError;
  Completer<void>? startGate;
  Completer<void>? cancelGate;
  final amplitude = StreamController<double>.broadcast();
  int startCalls = 0;
  int cancelCalls = 0;
  Duration? lastMaxDuration;
  bool? enhancementAtStart;
  bool _recording = false;

  @override
  bool get isRecording => _recording;

  @override
  Future<void> start({
    Duration maxDuration = AudioRecorderService.defaultMaxDuration,
  }) async {
    startCalls++;
    lastMaxDuration = maxDuration;
    enhancementAtStart = voiceEnhancement;
    if (startGate != null) await startGate!.future;
    if (startError != null) throw startError!;
    _recording = true;
  }

  @override
  Stream<double> amplitudeDb({
    Duration interval = const Duration(milliseconds: 200),
  }) =>
      amplitude.stream;

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    _recording = false;
    return const ThoughtRecording(
      path: '/data/thoughts/thought_inbox.m4a',
      duration: Duration(seconds: 6),
      sizeBytes: 4096,
    );
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    if (cancelGate != null) await cancelGate!.future;
    _recording = false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiSession.current = ApiSession('user_inbox', token: 'token');
  });

  tearDown(() => ApiSession.current = null);

  Future<FocusProvider> buildProvider(
    _FakeRecorder recorder,
    _TestClock clock, {
    InMemoryRunRepository? runRepo,
    bool autoStopOnSilence = true,
  }) async {
    final provider = FocusProvider(
      clock: clock,
      timer: FocusTimerService(clock: clock),
      recorder: recorder,
      repository: runRepo ?? InMemoryRunRepository(),
      thoughtRepository: InMemoryThoughtRepository(),
      outboxRepository: InMemoryOutboxRepository(),
      autoStopOnSilence: autoStopOnSilence,
    );
    await provider.restore();
    return provider;
  }

  test('Ngoài phiên: bấm ghi rồi dừng thì lưu 1 bản ghi âm mới, không gắn phiên',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    provider.onInboxRecordingSaved = saved.add;

    expect(provider.isActiveRun, isFalse);
    expect(provider.canRecordInInbox, isTrue);

    await provider.beginInboxRecording();
    expect(provider.inboxRecordingState, InboxRecordingState.recording);
    // Giới hạn của service phải dài hơn giới hạn Kho lưu trữ để callback
    // tự dừng của UF4 không bao giờ lưu nhầm bản này thành suy nghĩ trong phiên.
    expect(recorder.lastMaxDuration! > FocusProvider.inboxMaxRecording, isTrue);

    clock.advance(const Duration(seconds: 6));
    expect(provider.inboxRecordingElapsed, const Duration(seconds: 6));
    await provider.stopAndSaveInboxRecording();

    expect(provider.inboxRecordingState, InboxRecordingState.idle);
    expect(provider.thoughts, hasLength(1));
    final thought = provider.thoughts.first;
    expect(thought.inputType, 'audio');
    expect(thought.localAudioPath, '/data/thoughts/thought_inbox.m4a');
    expect(thought.sourceRunId, isNull);
    expect(thought.serverRunId, isNull);
    expect(thought.textContent, isNull);
    expect(thought.linkedDraftId, isNull);
    expect(thought.storageLabel, 'Ghi âm đã được lưu vào máy');
    expect(saved.single.clientThoughtId, thought.clientThoughtId);
    expect(provider.canUndoThought, isTrue);
    expect(provider.stage, FocusStage.ended);
  });

  test('Tự dừng và lưu sau 4 giây im lặng kể từ khi đã nói', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    provider.onInboxRecordingSaved = saved.add;

    await provider.beginInboxRecording();
    Future<void> sample(double db) async {
      recorder.amplitude.add(db);
      await pumpEventQueue();
    }

    // Im lặng trước khi nói không được tự dừng.
    await sample(-60);
    clock.advance(const Duration(seconds: 5));
    await sample(-60);
    expect(provider.isInboxRecording, isTrue);

    await sample(-20); // đang nói (liên tục ≥ 300ms)
    clock.advance(const Duration(milliseconds: 400));
    await sample(-20);
    await sample(-60); // bắt đầu im lặng
    clock.advance(const Duration(seconds: 2));
    await sample(-60);
    expect(provider.isInboxRecording, isTrue);

    clock.advance(const Duration(seconds: 2));
    await sample(-60); // đủ 4 giây im lặng
    expect(provider.isInboxRecording, isFalse);
    expect(saved, hasLength(1));
    expect(provider.thoughts, hasLength(1));
  });

  test('Phòng có tiếng ồn nền: vẫn tự lưu khi ngừng nói, bật lọc ồn khi thu',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    provider.onInboxRecordingSaved = saved.add;

    await provider.beginInboxRecording();
    expect(recorder.enhancementAtStart, isTrue);
    expect(recorder.voiceEnhancement, isFalse,
        reason: 'Cất suy nghĩ trong phiên giữ cấu hình thu cũ');
    Future<void> sample(double db) async {
      recorder.amplitude.add(db);
      await pumpEventQueue();
    }

    // Nền ồn -38 dB (trên ngưỡng -45 dB cũ) trước khi nói: không tự dừng.
    await sample(-38);
    clock.advance(const Duration(seconds: 5));
    await sample(-38);
    expect(provider.isInboxRecording, isTrue);

    await sample(-18); // đang nói
    clock.advance(const Duration(milliseconds: 500));
    await sample(-26); // vẫn đang nói, nhỏ hơn đỉnh nhưng chưa phải im lặng
    clock.advance(const Duration(seconds: 3));
    await sample(-24);
    expect(provider.isInboxRecording, isTrue);

    await sample(-38); // ngừng nói, chỉ còn tiếng ồn nền
    clock.advance(const Duration(seconds: 2));
    await sample(-37);
    expect(provider.isInboxRecording, isTrue);
    clock.advance(const Duration(seconds: 2));
    await sample(-38);
    expect(provider.isInboxRecording, isFalse);
    expect(saved, hasLength(1));
  });

  test('Phòng yên tĩnh: lọc ồn báo -Infinity khi im vẫn được tính là im lặng',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    provider.onInboxRecordingSaved = saved.add;

    await provider.beginInboxRecording();
    Future<void> sample(double db) async {
      recorder.amplitude.add(db);
      await pumpEventQueue();
    }

    await sample(double.negativeInfinity); // vừa bấm, chưa nói
    clock.advance(const Duration(milliseconds: 200));
    await sample(-3); // đang nói
    clock.advance(const Duration(milliseconds: 400));
    await sample(-5);
    clock.advance(const Duration(milliseconds: 100));
    await sample(double.negativeInfinity); // ngừng nói: im tuyệt đối
    clock.advance(const Duration(seconds: 2));
    await sample(double.negativeInfinity);
    expect(provider.isInboxRecording, isTrue);
    clock.advance(const Duration(seconds: 2));
    await sample(double.negativeInfinity);
    expect(provider.isInboxRecording, isFalse);
    expect(saved, hasLength(1));
  });

  test('Tiếng động lẻ ở phòng ồn không bị tính là đã nói (không tự lưu clip rỗng)',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    provider.onInboxRecordingSaved = saved.add;

    await provider.beginInboxRecording();
    Future<void> sample(double db) async {
      recorder.amplitude.add(db);
      await pumpEventQueue();
    }

    for (var i = 0; i < 4; i++) {
      await sample(-38); // nền ồn
      clock.advance(const Duration(milliseconds: 200));
    }
    await sample(-20); // tiếng cộc 1 mẫu
    clock.advance(const Duration(milliseconds: 200));
    for (var i = 0; i < 25; i++) {
      await sample(-38);
      clock.advance(const Duration(milliseconds: 200));
    }
    expect(provider.isInboxRecording, isTrue,
        reason: '5 giây chỉ có nền ồn sau tiếng cộc: chưa nói gì nên chưa lưu');
    expect(saved, isEmpty);
  });

  test('Bấm mic 2 lần khi micro đang khởi động chỉ gọi start 1 lần', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder()..startGate = Completer<void>();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);

    final first = provider.beginInboxRecording();
    await pumpEventQueue();
    expect(provider.inboxRecordingState, InboxRecordingState.starting);
    await provider.beginInboxRecording();
    recorder.startGate!.complete();
    await first;

    expect(recorder.startCalls, 1);
    expect(provider.isInboxRecording, isTrue);
  });

  test('Rời màn khi micro đang khởi động: hủy ngay sau khi khởi động, không thu ngầm',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder()..startGate = Completer<void>();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);

    final begin = provider.beginInboxRecording();
    await pumpEventQueue();
    await provider.cancelInboxRecording(); // màn Hộp dispose gọi hàm này
    recorder.startGate!.complete();
    await begin;

    expect(recorder.cancelCalls, 1);
    expect(recorder.isRecording, isFalse);
    expect(provider.inboxRecordingState, InboxRecordingState.idle);
    expect(provider.thoughts, isEmpty);
  });

  test('Đang hủy thì Dừng / hết giờ im lặng không lưu chồng lên', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    provider.onInboxRecordingSaved = saved.add;

    await provider.beginInboxRecording();
    recorder.cancelGate = Completer<void>();
    final cancel = provider.cancelInboxRecording();
    expect(provider.inboxRecordingState, InboxRecordingState.cancelling);
    await provider.stopAndSaveInboxRecording();
    recorder.cancelGate!.complete();
    await cancel;

    expect(saved, isEmpty);
    expect(provider.thoughts, isEmpty);
    expect(provider.inboxRecordingState, InboxRecordingState.idle);
  });

  test('Provider bị hủy khi đang thu trong Hộp thì hủy luôn bản ghi', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);

    await provider.beginInboxRecording();
    provider.dispose();
    await pumpEventQueue();

    expect(recorder.cancelCalls, 1);
    expect(recorder.isRecording, isFalse);
  });

  test('Thiếu quyền micro: báo lỗi rõ, không tạo bản ghi', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder(
      startError: const RecorderException(
        'Chưa có quyền dùng micro.',
        errorCode: 'MIC_PERMISSION_DENIED',
      ),
    );
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final errors = <String>[];
    provider.onInboxRecordingFailed = errors.add;

    await provider.beginInboxRecording();

    expect(provider.inboxRecordingState, InboxRecordingState.idle);
    expect(provider.thoughts, isEmpty);
    expect(errors.single, contains('quyền micro'));
    // Lỗi ngoài phiên không được ăn vào bộ đếm 3 lần của UF4.
    expect(recorder.failedAttempts, 0);
  });

  test('Hủy khi đang thu: không lưu gì', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);

    await provider.beginInboxRecording();
    await provider.cancelInboxRecording();

    expect(recorder.cancelCalls, 1);
    expect(provider.inboxRecordingState, InboxRecordingState.idle);
    expect(provider.thoughts, isEmpty);
  });

  test('Đang có phiên tập trung thì không cho ghi trong Kho lưu trữ', () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final runRepo = InMemoryRunRepository();
    await runRepo.saveActiveRun({
      'session': {
        'session_id': 'session_92',
        'task_id': 'task_1',
        'step_id': 'step_1',
        'schedule_revision': 1,
        'task_title': 'Task',
        'step_title': 'Step',
        'scheduled_start': clock.now().toIso8601String(),
        'scheduled_end':
            clock.now().add(const Duration(minutes: 25)).toIso8601String(),
        'work_seconds': 1500,
        'rest_seconds': 300,
        'micro_task_text': 'warmup',
        'segments': [
          {'kind': 'work', 'duration_seconds': 1500},
        ],
      },
      'stage': 'active',
      'run_ends_at':
          clock.now().add(const Duration(minutes: 25)).toIso8601String(),
      'timer_deadline':
          clock.now().add(const Duration(minutes: 25)).toIso8601String(),
      'timer_duration': 1500,
    });
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock, runRepo: runRepo);
    addTearDown(provider.dispose);
    await provider.resumeRecoveredRun();
    final errors = <String>[];
    provider.onInboxRecordingFailed = errors.add;

    expect(provider.isActiveRun, isTrue);
    expect(provider.canRecordInInbox, isFalse);
    await provider.beginInboxRecording();

    expect(recorder.startCalls, 0);
    expect(errors.single, contains('phiên tập trung'));
  });

  for (final scale in [1.3, 2.0]) {
    testWidgets(
        'Kho lưu trữ ở 320dp chữ ${scale}×: nút mic và hàng "Đang ghi âm" không tràn',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
      final recorder = _FakeRecorder();
      final dio = Dio()..httpClientAdapter = _OfflineAdapter();
      final focus = FocusProvider(
        clock: clock,
        timer: FocusTimerService(clock: clock),
        recorder: recorder,
        api: ApiClient(dio: dio),
        repository: InMemoryRunRepository(),
        thoughtRepository: InMemoryThoughtRepository(),
        outboxRepository: InMemoryOutboxRepository(),
      );
      final tasks = TaskProvider(ownerId: 'user_inbox');
      addTearDown(() {
        focus.dispose();
        tasks.dispose();
      });

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ChangeNotifierProvider<TaskProvider>.value(value: tasks),
        ],
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const ThoughtInboxScreen(),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 300));

      final mic = find.byKey(const ValueKey('thought-inbox-record'));
      expect(mic, findsOneWidget);
      expect(tester.takeException(), isNull);

      // Nút mic còn dừng AudioPlayer (plugin không có trong test) trước khi
      // thu, nên gọi thẳng provider để dựng trạng thái đang ghi.
      await tester.runAsync(focus.beginInboxRecording);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('thought-inbox-recording-row')),
          findsOneWidget);
      expect(find.textContaining('Đang ghi âm'), findsOneWidget);
      expect(find.byKey(const ValueKey('thought-inbox-record-cancel')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('thought-inbox-record-stop')),
          findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('thought-inbox-record-cancel')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('thought-inbox-recording-row')),
          findsNothing);
      expect(recorder.cancelCalls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  // -------------------------------------------------------------------------
  // #142: mốc im lặng dùng chung cho Hộp suy nghĩ và Cất suy nghĩ trong phiên.
  // -------------------------------------------------------------------------

  test('#142 Hộp suy nghĩ: bấm mà không nói gì 7 giây thì bỏ bản thu, báo thử lại',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await buildProvider(recorder, clock);
    addTearDown(provider.dispose);
    final saved = <ThoughtRecord>[];
    final errors = <String>[];
    provider.onInboxRecordingSaved = saved.add;
    provider.onInboxRecordingFailed = errors.add;

    await provider.beginInboxRecording();
    recorder.amplitude.add(-60);
    await pumpEventQueue();
    clock.advance(kVoiceNoSpeechTimeout - const Duration(milliseconds: 1));
    recorder.amplitude.add(-60);
    await pumpEventQueue();
    expect(provider.isInboxRecording, isTrue);

    clock.advance(const Duration(milliseconds: 1));
    recorder.amplitude.add(-60);
    await pumpEventQueue();
    expect(provider.inboxRecordingState, InboxRecordingState.idle);
    expect(recorder.cancelCalls, 1);
    expect(saved, isEmpty);
    expect(provider.thoughts, isEmpty);
    expect(errors.single, contains('Chưa nghe thấy bạn nói'));
  });

  Future<FocusProvider> activeRunProvider(
      _FakeRecorder recorder, _TestClock clock) async {
    final runRepo = InMemoryRunRepository();
    await runRepo.saveActiveRun({
      'session': {
        'session_id': 'session_142',
        'task_id': 'task_1',
        'step_id': 'step_1',
        'schedule_revision': 1,
        'task_title': 'Task',
        'step_title': 'Step',
        'scheduled_start': clock.now().toIso8601String(),
        'scheduled_end':
            clock.now().add(const Duration(minutes: 25)).toIso8601String(),
        'work_seconds': 1500,
        'rest_seconds': 300,
        'micro_task_text': 'warmup',
        'segments': [
          {'kind': 'work', 'duration_seconds': 1500},
        ],
      },
      'stage': 'active',
      'run_ends_at':
          clock.now().add(const Duration(minutes: 25)).toIso8601String(),
      'timer_deadline':
          clock.now().add(const Duration(minutes: 25)).toIso8601String(),
      'timer_duration': 1500,
    });
    final provider = await buildProvider(recorder, clock, runRepo: runRepo);
    await provider.resumeRecoveredRun();
    expect(provider.isActiveRun, isTrue);
    return provider;
  }

  test('#142 Cất suy nghĩ trong phiên: nói rồi im 4 giây thì tự lưu, phiên chạy tiếp',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await activeRunProvider(recorder, clock);
    addTearDown(provider.dispose);
    Future<void> sample(double db) async {
      recorder.amplitude.add(db);
      await pumpEventQueue();
    }

    await provider.beginRecording();
    expect(provider.isRecording, isTrue);
    expect(recorder.enhancementAtStart, isFalse,
        reason: 'Cất suy nghĩ trong phiên giữ cấu hình thu cũ');
    await sample(-55);
    clock.advance(const Duration(milliseconds: 200));
    await sample(-20);
    clock.advance(const Duration(milliseconds: 200));
    await sample(-22);
    await sample(-60);
    clock.advance(const Duration(milliseconds: 3999));
    await sample(-60);
    expect(provider.isRecording, isTrue);

    clock.advance(const Duration(milliseconds: 1));
    await sample(-60);
    expect(provider.isRecording, isFalse);
    expect(provider.thoughts, hasLength(1));
    expect(provider.thoughts.single.inputType, 'audio');
    expect(provider.stage, FocusStage.active);
    expect(provider.isActiveRun, isTrue);

    // Thả nút sau khi đã tự lưu: không lưu thêm bản nào.
    await provider.stopAndSaveThought();
    expect(provider.thoughts, hasLength(1));
  });

  test('#142 Cất suy nghĩ trong phiên: giữ nút mà không nói gì thì bỏ bản thu',
      () async {
    final clock = _TestClock(DateTime.utc(2026, 12, 11, 10));
    final recorder = _FakeRecorder();
    final provider = await activeRunProvider(recorder, clock);
    addTearDown(provider.dispose);

    await provider.beginRecording();
    recorder.amplitude.add(-60);
    await pumpEventQueue();
    clock.advance(kVoiceNoSpeechTimeout);
    recorder.amplitude.add(-60);
    await pumpEventQueue();

    expect(provider.isRecording, isFalse);
    expect(recorder.cancelCalls, 1);
    expect(provider.thoughts, isEmpty);
    expect(provider.lastError, contains('Chưa nghe thấy bạn nói'));
    expect(provider.stage, FocusStage.active);
    expect(provider.recordingAttempts, 0,
        reason: 'không nói gì không phải lỗi thu, không tính vào 3 lần thử');
  });

  test('#142 Lần thu thứ hai vẫn đọc được âm lượng (stream của record chỉ nghe được 1 lần)',
      () async {
    final native = _SingleListenRecorder();
    final service = AudioRecorderService.withRecorder(native);

    final first = <double>[];
    final sub1 = service.amplitudeDb().listen(first.add);
    native.emit(-30);
    await pumpEventQueue();
    await sub1.cancel();

    final second = <double>[];
    final sub2 = service.amplitudeDb().listen(second.add);
    native.emit(-25);
    await pumpEventQueue();
    await sub2.cancel();

    expect(first, [-30]);
    expect(second, [-25]);
    expect(native.amplitudeCalls, 2,
        reason: 'mỗi lần thu phải gọi lại để record bật lại bộ đo âm');
  });
}

/// Giống `record` 5.2.1: mọi lần gọi trả CÙNG một stream một-người-nghe.
class _SingleListenRecorder extends Fake implements AudioRecorder {
  final _controller = StreamController<Amplitude>();
  int amplitudeCalls = 0;

  void emit(double db) => _controller.add(Amplitude(current: db, max: db));

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) {
    amplitudeCalls++;
    return _controller.stream;
  }
}

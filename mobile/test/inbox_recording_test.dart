import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/timer_service.dart';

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
  }) async {
    final provider = FocusProvider(
      clock: clock,
      timer: FocusTimerService(clock: clock),
      recorder: recorder,
      repository: runRepo ?? InMemoryRunRepository(),
      thoughtRepository: InMemoryThoughtRepository(),
      outboxRepository: InMemoryOutboxRepository(),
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
    // Giới hạn của service phải dài hơn giới hạn Hộp suy nghĩ để callback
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

  test('Tự dừng và lưu sau 3,8 giây im lặng kể từ khi đã nói', () async {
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

    await sample(-20); // đang nói
    await sample(-60); // bắt đầu im lặng
    clock.advance(const Duration(seconds: 2));
    await sample(-60);
    expect(provider.isInboxRecording, isTrue);

    clock.advance(const Duration(seconds: 2));
    await sample(-60); // tổng 4 giây im lặng ≥ 3,8 giây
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

    await sample(-3); // đang nói
    clock.advance(const Duration(milliseconds: 500));
    await sample(double.negativeInfinity); // ngừng nói: im tuyệt đối
    clock.advance(const Duration(seconds: 2));
    await sample(double.negativeInfinity);
    expect(provider.isInboxRecording, isTrue);
    clock.advance(const Duration(seconds: 2));
    await sample(double.negativeInfinity);
    expect(provider.isInboxRecording, isFalse);
    expect(saved, hasLength(1));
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

  test('Đang có phiên tập trung thì không cho ghi trong Hộp suy nghĩ', () async {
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
}

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DelayedRecorder extends AudioRecorderService {
  _DelayedRecorder() : super.taskEntry();

  final gate = Completer<void>();
  int starts = 0;
  bool active = false;

  @override
  Future<void> start({
    Duration maxDuration = AudioRecorderService.defaultMaxDuration,
  }) async {
    starts++;
    await gate.future;
    active = true;
  }

  @override
  Future<void> cancel() async {
    active = false;
  }

  @override
  Stream<double> amplitudeDb({
    Duration interval = const Duration(milliseconds: 200),
  }) =>
      const Stream<double>.empty();
}

Future<FocusProvider> _runningFocus(_DelayedRecorder recorder) async {
  final clock = FakeClock(DateTime.utc(2026, 12, 13, 10));
  final end = clock.now().add(const Duration(minutes: 25)).toIso8601String();
  final runs = InMemoryRunRepository();
  await runs.saveActiveRun({
    'session': {
      'session_id': 'uf4-slow-start',
      'task_title': 'Soạn báo cáo',
      'step_title': 'Phân tích',
      'scheduled_start': clock.now().toIso8601String(),
      'scheduled_end': end,
      'work_seconds': 1500,
      'rest_seconds': 0,
      'segments': [
        {'kind': 'work', 'duration_seconds': 1500},
      ],
    },
    'stage': 'active',
    'run_ends_at': end,
    'timer_deadline': end,
    'timer_duration': 1500,
  });
  final focus = FocusProvider(
    clock: clock,
    recorder: recorder,
    repository: runs,
    thoughtRepository: InMemoryThoughtRepository(),
    outboxRepository: InMemoryOutboxRepository(),
  );
  await focus.restore();
  await focus.resumeRecoveredRun();
  expect(focus.stage, FocusStage.active);
  expect(focus.timer.isRunning, isTrue);
  return focus;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('UF4 drops late microphone startup after the session ends', () async {
    final recorder = _DelayedRecorder();
    final focus = await _runningFocus(recorder);
    addTearDown(focus.dispose);

    final pending = focus.beginRecording();
    await focus.endEarly();
    expect(focus.stage, FocusStage.ended);
    expect(focus.canRecordInInbox, isFalse);
    recorder.gate.complete();
    await pending;

    expect(recorder.active, isFalse);
    expect(focus.isRecording, isFalse);
    expect(focus.canRecordInInbox, isTrue);
    expect(focus.thoughts, isEmpty);
    expect(focus.stage, FocusStage.ended);
  });

  test('UF4 ignores duplicate starts and can retry after cancel', () async {
    final recorder = _DelayedRecorder();
    final focus = await _runningFocus(recorder);
    addTearDown(focus.dispose);

    final first = focus.beginRecording();
    final duplicate = focus.beginRecording();
    expect(recorder.starts, 1);
    await focus.cancelRecording();
    recorder.gate.complete();
    await Future.wait([first, duplicate]);
    expect(recorder.active, isFalse);
    expect(focus.isRecording, isFalse);
    expect(focus.recordingAttempts, 0);

    await focus.beginRecording();
    expect(recorder.starts, 2);
    expect(focus.isRecording, isTrue);
    await focus.cancelRecording();
  });

  test('UF4 cancels a recorder that starts after disposal', () async {
    final recorder = _DelayedRecorder();
    final focus = await _runningFocus(recorder);
    final pending = focus.beginRecording();
    focus.dispose();
    recorder.gate.complete();
    await pending;
    expect(recorder.active, isFalse);
  });

  test('UF4 startup failure cannot replace check-in with a retry screen',
      () async {
    final recorder = _DelayedRecorder();
    final focus = await _runningFocus(recorder);
    addTearDown(focus.dispose);
    final pending = focus.beginRecording();
    await focus.endEarly();
    recorder.gate.completeError(const RecorderException('Không có quyền mic.'));
    await pending;

    expect(focus.stage, FocusStage.ended);
    expect(focus.recordingAttempts, 0);
    expect(focus.lastError, isNull);
  });
}

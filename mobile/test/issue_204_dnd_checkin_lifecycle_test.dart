import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/dnd_service.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MutableClock implements Clock {
  _MutableClock(this._now);
  DateTime _now;

  @override
  DateTime now() => _now;

  void advance(Duration delta) => _now = _now.add(delta);
}

class _FakePlayback extends Fake implements VoicePlaybackService {
  @override
  bool get isSpeaking => false;

  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async =>
      VoicePlaybackResult(VoicePlaybackSource.device, text: text);

  @override
  Future<bool> prefetchCheckInPrompt({
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async =>
      false;

  @override
  Future<CheckInPromptPlayback> speakCheckInPrompt({
    required String fallbackText,
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async =>
      CheckInPromptPlayback(
        prompt: const {},
        playback: VoicePlaybackResult(
          VoicePlaybackSource.device,
          text: fallbackText,
        ),
      );

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _FakeSpeech extends Fake implements OnDeviceSpeechService {
  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required VoidCallback onDone,
    void Function(double)? onSoundLevel,
  }) async =>
      true;

  @override
  Future<void> dispose() async {}

  @override
  Future<void> cancel() async {}
}

class _FakeRecorder extends Fake implements Uf1VoiceRecorderService {
  @override
  bool isRecording = false;
  @override
  bool isFinalizing = false;
  @override
  void Function(ThoughtRecording)? onAutoStopped;
  @override
  void Function(RecorderException)? onAutoStopFailed;

  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}

class _FakeDndApi extends ApiClient {
  _FakeDndApi(this.clock) : super(bindSession: false);

  final _MutableClock clock;
  final List<String> calls = <String>[];
  String runId = 'run-204';
  String checkInState = 'open';
  int endSeq = 0;

  @override
  Future<Map<String, dynamic>> postData(
    String path, {
    Object? data,
    String? idempotencyKey,
    bool idempotent = true,
    Duration? receiveTimeout,
    Duration? sendTimeout,
    CancelToken? cancelToken,
  }) async {
    calls.add('POST $path');
    if (path == '/sessions/sess-204/start') {
      final plannedEnd = clock.now().toUtc().add(const Duration(minutes: 20));
      return {
        'run_id': runId,
        'device_id': 'dev-204',
        'run_revision': 1,
        'run_state': 'running',
        'started_at': clock.now().toUtc().toIso8601String(),
        'planned_ends_at': plannedEnd.toIso8601String(),
        'settings_snapshot': {
          'work_interval_seconds': 1200,
          'rest_interval_seconds': 0,
        },
      };
    }
    if (path == '/runs/$runId/end') {
      endSeq++;
      return {
        'run_id': runId,
        'device_id': 'dev-204',
        'run_revision': 2,
        'run_state': 'ended',
        'checkin_timeout_at':
            clock.now().toUtc().add(const Duration(minutes: 5)).toIso8601String(),
        'check_in': {
          'checkin_id': 'ck-$runId-$endSeq',
          'response_state': checkInState,
          'response_revision': 1,
        },
      };
    }
    return {};
  }

  @override
  Future<Map<String, dynamic>?> getOptionalData(String path) async {
    calls.add('GET? $path');
    return null;
  }

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    calls.add('GET $path');
    if (path == '/runs/$runId/check-ins') {
      return {
        'items': [
          {
            'checkin_id': 'ck-$runId-$endSeq',
            'response_state': checkInState,
            'response_revision': 1,
          },
        ],
      };
    }
    return {'items': const <dynamic>[]};
  }

  @override
  Future<Map<String, dynamic>> putData(
    String path, {
    required Object data,
    String? idempotencyKey,
  }) async {
    calls.add('PUT $path');
    checkInState = 'answered';
    return {
      'checkin_id': 'ck-$runId-$endSeq',
      'response_state': 'answered',
      'response_revision': 2,
    };
  }
}

class _AndroidDndHarness {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  static const dndChannel = MethodChannel('flutter_dnd');
  static const notifChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  static const alarmChannel = 'dev.fluttercommunity.plus/android_alarm_manager';
  static const deviceChannel = MethodChannel('proplan/device_state');
  static const chimeChannel = MethodChannel('proplan/session_chime');
  static const wakelockChannel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.wakelock_plus.WakelockPlusApi.toggle',
    StandardMessageCodec(),
  );
  static const jsonCodec = JSONMethodCodec();

  int currentFilter = 1; // INTERRUPTION_FILTER_ALL
  bool allowExactAlarm = true;
  bool allowAlarmManagerSchedule = true;
  final List<int> filterHistory = <int>[];
  final List<MethodCall> alarmCalls = <MethodCall>[];
  final List<MethodCall> deviceCalls = <MethodCall>[];

  void install() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(dndChannel, (call) async {
      switch (call.method) {
        case 'isNotificationPolicyAccessGranted':
          return true;
        case 'getCurrentInterruptionFilter':
          return currentFilter;
        case 'setAppNotificationPolicy':
          return true;
        case 'setInterruptionFilter':
          currentFilter = call.arguments as int;
          filterHistory.add(currentFilter);
          return true;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(notifChannel, (call) async {
      if (call.method == 'areNotificationsEnabled') return true;
      if (call.method == 'canScheduleExactNotifications') return allowExactAlarm;
      if (call.method == 'requestNotificationsPermission') return true;
      if (call.method == 'requestExactAlarmsPermission') return allowExactAlarm;
      if (call.method == 'requestFullScreenIntentPermission') return true;
      return null;
    });
    messenger.setMockMessageHandler(alarmChannel, (message) async {
      final call = jsonCodec.decodeMethodCall(message!);
      alarmCalls.add(call);
      return jsonCodec.encodeSuccessEnvelope(allowAlarmManagerSchedule);
    });
    messenger.setMockMethodCallHandler(deviceChannel, (call) async {
      deviceCalls.add(call);
      return true;
    });
    messenger.setMockMethodCallHandler(chimeChannel, (call) async => true);
    messenger.setMockMessageHandler(
      wakelockChannel.name,
      (_) async => const StandardMessageCodec().encodeMessage([null]),
    );
  }

  void dispose() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(dndChannel, null);
    messenger.setMockMethodCallHandler(notifChannel, null);
    messenger.setMockMessageHandler(alarmChannel, null);
    messenger.setMockMethodCallHandler(deviceChannel, null);
    messenger.setMockMethodCallHandler(chimeChannel, null);
    messenger.setMockMessageHandler(wakelockChannel.name, null);
  }
}

FocusSessionInfo _makeSession(
  DateTime start, {
  bool isLastSessionOfStep = true,
}) =>
    FocusSessionInfo(
      sessionId: 'sess-204',
      scheduleRevision: 1,
      taskTitle: 'Báo cáo tuần',
      stepTitle: 'Hoàn thiện slide cuối',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 20)),
      workSeconds: 1200,
      restSeconds: 0,
      microTaskText: 'Mở file slide',
      segments: const [],
      isLastSessionOfStep: isLastSessionOfStep,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _AndroidDndHarness harness;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    harness = _AndroidDndHarness()..install();
  });

  tearDown(() {
    harness.dispose();
  });

  test('#204 early stop keeps DND ON, tightens lock window, reschedules 5m release',
      () async {
    final clock = _MutableClock(DateTime(2026, 12, 15, 10, 0));
    final api = _FakeDndApi(clock);
    final focus = FocusProvider(
      clock: clock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _FakePlayback(),
      ownerId: 'user-204',
    );
    addTearDown(focus.dispose);

    await focus.startSession(_makeSession(clock.now()));
    await focus.startRun();
    expect(focus.isActiveRun, isTrue);
    expect(harness.currentFilter, 2, reason: 'DND turns ON during focus run');
    expect(await DndService.instance.pendingOwnerRunId(), 'run-204');

    clock.advance(const Duration(seconds: 15));
    final earlyEndTime = clock.now().toUtc();
    await focus.endEarly();
    expect(focus.canAnswerCheckIn, isTrue);
    expect(harness.currentFilter, 2,
        reason: 'Early stop must NOT turn off DND while check-in is open');
    expect(harness.filterHistory, [2]);
    expect(await DndService.instance.pendingOwnerRunId(), 'run-204');

    final lockUpdates = harness.deviceCalls
        .where((c) => c.method == 'setLockScreenVisible')
        .map((c) => c.arguments as Map)
        .toList();
    expect(lockUpdates.last['visible'], isTrue);
    expect(
      lockUpdates.last['expiresAtMs'],
      earlyEndTime.add(const Duration(minutes: 5)).millisecondsSinceEpoch,
    );
  });

  test('#204 other check-in outcomes restore DND promptly, skip keeps DND during 5s undo',
      () async {
    for (final outcome in ['completed_keep_step', 'incomplete', 'busy']) {
      SharedPreferences.setMockInitialValues({});
      harness.currentFilter = 1;
      harness.filterHistory.clear();
      final clock = _MutableClock(DateTime(2026, 12, 15, 11, 0));
      final api = _FakeDndApi(clock)..runId = 'run-$outcome';
      final focus = FocusProvider(
        clock: clock,
        api: api,
        repository: InMemoryRunRepository(),
        voicePlayback: _FakePlayback(),
        ownerId: 'user-204',
      );

      await focus.startSession(_makeSession(clock.now()));
      await focus.startRun();
      expect(harness.currentFilter, 2);

      clock.advance(const Duration(minutes: 5));
      await focus.endEarly();
      expect(harness.currentFilter, 2);

      if (outcome == 'completed_keep_step') {
        await focus.answerCheckIn('completed', stepCompleted: false);
      } else {
        await focus.answerCheckIn(outcome);
      }
      expect(harness.currentFilter, 1, reason: 'DND restored for $outcome');
      expect(await DndService.instance.pendingOwnerRunId(), isNull);
      focus.dispose();
    }

    SharedPreferences.setMockInitialValues({});
    harness.currentFilter = 1;
    final clock = _MutableClock(DateTime(2026, 12, 15, 12, 0));
    final api = _FakeDndApi(clock)..runId = 'run-skip';
    final focus = FocusProvider(
      clock: clock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _FakePlayback(),
      ownerId: 'user-204',
    );
    addTearDown(focus.dispose);
    await focus.startSession(_makeSession(clock.now()));
    await focus.startRun();
    await focus.endEarly();
    await focus.queueSkippedCheckIn('skip_session');
    expect(harness.currentFilter, 2, reason: 'DND stays ON during 5s skip undo');
    await focus.undoSkippedCheckIn();
    expect(harness.currentFilter, 2, reason: 'Undo returns to check-in with DND ON');
    await focus.answerCheckIn('skipped', skipScope: 'skip_session');
    expect(harness.currentFilter, 1, reason: 'Committed skip restores DND');
  });

  test('#204 5-minute no-response rule keeps DND at 299s and restores at 300s',
      () async {
    final clock = _MutableClock(DateTime(2026, 12, 15, 13, 0));
    final api = _FakeDndApi(clock)..runId = 'run-timeout';
    final focus = FocusProvider(
      clock: clock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _FakePlayback(),
      ownerId: 'user-204',
    );
    addTearDown(focus.dispose);

    await focus.startSession(_makeSession(clock.now()));
    await focus.startRun();
    expect(harness.currentFilter, 2);

    clock.advance(const Duration(minutes: 2));
    await focus.endEarly();
    expect(harness.currentFilter, 2);

    clock.advance(const Duration(seconds: 299));
    expect(await focus.checkCheckInExpiry(), isFalse);
    expect(harness.currentFilter, 2);

    clock.advance(const Duration(seconds: 1));
    expect(await focus.checkCheckInExpiry(), isTrue);
    expect(harness.currentFilter, 1);
    expect(focus.missedCheckIn, isTrue);
  });

  test('#204 beginEarlyCheckIn falls back to exact=false when exact alarm permission is denied',
      () async {
    harness.allowExactAlarm = false;
    final native = FocusNativeController.instance;
    final tap = DateTime(2026, 12, 15, 14, 5);
    SharedPreferences.setMockInitialValues({
      'focus_active_run': jsonEncode({
        'run_id': 'run-no-exact',
        'ends_at': tap.add(const Duration(minutes: 15)).toUtc().toIso8601String(),
        'step_title': 'Kiểm tra fallback',
        'phases': [],
      }),
    });
    expect(await native.beginEarlyCheckIn(runId: 'run-no-exact', endedAt: tap),
        isTrue);
    final oneShot = harness.alarmCalls
        .where((c) => c.arguments is List && (c.arguments as List).contains(9002))
        .single;
    final args = oneShot.arguments as List<dynamic>;
    expect(args[0], 9002);
    expect(args.contains(false), isTrue);
    expect(args.contains(true), isTrue);
  });

  test('#204 restore() cleans up DND snapshot if app crashed right after answering check-in',
      () async {
    SharedPreferences.setMockInitialValues({
      'dnd_snapshot': '{"run_id":"run-crash","previous":1}',
    });
    harness.currentFilter = 2;
    final clock = _MutableClock(DateTime(2026, 12, 15, 15, 0));
    final api = _FakeDndApi(clock)..runId = 'run-crash';
    final repo = InMemoryRunRepository();
    await repo.saveActiveRun({
      'session': _makeSession(clock.now()).toJson(),
      'stage': FocusStage.ended.name,
      'run_ends_at': clock.now().toUtc().toIso8601String(),
      'server_run': {
        'run_id': 'run-crash',
        'run_revision': 2,
        'run_state': 'ended',
        'check_in': {
          'checkin_id': 'ck-crash',
          'response_state': 'answered',
          'response_revision': 2,
        },
      },
    });
    final focus = FocusProvider(
      clock: clock,
      api: api,
      repository: repo,
      voicePlayback: _FakePlayback(),
      ownerId: 'user-204',
    );
    addTearDown(focus.dispose);

    await focus.restore();
    expect(harness.currentFilter, 1);
    expect(await DndService.instance.pendingOwnerRunId(), isNull);
  });

  testWidgets(
      '#204 tapping "Đã xong bước" restores DND IMMEDIATELY before "Về trang chủ"',
      (tester) async {
    tester.view.physicalSize = const Size(430, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final clock = _MutableClock(DateTime(2026, 12, 15, 10, 30));
    final api = _FakeDndApi(clock)..runId = 'run-done-step';
    final focus = FocusProvider(
      clock: clock,
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _FakePlayback(),
      ownerId: 'user-204',
    );
    addTearDown(focus.dispose);

    await tester.runAsync(() async {
      await focus
          .startSession(_makeSession(clock.now(), isLastSessionOfStep: true));
      await focus.startRun();
      clock.advance(const Duration(seconds: 10));
      await focus.endEarly();
    });
    expect(focus.canAnswerCheckIn, isTrue);
    expect(harness.currentFilter, 2);

    await tester.pumpWidget(
      ChangeNotifierProvider<FocusProvider>.value(
        value: focus,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: FocusScreen(
            checkInSpeech: _FakeSpeech(),
            checkInRecorder: _FakeRecorder(),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    final completeBtn = find.text('Hoàn thành');
    await tester.tap(completeBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Đã xong bước'), findsOneWidget);
    expect(harness.currentFilter, 2,
        reason: 'DND stays ON while choosing step completion');

    final doneStepBtn = find.text('Đã xong bước');
    await tester.tap(doneStepBtn);
    for (var i = 0;
        i < 20 && (focus.runCommandBusy || focus.canAnswerCheckIn);
        i++) {
      await tester.pump(const Duration(milliseconds: 30));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(
      find.byType(NextFocusActionScreen),
      findsOneWidget,
      reason:
          'busy=${focus.runCommandBusy} history=${harness.filterHistory} runError=${focus.runError} calls=${api.calls}',
    );
    expect(harness.currentFilter, 1,
        reason: '"Đã xong bước" must restore DND immediately, not wait for Về trang chủ');
    expect(harness.filterHistory, [2, 1]);
    expect(await DndService.instance.pendingOwnerRunId(), isNull);
    expect(harness.alarmCalls.last.method.toLowerCase(), contains('cancel'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    debugDefaultTargetPlatformOverride = null;
  });
}

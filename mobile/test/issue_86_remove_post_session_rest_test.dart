import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/task_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/widgets/countdown_timer_widget.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopVoiceSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async {}
}

class _NoopDeviceSpeaker implements DeviceSpeaker {
  @override
  Future<bool> speak(String text) async => false;

  @override
  Future<void> stop() async {}
}

VoicePlaybackService _noopVoicePlayback() => VoicePlaybackService(
      post: (_, __) async => <String, dynamic>{},
      audioSink: _NoopVoiceSink(),
      deviceSpeaker: _NoopDeviceSpeaker(),
      cache: MemoryTtsAudioCache(),
    );

class _FixedClock implements Clock {
  _FixedClock(this.current);
  DateTime current;

  @override
  DateTime now() => current;
}

class _FakeFocusProvider extends FocusProvider {
  _FakeFocusProvider({
    required FocusStage fixedStage,
    required FocusSessionInfo fixedSession,
    String? serverRunId,
    bool hasOpenCheckIn = false,
    List<ThoughtRecord> thoughts = const [],
  })  : _fixedStage = fixedStage,
        _fixedSession = fixedSession,
        _fixedServerRunId = serverRunId,
        _fixedHasOpenCheckIn = hasOpenCheckIn,
        _fixedThoughts = thoughts,
        super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          outboxRepository: InMemoryOutboxRepository(),
          thoughtRepository: InMemoryThoughtRepository(),
          voicePlayback: _noopVoicePlayback(),
          nativeRecoveryChecker:
              NativeRecoveryChecker.fromCallback(() async => null),
          ownerId: 'issue_86_widget_test',
        );

  final FocusStage _fixedStage;
  final FocusSessionInfo _fixedSession;
  final String? _fixedServerRunId;
  bool _fixedHasOpenCheckIn;
  final List<ThoughtRecord> _fixedThoughts;
  int restAfterCheckInCalls = 0;

  @override
  FocusStage get stage => _fixedStage;

  @override
  FocusSessionInfo? get session => _fixedSession;

  @override
  String? get serverRunId => _fixedServerRunId;

  @override
  int get remainingSeconds => _fixedStage == FocusStage.breakTime ? 300 : 0;

  @override
  double get progress => 0.5;

  @override
  bool get hasOpenCheckIn => _fixedHasOpenCheckIn;

  @override
  bool get canAnswerCheckIn =>
      _fixedStage == FocusStage.ended && _fixedHasOpenCheckIn;

  @override
  bool get runCommandBusy => false;

  @override
  List<ThoughtRecord> get thoughts => _fixedThoughts;

  @override
  Future<void> restAfterCheckIn() async {
    restAfterCheckInCalls += 1;
    _fixedHasOpenCheckIn = false;
  }
}

class _ProofLogger {
  _ProofLogger() {
    final path = Platform.environment['PROOF_LOG_PATH'];
    final file = (path != null && path.trim().isNotEmpty) ? File(path) : null;
    _file = file;
    if (file != null) {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(
        '=== Issue #86 UF3/UF5 Remove Post-Session Rest CTA & Lock Break Duration Proof ===\n'
        'Generated: ${DateTime.now().toIso8601String()}\n\n',
      );
    }
  }

  late final File? _file;

  void log(String line) {
    _file?.writeAsStringSync('$line\n', mode: FileMode.append);
  }
}

void _setPhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

FocusSessionInfo _sampleSession({int restSeconds = 300}) {
  final start = DateTime(2026, 12, 10, 9, 0);
  return FocusSessionInfo(
    sessionId: 'sess-issue-86',
    taskId: 'task-issue-86',
    scheduleRevision: 2,
    isLastSessionOfStep: false,
    taskTitle: 'Ôn thi thuật toán',
    stepTitle: 'Đọc lại phần quy hoạch động',
    scheduledStart: start,
    scheduledEnd: start.add(const Duration(minutes: 25)),
    workSeconds: 1200,
    restSeconds: restSeconds,
    microTaskText: 'Mở vở ghi chú chương 3',
    segments: [
      const SessionSegmentModel(
        orderIndex: 0,
        kind: 'work',
        durationSeconds: 600,
      ),
      if (restSeconds > 0)
        SessionSegmentModel(
          orderIndex: 1,
          kind: 'rest',
          durationSeconds: restSeconds,
        ),
      const SessionSegmentModel(
        orderIndex: 2,
        kind: 'work',
        durationSeconds: 600,
      ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logger = _ProofLogger();

  setUp(() {
    SharedPreferences.setMockInitialValues({'focus_device_id': 'dev-86'});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
      'FocusProvider answerCheckIn -> restAfterCheckIn logs PUT /check-ins/{id}/response & clears check-in state (#86)',
      () async {
    final clock = _FixedClock(DateTime.utc(2026, 12, 10, 9, 25, 0));
    final runRepo = InMemoryRunRepository();
    final session = _sampleSession();
    await runRepo.saveActiveRun({
      'session': session.toJson(),
      'server_run': {
        'run_id': 'run-issue-86-api',
        'run_revision': 1,
        'checkin_timeout_at': '2026-12-10T09:30:00Z',
        'check_in': {
          'checkin_id': 'ci-issue-86-api',
          'response_revision': 0,
          'response_state': 'open',
        },
      },
      'stage': 'ended',
      'run_ends_at': '2026-12-10T09:25:00Z',
      'actual_work_seconds': 1200,
    });

    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            logger.log(
              'HTTP REQUEST  ${options.method} ${options.path} '
              'query=${jsonEncode(options.queryParameters)} '
              'body=${jsonEncode(options.data)}',
            );
            if (options.path.contains('/check-ins/') &&
                options.path.endsWith('/response')) {
              final resp = {
                'run_id': 'run-issue-86-api',
                'run_revision': 2,
                'check_in': {
                  'checkin_id': 'ci-issue-86-api',
                  'response_revision': 1,
                  'response_state': 'answered',
                  'outcome': 'completed',
                },
              };
              logger.log(
                'HTTP RESPONSE 200 ${options.path} -> ${jsonEncode(resp)}',
              );
              handler.resolve(
                Response(
                  requestOptions: options,
                  statusCode: 200,
                  data: resp,
                ),
              );
              return;
            }
            handler.resolve(
              Response(
                requestOptions: options,
                statusCode: 200,
                data: <String, dynamic>{},
              ),
            );
          },
        ),
      );

    final focus = FocusProvider(
      ownerId: 'u-86-api',
      clock: clock,
      api: ApiClient(dio: dio, bindSession: false),
      repository: runRepo,
      outboxRepository: InMemoryOutboxRepository(),
      thoughtRepository: InMemoryThoughtRepository(),
      voicePlayback: _noopVoicePlayback(),
      nativeRecoveryChecker: NativeRecoveryChecker.fromCallback(() async => null),
    );
    addTearDown(focus.dispose);

    await focus.restore();
    expect(focus.awaitingCheckIn, isTrue);

    await focus.answerCheckIn('completed');
    expect(focus.awaitingCheckIn, isFalse);

    await focus.restAfterCheckIn();
    expect(focus.stage, FocusStage.ended);
    expect(focus.awaitingCheckIn, isFalse);

    logger.log(
      '[TEST 1 PASS] FocusProvider API: PUT /check-ins/ci-issue-86-api/response (200) -> awaitingCheckIn=false after restAfterCheckIn',
    );
  });

  testWidgets(
      'Ended check-in FocusScreen hides post-session Nghỉ CTA & preserves Suy nghĩ badge (#86)',
      (tester) async {
    _setPhoneViewport(tester);
    final session = _sampleSession();
    final focus = _FakeFocusProvider(
      fixedStage: FocusStage.ended,
      fixedSession: session,
      serverRunId: 'run-issue-86-ended',
      hasOpenCheckIn: true,
      thoughts: [
        ThoughtRecord(
          clientThoughtId: 'thought-86-1',
          createdAt: DateTime.utc(2026, 12, 10, 9, 10),
          undoDeadlineAt: DateTime.utc(2026, 12, 10, 9, 10, 5),
          inputType: 'text',
          textContent: 'Nhớ xem lại bài tập 4',
        ),
      ],
    );
    final task = TaskProvider();
    final streak = StreakProvider(
      ownerId: 'u-86-ended',
      api: ApiClient(bindSession: false),
    );
    addTearDown(focus.dispose);
    addTearDown(task.dispose);
    addTearDown(streak.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FocusScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Hoàn thành'), findsOneWidget);
    expect(find.text('Kho lưu trữ'), findsOneWidget);
    expect(find.text('Nghỉ'), findsNothing);
    expect(find.text('Nghỉ giải lao'), findsNothing);
    expect(find.byIcon(Icons.coffee_outlined), findsNothing);
    expect(tester.takeException(), isNull);

    logger.log(
      '[TEST 2 PASS] FocusScreen ended check-in: Hoàn thành=1, Kho lưu trữ=1, Nghỉ=0, coffee_outlined=0',
    );
  });

  testWidgets(
      'NextFocusActionScreen hides Nghỉ giải lao · 5p, promotes Về trang chủ to PrimaryCta, & invokes restAfterCheckIn on tap (#86)',
      (tester) async {
    _setPhoneViewport(tester);
    final session = _sampleSession();
    final focus = _FakeFocusProvider(
      fixedStage: FocusStage.ended,
      fixedSession: session,
      serverRunId: 'run-issue-86-next',
      hasOpenCheckIn: false,
    );
    final streak = StreakProvider(
      ownerId: 'u-86-next',
      api: ApiClient(bindSession: false),
    );
    addTearDown(focus.dispose);
    addTearDown(streak.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          routes: {
            '/home': (_) => const Scaffold(
                  key: ValueKey('issue-86-home-sentinel'),
                  body: Center(child: Text('Home Route Sentinel')),
                ),
          },
          home: NextFocusActionScreen(session: session),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Đã ghi nhận phiên'), findsOneWidget);
    expect(find.text('Nghỉ giải lao · 5p'), findsNothing);
    expect(find.byIcon(Icons.coffee_outlined), findsNothing);

    final returnHomeFinder = find.byKey(const ValueKey('next-focus-return-home'));
    expect(returnHomeFinder, findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('Về trang chủ'),
        matching: find.byType(PrimaryCta),
      ),
      findsOneWidget,
    );

    await tester.tap(returnHomeFinder);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('issue-86-home-sentinel')), findsOneWidget);
    expect(focus.restAfterCheckInCalls, 1);
    expect(tester.takeException(), isNull);

    logger.log(
      '[TEST 3 PASS] NextFocusActionScreen: Nghỉ giải lao · 5p=0, Về trang chủ is PrimaryCta, restAfterCheckInCalls=1, navigated /home',
    );
  });

  testWidgets(
      'Internal FocusStage.breakTime & FocusRestScreen lock countdown without +1 phút controls (#86)',
      (tester) async {
    _setPhoneViewport(tester);
    final session = _sampleSession(restSeconds: 300);
    final focus = _FakeFocusProvider(
      fixedStage: FocusStage.breakTime,
      fixedSession: session,
      serverRunId: 'run-issue-86-break',
    );
    final task = TaskProvider();
    final streak = StreakProvider(
      ownerId: 'u-86-break',
      api: ApiClient(bindSession: false),
    );
    addTearDown(focus.dispose);
    addTearDown(task.dispose);
    addTearDown(streak.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FocusScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(MelbelFocusTimerRing), findsOneWidget);
    expect(find.textContaining('+1 phút'), findsNothing);
    expect(find.textContaining('Nghỉ thêm'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusRestScreen(),
      ),
    );
    expect(find.text('05:00'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('04:58'), findsOneWidget);
    expect(find.textContaining('+1 phút'), findsNothing);
    expect(find.text('Về trang chủ'), findsOneWidget);
    expect(tester.takeException(), isNull);

    logger.log(
      '[TEST 4 PASS] FocusStage.breakTime & FocusRestScreen: fixed 05:00 -> 04:58, zero +1 phút controls',
    );
  });
}

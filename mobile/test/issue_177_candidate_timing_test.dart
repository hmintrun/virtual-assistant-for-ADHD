import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/models/task_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/candidate_timing.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/widgets/focus_stage_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _QuietSpeaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}
  @override
  Future<void> speak(String text) async {}
  @override
  Future<void> stop() async {}
}

class _SilentVoicePlayback extends Fake implements VoicePlaybackService {
  @override
  bool get isSpeaking => false;
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

class _Plan extends TaskProvider {
  _Plan(this.candidate);
  @override
  final PlanCandidateModel candidate;
  @override
  String get title => 'Ôn bài';
  int? editedSeconds;
  @override
  Future<void> editCandidateStep({
    required String clientStepKey,
    required String title,
    required String expectedOutput,
    required int estimatedBaseSeconds,
  }) async {
    editedSeconds = estimatedBaseSeconds;
  }
}

class _LockedTask extends TaskProvider {
  _LockedTask(this.mockConfirmedTask);
  final TaskModel mockConfirmedTask;
  @override
  TaskModel? get confirmedTask => mockConfirmedTask;
  @override
  bool get planLocked => true;
}

class _FixedFocusProvider extends FocusProvider {
  _FixedFocusProvider({
    required FocusStage fixedStage,
    required FocusSessionInfo fixedSession,
  })  : _fixedStage = fixedStage,
        _fixedSession = fixedSession,
        super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          voicePlayback: _SilentVoicePlayback(),
          ownerId: 'issue-177-focus',
        );

  final FocusStage _fixedStage;
  final FocusSessionInfo _fixedSession;

  @override
  FocusStage get stage => _fixedStage;
  @override
  FocusSessionInfo? get session => _fixedSession;
  @override
  bool get runCommandBusy => false;
  @override
  bool get supportsDnd => false;
}

Map<String, dynamic> slot(int day, int work, int rest, {String key = 'a'}) {
  final start = DateTime(2099, 4, day, 20);
  return {
    'client_step_key': key,
    'scheduled_start': start.toUtc().toIso8601String(),
    'scheduled_end':
        start.add(Duration(seconds: work + rest)).toUtc().toIso8601String(),
    'work_seconds': work,
    'rest_seconds': rest,
    'duration_seconds': work + rest,
  };
}

Future<_Plan> _showPlan(
  WidgetTester tester,
  List<Map<String, dynamic>> slots, {
  bool narrow = false,
}) async {
  tester.view.physicalSize = Size(narrow ? 320 : 430, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final task = _Plan(PlanCandidateModel.fromJson({
    'candidate_id': 'c177',
    'draft_id': 'd177',
    'review_revision': 1,
    'source_summary_revision': 1,
    'source_planning_input_revision': 1,
    'feasibility': const {'status': 'feasible', 'deficit_seconds': 0},
    'steps': [
      for (final key in slots.map((s) => s['client_step_key']).toSet())
        {
          'client_step_key': key,
          'title': 'Đọc phần $key',
          'expected_output': 'Ghi chú chương 4',
          'estimated_base_seconds': key == 'b' ? 1800 : 900,
          'buffered_work_seconds': key == 'b' ? 1620 : 810,
          'buffer_multiplier': 1.2,
          'estimation_rationale':
              'Dành 15 phút để đối chiếu chương 4 với 3 ví dụ phần $key.',
        }
    ],
    'sessions': slots,
  }));
  addTearDown(task.dispose);
  await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
    value: task,
    child: MaterialApp(
      theme: MelbelTheme.themeFor(isDark: narrow),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(narrow ? 2 : 1)),
        child: child!,
      ),
      home: CandidateReviewScreen(speaker: _QuietSpeaker()),
    ),
  ));
  await tester.pumpAndSettle();
  return task;
}

ApiClient _mockScheduleApi(List<Map<String, dynamic>> items) {
  final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/schedule') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {'items': items}
              },
            ));
            return;
          }
          if (options.path == '/streak') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'current_streak': 0,
                  'longest_streak': 0,
                  'freeze_count': 0,
                  'today_done': false,
                }
              },
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ),
    );
  return ApiClient(dio: dio, bindSession: false);
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('20:00–20:45 shows final 45 phút without separate break suffix',
      (tester) async {
    final task = await _showPlan(tester, [slot(2, 2460, 240)]);
    expect(find.text('1 phiên · 45 phút'), findsOneWidget);
    expect(find.text('45 phút'), findsOneWidget);
    expect(find.textContaining('gồm 4 phút nghỉ'), findsNothing);
    expect(find.textContaining('20:00 – 20:45'), findsOneWidget);
    expect(task.candidate.sessions.single['work_seconds'], 2460);
    expect(task.candidate.steps.single['estimated_base_seconds'], 900);
    await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();
    expect(find.text('Cách tính: 45 phút'), findsOneWidget);
    expect(find.text('15'), findsNothing);
    await tester.tap(find.text('Gửi thay đổi'));
    await tester.pumpAndSettle();
    expect(task.editedSeconds, 900);
  });

  testWidgets(
      'A step over two dates shows both time ranges and only their 100 minutes',
      (tester) async {
    await _showPlan(tester, [slot(3, 2460, 240), slot(2, 2940, 360)],
        narrow: true);
    expect(find.text('2 phiên · 100 phút'), findsOneWidget);
    expect(find.text('Ước lượng toàn kế hoạch · 100 phút'), findsOneWidget);
    expect(find.text('100 phút'), findsOneWidget);
    expect(find.textContaining('gồm 10 phút nghỉ'), findsNothing);
    expect(find.text('2 phiên\n02/04 20:00 – 20:55\n03/04 20:00 – 20:45'),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '810 + 1620 + 810 seconds of work and 300 seconds of rest = 59 minutes',
      (tester) async {
    await _showPlan(tester, [
      slot(2, 810, 0),
      slot(3, 1620, 300, key: 'b'),
      slot(4, 810, 0, key: 'c')
    ]);
    expect(find.text('3 phiên · 59 phút'), findsOneWidget);
    expect(find.text('Ước lượng toàn kế hoạch · 59 phút'), findsOneWidget);
    expect(find.text('13 phút 30 giây'), findsNWidgets(2));
    expect(find.text('32 phút'), findsOneWidget);
    expect(find.textContaining('gồm 5 phút nghỉ'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('plan-estimation-rationale')));
    await tester.pumpAndSettle();
    final overview = find.byKey(const ValueKey('plan-estimation-rationale'));
    expect(
        find.descendant(
            of: overview,
            matching: find.textContaining('Không tính khoảng trống giữa các phiên.')),
        findsOneWidget);
    expect(find.textContaining('5 phút nghỉ'), findsNothing);
    expect(find.textContaining('thời gian đệm'), findsNothing);
    expect(
        find.descendant(
            of: overview, matching: find.textContaining('Đối chiếu chương 4')),
        findsNothing);
    expect(find.textContaining('Dành 15 phút'), findsNothing);
    expect(find.textContaining('Đối chiếu chương 4 với 3 ví dụ phần a.'),
        findsOneWidget);
    expect(find.textContaining('gốc'), findsNothing);
    expect(find.textContaining('Nghỉ ngắn xen kẽ'), findsNothing);
  });

  test('Use server duration on mismatch and do not invent a break', () {
    final data = slot(2, 2460, 0)..['duration_seconds'] = 2700;
    final timing = CandidateTiming.session(data);
    expect(timing.seconds, 2700);
    expect(timing.mismatch, isTrue);
    expect(timing.restSeconds, 0);
    expect(timing.detail, '45 phút');
  });

  test(
      'Older payloads use the paired time range or explicit components cleanly',
      () {
    final legacy = slot(2, 2460, 240)
      ..remove('duration_seconds')
      ..remove('rest_seconds');
    expect(CandidateTiming.session(legacy).detail, '45 phút');
    expect(
        CandidateTiming.session({'work_seconds': 2460, 'rest_seconds': 240})
            .detail,
        '45 phút');
    expect(
        CandidateTiming.estimatedSeconds({
          'estimated_base_seconds': 3600,
          'buffered_work_seconds': 3240,
          'buffer_multiplier': 1.2
        }),
        3240);
  });

  test('FocusSessionInfo & SessionModel expose plannedDurationSeconds safely',
      () {
    final start = DateTime(2099, 4, 2, 20, 0);
    final info = FocusSessionInfo(
      sessionId: 's-1',
      taskTitle: 'Viết báo cáo',
      stepTitle: 'Lập cấu trúc',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 45)),
      workSeconds: 2460,
      restSeconds: 240,
      microTaskText: 'Mở file',
      segments: const [],
    );
    expect(info.plannedDurationSeconds, 2700);
    expect(info.workSeconds, 2460);

    final fallbackInfo = FocusSessionInfo(
      sessionId: 's-2',
      taskTitle: 'Viết báo cáo',
      stepTitle: 'Lập cấu trúc',
      scheduledStart: start,
      scheduledEnd: start,
      workSeconds: 2460,
      restSeconds: 240,
      microTaskText: 'Mở file',
      segments: const [],
    );
    expect(fallbackInfo.plannedDurationSeconds, 2700);

    final model = SessionModel(
      sessionId: 'm-1',
      stepId: 'step-1',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 45)),
      microTaskText: 'Mở file',
      workSeconds: 2460,
      restSeconds: 240,
      durationSeconds: 2700,
    );
    expect(model.plannedDurationSeconds, 2700);
    expect(model.workSeconds, 2460);

    final fallbackModel = SessionModel(
      sessionId: 'm-2',
      stepId: 'step-1',
      scheduledStart: start,
      scheduledEnd: start,
      microTaskText: 'Mở file',
      workSeconds: 2460,
      restSeconds: 240,
      durationSeconds: 2700,
    );
    expect(fallbackModel.plannedDurationSeconds, 2700);

    final sumFallbackModel = SessionModel(
      sessionId: 'm-3',
      stepId: 'step-1',
      scheduledStart: start,
      scheduledEnd: start,
      microTaskText: 'Mở file',
      workSeconds: 2460,
      restSeconds: 240,
      durationSeconds: 0,
    );
    expect(sumFallbackModel.plannedDurationSeconds, 2700);
  });

  testWidgets('HomeScreen shows total 45p on CTA and hides split 41p',
      (tester) async {
    final now = DateTime.now();
    final s1Start = now.add(const Duration(minutes: 30));
    final s1End = s1Start.add(const Duration(minutes: 45));
    final api = _mockScheduleApi([
      {
        'session_id': 'sess-home-45',
        'task_id': 'task-1',
        'task_title': 'Báo cáo cuối kỳ',
        'step_title': 'Lập cấu trúc 5 phần chính',
        'status': 'scheduled',
        'scheduled_start': s1Start.toUtc().toIso8601String(),
        'scheduled_end': s1End.toUtc().toIso8601String(),
        'work_seconds': 2460,
        'rest_seconds': 240,
        'duration_seconds': 2700,
        'micro_task_text': 'Mở đề cương',
      },
    ]);
    final task = TaskProvider();
    final focus = FocusProvider(
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _SilentVoicePlayback(),
      ownerId: 'home-45',
    );
    final streak = StreakProvider(ownerId: 'home-45', api: api);
    await streak.restore();
    addTearDown(task.dispose);
    addTearDown(focus.dispose);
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
          home: HomeScreen(api: api, embeddedInShell: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bắt đầu · 45p'), findsOneWidget);
    expect(find.textContaining('41p'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'CalendarScreen day timeline shows 45 phút without 41p · nghỉ 4p',
      (tester) async {
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day, 20, 0);
    final end = start.add(const Duration(minutes: 45));
    final api = _mockScheduleApi([
      {
        'session_id': 'sess-cal-45',
        'task_id': 'task-cal',
        'task_title': 'Báo cáo cuối kỳ',
        'step_title': 'Lập cấu trúc 5 phần chính',
        'status': 'scheduled',
        'scheduled_start': start.toUtc().toIso8601String(),
        'scheduled_end': end.toUtc().toIso8601String(),
        'work_seconds': 2460,
        'rest_seconds': 240,
        'duration_seconds': 2700,
        'micro_task_text': 'Mở đề cương',
      },
    ]);
    final task = TaskProvider();
    final focus = FocusProvider(
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _SilentVoicePlayback(),
      ownerId: 'cal-45',
    );
    final streak = StreakProvider(ownerId: 'cal-45', api: api);
    await streak.restore();
    addTearDown(task.dispose);
    addTearDown(focus.dispose);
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
          home: CalendarScreen(client: api),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('45 phút'), findsWidgets);
    expect(find.textContaining('41p'), findsNothing);
    expect(find.textContaining('nghỉ 4p'), findsNothing);

    await tester.tap(find.byTooltip('Xem hôm nay'));
    await tester.pumpAndSettle();

    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);
    expect(
      find.descendant(of: sheet, matching: find.text('45 phút')),
      findsOneWidget,
    );
    expect(find.textContaining('41p · nghỉ 4p'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('PlanLockedScreen shows final 45p on imminent start button',
      (tester) async {
    final imminentStart = DateTime.now().add(const Duration(minutes: 5));
    final task = _LockedTask(
      TaskModel(
        taskId: 'task-locked-45',
        title: 'Báo cáo cuối kỳ',
        steps: const [
          StepModel(
            stepId: 'step-1',
            taskId: 'task-locked-45',
            planningPartId: 'part-1',
            title: 'Lập cấu trúc 5 phần chính',
            expectedOutput: 'Khung đề mục',
            orderIndex: 0,
            estimatedBaseSeconds: 2700,
          ),
        ],
        sessions: [
          SessionModel(
            sessionId: 'sess-locked-45',
            stepId: 'step-1',
            scheduledStart: imminentStart,
            scheduledEnd: imminentStart.add(const Duration(minutes: 45)),
            microTaskText: 'Mở file',
            workSeconds: 2460,
            restSeconds: 240,
            durationSeconds: 2700,
          ),
        ],
      ),
    );
    final focus = FocusProvider(
      api: ApiClient(bindSession: false),
      repository: InMemoryRunRepository(),
      voicePlayback: _SilentVoicePlayback(),
      ownerId: 'locked-45',
    );
    addTearDown(task.dispose);
    addTearDown(focus.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const PlanLockedScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bắt đầu đếm giờ 45p ngay bây giờ'), findsOneWidget);
    expect(find.textContaining('41p'), findsNothing);
  });

  testWidgets(
      'FocusScreen ready/reminder & FocusLaunchpadHero show unified 45 phút / 45:00',
      (tester) async {
    final start = DateTime(2099, 4, 2, 20, 0);
    final session = FocusSessionInfo(
      sessionId: 'sess-focus-45',
      taskTitle: 'Báo cáo cuối kỳ',
      stepTitle: 'Lập cấu trúc 5 phần chính',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 45)),
      workSeconds: 2460,
      restSeconds: 240,
      microTaskText: 'Mở file',
      segments: const [],
    );
    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'focus-45');
    final readyFocus = _FixedFocusProvider(
      fixedStage: FocusStage.ready,
      fixedSession: session,
    );
    final reminderFocus = _FixedFocusProvider(
      fixedStage: FocusStage.reminder,
      fixedSession: session,
    );
    addTearDown(task.dispose);
    addTearDown(streak.dispose);
    addTearDown(readyFocus.dispose);
    addTearDown(reminderFocus.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: readyFocus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FocusScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bắt đầu đếm giờ 45 phút'), findsOneWidget);
    expect(find.textContaining('41'), findsNothing);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: reminderFocus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FocusScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Khởi động 2 phút'), findsOneWidget);
    expect(find.text('Bắt đầu phiên chính'), findsOneWidget);
    expect(find.textContaining('45'), findsWidgets);
    expect(find.textContaining('41'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: FocusLaunchpadHero(
            session: session,
            mode: FocusLaunchpadMode.ready,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('45 phút'), findsOneWidget);
    expect(find.text('45:00'), findsOneWidget);
    expect(find.text('Tập trung 41p'), findsNothing);
    expect(find.text('Nghỉ 4p'), findsNothing);
  });
}

import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/api_session.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/outbox_record.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/calendar_connect_screen.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/screens/settings_screen.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/outbox_replay_worker.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/widgets/calendar_fallback.dart';
import 'package:proplan_va/widgets/melbel_budget_breakdown.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:proplan_va/widgets/task_delete_sheet.dart';

class _Feedback2ApiClient extends ApiClient {
  _Feedback2ApiClient() : super(bindSession: false);

  final List<({String method, String path, Map<String, dynamic>? body})> calls =
      [];

  @override
  Future<Map<String, dynamic>> checkHealth() async =>
      {'status': 'ok', 'database': 'ok'};

  @override
  Future<List<Map<String, dynamic>>> getListData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async =>
      const [];

  @override
  Future<Map<String, dynamic>?> getOptionalData(String path) async => null;

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    calls.add((method: 'GET', path: path, body: queryParameters));
    if (path == '/schedule') {
      final now = DateTime.now();
      final latestTodayStart = DateTime(now.year, now.month, now.day, 23, 40);
      final candidate = now.add(const Duration(hours: 2));
      final start = candidate.isAfter(latestTodayStart)
          ? latestTodayStart
          : candidate;
      return {
        'items': [
          {
            'session_id': 'sess-fb2-1',
            'task_id': 'task-fb2-1',
            'task_revision': 3,
            'task_title': 'Dọn phòng',
            'step_title': 'Phân loại quần áo',
            'scheduled_start': start.toUtc().toIso8601String(),
            'scheduled_end':
                start.add(const Duration(minutes: 18)).toUtc().toIso8601String(),
            'work_seconds': 1080,
            'rest_seconds': 0,
            'status': 'scheduled',
          }
        ],
      };
    }
    if (path == '/streak') {
      return {
        'current_streak': 4,
        'longest_streak': 4,
        'freeze_count': 1,
        'last_active_date': null,
        'today_done': true,
      };
    }
    if (path == '/thoughts') {
      return {'items': const <Map<String, dynamic>>[], 'next_cursor': null};
    }
    return {};
  }

  @override
  Future<Map<String, dynamic>> postData(
    String path, {
    Object? data,
    String? idempotencyKey,
    bool idempotent = true,
    Duration? receiveTimeout,
  }) async {
    calls.add((
      method: 'POST',
      path: path,
      body: data is Map ? Map<String, dynamic>.from(data) : null,
    ));
    if (path == '/thoughts') {
      return {'thought_id': 'srv-thought-1', 'thought_revision': 1};
    }
    return {};
  }

  @override
  Future<Map<String, dynamic>> deleteData(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    String? idempotencyKey,
    bool idempotent = false,
  }) async {
    calls.add((
      method: 'DELETE',
      path: path,
      body: data is Map ? Map<String, dynamic>.from(data) : null,
    ));
    return {'deleted': true};
  }
}

class _FixedFocusProvider extends FocusProvider {
  _FixedFocusProvider({
    required FocusStage fixedStage,
    required FocusSessionInfo fixedSession,
    ApiClient? api,
  })  : _fixedStage = fixedStage,
        _fixedSession = fixedSession,
        super(
          api: api ?? ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          voicePlayback: VoicePlaybackService(),
          ownerId: 'fb2_focus',
        );

  final FocusStage _fixedStage;
  final FocusSessionInfo _fixedSession;
  int endEarlyCalls = 0;

  @override
  FocusStage get stage => _fixedStage;

  @override
  FocusSessionInfo? get session => _fixedSession;

  @override
  int get remainingSeconds => _fixedStage == FocusStage.breakTime ? 300 : 1200;

  @override
  double get progress => 0.35;

  @override
  bool get isActiveRun =>
      _fixedStage == FocusStage.active || _fixedStage == FocusStage.breakTime;

  @override
  Future<void> endEarly() async {
    endEarlyCalls++;
  }
}

class _SilentPlanSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> prefetch(String text) async {}
}

class _CandidateReviewTask extends TaskProvider {
  _CandidateReviewTask(
    this._candidateValue,
    this._deadlineValue,
    ApiClient api,
  ) : super(
          planningApi: PlanningApi(client: api, ownerId: 'fb2_plan'),
          calendarApi: CalendarApi(client: api),
          ownerId: 'fb2_plan',
        );

  final PlanCandidateModel _candidateValue;
  final DateTime _deadlineValue;

  @override
  PlanCandidateModel? get candidate => _candidateValue;

  @override
  DateTime? get deadline => _deadlineValue;
}

class _FakeCalendarApi extends CalendarApi {
  _FakeCalendarApi() : super(client: ApiClient(bindSession: false));

  int saveCalls = 0;
  int refreshCalls = 0;
  String? savedWriteCalendarId;
  List<String>? savedReadCalendarIds;

  @override
  Future<List<CalendarConnection>> listConnections() async => [
        const CalendarConnection(
          connectionId: 'conn-fb2-1',
          accountRef: 'student@example.com',
          state: 'connected',
          readCalendarIds: [],
          writeCalendarId: null,
        ),
      ];

  @override
  Future<List<CalendarItem>> listCalendars(String connectionId) async => [
        const CalendarItem(
          id: 'primary-cal',
          summary: 'Lịch cá nhân',
          primary: true,
          accessRole: 'owner',
          selectedForRead: false,
          selectedForWrite: false,
        ),
        const CalendarItem(
          id: 'proplan-focus-cal',
          summary: 'ProPlan VA Focus',
          primary: false,
          accessRole: 'owner',
          selectedForRead: false,
          selectedForWrite: false,
        ),
      ];

  @override
  Future<CalendarConnection> saveSelection({
    required String connectionId,
    required List<String> readCalendarIds,
    String? writeCalendarId,
  }) async {
    saveCalls++;
    savedReadCalendarIds = readCalendarIds;
    savedWriteCalendarId = writeCalendarId;
    return CalendarConnection(
      connectionId: connectionId,
      accountRef: 'student@example.com',
      state: 'connected',
      readCalendarIds: readCalendarIds,
      writeCalendarId: writeCalendarId,
    );
  }

  @override
  Future<List<CalendarBusyEvent>> listBusyEvents({
    required String connectionId,
    required String googleCalendarId,
    required DateTime from,
    required DateTime to,
  }) async =>
      const [];

  @override
  Future<Map<String, dynamic>> refreshConnection(
    String connectionId, {
    DateTime? from,
    DateTime? to,
    int? expectedConnectionRevision,
  }) async {
    refreshCalls++;
    return const {
      'connection_id': 'conn-fb2-1',
      'sync_health': {'synced_links': 4, 'queued_jobs': 0, 'failed_jobs': 0},
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    MelbelSnackBarGuard.resetForTest();
  });

  tearDown(() {
    MelbelSnackBarGuard.resetForTest();
    ApiSession.current = null;
  });

  testWidgets(
      'showMelbelSnackBar replaces active notification without queueing',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => showMelbelSnackBar(context, 'Thông báo A'),
                  child: const Text('A'),
                ),
                TextButton(
                  onPressed: () => showMelbelSnackBar(context, 'Thông báo B'),
                  child: const Text('B'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Thông báo A'), findsOneWidget);

    await tester.tap(find.text('B'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Thông báo A'), findsNothing);
    expect(find.text('Thông báo B'), findsOneWidget);
  });

  testWidgets(
      'showMelbelSnackBar preserves active 5s Undo SnackBar without overwriting it',
      (tester) async {
    var undone = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => showMelbelUndoSnackBar(
                    context,
                    message: 'Đã bỏ qua bước.',
                    onUndo: () => undone = true,
                  ),
                  child: const Text('UndoToast'),
                ),
                TextButton(
                  onPressed: () => showMelbelSnackBar(context, 'Toast thường'),
                  child: const Text('NormalToast'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('UndoToast'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Đã bỏ qua bước.'), findsOneWidget);
    expect(find.text('Hoàn tác'), findsOneWidget);

    await tester.tap(find.text('NormalToast'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Đã bỏ qua bước.'), findsOneWidget);
    expect(find.text('Toast thường'), findsNothing);

    await tester.tap(find.text('Hoàn tác'));
    await tester.pump();
    expect(undone, isTrue);
  });

  testWidgets(
      'FocusScreen active focus uses hold-to-end (no AlertDialog, no Home) and exposes quick keyboard thought',
      (tester) async {
    final now = DateTime.now();
    final session = FocusSessionInfo(
      sessionId: 'sess-focus-lock',
      taskId: 'task-focus-lock',
      scheduleRevision: 1,
      isLastSessionOfStep: true,
      taskTitle: 'Dọn phòng',
      stepTitle: 'Phân loại quần áo',
      scheduledStart: now,
      scheduledEnd: now.add(const Duration(minutes: 20)),
      workSeconds: 1200,
      restSeconds: 0,
      microTaskText: 'Lấy rổ quần áo',
      segments: const [],
    );
    final api = _Feedback2ApiClient();
    final focus = _FixedFocusProvider(
      fixedStage: FocusStage.active,
      fixedSession: session,
      api: api,
    );
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'fb2_focus'),
      calendarApi: CalendarApi(client: api),
      ownerId: 'fb2_focus',
    );
    final streak = StreakProvider(ownerId: 'fb2_focus', api: api);
    var focusDisposed = false;
    addTearDown(() {
      if (!focusDisposed) focus.dispose();
      task.dispose();
      streak.dispose();
    });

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

    // Issue #65: đang tập trung chỉ còn nút giữ để kết thúc, không về Trang chủ.
    expect(find.byTooltip('Về trang chủ'), findsNothing);
    expect(find.byKey(const ValueKey('focus-hold-to-end')), findsOneWidget);
    expect(find.byKey(const ValueKey('focus-quick-type-thought')),
        findsOneWidget);
    expect(find.byTooltip('Nhập bằng bàn phím'), findsOneWidget);
    expect(find.text('Nhập bằng bàn phím'), findsOneWidget);
    expect(find.text('Gõ phím'), findsNothing);

    // Chạm nhanh: không kết thúc, chỉ nhắc giữ 2 giây; không có hộp thoại.
    await tester.tap(find.byKey(const ValueKey('focus-hold-to-end')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byKey(const ValueKey('focus-hold-hint')), findsOneWidget);
    expect(focus.endEarlyCalls, 0);

    // Giữ đủ 2 giây → kết thúc.
    final hold = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('focus-hold-to-end'))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 2100));
    await hold.up();
    await tester.pumpAndSettle();
    expect(focus.endEarlyCalls, 1);

    await tester.tap(find.byKey(const ValueKey('focus-quick-type-thought')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField),
      'Mua thêm móc treo áo',
    );
    await tester.pump();
    await tester.tap(find.text('Cất ghi chú'));
    await tester.pumpAndSettle();

    expect(
      focus.thoughts.any((t) => t.textContent == 'Mua thêm móc treo áo'),
      isTrue,
    );
    // #87: gõ nhanh trong phiên dùng SnackBar + Hoàn tác 5 giây.
    expect(find.text('Đã lưu ghi chú'), findsOneWidget);
    expect(find.text('Hoàn tác'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    // Provider dùng đồng hồ thật nên hẹn giờ gửi outbox sẽ tự lên lịch lại
    // trong fake-async; gỡ cây và dispose để hủy hẹn giờ trước khi test kết thúc.
    await tester.pumpWidget(const SizedBox.shrink());
    focus.dispose();
    focusDisposed = true;
  });

  testWidgets('NextFocusActionScreen includes Về trang chủ navigation button',
      (tester) async {
    final now = DateTime.now();
    final session = FocusSessionInfo(
      sessionId: 'sess-next-1',
      taskId: 'task-next-1',
      scheduleRevision: 1,
      isLastSessionOfStep: true,
      taskTitle: 'Bài tập',
      stepTitle: 'Làm xong câu 1',
      scheduledStart: now,
      scheduledEnd: now.add(const Duration(minutes: 25)),
      workSeconds: 1500,
      restSeconds: 0,
      microTaskText: 'Mở vở',
      segments: const [],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: NextFocusActionScreen(session: session),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('next-focus-return-home')), findsOneWidget);
    expect(find.text('Về trang chủ'), findsOneWidget);
  });

  testWidgets(
      'CandidateReviewScreen shows time estimation rationale & FeasibilityScreen explains time deficit cleanly',
      (tester) async {
    final api = _Feedback2ApiClient();
    final slotStart = DateTime.now().add(const Duration(hours: 2));
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-fb2-1',
      'review_revision': 1,
      'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
      'steps': [
        {
          'client_step_key': 'step-1',
          'title': 'Phân loại quần áo',
          'expected_output': 'Xong 2 giỏ đồ',
          'estimated_base_seconds': 900,
          'micro_task_text': 'Đặt giỏ đồ ra giữa phòng',
        }
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': slotStart.toUtc().toIso8601String(),
          'scheduled_end':
              slotStart.add(const Duration(minutes: 18)).toUtc().toIso8601String(),
          'work_seconds': 1080,
          'rest_seconds': 0,
        }
      ],
    });
    final task = _CandidateReviewTask(
      candidate,
      slotStart.add(const Duration(days: 1)),
      api,
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CandidateReviewScreen(speaker: _SilentPlanSpeaker()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('plan-estimation-rationale')),
        findsOneWidget);
    expect(find.text('1 phiên · 18 phút'), findsOneWidget);
    expect(find.text('Ước lượng toàn kế hoạch · 18 phút'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('plan-estimation-rationale')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Thời lượng dựa trên các bước'), findsOneWidget);
    expect(find.textContaining('gốc'), findsNothing);
    expect(find.textContaining('đệm ADHD'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FeasibilityScreen(
          deficitMinutes: 30,
          requiredMinutes: 90,
          availableMinutes: 60,
          unscheduledStepTitles: ['Gấp quần áo'],
          deadlineLabel: '18:00 hôm nay',
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('feasibility-rationale-card')),
        findsOneWidget);
    expect(find.textContaining('Tổng thời gian cần (gồm đệm ADHD): 90 phút'),
        findsOneWidget);
    expect(find.textContaining('Giờ rảnh hiện có trước 18:00 hôm nay: 60 phút'),
        findsOneWidget);
    expect(find.textContaining('Gấp quần áo'), findsOneWidget);
    expect(find.text('Nới hạn chót'), findsOneWidget);
  });

  testWidgets(
      'HomeScreen unifies Thought Inbox icon, removes bolt/lightbulb clutter, and exposes session reschedule menu',
      (tester) async {
    final api = _Feedback2ApiClient();
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'fb2_home'),
      calendarApi: CalendarApi(client: api),
      ownerId: 'fb2_home',
    );
    final focus = FocusProvider(
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: VoicePlaybackService(),
      ownerId: 'fb2_home',
    );
    final streak = StreakProvider(ownerId: 'fb2_home', api: api);
    final theme = ThemeProvider();

    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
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

      expect(find.byIcon(Icons.bolt_rounded), findsNothing);
      expect(find.byIcon(Icons.lightbulb_outline_rounded), findsNothing);
      expect(find.byIcon(Icons.inbox_outlined), findsOneWidget);
      expect(find.text('Kho lưu trữ'), findsOneWidget);

      await tester.ensureVisible(find.byTooltip('Tùy chọn').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Tùy chọn').first);
      await tester.pumpAndSettle();
      expect(find.text('Đổi giờ / Đổi lịch'), findsOneWidget);
      await tester.tap(find.text('Đổi giờ / Đổi lịch'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('session-manage-manual-time')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('session-manage-ai-reschedule')),
          findsOneWidget);
      expect(find.byKey(const ValueKey('session-manage-delete')), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      task.dispose();
      focus.dispose();
      streak.dispose();
      theme.dispose();
    }
  });

  testWidgets(
      'FocusProvider direct thought deletion syncs via DELETE /thoughts without SQLite outbox',
      (tester) async {
    final api = _Feedback2ApiClient();
    final focus = FocusProvider(
      api: api,
      repository: InMemoryRunRepository(),
      ownerId: 'fb2_web_sync',
    );
    addTearDown(focus.dispose);

    final saveFuture = focus.saveQuickThought('Ý tưởng Web');
    await tester.pump(const Duration(milliseconds: 50));
    await saveFuture;
    await tester.pump(const Duration(milliseconds: 50));
    expect(focus.thoughts.first.serverThoughtId, 'srv-thought-1');

    await focus.deleteThought(focus.thoughts.first);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      api.calls.any((c) =>
          c.method == 'DELETE' && c.path == '/thoughts/srv-thought-1'),
      isTrue,
    );
  });

  testWidgets(
      'CalendarConnectScreen auto-enables 2-way write calendar when writeCalendarId is null',
      (tester) async {
    final fakeApi = _FakeCalendarApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarConnectScreen(api: fakeApi),
      ),
    );
    await tester.pumpAndSettle();

    expect(fakeApi.saveCalls, 1);
    expect(fakeApi.savedWriteCalendarId, 'proplan-focus-cal');
    expect(fakeApi.savedReadCalendarIds, ['primary-cal']);
    expect(find.textContaining('Tự đẩy phiên lên:'), findsOneWidget);
  });

  testWidgets(
      'TaskEntryScreen shows labeled Nhập bằng bàn phím pill button without Gõ phím text',
      (tester) async {
    final api = _Feedback2ApiClient();
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'fb2_entry'),
      calendarApi: CalendarApi(client: api),
      ownerId: 'fb2_entry',
    );
    try {
      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const TaskEntryScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Nhập bằng bàn phím'), findsOneWidget);
      expect(find.byTooltip('Nhập bằng bàn phím'), findsOneWidget);
      expect(find.text('Gõ phím'), findsNothing);

      await tester.tap(find.byTooltip('Nhập bằng bàn phím'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      task.dispose();
    }
  });

  test(
      'OutboxReplayWorker.flushThoughtsBeforeSignOut flushes recent thoughtCapture while skipping checkinResponse',
      () async {
    ApiSession.current = ApiSession('fb2_signout', token: 'tok');
    final outbox = InMemoryOutboxRepository();
    final now = DateTime.now().toUtc();
    await outbox.enqueueOutboxRecord(
      OutboxRecord(
        clientEventId: 'thought-recent',
        eventType: OutboxEventType.thoughtCapture,
        targetResourceId: 'thought-recent',
        endpoint: '/thoughts',
        httpMethod: 'POST',
        payload: {
          'client_thought_id': 'thought-recent',
          'input_type': 'text',
          'text_content': 'Ghi chú trước đăng xuất',
          'attempt_count': 1,
          'capture_state': 'saved',
        },
        occurredAt: now,
        holdUntil: now.add(const Duration(seconds: 5)),
      ),
    );
    await outbox.enqueueOutboxRecord(
      OutboxRecord(
        clientEventId: 'checkin-pending',
        eventType: OutboxEventType.checkinResponse,
        targetResourceId: 'run-1',
        endpoint: '/runs/run-1/check-in',
        httpMethod: 'POST',
        payload: const {'outcome': 'skipped'},
        occurredAt: now,
        holdUntil: now.add(const Duration(seconds: 5)),
      ),
    );

    final sentPaths = <String>[];
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            sentPaths.add(options.path);
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: const {'thought_id': 'srv-thought-signout'},
              ),
            );
          },
        ),
      );
    final worker = OutboxReplayWorker(
      repository: outbox,
      apiClient: ApiClient(dio: dio),
    );

    final remaining = await worker.flushThoughtsBeforeSignOut(
      timeout: const Duration(seconds: 2),
    );

    expect(remaining, 0);
    expect(sentPaths, ['/thoughts']);
    expect((await outbox.getRecord('thought-recent'))?.status,
        OutboxStatus.synced);
    expect((await outbox.getRecord('checkin-pending'))?.status,
        OutboxStatus.pending);
  });

  test('MelbelTapDebounce blocks duplicate taps within 350ms window', () {
    MelbelTapDebounce.resetForTest();
    final t0 = DateTime(2026, 12, 9, 1, 0, 0);
    expect(MelbelTapDebounce.allow(t0), isTrue);
    expect(MelbelTapDebounce.allow(t0.add(const Duration(milliseconds: 120))),
        isFalse);
    expect(MelbelTapDebounce.allow(t0.add(const Duration(milliseconds: 349))),
        isFalse);
    expect(MelbelTapDebounce.allow(t0.add(const Duration(milliseconds: 350))),
        isTrue);
    MelbelTapDebounce.resetForTest();
  });

  testWidgets(
      'CandidateReviewScreen hides legacy formulas and keeps the expected output on row and editor',
      (tester) async {
    final futureStart = DateTime.now().add(const Duration(hours: 2));
    final futureEnd = futureStart.add(const Duration(minutes: 18));
    final api = _Feedback2ApiClient();
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-step-rationale',
      'draft_id': 'draft-1',
      'review_revision': 1,
      'source_summary_revision': 1,
      'source_planning_input_revision': 1,
      'stale': false,
      'feasibility': const {'status': 'feasible', 'deficit_seconds': 0},
      'steps': const [
        {
          'client_step_key': 'step-1',
          'title': 'Phân loại quần áo',
          'expected_output': 'Tủ gọn',
          'estimated_base_seconds': 900,
          'buffered_work_seconds': 1080,
          'estimation_rationale': '15p gốc (mức vừa) + 3p đệm (×1.2) = 18p',
        },
      ],
      'sessions': [
        {
          'client_step_key': 'step-1',
          'scheduled_start': futureStart.toUtc().toIso8601String(),
          'scheduled_end': futureEnd.toUtc().toIso8601String(),
          'work_seconds': 1080,
          'rest_seconds': 0,
        },
      ],
      'source_revisions': const {'summary': 1, 'planning_input': 1},
    });
    final task = _CandidateReviewTask(
      candidate,
      futureStart.add(const Duration(days: 1)),
      api,
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CandidateReviewScreen(speaker: _SilentPlanSpeaker()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('18 phút'), findsOneWidget);
    expect(find.textContaining('15p gốc'), findsNothing);
    expect(find.textContaining('kết quả cần đạt là Tủ gọn'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();

    expect(find.text('Cách tính: 18 phút'), findsOneWidget);
    expect(find.textContaining('15p gốc'), findsNothing);
    expect(find.textContaining('kết quả cần đạt là Tủ gọn'), findsAtLeastNWidgets(1));
  });

  testWidgets(
      'FeasibilityScreen renders MelbelBudgetBar waterfall from breakdown alongside Nới hạn chót',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FeasibilityScreen(
          deficitMinutes: 25,
          requiredMinutes: 90,
          availableMinutes: 65,
          breakdown: {
            'raw_free_seconds': 7200,
            'calendar_busy_deducted_seconds': 1800,
            'fixed_tasks_deducted_seconds': 900,
            'fragmented_unusable_seconds': 600,
            'net_available_seconds': 3900,
          },
          breakdownSummaryLines: ['Còn dùng được 65p trong 120p rảnh'],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(MelbelBudgetBar), findsNWidgets(6));
    expect(find.text('Giờ rảnh ban đầu'), findsOneWidget);
    expect(find.text('Trừ lịch bận'), findsOneWidget);
    expect(find.text('Trừ việc đã chốt'), findsOneWidget);
    expect(find.text('Khoảng vụn khó dùng'), findsOneWidget);
    expect(find.text('Còn dùng được'), findsOneWidget);
    expect(find.text('Nới hạn chót'), findsOneWidget);
  });

  testWidgets(
      'ScheduleComparisonScreen renders deadline, availability, and steps_to_skip diffs and guards empty diff',
      (tester) async {
    Map<String, dynamic> proposalPayload = {
      'proposal_id': 'prop-m9c',
      'status': 'pending',
      'stale': false,
      'feasibility': const {'confirmable': true, 'deficit_seconds': 0},
      'proposed_changes': const {
        'current_time_constraint': '2026-12-12T18:00:00Z',
        'proposed_time_constraint': '2026-12-14T20:00:00Z',
        'proposed_availability': [
          {'label': 'Tối mai 19:30–21:00'},
        ],
        'steps_to_skip': [
          {'step_title': 'Soạn phụ lục', 'cancelled_session_count': 2},
        ],
      },
    };
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {'data': proposalPayload},
              ),
            );
          },
        ),
      );
    final api = AdaptationApi(ApiClient(dio: dio, bindSession: false));

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'Chỉnh lịch linh hoạt',
          proposalId: 'prop-m9c',
          api: api,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('3 thay đổi lịch'), findsOneWidget);
    expect(find.textContaining('Hạn chót:'), findsOneWidget);
    expect(find.text('Giờ rảnh mới: Tối mai 19:30–21:00'), findsOneWidget);
    expect(find.text('Bỏ bước: Soạn phụ lục · huỷ 2 phiên'), findsOneWidget);

    proposalPayload = {
      'proposal_id': 'prop-empty',
      'status': 'pending',
      'stale': false,
      'feasibility': const {'confirmable': true, 'deficit_seconds': 0},
      'proposed_changes': const <String, dynamic>{},
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          key: const ValueKey('prop-empty'),
          reason: 'Kiểm tra rỗng',
          proposalId: 'prop-empty',
          api: api,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Không có thay đổi cần áp dụng'), findsOneWidget);
    expect(find.text('Sẵn sàng áp dụng lịch mới'), findsNothing);
  });

  testWidgets(
      'F8: SettingsScreen explains screen pinning consequences clearly on Android',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    final api = _Feedback2ApiClient();
    final theme = ThemeProvider();

    try {
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeProvider>.value(
          value: theme,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: SettingsScreen(api: api),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Khóa chặt màn hình trong phiên (Ghim ứng dụng)'),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Giữ bạn trong app khi phiên đang chạy. Android sẽ hỏi "Ghim ứng dụng?" ở lần đầu. Bạn luôn thoát được bằng cách giữ Back + Overview.',
        ),
        findsOneWidget,
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
      'F21: CalendarScreen opens 3-option session action sheet on session tap',
      (tester) async {
    final api = _Feedback2ApiClient();
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarScreen(client: api),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Xem hôm nay'));
    await tester.pumpAndSettle();

    final sheetSession = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('Phân loại quần áo'),
    );
    expect(sheetSession, findsOneWidget);
    await tester.tap(sheetSession);
    await tester.pumpAndSettle();

    expect(find.text('Bắt đầu phiên này'), findsOneWidget);
    expect(find.text('Chỉnh giờ hoặc lùi hạn'), findsOneWidget);
    expect(find.text('Xóa công việc'), findsOneWidget);
  });

  testWidgets(
      'FeasibilityScreen displays quantitative earliestFeasibleEndAt & suggestedExtraFreeMinutesPerDay hints with Nới hạn chót option',
      (tester) async {
    final earliestEnd = DateTime(2026, 12, 11, 17, 30);
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: FeasibilityScreen(
          deficitMinutes: 40,
          requiredMinutes: 120,
          availableMinutes: 80,
          earliestFeasibleEndAt: earliestEnd,
          suggestedExtraFreeMinutesPerDay: 25,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('• Mốc sớm nhất đủ chỗ: 17:30 11/12'), findsOneWidget);
    expect(
      find.text('• Hoặc mở thêm khoảng 25 phút rảnh/ngày'),
      findsOneWidget,
    );
    expect(find.text('Nới hạn chót'), findsOneWidget);
  });

  testWidgets(
      'CalendarConnectScreen exposes Đồng bộ ngay CTA when connected and shows sync feedback',
      (tester) async {
    final fakeApi = _FakeCalendarApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarConnectScreen(api: fakeApi),
      ),
    );
    await tester.pumpAndSettle();

    final syncFinder = find.byKey(const ValueKey('calendar-sync-now'));
    await tester.scrollUntilVisible(
      syncFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(syncFinder, findsOneWidget);
    expect(find.text('Đồng bộ ngay'), findsOneWidget);

    await tester.tap(syncFinder);
    await tester.pumpAndSettle();

    expect(fakeApi.refreshCalls, 1);
    expect(find.text('Đã đồng bộ Google Calendar (4 phiên).'), findsOneWidget);
  });

  testWidgets(
      'AiLoadingScreen offline retry screen uses cloud_off_outlined instead of bolt icons',
      (tester) async {
    final api = _Feedback2ApiClient();
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'fb2_offline_icon'),
      calendarApi: CalendarApi(client: api),
      ownerId: 'fb2_offline_icon',
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const AiLoadingScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Tiếp tục ngoại tuyến'), findsOneWidget);
    expect(find.byIcon(Icons.cloud_off_outlined), findsWidgets);
    expect(find.byIcon(Icons.offline_bolt_outlined), findsNothing);
    expect(find.byIcon(Icons.bolt_rounded), findsNothing);
  });

  testWidgets(
      'PrimaryCta, SecondaryCta, MelbelCard, and MelbelFloatingNavBar + button fire reliably across real 60ms touch dwell',
      (tester) async {
    var primaryHits = 0;
    var secondaryHits = 0;
    var cardHits = 0;
    var addTabHits = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PrimaryCta(
                  key: const ValueKey('press-primary'),
                  label: 'Bắt đầu · 36p',
                  onPressed: () => primaryHits++,
                ),
                const SizedBox(height: 12),
                SecondaryCta(
                  key: const ValueKey('press-secondary'),
                  label: 'Sửa một chút',
                  onPressed: () => secondaryHits++,
                ),
                const SizedBox(height: 12),
                MelbelCard(
                  key: const ValueKey('press-card'),
                  onTap: () => cardHits++,
                  child: const Text('Thẻ bấm được'),
                ),
              ],
            ),
          ),
          bottomNavigationBar: MelbelFloatingNavBar(
            selectedIndex: 0,
            onSelected: (index) {
              if (index == 2) addTabHits++;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> realisticTap(Finder target) async {
      final center = tester.getCenter(target);
      final gesture = await tester.startGesture(center);
      // Real finger dwell (~60ms) triggers _MelbelPressScale animation mid-press.
      await tester.pump(const Duration(milliseconds: 60));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await realisticTap(find.byKey(const ValueKey('press-primary')));
    await realisticTap(find.byKey(const ValueKey('press-secondary')));
    await realisticTap(find.byKey(const ValueKey('press-card')));
    await realisticTap(find.byTooltip('Thêm việc'));

    expect(primaryHits, 1);
    expect(secondaryHits, 1);
    expect(cardHits, 1);
    expect(addTabHits, 1);
  });

  test('formatCalendarSyncSuccessMessage parses real backend /refresh string payloads accurately',
      () {
    expect(
      formatCalendarSyncSuccessMessage({
        'status': 'refreshed',
        'jobs_processed': '3',
        'links_checked': '2',
        'links_deleted_externally': '0',
        'links_diverged': '0',
      }),
      'Đã đồng bộ Google Calendar (3 phiên).',
    );
    expect(
      formatCalendarSyncSuccessMessage({
        'status': 'refreshed',
        'jobs_processed': '0',
        'links_checked': '4',
        'links_deleted_externally': '1',
        'links_diverged': '2',
      }),
      'Đã kiểm tra lịch Google (phát hiện 3 phiên bị thay đổi hoặc xóa ngoài lịch).',
    );
    expect(
      formatCalendarSyncSuccessMessage({
        'status': 'failed',
        'jobs_processed': '0',
      }),
      'Đồng bộ Google Calendar chưa hoàn tất — vui lòng kiểm tra lại kết nối.',
    );
    expect(
      formatCalendarSyncSuccessMessage({
        'status': 'refreshed',
        'jobs_processed': '0',
        'links_checked': '0',
      }),
      'Lịch Google đã ở trạng thái mới nhất (không có phiên chờ đồng bộ).',
    );
  });

  testWidgets(
      'FeasibilityScreen selects Nới hạn chót, updates CTA to Chọn hạn chót mới, and pops deadline choice',
      (tester) async {
    FeasibilityAdjustment? popped;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  popped = await Navigator.of(context).push<FeasibilityAdjustment>(
                    MaterialPageRoute(
                      builder: (_) => const FeasibilityScreen(deficitMinutes: 30),
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(PrimaryCta, 'Thêm giờ rảnh trước hạn'),
      findsOneWidget,
    );
    await tester.tap(find.text('Nới hạn chót'));
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(PrimaryCta, 'Chọn hạn chót mới'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(PrimaryCta, 'Chọn hạn chót mới'));
    await tester.pumpAndSettle();
    expect(popped, FeasibilityAdjustment.deadline);
  });

  testWidgets(
      'showMelbelUndoSnackBar auto-dismisses after duration even with Undo action',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () {
                  showMelbelUndoSnackBar(
                    context,
                    message: 'Đã chọn bỏ qua.',
                    onUndo: () {},
                  );
                },
                child: const Text('Show Undo'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn bỏ qua.'), findsOneWidget);
    expect(find.text('Hoàn tác'), findsOneWidget);

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Đã chọn bỏ qua.'), findsNothing);
  });

  testWidgets(
      'FeasibilityScreen renders 1-tap suggested deadline button and pops applySuggestedDeadline',
      (tester) async {
    FeasibilityAdjustment? popped;
    final earliest = DateTime.now().add(const Duration(days: 1, hours: 3));
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  popped = await Navigator.of(context).push<FeasibilityAdjustment>(
                    MaterialPageRoute(
                      builder: (_) => FeasibilityScreen(
                        deficitMinutes: 45,
                        earliestFeasibleEndAt: earliest,
                      ),
                    ),
                  );
                },
                child: const Text('Open Feasibility'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Feasibility'));
    await tester.pumpAndSettle();

    final suggestedBtn =
        find.byKey(const ValueKey('feasibility-apply-suggested-deadline'));
    expect(suggestedBtn, findsOneWidget);
    expect(find.textContaining('Áp dụng mốc gợi ý'), findsOneWidget);

    await tester.tap(suggestedBtn);
    await tester.pumpAndSettle();
    expect(popped, FeasibilityAdjustment.applySuggestedDeadline);
  });

  testWidgets(
      'UI-10: FeasibilityScreen distinguishes Lưu phương án chưa chốt vs Chốt phần đã xếp lịch',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FeasibilityScreen(
          deficitMinutes: 25,
          canConfirmPartial: false,
        ),
      ),
    );
    expect(find.text('Lưu phương án chưa chốt'), findsOneWidget);
    expect(find.text('Chốt phần đã xếp lịch'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FeasibilityScreen(
          deficitMinutes: 25,
          canConfirmPartial: true,
          scheduledSessionCount: 2,
        ),
      ),
    );
    expect(find.text('Chốt phần đã xếp lịch'), findsOneWidget);
    expect(find.text('Chốt trước 2 phiên đã xếp được'), findsOneWidget);
  });

  testWidgets(
      'UI-06: owner invalidation cancels stale Undo and actionable calendar fallback is not swallowed',
      (tester) async {
    MelbelSnackBarGuard.resetForTest();
    var undoCount = 0;
    var fallbackCount = 0;
    final ownerA = Object();

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                ElevatedButton(
                  onPressed: () => showMelbelUndoSnackBar(
                    context,
                    owner: ownerA,
                    message: 'Đã xóa khung',
                    onUndo: () => undoCount++,
                  ),
                  child: const Text('Undo A'),
                ),
                ElevatedButton(
                  onPressed: () => showCalendarFallbackSnackBar(
                    context,
                    onUseManualAvailability: () => fallbackCount++,
                  ),
                  child: const Text('Calendar Fallback'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Undo A'));
    await tester.pumpAndSettle();
    expect(find.text('Hoàn tác'), findsOneWidget);

    await tester.tap(find.text('Calendar Fallback'));
    await tester.pumpAndSettle();
    expect(find.text('Dùng giờ rảnh nhập tay'), findsOneWidget);
    await tester.tap(find.text('Dùng giờ rảnh nhập tay'));
    await tester.pumpAndSettle();
    expect(fallbackCount, 1);

    await tester.tap(find.text('Undo A'));
    await tester.pumpAndSettle();
    MelbelSnackBarGuard.invalidateOwner(ownerA);
    await tester.tap(find.text('Hoàn tác'));
    await tester.pumpAndSettle();
    expect(undoCount, 0);
  });

  testWidgets(
      'UI-11: TaskSummaryScreen auto-saves and restores unsent clarification text on pop and reopen',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    TaskSummaryScreen.debugResetRecap();
    TaskSummaryScreen.debugClearUnsentClarifications();
    addTearDown(TaskSummaryScreen.debugClearUnsentClarifications);
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
      ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
        if (options.method == 'POST' &&
            (options.path == '/drafts' ||
                options.path == '/drafts/draft_ui11/analyze')) {
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: {
              'data': {
                'draft_id': 'draft_ui11',
                'stage': 'summary',
                'summary_revision': 1,
                'planning_input_revision': 1,
                'raw_input': 'Học Tiếng Anh',
                'summary': {
                  'title': 'Học Tiếng Anh',
                  'scope': '2 bài đọc',
                  'can_plan': true,
                  'availability': {
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'weekly_rules': [
                      {'weekday': 1, 'start_local': '09:00', 'end_local': '11:00'},
                    ],
                    'date_overrides': const [],
                  },
                  'clarification_issues': const [],
                  'estimated_steps': const [
                    {'order_index': 0, 'title': 'Đọc bài 1', 'base_minutes': 25},
                  ],
                },
              },
            },
          ));
          return;
        }
        if (options.method == 'GET' && options.path == '/calendar/connections') {
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': <dynamic>[]},
          ));
          return;
        }
        handler.resolve(Response(
          requestOptions: options,
          statusCode: 200,
          data: const {'data': <String, dynamic>{}},
        ));
      }));
    final apiClient = ApiClient(dio: dio, bindSession: false);
    final task = TaskProvider(
      planningApi: PlanningApi(client: apiClient, ownerId: 'ui11'),
      calendarApi: CalendarApi(client: apiClient),
      ownerId: 'ui11',
    );
    task.setTitle('Học Tiếng Anh');
    await tester.runAsync(() => task.prepareDraftAndAnalyze());
    addTearDown(task.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const TaskSummaryScreen(),
                  ),
                ),
                child: const Text('Open Summary'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Summary'));
    await tester.pumpAndSettle();
    await tester.dragUntilVisible(
      find.text('Yêu cầu thêm (không bắt buộc)'),
      find.byType(ListView),
      const Offset(0, -180),
    );
    await tester.tap(find.text('Yêu cầu thêm (không bắt buộc)'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Yêu cầu của bạn'),
      'Ưu tiên buổi sáng',
    );
    await tester.pump();

    await Navigator.of(
      tester.element(find.byType(TaskSummaryScreen)),
    ).maybePop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open Summary'));
    await tester.pumpAndSettle();
    await tester.dragUntilVisible(
      find.text('Yêu cầu thêm (không bắt buộc)'),
      find.byType(ListView),
      const Offset(0, -180),
    );
    await tester.tap(find.text('Yêu cầu thêm (không bắt buộc)'));
    await tester.pumpAndSettle();
    expect(find.text('Ưu tiên buổi sáng'), findsOneWidget);
  });

  testWidgets(
      'UI-12: scheduleTaskDeleteWithUndo supports 5s Undo cancel and commits DELETE when expired',
      (tester) async {
    MelbelSnackBarGuard.resetForTest();
    final api = _Feedback2ApiClient();
    var hidden = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => scheduleTaskDeleteWithUndo(
                  context,
                  taskId: 'task_ui12',
                  taskTitle: 'Viết ghi chú',
                  taskRevision: 2,
                  api: api,
                  onOptimisticHide: () => hidden = true,
                  onRestore: () => hidden = false,
                ),
                child: const Text('Delete UI12'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Delete UI12'));
    await tester.pumpAndSettle();
    expect(hidden, isTrue);
    expect(
      api.calls.where((c) => c.method == 'DELETE'),
      isEmpty,
    );

    await tester.tap(find.text('Hoàn tác'));
    await tester.pumpAndSettle();
    expect(hidden, isFalse);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(
      api.calls.where((c) => c.method == 'DELETE'),
      isEmpty,
    );

    await tester.tap(find.text('Delete UI12'));
    await tester.pumpAndSettle();
    expect(hidden, isTrue);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(
      api.calls.where((c) => c.method == 'DELETE' && c.path == '/tasks/task_ui12'),
      hasLength(1),
    );
  });

  test('UI-14: CalendarScreen light accent achieves >= 4.5:1 WCAG AA contrast on #F3E9FF',
      () {
    double luminance(Color c) {
      double ch(double v) =>
          v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
      return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
    }

    final fg = luminance(const Color(0xFF6A3AB2));
    final bg = luminance(const Color(0xFFF3E9FF));
    final ratio = (math.max(fg, bg) + 0.05) / (math.min(fg, bg) + 0.05);
    expect(ratio, greaterThanOrEqualTo(4.5));
  });
}

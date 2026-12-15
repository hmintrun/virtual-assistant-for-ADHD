import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/main_shell_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/auth_service.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

String _vnIso(DateTime instant) {
  final vn = instant.toUtc().add(const Duration(hours: 7));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${vn.year}-${two(vn.month)}-${two(vn.day)}T'
      '${two(vn.hour)}:${two(vn.minute)}:${two(vn.second)}+07:00';
}

class _FakeSpeechToText extends Fake implements SpeechToText {
  bool listening = false;
  int stopCalls = 0;
  int cancelCalls = 0;

  @override
  bool get isListening => listening;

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
  Future<List<LocaleName>> locales() async => [
        LocaleName('vi_VN', 'Tiếng Việt'),
      ];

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
  }
}

class _Issue26ApiClient extends ApiClient {
  _Issue26ApiClient() : super(bindSession: false);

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
    if (path == '/schedule') {
      return {'items': <Map<String, dynamic>>[]};
    }
    if (path == '/streak') {
      return {
        'current_streak': 1,
        'longest_streak': 2,
        'freeze_count': 1,
        'last_active_date': null,
        'today_done': false,
      };
    }
    if (path == '/preferences') {
      return {
        'work_interval_seconds': 1500,
        'rest_interval_seconds': 300,
        'buffer_multiplier': 1.2,
        'reminder_offsets': [600, 300],
        'reminder_style': 'gentle',
        'revision': 1,
      };
    }
    return {};
  }
}

class _FixedStageFocusProvider extends FocusProvider {
  _FixedStageFocusProvider({
    required FocusStage fixedStage,
    required FocusSessionInfo fixedSession,
  })  : _fixedStage = fixedStage,
        _fixedSession = fixedSession,
        super(
          api: ApiClient(bindSession: false),
          repository: InMemoryRunRepository(),
          voicePlayback: VoicePlaybackService(),
          ownerId: 'issue26_focus_test',
        );

  final FocusStage _fixedStage;
  final FocusSessionInfo _fixedSession;

  @override
  FocusStage get stage => _fixedStage;

  @override
  FocusSessionInfo? get session => _fixedSession;

  @override
  int get remainingSeconds => _fixedStage == FocusStage.breakTime ? 300 : 900;

  @override
  double get progress => 0.4;

  @override
  bool get isActiveRun => true;
}

Future<
    ({
      TaskProvider task,
      List<({String method, String path, Map<String, dynamic>? body})> requests,
    })> _buildSummaryMockTask({
  required JsonMap initialSummary,
  bool firstCandidateInfeasible = false,
}) async {
  final requests =
      <({String method, String path, Map<String, dynamic>? body})>[];
  var rev = 1;
  var summary = Map<String, dynamic>.from(initialSummary);

  bool computeCanPlan(Map<String, dynamic> s) {
    final tc = s['time_constraint'] as Map?;
    final hasDeadline = (tc?['deadline_at'] ?? tc?['finish_by_at']) is String &&
        ((tc?['deadline_at'] ?? tc?['finish_by_at']) as String).isNotEmpty;
    final avail = s['availability'] as Map?;
    final hasAvail =
        ((avail?['date_overrides'] as List?)?.isNotEmpty ?? false) ||
            ((avail?['weekly_rules'] as List?)?.isNotEmpty ?? false);
    final hasScope = (s['scope'] as String? ?? '').trim().isNotEmpty;
    return hasDeadline && hasAvail && hasScope;
  }

  final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          final body = request.data is Map
              ? Map<String, dynamic>.from(request.data as Map)
              : null;
          requests.add((
            method: request.method,
            path: request.path,
            body: body,
          ));
          if (request.method == 'GET' &&
              request.path == '/calendar/connections') {
            handler.resolve(Response(
              requestOptions: request,
              statusCode: 200,
              data: const {'data': <dynamic>[]},
            ));
            return;
          }
          if (request.method == 'PATCH' && request.path == '/drafts/draft-1') {
            rev++;
            final patch =
                ((body?['changes'] as Map?)?['summary'] as Map?) ?? const {};
            summary = {...summary, ...patch};
            final ok = computeCanPlan(summary);
            final blockers = <Map<String, dynamic>>[
              if ((summary['time_constraint']?['deadline_at'] ??
                      summary['time_constraint']?['finish_by_at']) ==
                  null)
                {
                  'code': 'MISSING_TIME_CONSTRAINT',
                  'field_path': 'time_constraint',
                  'blocking': true,
                  'question': 'Hạn chót khi nào?',
                },
              if (((summary['availability']?['date_overrides'] as List?)
                          ?.isEmpty ??
                      true) &&
                  ((summary['availability']?['weekly_rules'] as List?)
                          ?.isEmpty ??
                      true))
                {
                  'code': 'MISSING_AVAILABILITY',
                  'field_path': 'availability',
                  'blocking': true,
                  'question': 'Bạn rảnh vào khung giờ nào?',
                },
              if ((summary['scope'] as String? ?? '').trim().isEmpty)
                {
                  'code': 'MISSING_SCOPE',
                  'field_path': 'summary.scope',
                  'blocking': true,
                  'question': 'Phạm vi công việc là gì?',
                },
            ];
            summary['can_plan'] = ok;
            summary['clarification_issues'] = blockers;
            handler.resolve(Response(
              requestOptions: request,
              statusCode: 200,
              data: {
                'data': {
                  'draft_id': 'draft-1',
                  'client_draft_id': 'client-1',
                  'stage': ok ? 'summary_review' : 'collecting',
                  'summary_revision': rev,
                  'planning_input_revision': rev,
                  'raw_input': 'Viết báo cáo môn học',
                  'input_source': 'text',
                  'summary': summary,
                },
              },
            ));
            return;
          }
          if (request.method == 'POST' &&
              request.path == '/drafts/draft-1/confirm-summary') {
            handler.resolve(Response(
              requestOptions: request,
              statusCode: 200,
              data: {
                'data': {
                  'draft_id': 'draft-1',
                  'stage': 'summary_confirmed',
                  'summary_revision': rev,
                },
              },
            ));
            return;
          }
          if (request.method == 'POST' &&
              request.path == '/drafts/draft-1/candidates') {
            final isInfeasible = firstCandidateInfeasible && rev == 1;
            final start = DateTime.now().add(const Duration(hours: 1));
            final end = start.add(const Duration(minutes: 25));
            handler.resolve(Response(
              requestOptions: request,
              statusCode: 201,
              data: {
                'data': {
                  'candidate_id': 'cand-$rev',
                  'draft_id': 'draft-1',
                  'review_revision': rev,
                  'source_summary_revision': rev,
                  'source_planning_input_revision': rev,
                  'stale': false,
                  'feasibility': isInfeasible
                      ? const {'status': 'infeasible', 'deficit_seconds': 1800}
                      : const {'status': 'feasible'},
                  'steps': [
                    {
                      'client_step_key': 's1',
                      'title': 'Soạn dàn ý',
                      'expected_output': 'Dàn ý chi tiết',
                      'estimated_base_seconds': 1500,
                    },
                  ],
                  'sessions': isInfeasible
                      ? const <Map<String, dynamic>>[]
                      : [
                          {
                            'session_id': 'sess-1',
                            'client_step_key': 's1',
                            'step_title': 'Soạn dàn ý',
                            'scheduled_start': _vnIso(start),
                            'scheduled_end': _vnIso(end),
                            'work_seconds': 1500,
                            'rest_seconds': 300,
                          },
                        ],
                  'planning_parts': const <dynamic>[],
                  'source_revisions': const <String, dynamic>{},
                },
              },
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: request,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ),
    );

  final apiClient = ApiClient(dio: dio, bindSession: false);
  final task = TaskProvider(
    planningApi: PlanningApi(client: apiClient, ownerId: 'i26'),
    calendarApi: CalendarApi(client: apiClient),
    ownerId: 'i26',
  );

  final draft = PlanningDraftModel.fromJson({
    'draft_id': 'draft-1',
    'client_draft_id': 'client-1',
    'stage':
        initialSummary['can_plan'] == true ? 'summary_review' : 'collecting',
    'summary_revision': 1,
    'planning_input_revision': 1,
    'raw_input': 'Viết báo cáo môn học',
    'input_source': 'text',
    'summary': initialSummary,
  });

  await task.openServerDraft(draft);
  return (task: task, requests: requests);
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  group('Issue #26 Item 1: OnDeviceSpeechService silence auto-stop', () {
    test('auto-stops after silence following speech and resets on new words',
        () async {
      final fakeSpeech = _FakeSpeechToText();
      final service = OnDeviceSpeechService(
        speech: fakeSpeech,
        silenceTimeout: const Duration(milliseconds: 70),
        noSpeechTimeout: const Duration(milliseconds: 300),
        autoStopOnSilence: true,
      );
      var doneCount = 0;
      final wordsLog = <String>[];

      final started = await service.start(
        onWords: (words, _) => wordsLog.add(words),
        onError: (_) => fail('unexpected error'),
        onDone: () => doneCount++,
      );
      expect(started, isTrue);

      service.handleSpeechWordsForTest('Viết');
      await Future<void>.delayed(const Duration(milliseconds: 45));
      expect(doneCount, 0);
      expect(fakeSpeech.stopCalls, 0);

      // Renewed speech resets the silence timer.
      service.handleSpeechWordsForTest('Viết báo cáo');
      await Future<void>.delayed(const Duration(milliseconds: 45));
      expect(doneCount, 0);

      // Silence exceeds silenceTimeout -> auto-stops once.
      await Future<void>.delayed(const Duration(milliseconds: 55));
      expect(fakeSpeech.stopCalls, 1);
      expect(doneCount, 1);
      expect(wordsLog, ['Viết', 'Viết báo cáo']);
    });

    test('auto-stops after noSpeechTimeout when user stays silent', () async {
      final fakeSpeech = _FakeSpeechToText();
      final service = OnDeviceSpeechService(
        speech: fakeSpeech,
        silenceTimeout: const Duration(milliseconds: 60),
        noSpeechTimeout: const Duration(milliseconds: 90),
        autoStopOnSilence: true,
      );
      var doneCount = 0;

      final started = await service.start(
        onWords: (_, __) {},
        onError: (_) {},
        onDone: () => doneCount++,
      );
      expect(started, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(fakeSpeech.stopCalls, 1);
      expect(doneCount, 1);
    });
  });

  group('Issue #26 Item 3: Decluttered TaskSummaryScreen & 1-tap default skip', () {
    testWidgets('deadline picker shows the month being browsed', (tester) async {
      tester.view.physicalSize = const Size(900, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final mock = await _buildSummaryMockTask(initialSummary: {
        'title': 'Viết báo cáo môn học',
        'scope': '3 trang',
        'can_plan': false,
        'clarification_issues': [],
      });
      addTearDown(mock.task.dispose);
      final initial = DateTime.now().add(const Duration(days: 2));
      mock.task.setDeadline(initial);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: mock.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const TaskSummaryScreen(),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chọn ngày'));
      await tester.pumpAndSettle();
      final localizations = MaterialLocalizations.of(
        tester.element(find.byType(CalendarDatePicker)),
      );
      expect(find.text(localizations.formatMonthYear(initial)), findsOneWidget);
      await tester.tap(find.byTooltip(localizations.nextMonthTooltip));
      await tester.pumpAndSettle();
      final nextMonth = DateTime(initial.year, initial.month + 1);
      expect(find.text(localizations.formatMonthYear(nextMonth)), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'TaskSummaryScreen hides Cần bổ sung card and unlocks canPlan via direct deadline/availability edits',
        (tester) async {
      tester.view.physicalSize = const Size(900, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final mock = await _buildSummaryMockTask(
        initialSummary: {
          'title': 'Viết báo cáo môn học',
          'scope': '3 trang tóm tắt',
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'MISSING_TIME_CONSTRAINT',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': 'Hạn chót khi nào?',
            },
            {
              'code': 'MISSING_AVAILABILITY',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh vào khung giờ nào?',
            },
          ],
        },
      );
      addTearDown(mock.task.dispose);

      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: mock.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const TaskSummaryScreen(),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Cần bổ sung'), findsNothing);
      expect(find.text('Nhập thông tin còn thiếu'), findsNothing);

      final tomorrow = DateTime.now().add(const Duration(days: 2));
      mock.task.setDeadline(tomorrow);
      mock.task.addAvailabilitySlot(AvailabilitySlot(
        start: tomorrow.subtract(const Duration(hours: 6)),
        end: tomorrow.subtract(const Duration(hours: 4)),
      ));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.widgetWithText(PrimaryCta, 'Tạo phương án'),
      );
      await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án'));
      await tester.pumpAndSettle();

      expect(mock.task.canPlan, isTrue);
      expect(find.textContaining('Chưa đủ thông tin bắt buộc'), findsNothing);
      expect(mock.requests.where((r) => r.method == 'PATCH'), hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '1-tap "Mặc định" applies missing fields and unlocks Tạo phương án',
        (tester) async {
      tester.view.physicalSize = const Size(900, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final mock = await _buildSummaryMockTask(
        initialSummary: {
          'title': 'Ôn tập chương 3',
          'scope': '',
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'MISSING_TIME_CONSTRAINT',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': 'Hạn chót khi nào?',
            },
            {
              'code': 'MISSING_AVAILABILITY',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh lúc nào?',
            },
            {
              'code': 'MISSING_SCOPE',
              'field_path': 'summary.scope',
              'blocking': true,
              'question': 'Phạm vi công việc là gì?',
            },
          ],
        },
      );
      addTearDown(mock.task.dispose);

      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: mock.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const TaskSummaryScreen(),
        ),
      ));
      await tester.pumpAndSettle();

      final skipBtn = find.text('Mặc định');
      expect(skipBtn, findsOneWidget);
      await tester.ensureVisible(skipBtn);
      await tester.tap(skipBtn);
      await tester.pumpAndSettle();

      expect(mock.task.canPlan, isTrue);
      expect(mock.task.deadline, isNotNull);
      expect(mock.task.hasAvailability, isTrue);
      expect(mock.task.scope, isNotEmpty);
      expect(find.widgetWithText(PrimaryCta, 'Tạo phương án'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Issue #26 Item 2: Feasibility adjustment flow on CandidateReviewScreen',
      () {
    testWidgets(
        'Feasibility offers Nới hạn chót and opens TaskSummaryScreen for Thêm giờ rảnh trước hạn',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tomorrow = DateTime.now().add(const Duration(days: 1));
      final mock = await tester.runAsync(() async {
        final built = await _buildSummaryMockTask(
          firstCandidateInfeasible: true,
          initialSummary: {
            'title': 'Viết báo cáo',
            'scope': '3 trang',
            'can_plan': true,
            'time_constraint': {
              'kind': 'deadline',
              'deadline_at': _vnIso(tomorrow),
            },
            'availability': const {
              'timezone': 'Asia/Ho_Chi_Minh',
              'weekly_rules': [
                {'weekday': 1, 'start_local': '09:00', 'end_local': '11:00'},
              ],
              'date_overrides': <Map<String, dynamic>>[],
            },
          },
        );
        await built.task.confirmDraftSummaryOnBackend();
        await built.task.generateCandidateOnBackend();
        return built;
      });
      if (mock == null) fail('mock was null');
      addTearDown(mock.task.dispose);

      expect(mock.task.candidate?.isFeasible, isFalse);
      final speaker = _SilentPlanSpeaker();

      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: mock.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CandidateReviewScreen(speaker: speaker),
        ),
      ));
      await tester.pumpAndSettle();

      // Phương án mới → Melbel tự đọc to đúng 1 lần.
      expect(speaker.spoken, hasLength(1));
      expect(speaker.spoken.single, contains('thiếu khoảng'));

      await tester.tap(find.byKey(const ValueKey('plan-primary-action')));
      await tester.pumpAndSettle();

      expect(find.text('Nới hạn chót'), findsOneWidget);
      expect(find.text('Chọn hạn chót mới'), findsNothing);
      expect(find.text('Bổ sung giờ rảnh'), findsOneWidget);
      await tester.tap(find.text('Thêm giờ rảnh trước hạn'));
      await tester.pumpAndSettle();

      expect(find.text('Tóm tắt công việc'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
    });
  });

  group('Issue #26 Item 4: FocusScreen pinned bar & compact viewport fit', () {
    testWidgets(
        'FocusScreen active & break states pin bottom controls cleanly on 390x844 and 320x640 @ 1.3x',
        (tester) async {
      final now = DateTime.now();
      final session = FocusSessionInfo(
        sessionId: 'sess-pinned',
        taskTitle: 'Ôn thi cuối kỳ',
        stepTitle: 'Đọc lại chương 1',
        scheduledStart: now,
        scheduledEnd: now.add(const Duration(minutes: 25)),
        workSeconds: 1500,
        restSeconds: 300,
        microTaskText: 'Mở vở ghi chú',
        segments: const [],
      );

      for (final viewport in [
        (size: const Size(390, 844), scale: 1.0),
        (size: const Size(320, 640), scale: 1.3),
      ]) {
        tester.view.physicalSize = viewport.size;
        tester.view.devicePixelRatio = 1;

        final task = TaskProvider(ownerId: 'i26_focus');
        final streak = StreakProvider(ownerId: 'i26_focus');
        final activeFocus = _FixedStageFocusProvider(
          fixedStage: FocusStage.active,
          fixedSession: session,
        );

        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: viewport.size,
              textScaler: TextScaler.linear(viewport.scale),
            ),
            child: MultiProvider(
              providers: [
                ChangeNotifierProvider<TaskProvider>.value(value: task),
                ChangeNotifierProvider<FocusProvider>.value(value: activeFocus),
                ChangeNotifierProvider<StreakProvider>.value(value: streak),
              ],
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: false),
                home: const FocusScreen(),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Trang chủ'), findsNothing);
        expect(find.text('Suy nghĩ'), findsNothing);
        expect(find.text('Kết thúc'), findsNothing);
        // Issue #65: đang tập trung chỉ còn nút giữ để kết thúc.
        expect(find.byTooltip('Về trang chủ'), findsNothing);
        expect(find.byTooltip('Khóa màn hình tập trung'), findsNothing);
        expect(find.byTooltip('Mở Kho lưu trữ'), findsNothing);
        expect(find.byKey(const ValueKey('focus-hold-to-end')), findsOneWidget);
        expect(find.byKey(const ValueKey('focus-quick-type-thought')),
            findsOneWidget);
        expect(tester.takeException(), isNull);

        final breakFocus = _FixedStageFocusProvider(
          fixedStage: FocusStage.breakTime,
          fixedSession: session,
        );
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: viewport.size,
              textScaler: TextScaler.linear(viewport.scale),
            ),
            child: MultiProvider(
              providers: [
                ChangeNotifierProvider<TaskProvider>.value(value: task),
                ChangeNotifierProvider<FocusProvider>.value(value: breakFocus),
                ChangeNotifierProvider<StreakProvider>.value(value: streak),
              ],
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: false),
                home: const FocusScreen(),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Trang chủ'), findsNothing);
        expect(find.text('Kho lưu trữ'), findsNothing);
        expect(find.byTooltip('Về trang chủ'), findsOneWidget);
        expect(find.byTooltip('Kho lưu trữ'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        activeFocus.dispose();
        breakFocus.dispose();
        task.dispose();
        streak.dispose();
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  });

  group('Issue #26 Items 5, 6, 7: 5-tab Nav, Nhật ký toggle -> Home, Account',
      () {
    testWidgets(
        '5-tab MainShellScreen uses icon-only navigation, declutters Nhật ký, and streamlines Account',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final api = _Issue26ApiClient();
      final auth = AuthService();
      final theme = ThemeProvider();
      final focus = FocusProvider(api: api, ownerId: 'i26_shell');
      final task = TaskProvider(
        planningApi: PlanningApi(client: api, ownerId: 'i26_shell'),
        ownerId: 'i26_shell',
      );
      final streak = StreakProvider(api: api, ownerId: 'i26_shell');
      await streak.restore();

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<AuthService>.value(value: auth),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: MainShellScreen(api: api),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Initially Home hides the locked streak prompt.
        expect(find.text('Mở chuỗi tập trung'), findsNothing);
        expect(find.byIcon(Icons.local_fire_department_rounded), findsNothing);
        expect(find.byTooltip('Thêm việc'), findsOneWidget);
        // The visible bar stays compact. Long press still names each tab.
        for (final label
            in const ['Hôm nay', 'Lịch', 'Thêm việc', 'Nhật ký', 'Tài khoản']) {
          expect(
            find.descendant(
              of: find.byType(MelbelFloatingNavBar),
              matching: find.text(label),
            ),
            findsNothing,
          );
          expect(find.byTooltip(label), findsOneWidget);
        }

        // Navigate to Nhật ký tab and confirm redundant cards are removed.
        await tester.tap(find.byTooltip('Nhật ký'));
        await tester.pumpAndSettle();
        expect(find.text('Nhịp tuần này'), findsNothing);
        expect(find.text('Hiện thẻ ở Trang chủ'), findsNothing);
        expect(find.text('Tủ đồ của Melbel'), findsOneWidget);

        // Switch back to Hôm nay cleanly.
        await tester.tap(find.byTooltip('Hôm nay'));
        await tester.pumpAndSettle();
        expect(find.text('Mở chuỗi tập trung'), findsNothing);
        expect(find.byKey(const ValueKey('melbel_room_scene')), findsOneWidget);

        // Open Tài khoản tab and confirm streamlined view without repeated items.
        await tester.tap(find.byTooltip('Tài khoản'));
        await tester.pumpAndSettle();
        expect(find.text('Kho lưu trữ'), findsOneWidget);
        expect(find.text('Trợ giúp & Hướng dẫn'), findsOneWidget);
        expect(find.text('Thiết lập ban đầu'), findsNothing);
        expect(find.text('Giao diện'), findsNothing);
        expect(find.text('Nhịp đồng hành'), findsNothing);
        expect(find.text('Chuỗi ngày'), findsNothing);
        expect(find.text('Trạng thái kết nối'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        auth.dispose();
        theme.dispose();
        focus.dispose();
        task.dispose();
        streak.dispose();
      }
    });

    for (final isDark in [false, true]) {
      testWidgets(
          'Streamlined AccountScreen renders cleanly in Light/Dark (dark=$isDark)',
          (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final api = _Issue26ApiClient();
        final auth = AuthService();
        final theme = ThemeProvider();
        final focus = FocusProvider(api: api, ownerId: 'i26_acc_$isDark');
        final task = TaskProvider(
          planningApi: PlanningApi(client: api, ownerId: 'i26_acc_$isDark'),
          ownerId: 'i26_acc_$isDark',
        );

        try {
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<AuthService>.value(value: auth),
                ChangeNotifierProvider<ThemeProvider>.value(value: theme),
                ChangeNotifierProvider<FocusProvider>.value(value: focus),
                ChangeNotifierProvider<TaskProvider>.value(value: task),
              ],
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: isDark),
                home: AccountScreen(api: api, embeddedInShell: true),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('Kho lưu trữ'), findsOneWidget);
          expect(find.text('Google Calendar'), findsOneWidget);
          expect(find.text('Cài đặt trợ lý'), findsOneWidget);
          expect(find.text('Trợ giúp & Hướng dẫn'), findsOneWidget);
          expect(find.text('Thiết lập ban đầu'), findsNothing);
          expect(find.text('Giao diện'), findsNothing);
          expect(find.text('Nhịp đồng hành'), findsNothing);
          expect(find.text('Chuỗi ngày'), findsNothing);
          expect(find.text('Trạng thái kết nối'), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 200));
          auth.dispose();
          theme.dispose();
          focus.dispose();
          task.dispose();
        }
      });
    }

    testWidgets(
        'FeasibilityScreen Giữ giờ rảnh hiện tại confirms partial plan directly without forcing availability/deadline edits',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final requests =
          <({String method, String path, Map<String, dynamic>? body})>[];
      final start = DateTime.now().add(const Duration(hours: 2));
      final end = start.add(const Duration(minutes: 25));
      final deadline = DateTime.now().add(const Duration(days: 1));
      final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
        ..interceptors.add(InterceptorsWrapper(
          onRequest: (request, handler) {
            final body = request.data is Map
                ? Map<String, dynamic>.from(request.data as Map)
                : null;
            requests.add((
              method: request.method,
              path: request.path,
              body: body,
            ));
            if (request.method == 'GET' &&
                request.path == '/calendar/connections') {
              handler.resolve(Response(
                requestOptions: request,
                statusCode: 200,
                data: const {'data': <dynamic>[]},
              ));
              return;
            }
            if (request.method == 'POST' &&
                request.path == '/drafts/draft-partial/candidates') {
              handler.resolve(Response(
                requestOptions: request,
                statusCode: 201,
                data: {
                  'data': {
                    'candidate_id': 'cand-partial',
                    'draft_id': 'draft-partial',
                    'review_revision': 1,
                    'source_summary_revision': 1,
                    'source_planning_input_revision': 1,
                    'stale': false,
                    'feasibility': const {
                      'status': 'infeasible',
                      'fully_scheduled': false,
                      'deficit_seconds': 1800,
                    },
                    'steps': const [
                      {
                        'client_step_key': 's1',
                        'title': 'Soạn dàn ý',
                        'expected_output': 'Dàn ý chi tiết',
                        'estimated_base_seconds': 1500,
                      },
                      {
                        'client_step_key': 's2',
                        'title': 'Viết nội dung',
                        'expected_output': 'Bản nháp 3 trang',
                        'estimated_base_seconds': 1800,
                      },
                    ],
                    'sessions': [
                      {
                        'session_id': 'sess-1',
                        'client_step_key': 's1',
                        'step_title': 'Soạn dàn ý',
                        'scheduled_start': _vnIso(start),
                        'scheduled_end': _vnIso(end),
                        'work_seconds': 1500,
                        'rest_seconds': 300,
                      },
                    ],
                    'source_revisions': const <String, dynamic>{},
                  },
                },
              ));
              return;
            }
            if (request.method == 'POST' &&
                request.path == '/candidates/cand-partial/confirm') {
              handler.resolve(Response(
                requestOptions: request,
                statusCode: 201,
                data: {
                  'data': {
                    'app_save_state': 'saved',
                    'calendar_sync_summary': 'pending',
                    'schedule_version': {'version_number': 2},
                    'task': {
                      'task_id': 'task-partial-1',
                      'title': 'Viết báo cáo',
                      'scope': '3 trang',
                      'status': 'pending',
                      'decomposition_state': 'partial',
                      'steps': [
                        {
                          'step_id': 'step-1',
                          'order_index': 0,
                          'title': 'Soạn dàn ý',
                          'expected_output': 'Dàn ý chi tiết',
                        },
                      ],
                      'sessions': [
                        {
                          'session_id': 'sess-1',
                          'step_id': 'step-1',
                          'schedule_revision': 2,
                          'status': 'scheduled',
                          'scheduled_start': _vnIso(start),
                          'scheduled_end': _vnIso(end),
                          'work_seconds': 1500,
                          'rest_seconds': 300,
                        },
                      ],
                    },
                  },
                },
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: request,
              statusCode: 200,
              data: const {'data': null},
            ));
          },
        ));
      final apiClient = ApiClient(dio: dio, bindSession: false);
      final task = TaskProvider(
        planningApi: PlanningApi(client: apiClient, ownerId: 'i26_partial'),
        calendarApi: CalendarApi(client: apiClient),
        ownerId: 'i26_partial',
      );
      addTearDown(task.dispose);

      await tester.runAsync(() async {
        await task.openServerDraft(PlanningDraftModel.fromJson({
          'draft_id': 'draft-partial',
          'client_draft_id': 'client-partial',
          'stage': 'summary_confirmed',
          'summary_revision': 1,
          'summary_confirmed_revision': 1,
          'planning_input_revision': 1,
          'can_plan': true,
          'raw_input': 'Viết báo cáo',
          'input_source': 'text',
          'summary': {
            'title': 'Viết báo cáo',
            'scope': '3 trang',
            'can_plan': true,
            'time_constraint': {
              'kind': 'deadline',
              'deadline_at': _vnIso(deadline),
            },
          },
        }));
        await task.generateCandidateOnBackend();
      });

      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CandidateReviewScreen(speaker: _SilentPlanSpeaker()),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-primary-action')));
      await tester.pumpAndSettle();

      await tester.dragUntilVisible(
        find.text('Chốt phần đã xếp lịch'),
        find.byType(ListView),
        const Offset(0, -150),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chốt phần đã xếp lịch'));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(PrimaryCta, 'Chốt phần đã xếp lịch'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
      }
      await tester.pump();

      final confirmReq = requests.firstWhere(
        (r) =>
            r.method == 'POST' &&
            r.path == '/candidates/cand-partial/confirm',
      );
      expect(confirmReq.body?['allow_partial'], isTrue);
      expect(task.confirmedTask?.taskId, 'task-partial-1');
      expect(find.text('Kế hoạch đã sẵn sàng'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
    });
  });
}

class _SilentPlanSpeaker implements PlanSpeaker {
  final List<String> spoken = [];

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> stop() async {}

  @override
  Future<void> prefetch(String text) async {}
}

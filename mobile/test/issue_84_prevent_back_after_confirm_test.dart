import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/task_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SilentPlanSpeaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}
}

class _TestLockedTaskProvider extends TaskProvider {
  _TestLockedTaskProvider({required this.mockConfirmedTask}) : super();

  final TaskModel mockConfirmedTask;

  @override
  TaskModel? get confirmedTask => mockConfirmedTask;

  @override
  bool get planLocked => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final proofLogPath = Platform.environment['PROOF_LOG_PATH']?.trim();
  final proofEntries = <String>[];

  void logProof(String message) {
    if (proofLogPath == null || proofLogPath.isEmpty) return;
    proofEntries.add(message);
  }

  setUpAll(() {
    if (proofLogPath != null && proofLogPath.isNotEmpty) {
      final now = DateTime.now().toIso8601String();
      proofEntries.add(
        '========================================================================\n'
        'ISSUE #84 — MOBILE UF2 POST-CONFIRM NAVIGATION & START GUARD PROOF LOG\n'
        'Branch: fix/issue-84-prevent-back-after-confirm\n'
        'Generated: $now\n'
        '========================================================================\n',
      );
    }
  });

  tearDownAll(() async {
    if (proofLogPath != null && proofLogPath.isNotEmpty) {
      final file = File(proofLogPath);
      await file.parent.create(recursive: true);
      await file.writeAsString(proofEntries.join('\n'), flush: true);
    }
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-device'});
    MelbelSnackBarGuard.resetForTest();
  });

  Map<String, dynamic> draftJson(DateTime deadline) => {
        'draft_id': 'draft-84',
        'client_draft_id': 'client-84',
        'stage': 'summary_confirmed',
        'summary_revision': 1,
        'planning_input_revision': 1,
        'summary_confirmed_revision': 1,
        'input_source': 'text',
        'raw_input': 'Tổng hợp báo cáo tuần',
        'summary': {
          'title': 'Tổng hợp báo cáo tuần',
          'scope': 'Tổng hợp số liệu & slide',
          'can_plan': true,
          'time_constraint': {
            'kind': 'deadline',
            'start_at': DateTime.now().toUtc().toIso8601String(),
            'deadline_at': deadline.toUtc().toIso8601String(),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'date_overrides': [
              {
                'date': '2026-12-12',
                'windows': [
                  {'start': '19:00', 'end': '21:00'},
                ],
              },
            ],
          },
        },
      };

  Map<String, dynamic> candidateJson({
    required DateTime horizonEnd,
    required DateTime sessionStart,
  }) =>
      {
        'candidate_id': 'cand-84',
        'draft_id': 'draft-84',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'stale': false,
        'planning_horizon': {
          'start_at': DateTime.now().toUtc().toIso8601String(),
          'end_at': horizonEnd.toUtc().toIso8601String(),
        },
        'source_revisions': {
          'summary_revision': 1,
          'planning_input_revision': 1,
        },
        'steps': [
          {
            'client_step_key': 'step-1',
            'title': 'Gom số liệu',
            'expected_output': 'Bảng tổng hợp',
            'estimated_base_seconds': 1500,
            'buffered_work_seconds': 1800,
            'buffer_extra_seconds': 300,
          },
        ],
        'sessions': [
          {
            'client_session_key': 'sess-1',
            'client_step_key': 'step-1',
            'scheduled_start': sessionStart.toUtc().toIso8601String(),
            'scheduled_end':
                sessionStart.add(const Duration(minutes: 30)).toUtc().toIso8601String(),
            'work_seconds': 1800,
            'rest_seconds': 300,
          },
        ],
        'feasibility': {
          'status': 'feasible',
          'deficit_seconds': 0,
        },
      };

  Dio buildMockDio({
    required String scenarioLabel,
    required DateTime deadline,
    required DateTime sessionStart,
    required bool confirmSucceeds,
    required VoidCallback onConfirmCalled,
  }) {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' &&
              options.path == '/calendar/connections') {
            return handler.resolve(
              Response(
                requestOptions: options,
                statusCode: 200,
                data: {'data': const []},
              ),
            );
          }

          late Response<dynamic> response;
          if (options.method == 'POST' && options.path == '/drafts') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': draftJson(deadline)},
            );
          } else if (options.method == 'POST' &&
              options.path == '/drafts/draft-84/confirm-summary') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'summary_revision': 1,
                  'summary_confirmed_revision': 1,
                },
              },
            );
          } else if (options.method == 'POST' &&
              options.path == '/drafts/draft-84/candidates') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': candidateJson(
                  horizonEnd: deadline,
                  sessionStart: sessionStart,
                ),
              },
            );
          } else if (options.method == 'POST' &&
              options.path == '/candidates/cand-84/confirm') {
            onConfirmCalled();
            if (confirmSucceeds) {
              response = Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'schedule_version': {'version_number': 4},
                    'calendar_sync_summary': 'not_integrated',
                    'task': {
                      'task_id': 'task-84',
                      'title': 'Tổng hợp báo cáo tuần',
                      'scope': 'Tổng hợp số liệu & slide',
                      'status': 'confirmed',
                      'revision': 1,
                      'source_revisions': {'summary_revision': 1},
                      'steps': [
                        {
                          'step_id': 'step-db-1',
                          'task_id': 'task-84',
                          'planning_part_id': 'part-1',
                          'title': 'Gom số liệu',
                          'expected_output': 'Bảng tổng hợp',
                          'order_index': 0,
                          'estimated_base_seconds': 1500,
                        },
                      ],
                      'sessions': [
                        {
                          'session_id': 'sess-db-1',
                          'step_id': 'step-db-1',
                          'scheduled_start':
                              sessionStart.toUtc().toIso8601String(),
                          'scheduled_end': sessionStart
                              .add(const Duration(minutes: 30))
                              .toUtc()
                              .toIso8601String(),
                          'micro_task_text': 'Mở file số liệu',
                          'work_seconds': 1800,
                          'rest_seconds': 300,
                          'duration_seconds': 2100,
                          'status': 'scheduled',
                          'schedule_revision': 4,
                        },
                      ],
                    },
                  },
                },
              );
            } else {
              response = Response(
                requestOptions: options,
                statusCode: 409,
                data: {
                  'error': {
                    'code': 'REVISION_CONFLICT',
                    'message': 'Phiên bản kế hoạch đã thay đổi.',
                  },
                },
              );
            }
          } else {
            response = Response(requestOptions: options, statusCode: 404);
          }

          logProof(
            '[$scenarioLabel] --> ${options.method} ${options.path}\n'
            '  Headers: ${jsonEncode(Map<String, dynamic>.from(options.headers))}\n'
            '  Body: ${jsonEncode(options.data)}\n'
            '[$scenarioLabel] <-- HTTP ${response.statusCode}\n'
            '  Response: ${jsonEncode(response.data)}',
          );

          if ((response.statusCode ?? 500) >= 400) {
            return handler.reject(
              DioException(
                requestOptions: options,
                response: response,
                type: DioExceptionType.badResponse,
              ),
            );
          }
          return handler.resolve(response);
        },
      ),
    );
    return dio;
  }

  Future<TaskProvider> createPreparedTaskProvider(Dio dio) async {
    final api = ApiClient(dio: dio, bindSession: false);
    final provider = TaskProvider(
      planningApi: PlanningApi(client: api),
      calendarApi: CalendarApi(client: api),
    );
    provider.setTitle('Tổng hợp báo cáo tuần');
    provider.setDeadline(DateTime.now().add(const Duration(days: 2)));
    await provider.saveDraftToBackend();
    await provider.confirmDraftSummaryOnBackend();
    await provider.generateCandidateOnBackend();
    return provider;
  }

  group('Issue #84 — Prevent returning to planning wizard after confirm', () {
    testWidgets('QA A1 · removing voice entry after an edit keeps saved sessions',
        (tester) async {
      final deadline = DateTime.now().add(const Duration(days: 2));
      final dio = buildMockDio(
        scenarioLabel: 'VOICE_EDIT_AND_CONFIRM',
        deadline: deadline,
        sessionStart: DateTime.now().add(const Duration(hours: 3)),
        confirmSucceeds: true,
        onConfirmCalled: () {},
      );
      final api = ApiClient(dio: dio, bindSession: false);
      final task = TaskProvider(
        planningApi: PlanningApi(client: api),
        calendarApi: CalendarApi(client: api),
      );
      addTearDown(task.dispose);
      task.setTitle('Tổng hợp báo cáo tuần, làm slide, hạn tối mai',
          fromVoice: true);
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          navigatorKey: nav,
          home: const TaskEntryScreen(),
        ),
      ));
      await tester.pump();
      nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Tóm tắt')),
      ));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        task.setTitle('Tổng hợp báo cáo tuần');
        task.setDeadline(deadline);
        await task.saveDraftToBackend();
        await task.confirmDraftSummaryOnBackend();
        await task.generateCandidateOnBackend();
        await task.confirmCandidateOnBackend();
      });
      expect(task.confirmedTask?.sessions.single.sessionId, 'sess-db-1');
      nav.currentState!.pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const PlanLockedScreen()),
        (_) => false,
      );
      await tester.pumpAndSettle();
      expect(task.planLocked, isTrue);
      expect(task.confirmedTask?.sessions.single.sessionId, 'sess-db-1');
      expect(find.text('Tổng hợp báo cáo tuần'), findsWidgets);
      expect(find.text('1 phiên đã xếp'), findsOneWidget);
      expect(find.text('Chưa có giờ'), findsNothing);
    });

    testWidgets(
        '1. Confirm success clears UF1/UF2 wizard stack & Back returns directly to Home',
        (tester) async {
      final deadline = DateTime.now().add(const Duration(days: 2));
      final sessionStart = DateTime.now().add(const Duration(hours: 3));
      var confirmCalls = 0;

      final dio = buildMockDio(
        scenarioLabel: 'CASE_1_CONFIRM_CLEARS_WIZARD',
        deadline: deadline,
        sessionStart: sessionStart,
        confirmSucceeds: true,
        onConfirmCalled: () => confirmCalls++,
      );
      final taskProvider =
          await tester.runAsync(() => createPreparedTaskProvider(dio));
      if (taskProvider == null) fail('taskProvider was null');
      addTearDown(taskProvider.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: taskProvider,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (c1) => Scaffold(
                            body: TextButton(
                              onPressed: () {
                                Navigator.of(c1).push(
                                  MaterialPageRoute<void>(
                                    builder: (c2) => Scaffold(
                                      body: TextButton(
                                        onPressed: () {
                                          Navigator.of(c2).push(
                                            MaterialPageRoute<void>(
                                              builder: (_) =>
                                                  CandidateReviewScreen(
                                                speaker: _SilentPlanSpeaker(),
                                                scheduledSessions: const [],
                                              ),
                                            ),
                                          );
                                        },
                                        child: const Text('TaskSummaryStub'),
                                      ),
                                    ),
                                  ),
                                );
                              },
                              child: const Text('TaskEntryStub'),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('HomeStub'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Push [HomeStub -> TaskEntryStub -> TaskSummaryStub -> CandidateReviewScreen].
      await tester.tap(find.text('HomeStub'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TaskEntryStub'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TaskSummaryStub'));
      await tester.pumpAndSettle();

      expect(find.byType(CandidateReviewScreen), findsOneWidget);
      expect(find.text('Ổn rồi, chốt kế hoạch'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('plan-primary-action')));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();

      expect(confirmCalls, 1);
      expect(taskProvider.planLocked, isTrue);
      expect(find.byType(PlanLockedScreen), findsOneWidget);
      expect(find.byType(CandidateReviewScreen), findsNothing);
      expect(find.byTooltip('Quay lại'), findsNothing);

      // Trigger system back from PlanLockedScreen -> must jump straight to HomeStub,
      // never back to CandidateReviewScreen / TaskSummaryStub / TaskEntryStub.
      final lockedState = tester.element(find.byType(PlanLockedScreen));
      await Navigator.of(lockedState).maybePop();
      await tester.pumpAndSettle();

      expect(find.text('HomeStub'), findsOneWidget);
      expect(find.text('TaskSummaryStub'), findsNothing);
      expect(find.text('TaskEntryStub'), findsNothing);
      expect(find.byType(CandidateReviewScreen), findsNothing);
      expect(find.byType(PlanLockedScreen), findsNothing);

      logProof(
        '[CASE_1_CONFIRM_CLEARS_WIZARD] Verified PlanLockedScreen hides Back button, '
        'wizard routes removed, and system Back returns directly to HomeStub\n',
      );
    });

    testWidgets(
        '2. Confirm failure keeps planning flow intact and does NOT show PlanLockedScreen',
        (tester) async {
      final deadline = DateTime.now().add(const Duration(days: 2));
      final sessionStart = DateTime.now().add(const Duration(hours: 3));
      var confirmCalls = 0;

      final dio = buildMockDio(
        scenarioLabel: 'CASE_2_CONFIRM_FAILURE_KEEPS_FLOW',
        deadline: deadline,
        sessionStart: sessionStart,
        confirmSucceeds: false,
        onConfirmCalled: () => confirmCalls++,
      );
      final taskProvider =
          await tester.runAsync(() => createPreparedTaskProvider(dio));
      if (taskProvider == null) fail('taskProvider was null');
      addTearDown(taskProvider.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<TaskProvider>.value(
          value: taskProvider,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => CandidateReviewScreen(
                            speaker: _SilentPlanSpeaker(),
                            scheduledSessions: const [],
                          ),
                        ),
                      );
                    },
                    child: const Text('TaskSummaryStub'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('TaskSummaryStub'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-primary-action')));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();

      expect(confirmCalls, 1);
      expect(taskProvider.planLocked, isFalse);
      expect(find.byType(CandidateReviewScreen), findsOneWidget);
      expect(find.byType(PlanLockedScreen), findsNothing);
      expect(find.textContaining('Chưa chốt được kế hoạch'), findsOneWidget);

      // User can still navigate back to TaskSummaryStub when confirm failed.
      final reviewEl = tester.element(find.byType(CandidateReviewScreen));
      await Navigator.of(reviewEl).maybePop();
      await tester.pumpAndSettle();
      expect(find.text('TaskSummaryStub'), findsOneWidget);

      logProof(
        '[CASE_2_CONFIRM_FAILURE_KEEPS_FLOW] Verified 409 confirm keeps CandidateReviewScreen, '
        'planLocked=false, and Back returns to TaskSummaryStub\n',
      );
    });

    testWidgets(
        '3. PlanLockedScreen enforces start eligibility for future, empty, and imminent sessions',
        (tester) async {
      // 3a. Future session (>15m ahead): "Xem phiên sắp tới" does NOT start FocusProvider.
      final futureStart = DateTime.now().add(const Duration(minutes: 45));
      final futureTask = _TestLockedTaskProvider(
        mockConfirmedTask: TaskModel(
          taskId: 'task-84-future',
          title: 'Ôn thi tuần',
          steps: const [
            StepModel(
              stepId: 'step-1',
              taskId: 'task-84-future',
              planningPartId: 'part-1',
              title: 'Đọc tài liệu',
              expectedOutput: 'Tóm tắt 1 trang',
              orderIndex: 0,
              estimatedBaseSeconds: 1500,
            ),
          ],
          sessions: [
            SessionModel(
              sessionId: 'sess-future',
              stepId: 'step-1',
              scheduledStart: futureStart,
              scheduledEnd: futureStart.add(const Duration(minutes: 25)),
              microTaskText: 'Mở tài liệu',
            ),
          ],
        ),
      );
      final focusProvider = FocusProvider(
        api: ApiClient(bindSession: false),
      );
      addTearDown(futureTask.dispose);
      addTearDown(focusProvider.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: futureTask),
            ChangeNotifierProvider<FocusProvider>.value(value: focusProvider),
          ],
          child: MaterialApp(
            key: const ValueKey('app-future'),
            theme: MelbelTheme.themeFor(isDark: false),
            routes: {
              '/home': (_) => const Scaffold(body: Text('HomeTabRoute')),
            },
            home: const PlanLockedScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Về trang chủ'), findsOneWidget);
      expect(find.text('Xem phiên sắp tới'), findsOneWidget);
      expect(find.textContaining('ngay bây giờ'), findsNothing);

      await tester.tap(find.text('Xem phiên sắp tới'));
      await tester.pumpAndSettle();
      expect(focusProvider.isActiveRun, isFalse);
      expect(find.text('HomeTabRoute'), findsOneWidget);

      // 3b. Empty sessions: must NOT treat empty list as canStartNow.
      final emptyTask = _TestLockedTaskProvider(
        mockConfirmedTask: const TaskModel(
          taskId: 'task-84-empty',
          title: 'Việc chưa có phiên',
          steps: [],
          sessions: [],
        ),
      );
      addTearDown(emptyTask.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: emptyTask),
            ChangeNotifierProvider<FocusProvider>.value(value: focusProvider),
          ],
          child: MaterialApp(
            key: const ValueKey('app-empty'),
            theme: MelbelTheme.themeFor(isDark: false),
            home: const PlanLockedScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.widgetWithText(PrimaryCta, 'Về trang chủ'), findsOneWidget);
      expect(
        find.widgetWithText(PrimaryCta, 'Bắt đầu phiên đầu tiên'),
        findsNothing,
      );
      expect(find.textContaining('ngay bây giờ'), findsNothing);

      // 3c. Imminent session (<15m): shows "Bắt đầu đếm giờ 25p ngay bây giờ".
      final imminentStart = DateTime.now().add(const Duration(minutes: 5));
      final imminentTask = _TestLockedTaskProvider(
        mockConfirmedTask: TaskModel(
          taskId: 'task-84-now',
          title: 'Ôn thi ngay',
          steps: const [
            StepModel(
              stepId: 'step-1',
              taskId: 'task-84-now',
              planningPartId: 'part-1',
              title: 'Đọc chương 1',
              expectedOutput: 'Ghi chú ý chính',
              orderIndex: 0,
              estimatedBaseSeconds: 1500,
            ),
          ],
          sessions: [
            SessionModel(
              sessionId: 'sess-now',
              stepId: 'step-1',
              scheduledStart: imminentStart,
              scheduledEnd: imminentStart.add(const Duration(minutes: 25)),
              microTaskText: 'Mở trang 1',
              workSeconds: 1500,
            ),
          ],
        ),
      );
      addTearDown(imminentTask.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: imminentTask),
            ChangeNotifierProvider<FocusProvider>.value(value: focusProvider),
          ],
          child: MaterialApp(
            key: const ValueKey('app-imminent'),
            theme: MelbelTheme.themeFor(isDark: false),
            home: const PlanLockedScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Bắt đầu đếm giờ 25p ngay bây giờ'), findsOneWidget);
      logProof(
        '[CASE_3_START_ELIGIBILITY] Verified future (>15m), empty-sessions, and imminent (<15m) gates\n',
      );
    });
  });
}

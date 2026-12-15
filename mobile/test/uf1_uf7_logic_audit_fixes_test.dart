import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/models/proposal_blockers.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/alarm_service.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/pre_session_reminder_sync.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SilentVoicePlayback extends Fake implements VoicePlaybackService {
  @override
  bool get isSpeaking => false;
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'dev-audit'});
  });

  test('UF1: TaskProvider.hasConflict checks editableAvailabilitySlots',
      () async {
    final futureDay = DateTime.now().add(const Duration(days: 2));
    final slotStart = DateTime(futureDay.year, futureDay.month, futureDay.day, 19);
    final slotEnd = slotStart.add(const Duration(hours: 2));
    final earlierDeadline =
        DateTime(futureDay.year, futureDay.month, futureDay.day, 18);

    final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path.startsWith('/task-drafts/') &&
              options.method == 'GET') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'draft_id': 'draft-conflict',
                  'summary_revision': 1,
                  'planning_input_revision': 1,
                  'stage': 'clarifying',
                  'summary': {
                    'title': 'Ôn thi',
                    'scope': 'Chương 1',
                    'time_constraint': {
                      'deadline_at': slotEnd.toUtc().toIso8601String(),
                    },
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'date_overrides': [
                        {
                          'date':
                              '${futureDay.year.toString().padLeft(4, '0')}-${futureDay.month.toString().padLeft(2, '0')}-${futureDay.day.toString().padLeft(2, '0')}',
                          'mode': 'add',
                          'intervals': const [
                            {'start_local': '19:00', 'end_local': '21:00'},
                          ],
                        }
                      ],
                    },
                  },
                  'clarification_issues': const [],
                }
              },
            ));
            return;
          }
          if (options.path == '/tasks/task-late') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {
                'data': {
                  'task_id': 'task-late',
                  'revision': 1,
                  'availability': {
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'weekly_rules': <Map<String, dynamic>>[],
                    'date_overrides': <Map<String, dynamic>>[],
                  },
                },
              },
            ));
            return;
          }
          if (options.path == '/calendar/connections') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': {'items': <Map<String, dynamic>>[]}},
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ));
    final api = ApiClient(dio: dio, bindSession: false);
    final task = TaskProvider(planningApi: PlanningApi(client: api));
    addTearDown(task.dispose);

    await task.openServerDraft(PlanningDraftModel.fromJson({
      'draft_id': 'draft-conflict',
      'summary_revision': 1,
      'planning_input_revision': 1,
      'stage': 'clarifying',
      'summary': {
        'title': 'Ôn thi',
        'scope': 'Chương 1',
        'time_constraint': {
          'deadline_at': slotEnd.toUtc().toIso8601String(),
        },
        'availability': {
          'timezone': 'Asia/Ho_Chi_Minh',
          'date_overrides': [
            {
              'date':
                  '${futureDay.year.toString().padLeft(4, '0')}-${futureDay.month.toString().padLeft(2, '0')}-${futureDay.day.toString().padLeft(2, '0')}',
              'mode': 'add',
              'intervals': const [
                {'start_local': '19:00', 'end_local': '21:00'},
              ],
            }
          ],
        },
      },
      'clarification_issues': const [],
    }));
    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(task.hasConflict, isFalse);

    task.setDeadline(earlierDeadline);
    expect(task.hasConflict, isTrue);
    expect(task.conflictMessage, 'Khung giờ rảnh kết thúc sau hạn chót đã chọn.');
  });

  test(
      'UF3: PreSessionReminderSync uses plannedDurationSeconds, dedupes before terminal filter, and skips fallback when server returned terminal rows',
      () async {
    final start = DateTime.now().add(const Duration(hours: 2));
    final end = start.add(const Duration(minutes: 45));
    final rows = [
      {
        'session_id': 's-45',
        'task_title': 'Báo cáo',
        'step_title': 'Lập cấu trúc',
        'status': 'scheduled',
        'scheduled_start': start.toUtc().toIso8601String(),
        'scheduled_end': end.toUtc().toIso8601String(),
        'work_seconds': 2460,
        'rest_seconds': 240,
        'micro_task_text': 'Mở file',
      }
    ];

    final built = PreSessionReminderSync.buildReminderSessions(rows);
    expect(built, hasLength(1));
    expect(built.single.plannedMinutes, 45);

    final now = DateTime.now();
    final reconciled = PreSessionReminderSync.reconcileServerReminders(
      serverReminders: [
        {
          'reminder_id': 'r-1',
          'dedupe_key': 's-45:900',
          'session_id': 's-45',
          'schedule_revision': 1,
          'delivery_state': 'scheduled',
          'fire_at': start.subtract(const Duration(minutes: 15)).toUtc().toIso8601String(),
        },
        {
          'reminder_id': 'r-2',
          'dedupe_key': 's-45:900',
          'session_id': 's-45',
          'schedule_revision': 2,
          'delivery_state': 'cancelled',
          'fire_at': start.subtract(const Duration(minutes: 15)).toUtc().toIso8601String(),
        },
      ],
      sessions: built,
      now: now,
    );
    expect(reconciled, isEmpty);

    final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/reminders') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'items': [
                    {
                      'reminder_id': 'r-dismissed',
                      'dedupe_key': 's-45:900',
                      'session_id': 's-45',
                      'schedule_revision': 2,
                      'delivery_state': 'dismissed',
                      'fire_at': start
                          .subtract(const Duration(minutes: 15))
                          .toUtc()
                          .toIso8601String(),
                    },
                  ],
                },
              },
            ));
            return;
          }
          if (options.path == '/tasks/task-late') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {
                'data': {
                  'task_id': 'task-late',
                  'revision': 1,
                  'availability': {
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'weekly_rules': <Map<String, dynamic>>[],
                    'date_overrides': <Map<String, dynamic>>[],
                  },
                },
              },
            ));
            return;
          }
          if (options.path == '/calendar/connections') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': {'items': <Map<String, dynamic>>[]}},
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ));
    final api = ApiClient(dio: dio, bindSession: false);
    var explicitCalls = 0;
    var localFallbackCalls = 0;
    final sync = PreSessionReminderSync(
      isAndroid: () => true,
      scheduleExplicit: (plan) async {
        explicitCalls++;
        expect(plan, isEmpty);
        return 0;
      },
      schedule: ({required sessions, offsetsSeconds, now}) async {
        localFallbackCalls++;
        return sessions.length;
      },
    );

    await sync.sync(api: api, sessions: rows);
    expect(explicitCalls, 1);
    expect(localFallbackCalls, 0);
  });

  test('UF4: FocusNativeController.phasesMatchDuration tolerates minor network latency',
      () {
    const phases = [
      FocusPhase(kind: 'work', durationSeconds: 1500),
      FocusPhase(kind: 'rest', durationSeconds: 300),
      FocusPhase(kind: 'work', durationSeconds: 1500),
    ];
    expect(
      FocusNativeController.phasesMatchDuration(
        phases,
        const Duration(seconds: 3299),
      ),
      isTrue,
    );
    expect(
      FocusNativeController.phasesMatchDuration(
        phases,
        const Duration(seconds: 1800),
      ),
      isFalse,
    );
  });

  test('UF6: ProposalBlockers.describe shows continuous duration without work+rest split',
      () {
    final session = FocusSessionInfo(
      sessionId: 'sess-pb',
      taskTitle: 'Ôn thi',
      stepTitle: 'Đọc tài liệu',
      scheduledStart: DateTime(2026, 12, 14, 19),
      scheduledEnd: DateTime(2026, 12, 14, 19, 30),
      workSeconds: 1530,
      restSeconds: 270,
      microTaskText: 'Mở file',
      segments: const [],
    );
    final blockers = ProposalBlockers({
      'blocking_details': [
        {
          'session_id': 'sess-pb',
          'code': 'FRAGMENTED_FREE_SLOTS',
          'required_slot_seconds': 1800,
          'longest_slot_seconds': 900,
        }
      ],
    });
    final text = blockers.describe(formatTime: (_) => '', session: session);
    expect(text, contains('cần 30 phút liên tục'));
    expect(text, isNot(contains('phút làm +')));
  });

  test('UF6/Streak: repair day preserves calendar streak ribbon continuity',
      () async {
    final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/streak') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'current_streak': 4,
                  'longest_streak': 4,
                  'freeze_count': 1,
                  'today_done': true,
                  'day_records': [
                    {'date': '2026-12-10', 'kind': 'done', 'focus_minutes': 25},
                    {'date': '2026-12-11', 'kind': 'repair', 'focus_minutes': 25},
                    {'date': '2026-12-12', 'kind': 'done', 'focus_minutes': 25},
                    {'date': '2026-12-13', 'kind': 'done', 'focus_minutes': 25},
                  ],
                },
              },
            ));
            return;
          }
          if (options.path == '/tasks/task-late') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {
                'data': {
                  'task_id': 'task-late',
                  'revision': 1,
                  'availability': {
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'weekly_rules': <Map<String, dynamic>>[],
                    'date_overrides': <Map<String, dynamic>>[],
                  },
                },
              },
            ));
            return;
          }
          if (options.path == '/calendar/connections') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': {'items': <Map<String, dynamic>>[]}},
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ));
    final streak = StreakProvider(
      ownerId: 'audit-repair-ribbon',
      api: ApiClient(dio: dio, bindSession: false),
    );
    addTearDown(streak.dispose);
    await streak.syncFromBackend(forceFresh: true);

    expect(streak.isInUnlockedRibbon(DateTime(2026, 12, 11)), isTrue);
    expect(streak.isInUnlockedRibbon(DateTime(2026, 12, 12)), isTrue);
    expect(streak.hasRibbonNext(DateTime(2026, 12, 10)), isTrue);
    expect(streak.hasRibbonNext(DateTime(2026, 12, 11)), isTrue);
  });

  test('UF7: formatCalendarSyncSuccessMessage reads links_enqueued', () {
    final msg = formatCalendarSyncSuccessMessage({
      'status': 'refreshed',
      'links_enqueued': '3',
      'jobs_processed': 0,
      'links_checked': 0,
    });
    expect(msg, 'Đã gửi đồng bộ (3 phiên đang chờ đẩy).');
  });

  testWidgets('UF7: CalendarScreen month navigation keeps _selectedDay inside active month',
      (tester) async {
    final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': {'items': <Map<String, dynamic>>[]}},
          ));
        },
      ));
    final api = ApiClient(dio: dio, bindSession: false);
    final task = TaskProvider();
    final focus = FocusProvider(
      api: api,
      repository: InMemoryRunRepository(),
      voicePlayback: _SilentVoicePlayback(),
      ownerId: 'cal-month-nav',
    );
    final streak = StreakProvider(ownerId: 'cal-month-nav', api: api);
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

    final now = DateTime.now();
    final nextMonth = DateTime(now.year, now.month + 1);
    await tester.tap(find.byTooltip('Tháng sau'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('tháng ${nextMonth.month}, ${nextMonth.year}'),
      findsWidgets,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'UF7: CalendarVoiceQuestionScreen clamps out-of-range queried date before opening showDatePicker',
      (tester) async {
    final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': {'items': <Map<String, dynamic>>[]}},
          ));
        },
      ));
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarVoiceQuestionScreen(
          client: ApiClient(dio: dio, bindSession: false),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '01/01/2025');
    await tester.pump();
    await tester.tap(find.text('Xem lịch ngày này'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Chọn ngày'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(DatePickerDialog), findsOneWidget);
  });

  testWidgets(
      'UF6: ScheduleComparisonScreen opening availability after 23:45 move does not throw ArgumentError',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tomorrow = DateUtils.dateOnly(DateTime.now().add(const Duration(days: 1)));
    final lateStart = DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 23, 45);
    final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'))
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/proposals/prop-2345') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'proposal_id': 'prop-2345',
                  'status': 'pending',
                  'confirmable': false,
                  'target_task_id': 'task-late',
                  'feasibility': {
                    'status': 'infeasible',
                    'confirmable': false,
                    'deficit_seconds': 0,
                    'blocking_reasons': [
                      {
                        'code': 'INSUFFICIENT_AVAILABILITY',
                        'message': 'Chưa đủ khung rảnh.',
                      }
                    ],
                  },
                  'proposed_changes': const {},
                },
              },
            ));
            return;
          }
          if (options.path == '/tasks/task-late') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {
                'data': {
                  'task_id': 'task-late',
                  'revision': 1,
                  'availability': {
                    'timezone': 'Asia/Ho_Chi_Minh',
                    'weekly_rules': <Map<String, dynamic>>[],
                    'date_overrides': <Map<String, dynamic>>[],
                  },
                },
              },
            ));
            return;
          }
          if (options.path == '/calendar/connections') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': {'items': <Map<String, dynamic>>[]}},
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ));
    final api = ApiClient(dio: dio, bindSession: false);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'Xem lại lịch',
          proposalId: 'prop-2345',
          taskId: 'task-late',
          manualEdits: {
            'session_moves': [
              {'target_start': lateStart.toUtc().toIso8601String()}
            ],
          },
          api: AdaptationApi(api),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Mở thêm giờ rảnh'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(AvailabilityAdjustmentScreen), findsOneWidget);
  });
}

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      '#140 (Connected Calendar): shows suggestions respecting deadline & confirmed sessions, prefills without auto-saving, then saves on explicit tap',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tomorrow = DateUtils.dateOnly(
      DateTime.now().add(const Duration(days: 1)),
    );
    final deadline =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21, 0);
    final busySessionStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 10, 0);
    final busySessionEnd =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 11, 0);
    final freeValidStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 15, 0);
    final freeValidEnd =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 17, 0);
    final pastDeadlineStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21, 30);
    final pastDeadlineEnd =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 22, 30);

    var settingsChangePosts = 0;
    Map<String, dynamic>? capturedSettingsPayload;
    DateTime? queriedWindowEnd;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-140') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-140',
                    'revision': 3,
                    'time_constraint': {
                      'kind': 'deadline',
                      'deadline_at': deadline.toUtc().toIso8601String(),
                    },
                    'sessions': [
                      {
                        'session_id': 'sess-locked',
                        'status': 'scheduled',
                        'scheduled_start':
                            busySessionStart.toUtc().toIso8601String(),
                        'scheduled_end':
                            busySessionEnd.toUtc().toIso8601String(),
                      },
                    ],
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'weekly_rules': const [],
                      'date_overrides': const [],
                    },
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/calendar/connections') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'connection_id': 'conn-140',
                      'account_ref': 'user@example.com',
                      'connection_state': 'connected',
                      'read_calendar_ids': ['primary'],
                      'write_calendar_id': 'primary',
                    },
                  ],
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path ==
                  '/calendar/connections/conn-140/free-slot-suggestions') {
            queriedWindowEnd = DateTime.tryParse(
              options.queryParameters['window_end'] as String? ?? '',
            )?.toLocal();
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'binding': false,
                    'slots': [
                      // Overlaps confirmed session -> must be excluded
                      {
                        'start_at':
                            busySessionStart.toUtc().toIso8601String(),
                        'end_at': busySessionEnd.toUtc().toIso8601String(),
                        'duration_minutes': 60,
                        'binding': false,
                      },
                      // Valid free slot before deadline
                      {
                        'start_at': freeValidStart.toUtc().toIso8601String(),
                        'end_at': freeValidEnd.toUtc().toIso8601String(),
                        'duration_minutes': 120,
                        'binding': false,
                      },
                      // After deadline -> must be excluded
                      {
                        'start_at':
                            pastDeadlineStart.toUtc().toIso8601String(),
                        'end_at': pastDeadlineEnd.toUtc().toIso8601String(),
                        'duration_minutes': 60,
                        'binding': false,
                      },
                    ],
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/settings/change-requests') {
            settingsChangePosts++;
            capturedSettingsPayload =
                Map<String, dynamic>.from(options.data as Map);
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {'pending_proposal_id': 'prop-avail-140'},
                },
              ),
            );
            return;
          }
          throw StateError('Unexpected request: ${options.method} ${options.path}');
        },
      ),
    );

    final api = ApiClient(dio: dio, bindSession: false);
    String? poppedProposalId;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: AvailabilityAdjustmentScreen(
          taskId: 'task-140',
          api: api,
          onSaved: (out) => poppedProposalId = out.proposalId,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(queriedWindowEnd, isNotNull);
    expect(queriedWindowEnd!.isAfter(deadline), isFalse);
    expect(find.byKey(const ValueKey('uf6-calendar-suggestions-card')),
        findsOneWidget);
    expect(find.text('Gợi ý từ Google Calendar'), findsOneWidget);
    expect(find.textContaining('15:00–17:00'), findsOneWidget);
    // Excluded overlapping confirmed session & past-deadline slot:
    expect(find.textContaining('10:00–11:00'), findsNothing);
    expect(find.textContaining('21:30–22:30'), findsNothing);

    // Selecting suggestion ONLY fills inputs; zero save requests fired!
    await tester.tap(find.byKey(const ValueKey('uf6-calendar-suggestion-chip-0')));
    await tester.pumpAndSettle();

    expect(settingsChangePosts, 0);
    expect(find.text('Bắt đầu: 15:00'), findsOneWidget);
    expect(find.text('Kết thúc: 17:00'), findsOneWidget);

    // Explicit save submits selected suggestion range:
    await tester.ensureVisible(
      find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'),
    );
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.pumpAndSettle();

    expect(settingsChangePosts, 1);
    expect(poppedProposalId, 'prop-avail-140');
    final avail = (capturedSettingsPayload!['changes'] as Map)['availability']
        as Map<String, dynamic>;
    final overrides = avail['date_overrides'] as List;
    expect(overrides.single['intervals'], [
      {'start_local': '15:00', 'end_local': '17:00'},
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '#140 (Permission expired / needs_reconnect): shows reconnect status and allows manual submission',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var saved = false;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-140') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-140',
                    'revision': 2,
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'weekly_rules': const [],
                      'date_overrides': const [],
                    },
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/calendar/connections') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'connection_id': 'conn-exp',
                      'account_ref': 'user@example.com',
                      'connection_state': 'needs_reconnect',
                      'read_calendar_ids': ['primary'],
                    },
                  ],
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/settings/change-requests') {
            saved = true;
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {'pending_proposal_id': 'prop-manual-after-reauth'},
                },
              ),
            );
            return;
          }
          throw StateError('Unexpected request: ${options.method} ${options.path}');
        },
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: AvailabilityAdjustmentScreen(
          taskId: 'task-140',
          api: ApiClient(dio: dio, bindSession: false),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('uf6-calendar-suggestions-card')),
        findsOneWidget);
    expect(find.textContaining('kết nối lại'), findsOneWidget);
    expect(find.text('Bắt đầu: 18:00'), findsOneWidget);

    await tester.ensureVisible(
      find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'),
    );
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.pumpAndSettle();
    expect(saved, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '#140 (Network error + Retry): displays clear error state, allows retry recovery, and keeps manual entry active',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tomorrow = DateUtils.dateOnly(
      DateTime.now().add(const Duration(days: 1)),
    );
    final sugStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 19, 0);
    final sugEnd =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 20, 30);

    var failCalendar = true;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-140') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-140',
                    'revision': 2,
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'weekly_rules': const [],
                      'date_overrides': const [],
                    },
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/calendar/connections') {
            if (failCalendar) {
              handler.reject(
                DioException(
                  requestOptions: options,
                  type: DioExceptionType.connectionError,
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'connection_id': 'conn-ok',
                      'account_ref': 'user@example.com',
                      'connection_state': 'connected',
                      'read_calendar_ids': ['primary'],
                    },
                  ],
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path ==
                  '/calendar/connections/conn-ok/free-slot-suggestions') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'slots': [
                      {
                        'start_at': sugStart.toUtc().toIso8601String(),
                        'end_at': sugEnd.toUtc().toIso8601String(),
                        'duration_minutes': 90,
                        'binding': false,
                      },
                    ],
                  },
                },
              ),
            );
            return;
          }
          throw StateError('Unexpected request: ${options.method} ${options.path}');
        },
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: AvailabilityAdjustmentScreen(
          taskId: 'task-140',
          api: ApiClient(dio: dio, bindSession: false),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Không tải được gợi ý Google Calendar'),
        findsOneWidget);
    expect(find.byKey(const ValueKey('uf6-calendar-suggestions-retry')),
        findsOneWidget);

    failCalendar = false;
    await tester.tap(find.byKey(const ValueKey('uf6-calendar-suggestions-retry')));
    await tester.pumpAndSettle();

    expect(find.text('Gợi ý từ Google Calendar'), findsOneWidget);
    expect(find.textContaining('19:00–20:30'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '#140 (Empty slots & Not connected): displays clear empty/notConnected feedback while manual entry remains usable',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    var returnEmptyConnection = true;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-140') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-140',
                    'revision': 2,
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'weekly_rules': const [],
                      'date_overrides': const [],
                    },
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/calendar/connections') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': returnEmptyConnection
                      ? const []
                      : [
                          {
                            'connection_id': 'conn-empty',
                            'account_ref': 'user@example.com',
                            'connection_state': 'connected',
                            'read_calendar_ids': ['primary'],
                          },
                        ],
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path ==
                  '/calendar/connections/conn-empty/free-slot-suggestions') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {'slots': const []},
                },
              ),
            );
            return;
          }
          throw StateError('Unexpected request: ${options.method} ${options.path}');
        },
      ),
    );

    final api = ApiClient(dio: dio, bindSession: false);
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: AvailabilityAdjustmentScreen(taskId: 'task-140', api: api),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Chưa kết nối hoặc chưa chọn lịch Google'),
        findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'),
        findsOneWidget);

    returnEmptyConnection = false;
    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey('empty-slots-case'),
        theme: MelbelTheme.themeFor(isDark: false),
        home: AvailabilityAdjustmentScreen(taskId: 'task-140', api: api),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Chưa có khe rảnh trống phù hợp'),
        findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '#140 + #141 combined E2E: picking a Calendar suggestion in UF6 replays reschedule and shows before/after schedule',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tomorrow = DateUtils.dateOnly(
      DateTime.now().add(const Duration(days: 1)),
    );
    final origStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 19, 0);
    final origEnd = origStart.add(const Duration(minutes: 35));
    final sugStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 20, 30);
    final sugEnd =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21, 30);
    final movedEnd = sugStart.add(const Duration(minutes: 35));
    final deadline =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 22, 0);

    final session = FocusSessionInfo(
      sessionId: 'sess-combo',
      taskId: 'task-combo',
      taskRevision: 2,
      scheduleRevision: 4,
      taskTitle: 'Đọc sách chuyên ngành',
      stepTitle: 'Đọc chương 2',
      scheduledStart: origStart,
      scheduledEnd: origEnd,
      workSeconds: origEnd.difference(origStart).inSeconds,
      restSeconds: 0,
      microTaskText: '',
      segments: const [],
    );

    var proposalCalls = 0;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-combo') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-combo',
                    'revision': proposalCalls < 2 ? 2 : 3,
                    'source_revisions': {
                      'task': proposalCalls < 2 ? 2 : 3,
                      'schedule': 4,
                      'availability': proposalCalls < 2 ? 5 : 6,
                      'settings': 1,
                      'calendar': 1,
                    },
                    'time_constraint': {
                      'kind': 'deadline',
                      'deadline_at': deadline.toUtc().toIso8601String(),
                    },
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'weekly_rules': const [],
                      'date_overrides': const [],
                    },
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/calendar/connections') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': [
                    {
                      'connection_id': 'conn-combo',
                      'account_ref': 'user@example.com',
                      'connection_state': 'connected',
                      'read_calendar_ids': ['primary'],
                    },
                  ],
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path ==
                  '/calendar/connections/conn-combo/free-slot-suggestions') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'slots': [
                      {
                        'start_at': sugStart.toUtc().toIso8601String(),
                        'end_at': sugEnd.toUtc().toIso8601String(),
                        'duration_minutes': 60,
                        'binding': false,
                      },
                    ],
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' && options.path == '/proposals') {
            proposalCalls++;
            if (proposalCalls == 1) {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: {
                    'data': {
                      'proposal_id': 'prop-combo-1',
                      'status': 'pending',
                      'trigger_reason': 'user_reschedule',
                      'target_task_id': 'task-combo',
                      'proposal_revision': 1,
                      'base_schedule_revision': 4,
                      'source_revisions': {
                        'task': 2,
                        'schedule': 4,
                        'availability': 5,
                        'settings': 1,
                        'calendar': 1,
                      },
                      'feasibility': {
                        'status': 'infeasible',
                        'confirmable': false,
                        'deficit_seconds': 2100,
                      },
                      'proposed_changes': const {},
                    },
                  },
                ),
              );
              return;
            }
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {
                    'proposal_id': 'prop-combo-2',
                    'status': 'pending',
                    'trigger_reason': 'user_reschedule',
                    'target_task_id': 'task-combo',
                    'proposal_revision': 1,
                    'base_schedule_revision': 4,
                    'source_revisions': {
                      'task': 3,
                      'schedule': 4,
                      'availability': 6,
                      'settings': 1,
                      'calendar': 1,
                    },
                    'feasibility': {'status': 'feasible', 'confirmable': true},
                    'explanation': 'Đã dời sang khe gợi ý 20:30.',
                    'proposed_changes': {
                      'sessions_to_move': [
                        {
                          'session_id': 'sess-combo',
                          'before': {
                            'start': origStart.toUtc().toIso8601String(),
                            'end': origEnd.toUtc().toIso8601String(),
                          },
                          'after': {
                            'start': sugStart.toUtc().toIso8601String(),
                            'end': movedEnd.toUtc().toIso8601String(),
                          },
                        },
                      ],
                    },
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/settings/change-requests') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {'pending_proposal_id': 'prop-combo-avail'},
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/proposals/prop-combo-avail') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-combo-avail',
                    'status': 'pending',
                    'trigger_reason': 'settings_change',
                    'target_task_id': 'task-combo',
                    'proposal_revision': 1,
                    'base_schedule_revision': 4,
                    'source_revisions': {
                      'task': 2,
                      'schedule': 4,
                      'availability': 5,
                      'settings': 1,
                      'calendar': 1,
                    },
                    'feasibility': {'status': 'feasible', 'confirmable': true},
                    'proposed_changes': const {},
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/proposals/prop-combo-avail/approve') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-combo-avail',
                    'status': 'approved',
                  },
                },
              ),
            );
            return;
          }
          throw StateError('Unexpected request: ${options.method} ${options.path}');
        },
      ),
    );

    final api = ApiClient(dio: dio, bindSession: false);
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'Đổi lịch theo yêu cầu',
          trigger: 'user_reschedule',
          taskId: 'task-combo',
          session: session,
          requestText: 'dời sang tối mai',
          api: AdaptationApi(api),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(PrimaryCta, 'Mở thêm giờ rảnh'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('uf6-calendar-suggestion-chip-0')));
    await tester.pumpAndSettle();
    expect(find.text('Bắt đầu: 20:30'), findsOneWidget);
    expect(find.text('Kết thúc: 21:30'), findsOneWidget);

    await tester.ensureVisible(
      find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'),
    );
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.pumpAndSettle();

    expect(find.text('19:00–19:35'), findsOneWidget);
    expect(find.text('20:30–21:05'), findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Áp dụng lịch mới'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

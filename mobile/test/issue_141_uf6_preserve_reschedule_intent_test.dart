import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

FocusSessionInfo _sampleSession({
  required DateTime start,
  required DateTime end,
}) =>
    FocusSessionInfo(
      sessionId: 'sess-141',
      taskId: 'task-141',
      taskRevision: 2,
      scheduleRevision: 4,
      taskTitle: 'Ôn tập chương 4',
      stepTitle: 'Làm đề mẫu',
      scheduledStart: start,
      scheduledEnd: end,
      workSeconds: end.difference(start).inSeconds,
      restSeconds: 0,
      microTaskText: '',
      segments: const [],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
      '#141 (AI reschedule): preserves request_text & session after expanding availability, replays proposal with before/after table, and approves',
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
    final movedStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 20, 30);
    final movedEnd = movedStart.add(const Duration(minutes: 35));
    final session = _sampleSession(start: origStart, end: origEnd);

    var taskRevision = 2;
    var availRevision = 5;
    var settingsChangeCalls = 0;
    var proposalCreateCalls = 0;
    final recordedRequests = <String>[];
    final replayIdempotencyKeys = <String?>[];
    String? approvedFinalProposalId;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          recordedRequests.add('${options.method} ${options.path}');
          if (options.method == 'GET' && options.path == '/tasks/task-141') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-141',
                    'revision': taskRevision,
                    'source_revisions': {
                      'task': taskRevision,
                      'schedule': 4,
                      'availability': availRevision,
                      'settings': 1,
                      'calendar': 1,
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

          if (options.method == 'POST' && options.path == '/proposals') {
            proposalCreateCalls++;
            replayIdempotencyKeys.add(
              options.headers['Idempotency-Key'] as String?,
            );
            final body = Map<String, dynamic>.from(options.data as Map);
            expect(body['trigger_reason'], 'user_reschedule');
            expect(body['request_text'], 'dời sang 20:30');
            if (proposalCreateCalls == 1) {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: {
                    'data': {
                      'proposal_id': 'prop-initial-infeasible',
                      'status': 'pending',
                      'trigger_reason': 'user_reschedule',
                      'target_task_id': 'task-141',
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
                      'explanation':
                          'Khung 20:30 chưa nằm trong giờ rảnh của công việc.',
                      'proposed_changes': {
                        'sessions_to_move': const [],
                        'sessions_to_add': const [],
                        'sessions_to_cancel': const [],
                      },
                    },
                  },
                ),
              );
              return;
            }

            // Replayed proposal after availability expanded -> confirmable & moves session!
            expect(
              (body['expected_source_revisions'] as Map)['availability'],
              availRevision,
            );
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {
                    'proposal_id': 'prop-replayed-141',
                    'status': 'pending',
                    'trigger_reason': 'user_reschedule',
                    'target_task_id': 'task-141',
                    'proposal_revision': 1,
                    'base_schedule_revision': 4,
                    'source_revisions': {
                      'task': taskRevision,
                      'schedule': 4,
                      'availability': availRevision,
                      'settings': 1,
                      'calendar': 1,
                    },
                    'feasibility': {
                      'status': 'feasible',
                      'confirmable': true,
                    },
                    'explanation': 'Đã xếp lại phiên sang 20:30.',
                    'proposed_changes': {
                      'sessions_to_move': [
                        {
                          'session_id': 'sess-141',
                          'before': {
                            'start': origStart.toUtc().toIso8601String(),
                            'end': origEnd.toUtc().toIso8601String(),
                          },
                          'after': {
                            'start': movedStart.toUtc().toIso8601String(),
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
            settingsChangeCalls++;
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {
                    'change_request_id': 'scr-141',
                    'pending_proposal_id': 'prop-avail-141',
                  },
                },
              ),
            );
            return;
          }

          if (options.method == 'GET' &&
              options.path == '/proposals/prop-avail-141') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-avail-141',
                    'status': 'pending',
                    'trigger_reason': 'settings_change',
                    'target_task_id': 'task-141',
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
                      'status': 'feasible',
                      'confirmable': true,
                    },
                    'explanation': 'Đã thêm khung giờ rảnh mới.',
                    'proposed_changes': {
                      'sessions_to_move': const [],
                      'sessions_to_add': const [],
                      'sessions_to_cancel': const [],
                    },
                  },
                },
              ),
            );
            return;
          }

          if (options.method == 'POST' &&
              options.path == '/proposals/prop-avail-141/approve') {
            taskRevision++;
            availRevision++;
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-avail-141',
                    'status': 'approved',
                  },
                },
              ),
            );
            return;
          }

          if (options.method == 'POST' &&
              options.path == '/proposals/prop-replayed-141/approve') {
            approvedFinalProposalId = 'prop-replayed-141';
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-replayed-141',
                    'status': 'approved',
                    'calendar_sync_summary': 'synced',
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

    final apiClient = ApiClient(dio: dio, bindSession: false);
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'Đổi lịch theo yêu cầu',
          trigger: 'user_reschedule',
          taskId: 'task-141',
          session: session,
          requestText: 'dời sang 20:30',
          api: AdaptationApi(apiClient),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Thiếu 35 phút'), findsOneWidget);
    await tester.tap(find.widgetWithText(PrimaryCta, 'Mở thêm giờ rảnh'));
    await tester.pumpAndSettle();

    // AvailabilityAdjustmentScreen preserves session & reschedule intent!
    expect(find.text('Mở thêm giờ rảnh'), findsOneWidget);
    expect(find.byKey(const ValueKey('availability-preserved-intent-card')),
        findsOneWidget);
    expect(find.textContaining('dời sang 20:30'), findsOneWidget);
    expect(find.text('Làm đề mẫu'), findsOneWidget);

    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.pumpAndSettle();

    // Back on ScheduleComparisonScreen with saved availability + replayed before/after diff!
    expect(settingsChangeCalls, 1);
    expect(proposalCreateCalls, 2);
    expect(replayIdempotencyKeys[0], isNot(equals(replayIdempotencyKeys[1])));
    expect(find.textContaining('Đã lưu khung giờ rảnh mới'), findsOneWidget);
    expect(find.text('19:00–19:35'), findsOneWidget);
    expect(find.text('20:30–21:05'), findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Áp dụng lịch mới'), findsOneWidget);

    await tester.tap(find.widgetWithText(PrimaryCta, 'Áp dụng lịch mới'));
    await tester.pumpAndSettle();
    expect(approvedFinalProposalId, 'prop-replayed-141');
    expect(recordedRequests, contains('POST /proposals/prop-avail-141/approve'));
    expect(recordedRequests, contains('POST /proposals/prop-replayed-141/approve'));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '#141 (Manual reschedule): keeps manual session_moves and prefills AvailabilityAdjustmentScreen date/time',
      (tester) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tomorrow = DateUtils.dateOnly(
      DateTime.now().add(const Duration(days: 1)),
    );
    final origStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 10, 0);
    final origEnd = origStart.add(const Duration(minutes: 40));
    final targetStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 14, 0);
    final targetEnd = targetStart.add(const Duration(minutes: 40));
    final session = _sampleSession(start: origStart, end: origEnd);

    var proposalCalls = 0;
    Map<String, dynamic>? replayedBody;
    var approvedManual = false;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-141') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-141',
                    'revision': proposalCalls == 0 ? 2 : 3,
                    'source_revisions': {
                      'task': proposalCalls == 0 ? 2 : 3,
                      'schedule': 4,
                      'availability': proposalCalls == 0 ? 5 : 6,
                      'settings': 1,
                      'calendar': 1,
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
          if (options.method == 'POST' && options.path == '/proposals') {
            proposalCalls++;
            final body = Map<String, dynamic>.from(options.data as Map);
            if (proposalCalls == 1) {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: {
                    'data': {
                      'proposal_id': 'prop-manual-blocked',
                    },
                  },
                ),
              );
              return;
            }
            replayedBody = body;
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {
                    'proposal_id': 'prop-manual-replayed',
                    'status': 'pending',
                    'trigger_reason': 'user_reschedule',
                    'target_task_id': 'task-141',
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
                    'explanation': 'Đã dời phiên sang 14:00 theo yêu cầu.',
                    'proposed_changes': {
                      'sessions_to_move': [
                        {
                          'session_id': 'sess-141',
                          'before': {
                            'start': origStart.toUtc().toIso8601String(),
                            'end': origEnd.toUtc().toIso8601String(),
                          },
                          'after': {
                            'start': targetStart.toUtc().toIso8601String(),
                            'end': targetEnd.toUtc().toIso8601String(),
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
          if (options.method == 'GET' &&
              options.path == '/proposals/prop-manual-blocked') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-manual-blocked',
                    'status': 'pending',
                    'trigger_reason': 'user_reschedule',
                    'target_task_id': 'task-141',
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
                      'deficit_seconds': 2400,
                    },
                    'explanation': '14:00 chưa nằm trong giờ rảnh.',
                    'proposed_changes': const {},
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
                  'data': {'pending_proposal_id': 'prop-avail-manual'},
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/proposals/prop-avail-manual') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-avail-manual',
                    'status': 'pending',
                    'trigger_reason': 'settings_change',
                    'target_task_id': 'task-141',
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
                    'explanation': 'Đã lưu khung rảnh.',
                    'proposed_changes': const {},
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/proposals/prop-avail-manual/approve') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-avail-manual',
                    'status': 'approved',
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/proposals/prop-manual-replayed/approve') {
            approvedManual = true;
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-manual-replayed',
                    'status': 'approved',
                    'calendar_sync_summary': 'synced',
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
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => showMelbelSessionManageSheet(
                  context,
                  session: session,
                  api: api,
                ),
                child: const Text('Quản lý phiên'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Quản lý phiên'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('session-manage-manual-time')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Chiều mai 14:00'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Xem lịch sau khi đổi'));
    await tester.tap(find.text('Xem lịch sau khi đổi'));
    await tester.pumpAndSettle();

    expect(find.text('Thiếu 40 phút'), findsOneWidget);
    await tester.tap(find.widgetWithText(PrimaryCta, 'Mở thêm giờ rảnh'));
    await tester.pumpAndSettle();

    // Prefilled start/end matches target slot 14:00 - 14:40!
    expect(find.text('Bắt đầu: 14:00'), findsOneWidget);
    expect(find.text('Kết thúc: 14:40'), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.pumpAndSettle();

    expect(replayedBody, isNotNull);
    expect(replayedBody!['manual_edits'], {
      'session_moves': [
        {
          'session_id': 'sess-141',
          'target_start': targetStart.toUtc().toIso8601String(),
        },
      ],
    });
    expect(find.text('10:00–10:40'), findsOneWidget);
    expect(find.text('14:00–14:40'), findsOneWidget);
    await tester.tap(find.widgetWithText(PrimaryCta, 'Áp dụng lịch mới'));
    await tester.pumpAndSettle();
    expect(approvedManual, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      '#141 (Still blocked after saving availability): reports saved slot + blocking reason clearly and continues from the same session',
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
    final altStart =
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 15, 0);
    final altEnd = altStart.add(const Duration(minutes: 35));
    final session = _sampleSession(start: origStart, end: origEnd);

    var proposalCalls = 0;

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'GET' && options.path == '/tasks/task-141') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'task_id': 'task-141',
                    'revision': proposalCalls == 0 ? 2 : 3,
                    'source_revisions': {
                      'task': proposalCalls == 0 ? 2 : 3,
                      'schedule': 4,
                      'availability': proposalCalls == 0 ? 5 : 6,
                      'settings': 1,
                      'calendar': 1,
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
          if (options.method == 'POST' && options.path == '/proposals') {
            proposalCalls++;
            if (proposalCalls == 1) {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: {
                    'data': {
                      'proposal_id': 'prop-blk-1',
                      'status': 'pending',
                      'trigger_reason': 'user_reschedule',
                      'target_task_id': 'task-141',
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
                        'deficit_seconds': 1800,
                      },
                      'proposed_changes': const {},
                    },
                  },
                ),
              );
              return;
            }
            if (proposalCalls == 2) {
              // Availability added, but another Google Calendar busy event still blocks 20:30!
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 201,
                  data: {
                    'data': {
                      'proposal_id': 'prop-still-blocked',
                      'status': 'pending',
                      'trigger_reason': 'user_reschedule',
                      'target_task_id': 'task-141',
                      'proposal_revision': 1,
                      'base_schedule_revision': 4,
                      'source_revisions': {
                        'task': 3,
                        'schedule': 4,
                        'availability': 6,
                        'settings': 1,
                        'calendar': 1,
                      },
                      'feasibility': {
                        'status': 'conflict',
                        'confirmable': false,
                        'blocking_reasons': [
                          {
                            'code': 'OVERLAPS_GOOGLE_BUSY',
                            'message': 'Khung giờ trùng sự kiện Google Calendar.',
                          },
                        ],
                      },
                      'explanation': 'Khung giờ trùng sự kiện Google Calendar.',
                      'proposed_changes': const {},
                    },
                  },
                ),
              );
              return;
            }
            // Third call after continuing from same session -> succeeds at 15:00!
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 201,
                data: {
                  'data': {
                    'proposal_id': 'prop-alt-ok',
                    'status': 'pending',
                    'trigger_reason': 'user_reschedule',
                    'target_task_id': 'task-141',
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
                    'explanation': 'Đã dời phiên sang 15:00.',
                    'proposed_changes': {
                      'sessions_to_move': [
                        {
                          'session_id': 'sess-141',
                          'before': {
                            'start': origStart.toUtc().toIso8601String(),
                            'end': origEnd.toUtc().toIso8601String(),
                          },
                          'after': {
                            'start': altStart.toUtc().toIso8601String(),
                            'end': altEnd.toUtc().toIso8601String(),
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
                  'data': {'pending_proposal_id': 'prop-avail-blk'},
                },
              ),
            );
            return;
          }
          if (options.method == 'GET' &&
              options.path == '/proposals/prop-avail-blk') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-avail-blk',
                    'status': 'pending',
                    'trigger_reason': 'settings_change',
                    'target_task_id': 'task-141',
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
                    'explanation': 'Đã thêm giờ rảnh.',
                    'proposed_changes': const {},
                  },
                },
              ),
            );
            return;
          }
          if (options.method == 'POST' &&
              options.path == '/proposals/prop-avail-blk/approve') {
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'proposal_id': 'prop-avail-blk',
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

    final apiClient = ApiClient(dio: dio, bindSession: false);
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'Đổi lịch theo yêu cầu',
          trigger: 'user_reschedule',
          taskId: 'task-141',
          session: session,
          requestText: 'dời sang 20:30',
          api: AdaptationApi(apiClient),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(PrimaryCta, 'Mở thêm giờ rảnh'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án giờ rảnh'));
    await tester.pumpAndSettle();

    // Verify clear communication + same session + recovery actions!
    expect(find.byKey(const ValueKey('availability-saved-still-blocked-card')),
        findsOneWidget);
    expect(find.textContaining('Đã lưu khung giờ rảnh mới'), findsOneWidget);
    expect(find.textContaining('Khung giờ trùng sự kiện Google Calendar.'),
        findsWidgets);
    expect(find.text('Làm đề mẫu'), findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Mở thêm giờ rảnh'), findsOneWidget);

    // Continue handling from the same session via AI preference sheet!
    await tester.tap(find.byKey(const ValueKey('continue-same-session-reschedule')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'dời sang 15:00');
    await tester.tap(find.widgetWithText(PrimaryCta, 'Tìm phương án mới'));
    await tester.pumpAndSettle();

    expect(proposalCalls, 3);
    expect(find.text('15:00–15:35'), findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Áp dụng lịch mới'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

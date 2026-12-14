import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/plan_command_listener.dart';
import 'package:proplan_va/widgets/proposal_voice_dialog.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ProposalListener extends PlanCommandListener {
  late void Function(String, bool) words;
  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required VoidCallback onDone,
  }) async {
    words = onWords;
    return true;
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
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
        'ISSUE #93 — MOBILE UF6 POST-APPROVAL CALENDAR NAVIGATION PROOF LOG\n'
        'Branch: fix/issue-93-uf6-open-updated-calendar\n'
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

  const apply = 'Xác nhận áp dụng lịch mới';
  for (final example in [
    'Chốt',
    'Ổn rồi',
    'Áp dụng',
    'Đừng $apply',
    'Không $apply',
    '$apply?',
    '$apply？',
    '$apply được không',
    '$apply, à không',
    'Nếu $apply',
    'Mình đang hỏi về $apply',
    'Giữ lịch hiện tại',
    'Xác nhận',
  ]) {
    test('QA C5 · no approval for "$example"', () {
      expect(ProposalVoiceDialog.isApproval(example), isFalse);
    });
  }

  Map<String, dynamic> pendingProposalJson() {
    final beforeStart = DateTime.now().add(const Duration(hours: 2));
    final afterStart = DateTime.now().add(const Duration(hours: 4));
    return {
      'proposal_id': 'prop-93',
      'proposal_revision': 2,
      'base_schedule_revision': 5,
      'source_revisions': {'schedule': 5, 'task': 3},
      'target_task_id': 'task-93',
      'status': 'pending',
      'stale': false,
      'feasibility': {'confirmable': true, 'deficit_seconds': 0},
      'reason': 'Đổi giờ phiên tập trung sang chiều muộn',
      'proposed_changes': {
        'sessions_to_move': [
          {
            'session_id': 'sess-93',
            'before': {
              'start': beforeStart.toUtc().toIso8601String(),
              'end': beforeStart
                  .add(const Duration(minutes: 25))
                  .toUtc()
                  .toIso8601String(),
            },
            'after': {
              'start': afterStart.toUtc().toIso8601String(),
              'end': afterStart
                  .add(const Duration(minutes: 25))
                  .toUtc()
                  .toIso8601String(),
            },
          },
        ],
      },
    };
  }

  Dio buildMockDio({
    required String scenarioLabel,
    required bool approveSucceeds,
    required VoidCallback onApproveCalled,
    String calendarSyncSummary = 'failed',
    Map<String, dynamic>? testProposal,
  }) {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          late Response<dynamic> response;
          if (options.method == 'GET' && options.path == '/tasks/task-93') {
            final day = DateTime.now().add(const Duration(days: 1));
            response =
                Response(requestOptions: options, statusCode: 200, data: {
              'data': {
                'task_id': 'task-93',
                'sessions': [
                  for (final i in [1, 2, 3])
                    {
                      'session_id': 'old-$i',
                      'scheduled_start':
                          DateTime(day.year, day.month, day.day, 12 + i)
                              .toIso8601String(),
                      'scheduled_end':
                          DateTime(day.year, day.month, day.day, 12 + i, 25)
                              .toIso8601String(),
                    },
                ]
              }
            });
          } else if (options.method == 'GET' &&
              options.path == '/proposals/prop-93') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': testProposal ?? pendingProposalJson()},
            );
          } else if (options.method == 'POST' &&
              options.path == '/proposals/prop-93/approve') {
            onApproveCalled();
            if (approveSucceeds) {
              response = Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    ...pendingProposalJson(),
                    'proposal_revision': 3,
                    'status': 'approved',
                    'calendar_sync_summary': calendarSyncSummary,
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
                    'message': 'Phương án vừa có phiên bản mới.',
                  },
                },
              );
            }
          } else if (options.method == 'GET' &&
              options.path == '/proposals/current') {
            response = Response(
              requestOptions: options,
              statusCode: 200,
              data: {'data': pendingProposalJson()},
            );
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

  group('Issue #93 — UF6 navigation to updated Calendar after approval', () {
    testWidgets(
        '1. Approving proposal clears reschedule routes, refreshes sync revision, and shows calendar sync distinction',
        (tester) async {
      var approveCalls = 0;
      final dio = buildMockDio(
        scenarioLabel: 'CASE_1_APPROVE_OPENS_UPDATED_CALENDAR',
        approveSucceeds: true,
        calendarSyncSummary: 'failed',
        onApproveCalled: () => approveCalls++,
      );
      final adaptation = AdaptationApi(ApiClient(dio: dio, bindSession: false));
      final focus = FocusProvider(api: ApiClient(bindSession: false));
      addTearDown(focus.dispose);
      final initialSyncRev = focus.scheduleSyncRevision;

      await tester.pumpWidget(
        ChangeNotifierProvider<FocusProvider>.value(
          value: focus,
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
                                    builder: (_) => ScheduleComparisonScreen(
                                      reason: 'Đổi lịch theo yêu cầu',
                                      proposalId: 'prop-93',
                                      api: adaptation,
                                    ),
                                  ),
                                );
                              },
                              child: const Text('ScheduleChangeFormStub'),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('CalendarRootStub'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Push [CalendarRootStub -> ScheduleChangeFormStub -> ScheduleComparisonScreen].
      await tester.tap(find.text('CalendarRootStub'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('ScheduleChangeFormStub'));
      await tester.pumpAndSettle();

      expect(find.byType(ScheduleComparisonScreen), findsOneWidget);
      expect(find.text('Áp dụng lịch mới'), findsOneWidget);

      await tester.tap(find.text('Áp dụng lịch mới'));
      await tester.pumpAndSettle();

      expect(approveCalls, 1);
      expect(focus.scheduleSyncRevision, greaterThan(initialSyncRev));
      expect(find.text('CalendarRootStub'), findsOneWidget);
      expect(find.text('ScheduleChangeFormStub'), findsNothing);
      expect(find.byType(ScheduleComparisonScreen), findsNothing);
      expect(
        find.text(
          'Đã áp dụng lịch mới trên app (Google Calendar chưa đồng bộ).',
        ),
        findsOneWidget,
      );

      logProof(
        '[CASE_1_APPROVE_OPENS_UPDATED_CALENDAR] Returned straight to CalendarRootStub, '
        'ScheduleChangeFormStub removed, syncRev=${focus.scheduleSyncRevision}\n',
      );
    });

    testWidgets(
        '2. Failed approval keeps proposal screen open with error so user can retry',
        (tester) async {
      var approveCalls = 0;
      final dio = buildMockDio(
        scenarioLabel: 'CASE_2_APPROVE_ERROR_STAYS_ON_PROPOSAL',
        approveSucceeds: false,
        onApproveCalled: () => approveCalls++,
      );
      final adaptation = AdaptationApi(ApiClient(dio: dio, bindSession: false));

      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ScheduleComparisonScreen(
                        reason: 'Đổi giờ',
                        proposalId: 'prop-93',
                        api: adaptation,
                      ),
                    ),
                  );
                },
                child: const Text('CalendarRootStub'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('CalendarRootStub'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Áp dụng lịch mới'));
      await tester.pumpAndSettle();

      expect(approveCalls, 1);
      expect(find.byType(ScheduleComparisonScreen), findsOneWidget);
      expect(find.text('Áp dụng lịch mới'), findsOneWidget);
      expect(find.text('CalendarRootStub'), findsNothing);
      logProof(
        '[CASE_2_APPROVE_ERROR_STAYS_ON_PROPOSAL] Kept ScheduleComparisonScreen open on error\n',
      );
    });

    for (final action in ['confirm', 'cancel', 'pause', 'question']) {
      testWidgets('QA C5 · only a current terminal approval is sent ($action)',
          (tester) async {
        var approvals = 0;
        final listener = _ProposalListener();
        final dio = buildMockDio(
          scenarioLabel: 'QA_C5',
          approveSucceeds: true,
          onApproveCalled: () => approvals++,
        );
        await tester.pumpWidget(MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: ScheduleComparisonScreen(
            reason: 'Đổi giờ',
            proposalId: 'prop-93',
            createVoiceListener: () => listener,
            api: AdaptationApi(ApiClient(dio: dio, bindSession: false)),
          ),
        ));
        await tester.pumpAndSettle();
        final mic = find.byTooltip('Duyệt bằng giọng nói');
        await tester.ensureVisible(mic);
        await tester.tap(mic);
        await tester.pumpAndSettle();
        listener.words(apply, false);
        await tester.pump();
        expect(approvals, 0);
        if (action == 'pause') {
          tester.binding
              .handleAppLifecycleStateChanged(AppLifecycleState.paused);
          tester.binding
              .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          await tester.pumpAndSettle();
        } else if (action == 'cancel') {
          await tester.tap(find.text('Hủy'));
        } else if (action == 'question') {
          listener.words('$apply?', true);
        }
        listener.words(apply, true);
        listener.words(apply, true);
        await tester.pumpAndSettle();
        expect(approvals, action == 'confirm' ? 1 : 0);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final mode in ['gap', 'settings', 'other-task']) {
      testWidgets('QA UF6 · $mode', (tester) async {
        tester.view.physicalSize = const Size(390, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final proposal = pendingProposalJson();
        if (mode == 'gap') {
          proposal['feasibility'] = {
            'confirmable': false,
            'required_seconds': 14880,
            'blocking_reasons': [
              {'code': 'OVERLAPS_OTHER_TASK', 'message': 'Số liệu kỹ thuật'}
            ],
          };
        } else if (mode == 'settings') {
          proposal['trigger_reason'] = 'settings_change';
          proposal['proposed_changes'] = {
            'sessions_to_cancel': [
              for (final i in [1, 2, 3])
                {
                  'task_id': 'task-93',
                  'session_id': 'old-$i',
                  'reason': 'resegmented_by_settings_change',
                }
            ],
          };
        } else {
          proposal['target_task_id'] = 'not-task-93';
        }
        final dio = buildMockDio(
          scenarioLabel: 'QA_UF6',
          approveSucceeds: true,
          testProposal: proposal,
          onApproveCalled: () => fail('review only'),
        );
        final session = FocusSessionInfo(
          sessionId: 'session-93',
          taskId: 'task-93',
          scheduleRevision: 5,
          taskTitle: 'Ôn thi',
          stepTitle: 'Đọc',
          scheduledStart: DateTime.now().add(const Duration(hours: 1)),
          scheduledEnd: DateTime.now().add(const Duration(hours: 2)),
          workSeconds: 3600,
          restSeconds: 0,
          microTaskText: 'Mở sách',
          segments: const [],
        );
        await tester.pumpWidget(MaterialApp(
          theme: MelbelTheme.themeFor(isDark: true),
          home: ScheduleComparisonScreen(
            reason: 'Đổi giờ',
            proposalId: 'prop-93',
            session: mode == 'settings' ? null : session,
            manualEdits: mode == 'settings' ? null : const {},
            api: AdaptationApi(ApiClient(dio: dio, bindSession: false)),
          ),
        ));
        await tester.pumpAndSettle();
        if (mode == 'settings') {
          for (final h in [13, 14, 15]) {
            expect(find.textContaining('$h:00–$h:25'), findsOneWidget);
          }
          expect(find.textContaining('bỏ thay đổi giờ rảnh của công việc này'), findsOneWidget);
        } else {
          expect(find.byTooltip('Duyệt bằng giọng nói'), findsNothing);
          expect(find.text('Áp dụng lịch mới'), findsNothing);
          if (mode == 'gap') {
            expect(find.text('Nghe lý do'), findsOneWidget);
            expect(find.text('Vì sao cần điều chỉnh?'), findsNothing);
            expect(find.text('Chọn giờ khác'), findsOneWidget);
          }
        }
      });
    }

    testWidgets('QA D8 · show the makeup before three shifted sessions',
        (tester) async {
      final proposal = pendingProposalJson();
      final changes =
          Map<String, dynamic>.from(proposal['proposed_changes'] as Map);
      proposal['proposed_changes'] = changes;
      final move = (changes['sessions_to_move'] as List).single as Map;
      changes['sessions_to_move'] = List.filled(3, move);
      changes['sessions_to_add'] = [
        {'after': move['after']}
      ];
      proposal['trigger_reason'] = 'checkin_incomplete';
      final dio = buildMockDio(
        scenarioLabel: 'QA_D8',
        approveSucceeds: true,
        testProposal: proposal,
        onApproveCalled: () => fail('review only'),
      );
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'Chưa xong',
          proposalId: 'prop-93',
          api: AdaptationApi(ApiClient(dio: dio, bindSession: false)),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('Phiên bù:'), findsOneWidget);
      expect(find.textContaining('Xem thêm 1 thay đổi'), findsOneWidget);
    });

    testWidgets(
        '3. App lifecycle paused while pending does NOT auto-approve proposal',
        (tester) async {
      var approveCalls = 0;
      final dio = buildMockDio(
        scenarioLabel: 'CASE_3_LIFECYCLE_NEVER_AUTO_APPROVES',
        approveSucceeds: true,
        onApproveCalled: () => approveCalls++,
      );
      final adaptation = AdaptationApi(ApiClient(dio: dio, bindSession: false));

      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: ScheduleComparisonScreen(
            reason: 'Đổi giờ',
            proposalId: 'prop-93',
            api: adaptation,
          ),
        ),
      );
      await tester.pumpAndSettle();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(approveCalls, 0);
      expect(find.byType(ScheduleComparisonScreen), findsOneWidget);
      logProof(
        '[CASE_3_LIFECYCLE_NEVER_AUTO_APPROVES] Confirmed 0 approve calls on app pause/resume\n',
      );
    });
  });
}

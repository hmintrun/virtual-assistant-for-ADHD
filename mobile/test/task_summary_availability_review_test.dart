import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

String _vnIso(DateTime instant) {
  final vn = instant.toUtc().add(const Duration(hours: 7));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${vn.year}-${two(vn.month)}-${two(vn.day)}T'
      '${two(vn.hour)}:${two(vn.minute)}:${two(vn.second)}+07:00';
}

String _vnDate(DateTime instant) {
  final vn = instant.toUtc().add(const Duration(hours: 7));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${vn.year}-${two(vn.month)}-${two(vn.day)}';
}

Future<({
  TaskProvider task,
  List<({String method, String path, Map<String, dynamic>? body})> requests,
})> _buildMockTask({
  required JsonMap initialDraftSummary,
  required DateTime deadline,
  JsonMap Function(Map<String, dynamic> body)? onPatchSummary,
  JsonMap Function(String? message)? onAnalyze,
}) async {
  final requests =
      <({String method, String path, Map<String, dynamic>? body})>[];
  var rev = 1;
  var currentSummary = Map<String, dynamic>.from(initialDraftSummary);
  final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'));
  dio.interceptors.add(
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
          handler.resolve(
            Response(
              requestOptions: request,
              statusCode: 200,
              data: const <String, dynamic>{'data': <dynamic>[]},
            ),
          );
          return;
        }
        if (request.method == 'POST' &&
            request.path == '/drafts/draft-1/confirm-summary') {
          handler.resolve(
            Response(
              requestOptions: request,
              statusCode: 200,
              data: <String, dynamic>{
                'data': <String, dynamic>{
                  'draft_id': 'draft-1',
                  'stage': 'summary_confirmed',
                  'summary_revision': rev,
                },
              },
            ),
          );
          return;
        }
        if (request.method == 'POST' &&
            request.path == '/drafts/draft-1/candidates') {
          handler.resolve(
            Response(
              requestOptions: request,
              statusCode: 201,
              data: <String, dynamic>{
                'data': <String, dynamic>{
                  'candidate_id': 'cand-1',
                  'draft_id': 'draft-1',
                  'review_revision': 1,
                  'source_summary_revision': rev,
                  'source_planning_input_revision': rev,
                  'stale': false,
                  'feasibility': const <String, dynamic>{'status': 'feasible'},
                  'steps': const <dynamic>[],
                  'sessions': const <dynamic>[],
                  'planning_parts': const <dynamic>[],
                  'source_revisions': const <String, dynamic>{},
                },
              },
            ),
          );
          return;
        }
        if (request.method == 'PATCH' && request.path == '/drafts/draft-1') {
          rev++;
          if (onPatchSummary != null && body != null) {
            currentSummary = onPatchSummary(body);
          } else {
            final changes = Map<String, dynamic>.from(
              (body?['changes'] as Map?)?['summary'] as Map? ?? const {},
            );
            currentSummary = {
              ...currentSummary,
              ...changes,
              'can_plan': true,
              'clarification_issues': const <JsonMap>[],
            };
          }
        } else if (request.method == 'POST' &&
            request.path == '/drafts/draft-1/analyze') {
          rev++;
          final message = body?['message'] as String?;
          if (onAnalyze != null) {
            currentSummary = onAnalyze(message);
          } else {
            currentSummary = {
              ...currentSummary,
              'can_plan': true,
              'clarification_issues': const <JsonMap>[],
            };
          }
        }
        handler.resolve(
          Response(
            requestOptions: request,
            statusCode: 200,
            data: <String, dynamic>{
              'data': <String, dynamic>{
                'draft_id': 'draft-1',
                'client_draft_id': 'client-draft-1',
                'stage': currentSummary['can_plan'] == true
                    ? 'summary_review'
                    : 'collecting',
                'summary_revision': rev,
                'planning_input_revision': rev,
                'input_source': 'text',
                'raw_input': 'Hoàn thành báo cáo',
                'summary': currentSummary,
              },
            },
          ),
        );
      },
    ),
  );

  final apiClient = ApiClient(dio: dio);
  final task = TaskProvider(
    planningApi: PlanningApi(client: apiClient),
    calendarApi: CalendarApi(client: apiClient),
  );
  // Nạp bản nháp ban đầu vào TaskProvider qua openServerDraft đồng bộ không cần HTTP.
  final seedDraft = PlanningDraftModel(
    draftId: 'draft-1',
    clientDraftId: 'client-draft-1',
    stage: 'collecting',
    summary: currentSummary,
    summaryRevision: 1,
    planningInputRevision: 1,
    inputSource: 'text',
    rawInput: 'Hoàn thành báo cáo',
  );
  await task.openServerDraft(seedDraft);
  task.setDeadline(deadline);
  return (task: task, requests: requests);
}

Future<void> _pumpSummary(
  WidgetTester tester,
  TaskProvider task, {
  Size size = const Size(900, 1800),
  bool returnToReview = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.currentTheme,
        home: returnToReview
            ? Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute<bool>(
                          builder: (_) =>
                              const TaskSummaryScreen(returnToReview: true),
                        ),
                      );
                    },
                    child: const Text('Mở tóm tắt'),
                  ),
                ),
              )
            : const TaskSummaryScreen(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (returnToReview) {
    await tester.tap(find.text('Mở tóm tắt'));
    await tester.pumpAndSettle();
  }
}

Future<void> _disposeSummary(WidgetTester tester, TaskProvider task) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 200));
  task.dispose();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Shared review & availability helpers', () {
    test('classifies review issues, availability issues, and keep answers', () {
      expect(
        isReviewRequiredIssue({'code': 'AI_AVAILABILITY_REVIEW_REQUIRED'}),
        isTrue,
      );
      expect(
        isReviewRequiredIssue({'code': 'AI_TIME_REVIEW_REQUIRED'}),
        isTrue,
      );
      expect(
        isReviewRequiredIssue({'code': 'AI_FIELD_REVIEW_REQUIRED'}),
        isTrue,
      );
      expect(
        isReviewRequiredIssue({'code': 'AI_FALLBACK_REVIEW_REQUIRED'}),
        isTrue,
      );
      expect(
        isReviewRequiredIssue({'code': 'AI_AVAILABILITY_INCOMPLETE'}),
        isFalse,
      );

      expect(
        isAvailabilityClarificationIssue({
          'code': 'AI_AVAILABILITY_INCOMPLETE',
          'field_path': 'structured_free_windows[0]',
        }),
        isTrue,
      );
      expect(
        isAvailabilityClarificationIssue({
          'code': 'AI_MISSING_TIME_WINDOW',
          'field_path': 'summary.availability.date_overrides',
        }),
        isTrue,
      );
      expect(
        isAvailabilityClarificationIssue({
          'code': 'AI_MISSING_DEADLINE',
          'field_path': 'time_constraint',
        }),
        isFalse,
      );

      expect(isKeepCurrentAvailabilityAnswer('giữ nguyên'), isTrue);
      expect(
        isKeepCurrentAvailabilityAnswer('giữ nguyên giờ rảnh hiện tại'),
        isTrue,
      );
      expect(
        isKeepCurrentAvailabilityAnswer('giữ nguyên thời gian rảnh'),
        isTrue,
      );
      expect(
        isKeepCurrentAvailabilityAnswer('giữ thời gian rảnh hiện tại'),
        isTrue,
      );
      expect(isKeepCurrentAvailabilityAnswer('giữ giờ cũ'), isTrue);
      expect(isKeepCurrentAvailabilityAnswer('để như cũ'), isTrue);
      expect(isKeepCurrentAvailabilityAnswer('không đổi nữa'), isTrue);
      expect(isKeepCurrentAvailabilityAnswer('đồng ý dùng đề xuất'), isFalse);
      expect(isKeepCurrentAvailabilityAnswer('giữ nguyên 20:00-22:00'), isFalse);
      expect(isKeepCurrentAvailabilityAnswer('giữ nguyên thời gian'), isFalse);
      expect(isKeepCurrentAvailabilityAnswer('giữ nguyên tiêu đề'), isFalse);
      expect(isKeepCurrentAvailabilityAnswer('giữ trích dẫn APA'), isFalse);
    });
  });

  group('applyExplicitAvailabilityAnswer & multi-slot PATCH payload', () {
    test('parses all 3 default quick chips cleanly', () {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.utc(2026, 12, 1, 1, 0); // 08:00 VN 01/12/2026
      final task = TaskProvider();
      addTearDown(task.dispose);

      expect(
        task.applyExplicitAvailabilityAnswer('Tối nay 20:00–22:00', now: now),
        isTrue,
      );
      expect(task.availabilitySlots, hasLength(1));
      expect(task.availability!.start, DateTime.utc(2026, 12, 1, 13, 0));
      expect(task.availability!.end, DateTime.utc(2026, 12, 1, 15, 0));

      expect(
        task.applyExplicitAvailabilityAnswer('Sáng mai 09:00–11:00', now: now),
        isTrue,
      );
      expect(task.availability!.start, DateTime.utc(2026, 12, 2, 2, 0));
      expect(task.availability!.end, DateTime.utc(2026, 12, 2, 4, 0));

      expect(
        task.applyExplicitAvailabilityAnswer('Tối mai 19:30–21:30', now: now),
        isTrue,
      );
      expect(task.availability!.start, DateTime.utc(2026, 12, 2, 12, 30));
      expect(task.availability!.end, DateTime.utc(2026, 12, 2, 14, 30));
    });

    test('parses multi-slot inputs, HHh syntax, DD/MM, and 12h disambiguation',
        () async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.utc(2026, 11, 30, 2, 0); // 09:00 VN 30/11/2026
      final patchedPayloads = <JsonMap>[];
      final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'));
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            if (request.method == 'PATCH') {
              patchedPayloads.add(
                Map<String, dynamic>.from(request.data as Map),
              );
            }
            handler.resolve(
              Response(
                requestOptions: request,
                statusCode: 200,
                data: <String, dynamic>{
                  'data': <String, dynamic>{
                    'draft_id': 'draft-multi',
                    'stage': 'summary_review',
                    'summary_revision': 2,
                    'planning_input_revision': 2,
                    'raw_input': 'Báo cáo',
                    'summary': <String, dynamic>{
                      'title': 'Báo cáo',
                      'scope': '4 trang',
                      'can_plan': true,
                      'clarification_issues': const <JsonMap>[],
                    },
                  },
                },
              ),
            );
          },
        ),
      );
      final task = TaskProvider(
        planningApi: PlanningApi(client: ApiClient(dio: dio)),
      );
      addTearDown(task.dispose);
      await task.openServerDraft(
        const PlanningDraftModel(
          draftId: 'draft-multi',
          stage: 'collecting',
          summary: {'title': 'Báo cáo', 'scope': '4 trang'},
          summaryRevision: 1,
          planningInputRevision: 1,
          inputSource: 'text',
          rawInput: 'Báo cáo',
        ),
      );

      // 1) "và" với 2 khung giờ
      expect(
        task.applyExplicitAvailabilityAnswer(
          'tối nay 21:50-23:55 và sáng mai 06:00-08:30',
          now: now,
        ),
        isTrue,
      );
      await task.updateDraftOnBackend();
      expect(
        (patchedPayloads.last['changes'] as Map)['summary']['availability'],
        {
          'timezone': 'Asia/Ho_Chi_Minh',
          'date_overrides': [
            {
              'date': '2026-11-30',
              'intervals': [
                {'start_local': '21:50', 'end_local': '23:55'},
              ],
            },
            {
              'date': '2026-12-01',
              'intervals': [
                {'start_local': '06:00', 'end_local': '08:30'},
              ],
            },
          ],
        },
      );

      // 2) Ký hiệu HHh-HHhMM ngăn bởi dấu phẩy
      expect(
        task.applyExplicitAvailabilityAnswer(
          'tối nay 21h-23h55, sáng mai 7h-8h30',
          now: now,
        ),
        isTrue,
      );
      expect(task.availabilitySlots[0].start, DateTime.utc(2026, 11, 30, 14, 0));
      expect(task.availabilitySlots[0].end, DateTime.utc(2026, 11, 30, 16, 55));
      expect(task.availabilitySlots[1].start, DateTime.utc(2026, 12, 1, 0, 0));
      expect(task.availabilitySlots[1].end, DateTime.utc(2026, 12, 1, 1, 30));

      // 3) Định dạng DD/MM: HH:MM–HH:MM ngăn bởi ;
      expect(
        task.applyExplicitAvailabilityAnswer(
          '30/11: 21:00–23:55; 01/12: 06:00–08:30',
          now: now,
        ),
        isTrue,
      );
      expect(task.availabilitySlots, hasLength(2));

      // 4) 12h disambiguation với "tối nay 8h-10h" -> 20:00–22:00
      expect(
        task.applyExplicitAvailabilityAnswer('tối nay 8h-10h', now: now),
        isTrue,
      );
      expect(task.availability!.start, DateTime.utc(2026, 11, 30, 13, 0));
      expect(task.availability!.end, DateTime.utc(2026, 11, 30, 15, 0));

      // 5) Hai khung cùng ngày được gộp vào 1 DateOverride duy nhất không trùng ngày
      expect(
        task.applyExplicitAvailabilityAnswer(
          'hôm nay 09:30-11:00, hôm nay 18:00-20:00 và hôm nay 19:30-21:00',
          now: now,
        ),
        isTrue,
      );
      await task.updateDraftOnBackend();
      expect(
        (patchedPayloads.last['changes'] as Map)['summary']['availability'],
        {
          'timezone': 'Asia/Ho_Chi_Minh',
          'date_overrides': [
            {
              'date': '2026-11-30',
              'intervals': [
                {'start_local': '09:30', 'end_local': '11:00'},
                {'start_local': '18:00', 'end_local': '21:00'},
              ],
            },
          ],
        },
      );
    });

    test('rejects ambiguous/negated inputs and throws when exceeding deadline',
        () {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.utc(2026, 11, 30, 2, 0); // 09:00 VN 30/11/2026
      final task = TaskProvider();
      addTearDown(task.dispose);
      task.setDeadline(DateTime.utc(2026, 12, 1, 2, 0)); // 09:00 VN 01/12

      for (final invalid in const [
        'giữ nguyên',
        'đồng ý dùng đề xuất',
        'tối nay và sáng mai',
        'tối nay 21:00-23:00 và sáng mai',
        'trừ tối nay 20:00-21:00',
        'tối nay 20:00-22:00 hoặc sáng mai 06:00-08:00',
        '2-3 trang',
      ]) {
        expect(
          task.applyExplicitAvailabilityAnswer(invalid, now: now),
          isFalse,
          reason: 'Expected false for: $invalid',
        );
      }
      expect(task.availabilitySlots, isEmpty);

      expect(
        () => task.applyExplicitAvailabilityAnswer(
          'sáng mai 09:00-11:00',
          now: now,
        ),
        throwsA(isA<ApiException>()),
      );
    });

    test('parses Vietnamese "giờ/phút" spaces and leading edit cues', () {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.utc(2026, 11, 30, 2, 0); // 09:00 VN 30/11/2026
      final task = TaskProvider();
      addTearDown(task.dispose);

      expect(
        task.applyExplicitAvailabilityAnswer(
          'tối nay 21 giờ 30 - 23 giờ 55 và sáng mai 7 giờ - 8 giờ 30 phút',
          now: now,
        ),
        isTrue,
      );
      expect(task.availabilitySlots, hasLength(2));
      expect(task.availabilitySlots[0].start, DateTime.utc(2026, 11, 30, 14, 30));
      expect(task.availabilitySlots[0].end, DateTime.utc(2026, 11, 30, 16, 55));
      expect(task.availabilitySlots[1].start, DateTime.utc(2026, 12, 1, 0, 0));
      expect(task.availabilitySlots[1].end, DateTime.utc(2026, 12, 1, 1, 30));

      expect(
        task.applyExplicitAvailabilityAnswer(
          'đổi sang tối nay 21h-23h55 và sáng mai 6h-8h30',
          now: now,
        ),
        isTrue,
      );
      expect(task.availabilitySlots, hasLength(2));
      expect(task.availabilitySlots[0].start, DateTime.utc(2026, 11, 30, 14, 0));
      expect(task.availabilitySlots[1].end, DateTime.utc(2026, 12, 1, 1, 30));

      expect(
        task.applyExplicitAvailabilityAnswer('đổi sang đề xuất', now: now),
        isFalse,
      );
      expect(
        task.applyExplicitAvailabilityAnswer('2-3 trang', now: now),
        isFalse,
      );
    });
  });

  group('TaskSummaryScreen availability & review flows', () {
    testWidgets(
        'AI_AVAILABILITY_REVIEW_REQUIRED shows 1-tap buttons without static chips and keeps current via single-field PATCH',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrow = DateTime.utc(vn.year, vn.month, vn.day + 1);
      final tomorrowStr = _vnDate(tomorrow);
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);
      final existingAvail = <String, dynamic>{
        'timezone': 'Asia/Ho_Chi_Minh',
        'weekly_rules': const <JsonMap>[],
        'date_overrides': [
          {
            'date': tomorrowStr,
            'intervals': [
              {'start_local': '21:00', 'end_local': '23:55'},
            ],
          },
        ],
      };

      final mock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': existingAvail,
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability',
              'blocking': true,
              'question':
                  'Bạn muốn giữ giờ rảnh hiện tại hay sửa thành $tomorrowStr: 19:00–21:00?',
            },
          ],
        },
      );
      try {
        await _pumpSummary(tester, mock.task);

        expect(find.text('Cần xác nhận'), findsOneWidget);
        expect(find.text('Cần bổ sung'), findsNothing);
        expect(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'), findsOneWidget);
        expect(find.text('Giữ giờ rảnh hiện tại'), findsOneWidget);
        expect(find.text('Dùng đề xuất mới'), findsOneWidget);
        expect(find.text('Tối nay 20:00–22:00'), findsNothing);

        await tester.ensureVisible(find.text('Giữ giờ rảnh hiện tại'));
        await tester.tap(find.text('Giữ giờ rảnh hiện tại'));
        await tester.pumpAndSettle();

        final patchReq = mock.requests.single;
        expect(patchReq.method, 'PATCH');
        expect(patchReq.path, '/drafts/draft-1');
        final sentSummary =
            (patchReq.body?['changes'] as Map)['summary'] as Map;
        expect(sentSummary.keys.toList(), ['availability']);
        expect(sentSummary['availability'], existingAvail);
        expect(mock.task.canPlan, isTrue);
        expect(find.widgetWithText(PrimaryCta, 'Tạo phương án'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'typing "giữ nguyên" routes manual availability through PATCH and availability_ref through /analyze',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrowStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 1));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);

      // 1. Manual availability -> single-field PATCH
      final manualMock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': [
              {
                'date': tomorrowStr,
                'intervals': [
                  {'start_local': '21:00', 'end_local': '23:55'},
                ],
              },
            ],
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn muốn giữ giờ rảnh hiện tại hay sửa lại?',
            },
          ],
        },
      );
      try {
        await _pumpSummary(tester, manualMock.task);
        await tester.enterText(
          find.widgetWithText(TextField, 'Hoặc nhập giờ/giá trị mới'),
          'giữ nguyên',
        );
        await tester.ensureVisible(
          find.widgetWithText(PrimaryCta, 'Gửi xác nhận'),
        );
        await tester.tap(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
        await tester.pumpAndSettle();

        expect(manualMock.requests.single.method, 'PATCH');
        expect(manualMock.task.canPlan, isTrue);
        expect(find.widgetWithText(PrimaryCta, 'Tạo phương án'), findsOneWidget);
      } finally {
        await _disposeSummary(tester, manualMock.task);
      }

      // 2. availability_ref -> falls back cleanly to POST /analyze with message
      final refMock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability_ref': {
            'availability_id': 'avail-1',
            'revision': 1,
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn muốn giữ giờ rảnh hiện tại hay sửa lại?',
            },
          ],
        },
      );
      try {
        await _pumpSummary(tester, refMock.task);
        await tester.enterText(
          find.widgetWithText(TextField, 'Hoặc nhập giờ/giá trị mới'),
          'giữ nguyên',
        );
        await tester.ensureVisible(
          find.widgetWithText(PrimaryCta, 'Gửi xác nhận'),
        );
        await tester.tap(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
        await tester.pumpAndSettle();

        expect(refMock.requests.single.method, 'POST');
        expect(refMock.requests.single.path, '/drafts/draft-1/analyze');
        expect(refMock.requests.single.body?['message'], 'giữ nguyên');
        expect(refMock.task.canPlan, isTrue);
      } finally {
        await _disposeSummary(tester, refMock.task);
      }
    });

    testWidgets(
        'tapping "Dùng đề xuất mới" calls POST /analyze and updates availability',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrowStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 1));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);

      final mock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': [
              {
                'date': tomorrowStr,
                'intervals': [
                  {'start_local': '21:00', 'end_local': '23:55'},
                ],
              },
            ],
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability',
              'blocking': true,
              'question':
                  'Bạn muốn giữ giờ rảnh hiện tại hay sửa thành $tomorrowStr: 06:00–08:30?',
            },
          ],
        },
        onAnalyze: (_) => {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': [
              {
                'date': tomorrowStr,
                'intervals': [
                  {'start_local': '06:00', 'end_local': '08:30'},
                ],
              },
            ],
          },
          'can_plan': true,
          'clarification_issues': const <JsonMap>[],
        },
      );
      try {
        await _pumpSummary(tester, mock.task);
        await tester.ensureVisible(find.text('Dùng đề xuất mới'));
        await tester.tap(find.text('Dùng đề xuất mới'));
        await tester.pumpAndSettle();

        expect(mock.requests.single.method, 'POST');
        expect(mock.requests.single.path, '/drafts/draft-1/analyze');
        expect(mock.requests.single.body?['message'], 'đồng ý dùng đề xuất');
        expect(mock.task.availabilitySummary, contains('06:00–08:30'));
        expect(mock.task.canPlan, isTrue);
        expect(find.widgetWithText(PrimaryCta, 'Tạo phương án'), findsOneWidget);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'entering 2 explicit ranges sends 2 date_overrides via PATCH on both REVIEW_REQUIRED and INCOMPLETE',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrowStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 1));
      final dayAfterStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 2));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 4, 2, 0);

      for (final spec in [
        (
          code: 'AI_AVAILABILITY_REVIEW_REQUIRED',
          ctaLabel: 'Gửi xác nhận',
          inputLabel: 'Hoặc nhập giờ/giá trị mới',
        ),
        (
          code: 'AI_AVAILABILITY_INCOMPLETE',
          ctaLabel: 'Bổ sung thông tin',
          inputLabel: 'Nhập thông tin còn thiếu',
        ),
      ]) {
        final mock = await _buildMockTask(
          deadline: deadline,
          initialDraftSummary: {
            'title': 'Hoàn thành báo cáo',
            'scope': '4 trang',
            'time_constraint': {
              'kind': 'deadline',
              'deadline_at': _vnIso(deadline),
            },
            'availability': {
              'timezone': 'Asia/Ho_Chi_Minh',
              'weekly_rules': const <JsonMap>[],
              'date_overrides': [
                {
                  'date': tomorrowStr,
                  'intervals': [
                    {'start_local': '21:00', 'end_local': '23:55'},
                  ],
                },
              ],
            },
            'can_plan': false,
            'clarification_issues': [
              {
                'code': spec.code,
                'field_path': 'availability',
                'blocking': true,
                'question': 'Nhập khung giờ bạn rảnh.',
              },
            ],
          },
        );
        try {
          await _pumpSummary(tester, mock.task);
          await tester.enterText(
            find.widgetWithText(TextField, spec.inputLabel),
            'ngày mai 06:00-08:30 và ngày kia 20:00-22:00',
          );
          await tester.ensureVisible(
            find.widgetWithText(PrimaryCta, spec.ctaLabel),
          );
          await tester.tap(find.widgetWithText(PrimaryCta, spec.ctaLabel));
          await tester.pumpAndSettle();

          expect(mock.requests.single.method, 'PATCH');
          final sentAvail = (mock.requests.single.body?['changes']
              as Map)['summary']['availability'] as Map;
          expect(sentAvail['date_overrides'], [
            {
              'date': tomorrowStr,
              'intervals': [
                {'start_local': '06:00', 'end_local': '08:30'},
              ],
            },
            {
              'date': dayAfterStr,
              'intervals': [
                {'start_local': '20:00', 'end_local': '22:00'},
              ],
            },
          ]);
          expect(mock.task.canPlan, isTrue);
        } finally {
          await _disposeSummary(tester, mock.task);
        }
      }
    });

    testWidgets(
        'AI_AVAILABILITY_INCOMPLETE with existing availability and tomorrow 09:00 deadline shows keep button and filters post-deadline static chips',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrowStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 1));
      // 09:00 VN ngày mai (= 02:00 UTC ngày mai).
      final tomorrowNineAm = DateTime.utc(vn.year, vn.month, vn.day + 1, 2, 0);

      final mock = await _buildMockTask(
        deadline: tomorrowNineAm,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(tomorrowNineAm),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': [
              {
                'date': tomorrowStr,
                'intervals': [
                  {'start_local': '06:00', 'end_local': '08:30'},
                ],
              },
            ],
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_INCOMPLETE',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn làm rõ ngày và giờ bắt đầu–kết thúc cho sáng mai.',
            },
          ],
        },
      );
      try {
        await _pumpSummary(tester, mock.task);

        expect(find.text('Cần bổ sung'), findsOneWidget);
        expect(find.text('Giữ giờ rảnh hiện tại'), findsOneWidget);
        expect(find.text('Dùng đề xuất mới'), findsNothing);
        expect(find.text('Sáng mai 09:00–11:00'), findsNothing);
        expect(find.text('Tối mai 19:30–21:30'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'AI_FALLBACK_REVIEW_REQUIRED shows "Cần xác nhận" and "Giữ hiện tại" without "Dùng đề xuất mới"',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);

      final mock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_FALLBACK_REVIEW_REQUIRED',
              'field_path': 'scope',
              'blocking': true,
              'question': 'Bạn muốn giữ phạm vi hiện tại hay cập nhật lại?',
            },
          ],
        },
      );
      try {
        await _pumpSummary(tester, mock.task);

        expect(find.text('Cần xác nhận'), findsOneWidget);
        expect(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'), findsOneWidget);
        expect(find.text('Giữ hiện tại'), findsOneWidget);
        expect(find.text('Dùng đề xuất mới'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'empty availability map sets hasAvailability=false and hides keep button on INCOMPLETE',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);

      final mock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': const <JsonMap>[],
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_INCOMPLETE',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh cụ thể từ mấy giờ đến mấy giờ?',
            },
          ],
        },
      );
      try {
        expect(mock.task.hasAvailability, isFalse);
        await _pumpSummary(tester, mock.task);

        expect(find.text('Cần bổ sung'), findsOneWidget);
        expect(find.text('Giữ giờ rảnh hiện tại'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'multiple simultaneous *_REVIEW_REQUIRED blockers send "giữ nguyên tất cả"',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrowStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 1));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);

      final mock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': [
              {
                'date': tomorrowStr,
                'intervals': [
                  {'start_local': '21:00', 'end_local': '23:55'},
                ],
              },
            ],
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn muốn giữ giờ rảnh hiện tại hay sửa lại?',
            },
            {
              'code': 'AI_TIME_REVIEW_REQUIRED',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': 'Bạn muốn giữ hạn chót hiện tại hay sửa lại?',
            },
          ],
        },
      );
      try {
        await _pumpSummary(tester, mock.task);
        expect(find.text('Giữ hiện tại'), findsOneWidget);
        expect(find.text('Dùng đề xuất mới'), findsOneWidget);

        await tester.ensureVisible(find.text('Giữ hiện tại'));
        await tester.tap(find.text('Giữ hiện tại'));
        await tester.pumpAndSettle();

        expect(mock.requests.single.method, 'POST');
        expect(mock.requests.single.path, '/drafts/draft-1/analyze');
        expect(mock.requests.single.body?['message'], 'giữ nguyên tất cả');
        expect(mock.task.canPlan, isTrue);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'accepting AI_TIME_REVIEW_REQUIRED syncs _initialDeadline and skips redundant PATCH before confirm-summary',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final oldDeadline = DateTime.utc(vn.year, vn.month, vn.day + 2, 2, 0);
      final proposedDeadline =
          DateTime.utc(vn.year, vn.month, vn.day + 4, 5, 0);

      final mock = await _buildMockTask(
        deadline: oldDeadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(oldDeadline),
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_TIME_REVIEW_REQUIRED',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': 'Bạn muốn giữ thời gian cũ hay sửa theo đề xuất mới?',
            },
          ],
        },
        onAnalyze: (_) => {
          'title': 'Hoàn thành báo cáo',
          'scope': '4 trang',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(proposedDeadline),
          },
          'can_plan': true,
          'clarification_issues': const <JsonMap>[],
        },
      );
      try {
        await _pumpSummary(tester, mock.task, returnToReview: true);

        await tester.ensureVisible(find.text('Dùng đề xuất mới'));
        await tester.tap(find.text('Dùng đề xuất mới'));
        await tester.pumpAndSettle();

        expect(mock.task.deadline?.isAtSameMomentAs(proposedDeadline), isTrue);
        expect(find.widgetWithText(PrimaryCta, 'Tạo phương án'), findsOneWidget);

        await tester.ensureVisible(
          find.widgetWithText(PrimaryCta, 'Tạo phương án'),
        );
        await tester.tap(find.widgetWithText(PrimaryCta, 'Tạo phương án'));
        await tester.pumpAndSettle();

        expect(
          mock.requests.map((r) => '${r.method} ${r.path}').toList(),
          [
            'POST /drafts/draft-1/analyze',
            'POST /drafts/draft-1/confirm-summary',
            'GET /calendar/connections',
            'POST /drafts/draft-1/candidates',
          ],
        );
        expect(find.text('Mở tóm tắt'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });

    testWidgets(
        'AI_AVAILABILITY_REVIEW_REQUIRED renders cleanly without overflow on narrow 360x780 viewport',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final now = DateTime.now();
      final vn = now.toUtc().add(const Duration(hours: 7));
      final tomorrowStr =
          _vnDate(DateTime.utc(vn.year, vn.month, vn.day + 1));
      final deadline = DateTime.utc(vn.year, vn.month, vn.day + 3, 2, 0);

      final mock = await _buildMockTask(
        deadline: deadline,
        initialDraftSummary: {
          'title': 'Hoàn thành báo cáo tiến độ',
          'scope': '4 trang báo cáo chi tiết',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': _vnIso(deadline),
          },
          'availability': {
            'timezone': 'Asia/Ho_Chi_Minh',
            'weekly_rules': const <JsonMap>[],
            'date_overrides': [
              {
                'date': tomorrowStr,
                'intervals': [
                  {'start_local': '21:00', 'end_local': '23:55'},
                ],
              },
            ],
          },
          'can_plan': false,
          'clarification_issues': [
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability',
              'blocking': true,
              'question':
                  'Bạn muốn giữ giờ rảnh hiện tại hay sửa thành $tomorrowStr: 19:00–21:00?',
            },
          ],
        },
      );
      try {
        await _pumpSummary(
          tester,
          mock.task,
          size: const Size(360, 780),
        );

        await tester.scrollUntilVisible(
          find.text('Dùng đề xuất mới'),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(find.text('Cần xác nhận'), findsOneWidget);
        expect(find.text('Giữ giờ rảnh hiện tại'), findsOneWidget);
        expect(find.text('Dùng đề xuất mới'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _disposeSummary(tester, mock.task);
      }
    });
  });
}

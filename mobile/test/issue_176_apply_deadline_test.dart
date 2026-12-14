import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final year = DateTime.now().year + 1;
  final deadline = DateTime.parse('$year-06-02T12:00:00+07:00');
  final later = DateTime.parse('$year-06-03T11:00:00+07:00');
  late TaskProvider task;
  late List<RequestOptions> calls;
  late bool sourcesChanged;
  late bool deadlineInfeasible;

  Map<String, dynamic> candidate({required bool applied}) => {
        'candidate_id': applied ? 'revised-176' : 'candidate-176',
        'draft_id': 'draft-176',
        'review_revision': applied ? 1 : 7,
        'source_summary_revision': applied ? 4 : 3,
        'source_planning_input_revision': 5,
        'source_revisions': {
          'calendar_context': {'revision': applied ? 12 : 11},
        },
        'stale': false,
        'steps': [
          {'client_step_key': 'step-1', 'title': 'Đọc lại nội dung'},
        ],
        'sessions': [
          {
            'client_session_key': 'session-1',
            'client_step_key': 'step-1',
            'scheduled_start': '$year-06-02T09:00:00+07:00',
            'scheduled_end': '$year-06-02T10:00:00+07:00',
          },
        ],
        'feasibility': {
          'status': applied ? 'feasible' : 'infeasible',
          'deficit_seconds': applied ? 0 : 3600,
          'fully_scheduled': applied,
          if (!applied) 'earliest_feasible_end_at': later.toIso8601String(),
        },
      };

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-device'});
    calls = [];
    sourcesChanged = false;
    deadlineInfeasible = false;
    final draft = {
      'draft_id': 'draft-176',
      'stage': 'summary_confirmed',
      'summary_revision': 3,
      'summary_confirmed_revision': 3,
      'planning_input_revision': 5,
      'input_source': 'text',
      'summary': {
        'title': 'Sửa báo cáo',
        'scope': 'Hai chương',
        'can_plan': true,
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': deadline.toIso8601String(),
        },
        'availability': {
          'timezone': 'Asia/Ho_Chi_Minh',
          'date_overrides': [
            for (final day in ['02', '03'])
              {
                'date': '$year-06-$day',
                'intervals': [
                  {'start_local': '09:00', 'end_local': '11:00'},
                ],
              },
          ],
        },
      },
    };
    final dio = Dio();
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (request, handler) {
        calls.add(request);
        if (sourcesChanged && request.path.endsWith('/apply-deadline')) {
          return handler.reject(DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response(
              requestOptions: request,
              statusCode: 409,
              data: {
                'error': {'code': 'SOURCE_CHANGED', 'message': 'Lịch đã đổi'},
              },
            ),
          ));
        }
        if (deadlineInfeasible && request.path.endsWith('/apply-deadline')) {
          return handler.reject(DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response(
              requestOptions: request,
              statusCode: 409,
              data: {
                'error': {
                  'code': 'DEADLINE_INFEASIBLE',
                  'message': 'Hạn này không còn đủ giờ vì lịch đã thay đổi.',
                },
              },
            ),
          ));
        }
        final data = switch ('${request.method} ${request.path}') {
          'GET /calendar/connections' => const <Object>[],
          'POST /drafts' || 'POST /drafts/draft-176/analyze' => draft,
          'POST /drafts/draft-176/candidates' => candidate(applied: false),
          'POST /candidates/candidate-176/apply-deadline' =>
            candidate(applied: true),
          'POST /candidates/revised-176/confirm' => {
              'task': {'task_id': 'task-176', 'title': 'Sửa báo cáo'},
            },
          _ => null,
        };
        if (data == null) {
          return handler.reject(DioException(
            requestOptions: request,
            message: 'Unexpected ${request.method} ${request.path}',
          ));
        }
        handler.resolve(Response(
          requestOptions: request,
          statusCode: 200,
          data: {'data': data},
        ));
      },
    ));
    final client = ApiClient(dio: dio, bindSession: false);
    task = TaskProvider(
      planningApi: PlanningApi(client: client),
      calendarApi: CalendarApi(client: client),
    );
    addTearDown(task.dispose);
    task.setTitle('Sửa báo cáo');
    await task.prepareDraftAndAnalyze();
    await task.generateCandidateOnBackend();
    calls.clear();
  });

  test(
      'Apply the verified suggestion, then explicitly confirm its new revisions',
      () async {
    expect(task.suggestedDeadline?.isAtSameMomentAs(later), isTrue);
    await task.reviseDeadlineAndRegenerate(task.suggestedDeadline!);

    expect(calls.single.path, '/candidates/candidate-176/apply-deadline');
    expect(calls.single.data, {'expected_review_revision': 7});
    expect(calls.single.headers['Idempotency-Key'], isNotEmpty);
    expect(task.candidate?.candidateId, 'revised-176');
    expect(task.candidate?.reviewRevision, 1);
    expect(task.candidate?.isFeasible, isTrue);
    expect(task.deadline?.isAtSameMomentAs(later), isTrue);
    expect(task.suggestedDeadline, isNull);
    expect(task.planLocked, isFalse);
    expect(task.confirmedTask, isNull);

    await task.confirmCandidateOnBackend();
    expect(calls, hasLength(2));
    expect(calls.last.path, '/candidates/revised-176/confirm');
    expect(calls.last.data, {
      'expected_review_revision': 1,
      'expected_summary_revision': 4,
      'expected_planning_input_revision': 5,
      'expected_source_revisions': {
        'calendar_context': {'revision': 12},
      },
    });
    expect(task.confirmedTask?.taskId, 'task-176');
  });

  test('A status label alone never authorizes an empty or incomplete plan',
      () async {
    final current = task.candidate!;
    final result = current.raw['feasibility'] as Map;
    result['status'] = 'feasible';
    result['deficit_seconds'] = 0;
    expect(current.isFeasible, isFalse);
    result['fully_scheduled'] = true;
    result['unscheduled_step_keys'] = ['step-1'];
    expect(current.isFeasible, isFalse);
    result['unscheduled_step_keys'] = [];
    current.raw['sessions'] = [];
    expect(current.isFeasible, isFalse);
    await expectLater(
        task.confirmCandidateOnBackend(), throwsA(isA<ApiException>()));
    expect(task.planLocked, isFalse);
    expect(calls, isEmpty);
  });

  test('A later date without additional availability triggers a warning', () {
    expect(task.deadlineWarningFor(deadline.add(const Duration(hours: 2))),
        isNotNull);
    expect(task.deadlineWarningFor(later.subtract(const Duration(minutes: 90))),
        contains('30 phút'));
    expect(task.deadlineWarningFor(later.subtract(const Duration(minutes: 30))),
        isNull);
    expect(task.deadlineWarningFor(later), isNull);
    expect(task.deadline?.isAtSameMomentAs(deadline), isTrue);
    expect(calls, isEmpty);
  });

  test('A stale source invalidates the suggestion and leaves the draft intact',
      () async {
    sourcesChanged = true;
    final before = task.candidate;
    await expectLater(
      task.reviseDeadlineAndRegenerate(task.suggestedDeadline!),
      throwsA(isA<ApiException>().having(
        (error) => error.code,
        'code',
        'SOURCE_CHANGED',
      )),
    );
    expect(task.suggestedDeadline, isNull);
    expect(task.candidate, same(before));
    expect(task.draft?.summaryRevision, 3);
    expect(task.deadline?.isAtSameMomentAs(deadline), isTrue);
    expect(task.confirmedTask, isNull);
    expect(calls, hasLength(1));
  });

  test('A past deadline is rejected locally without changing the candidate',
      () async {
    final previous = task.candidate;
    await expectLater(
      task.reviseDeadlineAndRegenerate(DateTime(2020)),
      throwsA(isA<ApiException>()),
    );
    expect(calls, isEmpty);
    expect(task.candidate, same(previous));
    expect(task.deadline?.isAtSameMomentAs(deadline), isTrue);
  });

  test('Zero-slot deadline warning names the window and covers >24h extensions',
      () {
    final plus2h = deadline.add(const Duration(hours: 2));
    final w1 = task.deadlineWarningFor(plus2h);
    expect(w1, contains('Khung 12:00–14:00 không có thêm giờ rảnh'));

    // Remove the day-03 slot and add a past/distant day-10 slot so >24h
    // extension from 06-02 12:00 -> 06-04 12:00 adds 0 free minutes.
    while (task.editableAvailabilitySlots.isNotEmpty) {
      task.removeAvailabilitySlotAt(0);
    }
    task.addAvailabilitySlot(AvailabilitySlot(
      start: deadline.add(const Duration(days: 8)),
      end: deadline.add(const Duration(days: 8, hours: 2)),
    ));
    final emptyRange = deadline.add(const Duration(days: 2));
    final w2 = task.deadlineWarningFor(emptyRange);
    expect(w2, contains('không có thêm giờ rảnh'));
  });

  test(
      'DEADLINE_INFEASIBLE on suggested deadline invalidates suggestion without mutating candidate',
      () async {
    deadlineInfeasible = true;
    final before = task.candidate;
    await expectLater(
      task.reviseDeadlineAndRegenerate(task.suggestedDeadline!),
      throwsA(isA<ApiException>().having(
        (error) => error.code,
        'code',
        'DEADLINE_INFEASIBLE',
      )),
    );
    expect(task.suggestedDeadline, isNull);
    expect(task.isDeadlineSuggestionInvalidated, isTrue);
    expect(task.candidate, same(before));
    expect(task.draft?.summaryRevision, 3);
    expect(task.confirmedTask, isNull);
  });

  test(
      'DEADLINE_INFEASIBLE on manual deadline does NOT invalidate verified suggestion',
      () async {
    deadlineInfeasible = true;
    final manual = deadline.add(const Duration(hours: 2));
    await expectLater(
      task.reviseDeadlineAndRegenerate(manual),
      throwsA(isA<ApiException>().having(
        (error) => error.code,
        'code',
        'DEADLINE_INFEASIBLE',
      )),
    );
    expect(task.suggestedDeadline?.isAtSameMomentAs(later), isTrue);
    expect(task.isDeadlineSuggestionInvalidated, isFalse);
  });

  test(
      'suggestedDeadline returns null when candidate summary revision mismatches draft',
      () {
    task.candidate!.raw['source_summary_revision'] = 99;
    expect(task.suggestedDeadline, isNull);
  });

  testWidgets(
      'Extend deadline sheet surfaces availability shortcut on null suggestion and warning dialog',
      (tester) async {
    var editCount = 0;
    DateTime? picked;
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              picked = await showMelbelExtendDeadlineSheet(
                context,
                currentDeadline: deadline,
                suggestedDeadline: null,
                warningFor: (_) => 'Khung 12:00–14:00 không có giờ rảnh.',
                onEditAvailability: () => editCount++,
                formatDeadline: (value) => '${value?.hour} giờ',
              );
            },
            child: const Text('Mở bảng hạn'),
          ),
        ),
      ),
    ));

    // Tap "Sửa giờ rảnh" inside main sheet when suggestion == null
    await tester.tap(find.text('Mở bảng hạn'));
    await tester.pumpAndSettle();
    await tester
        .tap(find.byKey(const ValueKey('extend-deadline-edit-availability')));
    await tester.pumpAndSettle();
    expect(editCount, 1);
    expect(picked, isNull);

    // Re-open, tap "Thêm 2 giờ", then tap "Sửa giờ rảnh" inside warning sheet
    await tester.tap(find.text('Mở bảng hạn'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thêm 2 giờ'));
    await tester.pumpAndSettle();
    expect(find.text('Khung 12:00–14:00 không có giờ rảnh.'), findsOneWidget);
    await tester.tap(
        find.byKey(const ValueKey('extend-deadline-warning-edit-availability')));
    await tester.pumpAndSettle();
    expect(editCount, 2);
    expect(picked, isNull);
  });

  testWidgets(
      'FeasibilityScreen shows deadlineUnavailableReason under deadline option when suggestion is null',
      (tester) async {
    const reason =
        'Chưa kiểm tra được lịch bận sau hạn cũ. Hãy cập nhật lịch để tìm mốc đủ giờ.';
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: FeasibilityScreen(
        currentDeadline: deadline,
        earliestFeasibleEndAt: null,
        deadlineUnavailableReason: reason,
        deficitMinutes: 60,
      ),
    ));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('feasibility-deadline')),
        matching: find.textContaining(reason),
      ),
      findsOneWidget,
    );
  });
}

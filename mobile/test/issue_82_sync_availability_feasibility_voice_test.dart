import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingSpeaker implements PlanSpeaker {
  final List<String> spoken = [];

  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> stop() async {}
}

class _StubListener extends PlanCommandListener {
  @override
  Future<void> dispose() async {}

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async =>
      true;

  @override
  Future<void> stop() async {}
}

class _StubTaskSummarySeed extends TaskProvider {
  _StubTaskSummarySeed({
    required this.seedDraft,
    required this.seedDeadline,
    this.seedCandidate,
  });

  final PlanningDraftModel seedDraft;
  final DateTime seedDeadline;
  final PlanCandidateModel? seedCandidate;

  @override
  PlanningDraftModel? get draft => seedDraft;

  @override
  PlanCandidateModel? get candidate => seedCandidate;

  @override
  String get title => seedDraft.title;

  @override
  String get scope => seedDraft.scope;

  @override
  DateTime? get deadline => seedDeadline;

  @override
  bool get hasAvailability => true;

  @override
  bool get canPlan => seedDraft.canPlan;
}

class _StubCandidateRevisionTask extends TaskProvider {
  _StubCandidateRevisionTask({required DateTime initialDeadline})
      : _deadline = initialDeadline {
    _rebuildDraftAndCandidate(feasible: false, deficitSeconds: 2700);
  }

  DateTime _deadline;
  int _rev = 1;
  bool _fresh = false;
  late PlanningDraftModel _draft;
  late PlanCandidateModel _candidate;

  Object? nextError;
  bool nextFeasible = false;

  void _rebuildDraftAndCandidate({
    required bool feasible,
    required int deficitSeconds,
  }) {
    _draft = PlanningDraftModel(
      draftId: 'draft-82',
      stage: 'summary_confirmed',
      summaryRevision: _rev,
      planningInputRevision: 1,
      summaryConfirmedRevision: _rev,
      inputSource: 'text',
      summary: {
        'title': 'Hoàn thành slide',
        'scope': '12 slide',
        'can_plan': true,
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': _deadline.toUtc().toIso8601String(),
        },
        'availability': {
          'timezone': 'Asia/Ho_Chi_Minh',
          'weekly_rules': [
            for (var day = 1; day <= 7; day++)
              {'weekday': day, 'start_local': '18:00', 'end_local': '19:00'},
          ],
        },
      },
    );
    _candidate = PlanCandidateModel.fromJson(_candidatePayload(
      candidateId: 'cand-$_rev',
      reviewRevision: 1,
      summaryRevision: _rev,
      deadline: _deadline,
      feasible: feasible,
      deficitSeconds: deficitSeconds,
    ));
  }

  @override
  PlanningDraftModel? get draft => _draft;

  @override
  PlanCandidateModel? get candidate => _candidate;

  @override
  String get title => _draft.title;

  @override
  DateTime? get deadline => _deadline;

  @override
  bool get hasAvailability => true;

  @override
  bool get canPlan => true;

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) {
    if (!_fresh) return false;
    _fresh = false;
    return true;
  }

  @override
  Future<void> reviseDeadlineAndRegenerate(DateTime deadline) async {
    if (nextError != null) throw nextError!;
    _deadline = deadline;
    _rev++;
    _rebuildDraftAndCandidate(
      feasible: nextFeasible,
      deficitSeconds: nextFeasible ? 0 : 1800,
    );
    _fresh = true;
    notifyListeners();
  }
}

Map<String, dynamic> _candidatePayload({
  required String candidateId,
  required int reviewRevision,
  required int summaryRevision,
  int planningInputRevision = 1,
  required DateTime deadline,
  required bool feasible,
  required int deficitSeconds,
}) {
  final start = deadline.subtract(const Duration(hours: 2));
  return {
    'candidate_id': candidateId,
    'draft_id': 'draft-82',
    'source_draft_id': 'draft-82',
    'source_summary_revision': summaryRevision,
    'source_planning_input_revision': planningInputRevision,
    'summary_revision': summaryRevision,
    'review_revision': reviewRevision,
    'stale': false,
    'steps': [
      {
        'client_step_key': 'step-1',
        'title': 'Tổng hợp tài liệu',
        'expected_output': 'Bản nháp 3 trang',
        'estimated_base_seconds': 3600,
        'buffered_work_seconds': 4320,
        'estimate_source': 'ai',
      },
    ],
    'sessions': [
      {
        'client_session_key': 'sess-1',
        'client_step_key': 'step-1',
        'scheduled_start': start.toUtc().toIso8601String(),
        'scheduled_end':
            start.add(const Duration(minutes: 60)).toUtc().toIso8601String(),
        'work_seconds': 3600,
        'rest_seconds': 300,
      },
    ],
    'feasibility': {
      'status': feasible ? 'feasible' : 'infeasible',
      'feasible': feasible,
      'deficit_seconds': deficitSeconds,
      'required_seconds': 5400,
      'available_seconds': feasible ? 5400 : 5400 - deficitSeconds,
      'unscheduled_step_keys': feasible ? const <String>[] : const ['step-1'],
    },
    'horizon': {
      'start_at': DateTime.now().toUtc().toIso8601String(),
      'end_at': deadline.toUtc().toIso8601String(),
    },
    'rationale': {
      'summary': feasible ? 'Đủ giờ trước hạn.' : 'Thiếu giờ trước hạn.',
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-device'});
    MelbelSnackBarGuard.resetForTest();
    TaskSummaryScreen.debugResetRecap();
    TaskSummaryScreen.debugClearUnsentClarifications();
  });

  testWidgets(
      'AC #4: opening TaskSummaryScreen(returnToReview: true) on infeasible flow plays 0 false success announcements',
      (tester) async {
    final futureDeadline = DateTime.now().add(const Duration(days: 2));
    final draft = PlanningDraftModel(
      draftId: 'draft-82-ac4',
      stage: 'summary_confirmed',
      summaryRevision: 2,
      planningInputRevision: 2,
      summaryConfirmedRevision: 2,
      inputSource: 'text',
      summary: {
        'title': 'Ôn thi cuối kỳ',
        'scope': '3 chương trọng tâm',
        'can_plan': true,
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': futureDeadline.toUtc().toIso8601String(),
        },
        'availability': {
          'timezone': 'Asia/Ho_Chi_Minh',
          'weekly_rules': [
            {'weekday': 6, 'start_local': '09:00', 'end_local': '11:00'},
          ],
        },
      },
    );
    final infeasible = PlanCandidateModel.fromJson(_candidatePayload(
      candidateId: 'cand-infeasible',
      reviewRevision: 1,
      summaryRevision: 2,
      planningInputRevision: 2,
      deadline: futureDeadline,
      feasible: false,
      deficitSeconds: 2700,
    ));
    final task = _StubTaskSummarySeed(
      seedDraft: draft,
      seedDeadline: futureDeadline,
      seedCandidate: infeasible,
    );
    addTearDown(task.dispose);
    final speaker = _RecordingSpeaker();

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            returnToReview: true,
            speaker: speaker,
            listener: _StubListener(),
            scheduledSessions: const [],
            calendarSuggestions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      speaker.spoken,
      isEmpty,
      reason: 'Mở trang điều chỉnh chưa thao tác gì không được phát thông báo ổn',
    );
  });

  test(
      'AC #3 & #4: PlanVoiceSummary never praises success when adjusting infeasible plan or when Python still reports deficit',
      () {
    final now = DateTime(2026, 12, 12, 9, 0);
    final deadline = DateTime(2026, 12, 13, 21, 0);

    final openRecap = PlanVoiceSummary.draftRecap(
      title: 'Ôn thi',
      scope: 'Chương 1–3',
      deadline: deadline,
      hasAvailability: true,
      isFeasibilityAdjustment: true,
      hasPendingChanges: false,
      now: now,
    );
    expect(openRecap, isNot(contains('Đủ rồi nè')));
    expect(openRecap, contains('kiểm tra lại lịch'));

    final editedRecap = PlanVoiceSummary.draftRecap(
      title: 'Ôn thi',
      scope: 'Chương 1–3',
      deadline: deadline,
      hasAvailability: true,
      isFeasibilityAdjustment: true,
      hasPendingChanges: true,
      now: now,
    );
    expect(editedRecap, isNot(contains('Đủ rồi nè')));
    expect(editedRecap, contains('kiểm tra lại xem lịch đã đủ giờ chưa'));

    final stillShortVoice = PlanVoiceSummary.changes(
      before: [
        (key: 's1', title: 'Đọc đề', start: DateTime(2026, 12, 12, 10), minutes: 30),
      ],
      after: [
        (key: 's1', title: 'Đọc đề', start: DateTime(2026, 12, 12, 14), minutes: 30),
      ],
      feasible: false,
      deficitMinutes: 45,
      now: now,
    );
    expect(stillShortVoice, isNot(contains('Mình sửa xong rồi nè')));
    expect(stillShortVoice, contains('vẫn chưa đủ giờ'));
    expect(stillShortVoice, contains('45 phút'));
  });

  test(
      'AC #1 & #2: extending availability preserves weekly_rules and merges same-weekday rule into date_overrides before PATCH',
      () async {
    final deadline = DateTime.utc(2026, 12, 20, 14, 0);
    Map<String, dynamic>? capturedSummaryPatch;
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'POST' && options.path == '/drafts') {
            return handler.resolve(Response(
              requestOptions: options,
              statusCode: 201,
              data: {
                'data': {
                  'draft_id': 'draft-82',
                  'client_draft_id': 'client-82',
                  'stage': 'summary',
                  'summary_revision': 1,
                  'planning_input_revision': 1,
                  'input_source': 'text',
                  'raw_input': 'Ôn bài cuối kỳ',
                  'summary': {
                    'title': 'Ôn bài cuối kỳ',
                    'scope': '3 chương',
                    'can_plan': true,
                    'time_constraint': {
                      'kind': 'deadline',
                      'deadline_at': deadline.toIso8601String(),
                    },
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'date_overrides': [
                        {'date': '2026-12-20', 'intervals': []},
                      ],
                      'weekly_rules': [
                        {
                          'weekday': 7, // Sunday (2026-12-13)
                          'start_local': '09:00',
                          'end_local': '11:00',
                        },
                      ],
                    },
                  },
                },
              },
            ));
          }
          if (options.method == 'POST' &&
              options.path == '/drafts/draft-82/analyze') {
            return handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'draft_id': 'draft-82',
                  'client_draft_id': 'client-82',
                  'stage': 'summary',
                  'summary_revision': 1,
                  'planning_input_revision': 1,
                  'input_source': 'text',
                  'raw_input': 'Ôn bài cuối kỳ',
                  'summary': {
                    'title': 'Ôn bài cuối kỳ',
                    'scope': '3 chương',
                    'can_plan': true,
                    'time_constraint': {
                      'kind': 'deadline',
                      'deadline_at': deadline.toIso8601String(),
                    },
                    'availability': {
                      'timezone': 'Asia/Ho_Chi_Minh',
                      'date_overrides': [
                        {'date': '2026-12-20', 'intervals': []},
                      ],
                      'weekly_rules': [
                        {
                          'weekday': 7,
                          'start_local': '09:00',
                          'end_local': '11:00',
                        },
                      ],
                    },
                  },
                },
              },
            ));
          }
          if (options.method == 'PATCH' && options.path == '/drafts/draft-82') {
            capturedSummaryPatch =
                Map<String, dynamic>.from(options.data as Map);
            final summaryChanges = Map<String, dynamic>.from(
              capturedSummaryPatch!['changes']['summary'] as Map,
            );
            return handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: {
                'data': {
                  'draft_id': 'draft-82',
                  'client_draft_id': 'client-82',
                  'stage': 'summary',
                  'summary_revision': 2,
                  'planning_input_revision': 2,
                  'input_source': 'text',
                  'raw_input': 'Ôn bài cuối kỳ',
                  'summary': {
                    'title': 'Ôn bài cuối kỳ',
                    'scope': '3 chương',
                    'can_plan': true,
                    'time_constraint': {
                      'kind': 'deadline',
                      'deadline_at': deadline.toIso8601String(),
                    },
                    'availability': summaryChanges['availability'],
                  },
                },
              },
            ));
          }
          return handler.reject(DioException(
            requestOptions: options,
            message: 'Unexpected ${options.method} ${options.path}',
          ));
        },
      ),
    );
    final apiClient = ApiClient(dio: dio);
    final task = TaskProvider(
      planningApi: PlanningApi(client: apiClient),
      calendarApi: CalendarApi(client: apiClient),
    );
    addTearDown(task.dispose);

    task.setTitle('Ôn bài cuối kỳ');
    await task.prepareDraftAndAnalyze();

    // Add 18:00-20:00 VN (11:00-13:00 UTC) on Sunday 2026-12-13.
    task.addAvailabilitySlot(AvailabilitySlot(
      start: DateTime.utc(2026, 12, 13, 11, 0),
      end: DateTime.utc(2026, 12, 13, 13, 0),
    ));
    await task.updateDraftOnBackend();

    expect(capturedSummaryPatch, isNotNull);
    final sentAvailability =
        capturedSummaryPatch!['changes']['summary']['availability'] as Map<String, dynamic>;
    expect(sentAvailability['weekly_rules'], [
      {'weekday': 7, 'start_local': '09:00', 'end_local': '11:00'},
    ]);
    expect(sentAvailability['date_overrides'], [
      {
        'date': '2026-12-13',
        'intervals': [
          {'start_local': '09:00', 'end_local': '11:00'},
          {'start_local': '18:00', 'end_local': '20:00'},
        ],
      },
      {'date': '2026-12-20', 'intervals': []},
    ]);
  });

  test(
      'Manual deadline changes keep the old candidate on failure and adopt the retry result',
      () async {
    final now = DateTime.now().add(const Duration(days: 2));
    final initial = DateTime(now.year, now.month, now.day, now.hour);
    final draft = {
      'draft_id': 'draft-82',
      'client_draft_id': 'client-82',
      'stage': 'summary_confirmed',
      'summary_revision': 1,
      'planning_input_revision': 1,
      'summary_confirmed_revision': 1,
      'input_source': 'text',
      'raw_input': 'Hoàn thành slide',
      'summary': {
        'title': 'Hoàn thành slide',
        'scope': '12 slide',
        'can_plan': true,
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': initial.toUtc().toIso8601String(),
        },
        'availability': {
          'timezone': 'Asia/Ho_Chi_Minh',
          'weekly_rules': [
            {'weekday': 1, 'start_local': '09:00', 'end_local': '11:00'},
          ],
        },
      },
    };
    final calls = <RequestOptions>[];
    var failNextApply = true;
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          calls.add(options);
          void respond(Object data) => handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: {'data': data},
              ));

          switch ('${options.method} ${options.path}') {
            case 'GET /calendar/connections':
              return respond(const <Object>[]);
            case 'POST /drafts':
            case 'POST /drafts/draft-82/analyze':
              return respond(draft);
            case 'POST /drafts/draft-82/candidates':
              return respond(_candidatePayload(
                candidateId: 'cand-1',
                reviewRevision: 4,
                summaryRevision: 1,
                deadline: initial,
                feasible: false,
                deficitSeconds: 1800,
              ));
            case 'POST /candidates/cand-1/apply-deadline':
              if (failNextApply) {
                return handler.reject(DioException(
                  requestOptions: options,
                  type: DioExceptionType.badResponse,
                  response: Response(
                    requestOptions: options,
                    statusCode: 500,
                    data: {'message': 'Lỗi máy chủ khi lưu hạn mới'},
                  ),
                ));
              }
              return respond(_candidatePayload(
                candidateId: 'cand-2',
                reviewRevision: 1,
                summaryRevision: 2,
                deadline: DateTime.parse(options.data['deadline_at'] as String),
                feasible: true,
                deficitSeconds: 0,
              ));
            default:
              return handler.reject(DioException(
                requestOptions: options,
                message: 'Unexpected ${options.method} ${options.path}',
              ));
          }
        },
      ),
    );
    final apiClient = ApiClient(dio: dio);
    final task = TaskProvider(
      planningApi: PlanningApi(client: apiClient),
      calendarApi: CalendarApi(client: apiClient),
    );
    addTearDown(task.dispose);

    task.setTitle('Hoàn thành slide');
    await task.prepareDraftAndAnalyze();
    await task.generateCandidateOnBackend();
    final previous = task.candidate;
    final revisedDeadline = initial.add(const Duration(hours: 3));
    calls.clear();

    await expectLater(
      task.reviseDeadlineAndRegenerate(revisedDeadline),
      throwsA(isA<ApiException>()),
    );
    expect(task.deadline, initial);
    expect(task.candidate, same(previous));
    expect(task.draft?.summaryRevision, 1);
    expect(task.isApiBusy, isFalse);

    final saved = await const FlutterSecureStorage()
        .read(key: 'proplan.uf1.current_draft.v1');
    final snapshot = jsonDecode(saved!) as Map<String, dynamic>;
    expect(snapshot['deadline'], initial.toIso8601String());
    expect(snapshot['backend_candidate_id'], 'cand-1');

    failNextApply = false;
    await task.reviseDeadlineAndRegenerate(revisedDeadline);
    expect(calls, hasLength(2));
    for (final request in calls) {
      expect(request.method, 'POST');
      expect(request.path, '/candidates/cand-1/apply-deadline');
      expect(request.data['expected_review_revision'], 4);
      final deadline = request.data['deadline_at'] as String;
      expect(deadline, endsWith('+07:00'));
      expect(DateTime.parse(deadline).isAtSameMomentAs(revisedDeadline), isTrue);
    }
    expect(task.deadline!.isAtSameMomentAs(revisedDeadline), isTrue);
    expect(task.candidate?.candidateId, 'cand-2');
    expect(task.candidate?.reviewRevision, 1);
    expect(task.candidate?.sourceSummaryRevision, 2);
    expect(task.confirmedTask, isNull);
  });

  testWidgets(
      'AC #1, #2, #3 & #5: CandidateReviewScreen deadline extension reports errors, still-short deficit, and true feasible result',
      (tester) async {
    final rawInit = DateTime.now().toUtc().add(const Duration(days: 2));
    final initialDeadline = DateTime.utc(
      rawInit.year, rawInit.month, rawInit.day, 16,
    ).toLocal(); // 23:00 VN
    final task = _StubCandidateRevisionTask(initialDeadline: initialDeadline);
    addTearDown(task.dispose);
    final speaker = _RecordingSpeaker();

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CandidateReviewScreen(
            speaker: speaker,
            listener: _StubListener(),
            scheduledSessions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Case 1 (AC #5): backend update fails -> error SnackBar only, no success feedback.
    task.nextError = const ApiException('Lỗi lưu hạn');
    await tester.tap(find.text('Nới hạn hoặc thêm giờ rảnh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nới hạn chót'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chọn hạn chót mới'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thêm 2 giờ'));
    await tester.pumpAndSettle();
    expect(find.textContaining('không có thêm giờ rảnh'), findsOneWidget);
    await tester.tap(find.text('Vẫn dùng mốc này'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Chưa tính lại được: Lỗi lưu hạn'), findsOneWidget);
    expect(find.textContaining('Đã nới hạn chót'), findsNothing);
    expect(speaker.spoken, isEmpty);
    task.nextError = null;
    await tester.pump(const Duration(seconds: 5));

    // Case 2 (AC #2 & #3): extend deadline by +2h, Python still reports deficit 1800s (30p).
    task.nextFeasible = false;
    await tester.tap(find.text('Nới hạn hoặc thêm giờ rảnh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nới hạn chót'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chọn hạn chót mới'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thêm 2 giờ'));
    await tester.pumpAndSettle();
    expect(find.textContaining('không có thêm giờ rảnh'), findsOneWidget);
    await tester.tap(find.text('Vẫn dùng mốc này'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Thiếu ít nhất 30 phút vì chỉ còn 60 phút rảnh trước hạn.'),
      findsOneWidget,
      reason: 'Không được báo nới thành công/đủ giờ khi Python vẫn báo thiếu 30p',
    );
    expect(
      speaker.spoken.last,
      allOf(contains('30 phút'), isNot(contains('Vẫn kịp'))),
    );
    await tester.pump(const Duration(seconds: 5));

    // Case 3 (AC #1 & #2): extend deadline again, Python confirms feasible == true.
    task.nextFeasible = true;
    await tester.tap(find.text('Nới hạn hoặc thêm giờ rảnh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nới hạn chót'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chọn hạn chót mới'));
    await tester.pumpAndSettle();
    final extend1Day = find.text('Thêm 1 ngày');
    await tester.ensureVisible(extend1Day);
    await tester.pumpAndSettle();
    await tester.tap(extend1Day);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('lịch đã đủ giờ'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(speaker.spoken.last, contains('Vẫn kịp trước'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
      'UF6: AvailabilityAdjustmentScreen.mergeDayIntervals normalizes and merges overlapping/contiguous intervals',
      () {
    final merged = AvailabilityAdjustmentScreen.mergeDayIntervals([
      {'start_local': '18:00', 'end_local': '20:00'},
      {'start_local': '17:00', 'end_local': '18:30'},
      {'start_local': '20:00', 'end_local': '21:00'},
      {'start_local': '09:00', 'end_local': '10:00'},
      {'start_local': 'bad', 'end_local': '12:00'},
    ]);
    expect(merged, [
      {'start_local': '09:00', 'end_local': '10:00'},
      {'start_local': '17:00', 'end_local': '21:00'},
    ]);
  });
}

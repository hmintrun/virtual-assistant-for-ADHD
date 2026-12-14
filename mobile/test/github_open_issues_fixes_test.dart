import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/models/task_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _SilentPlanSpeaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}
}

class _StubTaskProvider extends TaskProvider {
  _StubTaskProvider({
    required this.stubTitle,
    this.stubCandidate,
    this.stubConfirmedTask,
  });

  final String stubTitle;
  final PlanCandidateModel? stubCandidate;
  final TaskModel? stubConfirmedTask;

  @override
  String get title => stubTitle;

  @override
  PlanCandidateModel? get candidate => stubCandidate;

  @override
  TaskModel? get confirmedTask => stubConfirmedTask;
}

class _FakeAdaptationApi extends AdaptationApi {
  _FakeAdaptationApi({required Map<String, dynamic> proposal})
      : _proposal = proposal,
        super(ApiClient(bindSession: false));

  final Map<String, dynamic> _proposal;

  @override
  Future<Map<String, dynamic>> proposal(String id) async => _proposal;
}

class _FakePlanningApi extends PlanningApi {
  _FakePlanningApi() : super(client: ApiClient(bindSession: false));

  @override
  Future<PlanningDraftModel> createDraft({
    required String clientDraftId,
    required String rawInput,
    required String title,
    required String scope,
    required DateTime? deadline,
    String inputSource = 'text',
    JsonMap? availability,
    List<JsonMap>? calendarSelections,
  }) async {
    return PlanningDraftModel(
      draftId: 'draft-194',
      clientDraftId: clientDraftId,
      stage: 'needs_clarification',
      summary: {
        'title': title,
        'scope': '',
        'can_plan': true,
      },
      summaryRevision: 1,
      planningInputRevision: 1,
      inputSource: inputSource,
      rawInput: rawInput,
    );
  }

  @override
  Future<PlanningDraftModel> analyzeDraft(
    PlanningDraftModel draft, {
    String? message,
  }) async {
    return PlanningDraftModel(
      draftId: draft.draftId,
      clientDraftId: draft.clientDraftId,
      stage: 'ready_for_summary',
      summary: {
        ...draft.summary,
        'scope': '',
      },
      summaryRevision: draft.summaryRevision + 1,
      planningInputRevision: draft.planningInputRevision,
      inputSource: draft.inputSource,
      rawInput: draft.rawInput,
    );
  }

  @override
  Future<PlanningDraftModel> updateSummary({
    required PlanningDraftModel draft,
    required String title,
    required String scope,
    required DateTime? deadline,
    JsonMap? availability,
    bool clearAvailability = false,
    List<String>? extraRequirements,
    List<JsonMap>? calendarSelections,
  }) async {
    return PlanningDraftModel(
      draftId: draft.draftId,
      clientDraftId: draft.clientDraftId,
      stage: draft.stage,
      summary: {
        ...draft.summary,
        'title': title,
        'scope': scope,
      },
      summaryRevision: draft.summaryRevision + 1,
      planningInputRevision: draft.planningInputRevision,
      inputSource: draft.inputSource,
      rawInput: rawInput(draft),
    );
  }

  String? rawInput(PlanningDraftModel draft) => draft.rawInput;
}

class _FakeCalendarApi extends CalendarApi {
  _FakeCalendarApi(this._suggestionsResult)
      : super(client: ApiClient(bindSession: false));

  final CalendarFreeSlotSuggestionsResult _suggestionsResult;

  @override
  Future<CalendarFreeSlotSuggestionsResult> fetchFreeSlotSuggestionsWithStatus({
    required DateTime windowStart,
    required DateTime windowEnd,
    int minSlotMinutes = 30,
    int maxSuggestions = 12,
    List<({DateTime start, DateTime end})> confirmedBusy = const [],
  }) async =>
      _suggestionsResult;
}

class _StubApiClient extends ApiClient {
  _StubApiClient({this.taskPayload}) : super(bindSession: false);

  final Map<String, dynamic>? taskPayload;

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    if (path.startsWith('/tasks/') && taskPayload != null) {
      return taskPayload!;
    }
    return {'items': <Map<String, dynamic>>[]};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets(
      '#187 PlanLockedScreen falls back to candidate parts and concises verbose title',
      (tester) async {
    final now = DateTime.now().add(const Duration(hours: 2));
    final task = _StubTaskProvider(
      stubTitle: 'Viết báo cáo môn hệ điều hành',
      stubCandidate: PlanCandidateModel.fromJson({
        'candidate_id': 'cand-187',
        'draft_id': 'draft-187',
        'review_revision': 1,
        'source_summary_revision': 1,
        'source_planning_input_revision': 1,
        'stale': false,
        'feasibility': const {
          'status': 'feasible',
          'deficit_seconds': 0,
        },
        'source_revisions': const {'summary': 1},
        'steps': [
          {
            'client_step_key': 'step-1',
            'title': 'Lập dàn ý 3 mục',
            'expected_output': 'Khung đề mục',
            'order_index': 0,
            'estimated_base_seconds': 1800,
          },
        ],
        'sessions': [
          {
            'session_id': 'sess-187',
            'client_step_key': 'step-1',
            'scheduled_start': now.toUtc().toIso8601String(),
            'scheduled_end':
                now.add(const Duration(minutes: 30)).toUtc().toIso8601String(),
            'work_seconds': 1800,
            'rest_seconds': 0,
            'duration_seconds': 1800,
            'micro_task_text': 'Mở file nháp',
          },
        ],
      }),
      stubConfirmedTask: const TaskModel(
        taskId: 'task-187',
        title: 'Viết báo cáo môn hệ điều hành',
        steps: [],
        sessions: [],
      ),
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const PlanLockedScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Lập dàn ý 3 mục'), findsOneWidget);
    expect(
      TaskProvider.conciseDraftTitle(
        'Viết báo cáo môn hệ điều hành',
        'Mình cần viết báo cáo môn hệ điều hành, deadline tối mai nhé',
      ),
      'Viết báo cáo môn hệ điều hành',
    );
  });

  test('#188 condenseDoubleCheckInPrompt shortens double check-in text', () {
    const raw =
        'Phiên cuối đã xong, bạn cho biết đã hoàn thành bước hay công việc chưa. '
        'Tách riêng xác nhận kết quả phiên với đánh dấu hoàn thành toàn bộ công việc.';
    expect(
      VoicePlaybackService.condenseDoubleCheckInPrompt(raw),
      'Phiên cuối xong rồi. Bạn làm xong bước này chưa?',
    );

    const normal = 'Bạn đã hoàn thành phần mở bài chưa?';
    expect(VoicePlaybackService.condenseDoubleCheckInPrompt(normal), normal);
  });

  testWidgets(
      '#189 & #190 ScheduleComparisonScreen prioritizes target session and guards empty proposal',
      (tester) async {
    final targetSession = FocusSessionInfo(
      sessionId: 'sess-target',
      taskId: 'task-189',
      taskTitle: 'Ôn tập chương 5',
      stepTitle: 'Làm đề mẫu target',
      scheduledStart: DateTime(2099, 5, 10, 19, 0),
      scheduledEnd: DateTime(2099, 5, 10, 19, 30),
      workSeconds: 1800,
      restSeconds: 0,
      microTaskText: 'Mở đề mẫu',
      segments: const [],
    );

    final proposal = <String, dynamic>{
      'proposal_id': 'prop-189',
      'status': 'pending_review',
      'trigger_reason': 'user_reschedule',
      'target_task_id': 'task-189',
      'proposed_changes': {
        'sessions_to_move': [
          {
            'session_id': 'sess-other-1',
            'step_title': 'Việc khác 1',
            'old_start_at': '2099-05-10T09:00:00Z',
            'new_start_at': '2099-05-10T10:00:00Z',
            'new_end_at': '2099-05-10T10:30:00Z',
          },
          {
            'session_id': 'sess-other-2',
            'step_title': 'Việc khác 2',
            'old_start_at': '2099-05-10T11:00:00Z',
            'new_start_at': '2099-05-10T12:00:00Z',
            'new_end_at': '2099-05-10T12:30:00Z',
          },
          {
            'session_id': 'sess-other-3',
            'step_title': 'Việc khác 3',
            'old_start_at': '2099-05-10T13:00:00Z',
            'new_start_at': '2099-05-10T14:00:00Z',
            'new_end_at': '2099-05-10T14:30:00Z',
          },
          {
            'session_id': 'sess-target',
            'step_title': 'Làm đề mẫu target',
            'old_start_at': '2099-05-10T19:00:00Z',
            'new_start_at': '2099-05-10T21:00:00Z',
            'new_end_at': '2099-05-10T21:30:00Z',
          },
        ],
      },
    };

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'user_reschedule',
          taskId: 'task-189',
          session: targetSession,
          proposalId: 'prop-189',
          api: _FakeAdaptationApi(proposal: proposal),
          speaker: _SilentPlanSpeaker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Làm đề mẫu target'), findsOneWidget);

    final emptyProposal = <String, dynamic>{
      'proposal_id': 'prop-190',
      'proposal_revision': 1,
      'status': 'pending',
      'trigger_reason': 'unfinished',
      'feasibility': const {'status': 'feasible', 'confirmable': true},
      'proposed_changes': {
        'sessions_to_add': <dynamic>[],
        'sessions_to_move': <dynamic>[],
        'sessions_to_drop': <dynamic>[],
      },
    };

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: ScheduleComparisonScreen(
          reason: 'unfinished',
          proposalId: 'prop-190',
          api: _FakeAdaptationApi(proposal: emptyProposal),
          speaker: _SilentPlanSpeaker(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Không có thay đổi cần áp dụng'), findsOneWidget);
    expect(find.text('Giữ lịch hiện tại'), findsOneWidget);
    expect(find.text('Áp dụng lịch mới'), findsNothing);
  });

  test('#191 FocusProvider consumeMicroTaskElapsedReady triggers once',
      () async {
    final focus = FocusProvider(
      api: _StubApiClient(),
      repository: InMemoryRunRepository(),
    );
    addTearDown(focus.dispose);

    final start = DateTime.now().add(const Duration(minutes: 2));
    await focus.startSession(
      FocusSessionInfo(
        sessionId: 'sess-191',
        taskId: 'task-191',
        taskTitle: 'Ôn tập',
        stepTitle: 'Khởi động',
        scheduledStart: start,
        scheduledEnd: start.add(const Duration(minutes: 30)),
        workSeconds: 1800,
        restSeconds: 0,
        microTaskText: 'Mở vở',
        segments: const [],
      ),
    );
    focus.showMicroTask();
    focus.continueFromMicroTask();
    expect(focus.stage, FocusStage.microTask);
    expect(focus.consumeMicroTaskElapsedReady(), isFalse);
    focus.microTaskTimer.onElapsed?.call();
    expect(focus.stage, FocusStage.ready);
    expect(focus.consumeMicroTaskElapsedReady(), isTrue);
    expect(focus.consumeMicroTaskElapsedReady(), isFalse);
  });

  test('#192 humanizeFocusRunError translates technical start blockers naturally',
      () {
    final msg = humanizeFocusRunError(
      'Vi phạm khoảng cách tối thiểu 15 phút giữa các phiên',
      code: 'START_REQUIRES_REPLAN',
    );
    expect(msg, isNot(contains('15 phút')));
    expect(msg, isNot(contains('vi phạm')));
    expect(
      humanizeFocusRunError(
        'Bước trước đó chưa hoàn thành',
        code: 'START_REQUIRES_REPLAN',
      ),
      contains('Bước trước'),
    );
  });

  test(
      '#194 TaskProvider.prepareDraftAndAnalyze preserves user scope when backend returns empty',
      () async {
    final fakeApi = _FakePlanningApi();
    final task = TaskProvider(planningApi: fakeApi);
    addTearDown(task.dispose);

    task.setTitle('Làm đồ án');
    task.setScope('Hoàn thành phần cơ sở dữ liệu và API');

    await task.prepareDraftAndAnalyze();

    expect(task.scope, 'Hoàn thành phần cơ sở dữ liệu và API');
  });

  testWidgets(
      '#207 AvailabilityAdjustmentScreen shows reconnect button when calendar token expired',
      (tester) async {
    final fakeClient = _StubApiClient(
      taskPayload: <String, dynamic>{
        'task': {
          'task_id': 'task-207',
          'title': 'Ôn thi cuối kỳ',
          'deadline_at': '2099-07-10T22:00:00Z',
          'availability_slots': <dynamic>[],
        },
        'steps': <dynamic>[],
        'sessions': <dynamic>[],
      },
    );
    final fakeCalendar = _FakeCalendarApi(
      const CalendarFreeSlotSuggestionsResult(
        status: CalendarFreeSlotSuggestionsStatus.needsReconnect,
        message: 'Phiên Google Calendar đã hết hạn.',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: AvailabilityAdjustmentScreen(
          taskId: 'task-207',
          api: fakeClient,
          calendarApi: fakeCalendar,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('uf6-calendar-suggestions-reconnect')),
      findsOneWidget,
    );
    expect(find.text('Kết nối lại'), findsOneWidget);
  });
}

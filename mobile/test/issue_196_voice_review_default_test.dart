import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _reviewQuestion =
    'Bạn muốn giữ giờ rảnh hiện tại hay sửa thành 14:30–19:00?';
const _voiceInstruction = 'Đổi giờ rảnh thành 14 giờ 30 đến 19 giờ';

class _SilentSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> prefetch(String text) async {}
}

class _FakeMic extends PlanCommandListener {
  late void Function(String words, bool isFinal) onWords;

  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required void Function() onDone,
  }) async {
    this.onWords = onWords;
    return true;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {}
}

class _OfflineCalendar extends Fake implements CalendarApi {
  @override
  Future<List<CalendarConnection>> listConnections() async => const [];

  @override
  Future<JsonMap?> createPlanningContextForDraft({
    required String draftId,
    required int summaryRevision,
    required DateTime from,
    required DateTime to,
    bool useManualAvailability = false,
  }) async =>
      null;
}

class _RecordedRequest {
  _RecordedRequest(this.method, this.path, this.body);
  final String method;
  final String path;
  final JsonMap? body;
}

class _Issue196PlanningApi extends Fake implements PlanningApi {
  _Issue196PlanningApi({
    required this.deadline,
    required this.oldStart,
    required this.oldEnd,
    required this.newStart,
    required this.newEnd,
  });

  final DateTime deadline;
  final DateTime oldStart;
  final DateTime oldEnd;
  final DateTime newStart;
  final DateTime newEnd;

  final List<_RecordedRequest> requests = [];
  int _rev = 1;

  String _vnDate(DateTime utc) {
    final vn = utc.toUtc().add(const Duration(hours: 7));
    return '${vn.year}-${vn.month.toString().padLeft(2, '0')}-${vn.day.toString().padLeft(2, '0')}';
  }

  String _vnHm(DateTime utc) {
    final vn = utc.toUtc().add(const Duration(hours: 7));
    return '${vn.hour.toString().padLeft(2, '0')}:${vn.minute.toString().padLeft(2, '0')}';
  }

  JsonMap _availMap(DateTime start, DateTime end) => {
        'timezone': 'Asia/Ho_Chi_Minh',
        'weekly_rules': const <JsonMap>[],
        'date_overrides': [
          {
            'date': _vnDate(start),
            'intervals': [
              {'start_local': _vnHm(start), 'end_local': _vnHm(end)},
            ],
          },
        ],
      };

  PlanningDraftModel buildDraft({
    required DateTime start,
    required DateTime end,
    required bool canPlan,
    required List<JsonMap> issues,
  }) =>
      PlanningDraftModel(
        draftId: 'draft-196',
        stage: 'collecting',
        inputSource: 'voice',
        rawInput: 'Ôn bài',
        summaryRevision: _rev,
        planningInputRevision: _rev,
        summary: {
          'title': 'Ôn bài',
          'scope': '10 bài',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': deadline.toUtc().toIso8601String(),
          },
          'availability': _availMap(start, end),
          'can_plan': canPlan,
          'clarification_issues': issues,
        },
      );

  @override
  Future<JsonMap> confirmSummary(PlanningDraftModel draft) async => {};

  @override
  Future<PlanCandidateModel> createCandidate(
    PlanningDraftModel draft, {
    JsonMap? calendarContextRef,
    String? stepProposal,
  }) async =>
      PlanCandidateModel.fromJson({
        'candidate_id': 'cand-196',
        'review_revision': 1,
        'stale': false,
        'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
        'steps': [
          {
            'client_step_key': 's1',
            'title': 'Ôn bài',
            'estimated_base_seconds': 1500,
          },
        ],
        'sessions': [
          {
            'client_step_key': 's1',
            'scheduled_start': oldStart.toUtc().toIso8601String(),
            'scheduled_end': oldStart
                .toUtc()
                .add(const Duration(minutes: 25))
                .toIso8601String(),
            'work_seconds': 1500,
            'rest_seconds': 0,
          },
        ],
      });

  @override
  Future<PlanningDraftModel> analyzeDraft(
    PlanningDraftModel draft, {
    String? message,
  }) async {
    requests.add(_RecordedRequest(
      'POST',
      '/drafts/${draft.draftId}/analyze',
      {'message': message},
    ));
    _rev++;
    if (message == 'đồng ý dùng đề xuất') {
      return buildDraft(
        start: newStart,
        end: newEnd,
        canPlan: true,
        issues: const [],
      );
    }
    return buildDraft(
      start: oldStart,
      end: oldEnd,
      canPlan: false,
      issues: const [
        {
          'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
          'field_path': 'availability',
          'blocking': true,
          'question': _reviewQuestion,
        },
      ],
    );
  }

  @override
  Future<PlanningDraftModel> updateSummary({
    required PlanningDraftModel draft,
    required String title,
    required String scope,
    required DateTime? deadline,
    JsonMap? availability,
    List<JsonMap>? calendarSelections,
    bool clearAvailability = false,
    List<String>? extraRequirements,
  }) async {
    requests.add(_RecordedRequest(
      'PATCH',
      '/drafts/${draft.draftId}',
      {
        'changes': {
          'summary': {
            if (availability != null) 'availability': availability,
          },
        },
      },
    ));
    _rev++;
    return buildDraft(
      start: oldStart,
      end: oldEnd,
      canPlan: true,
      issues: const [],
    );
  }
}

void main() {
  setUp(() {
    TaskSummaryScreen.debugResetRecap();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  ({
    _Issue196PlanningApi api,
    TaskProvider task,
    DateTime oldStart,
    DateTime oldEnd,
    DateTime newStart,
    DateTime newEnd,
  }) createFixture() {
    final now = DateTime.now().toUtc();
    final vn = now.add(const Duration(hours: 7));
    final tomorrow = DateTime.utc(vn.year, vn.month, vn.day + 1);
    final oldStart = tomorrow.add(const Duration(hours: 9 - 7));
    final oldEnd = tomorrow.add(const Duration(hours: 11 - 7));
    final newStart = tomorrow.add(const Duration(hours: 14 - 7, minutes: 30));
    final newEnd = tomorrow.add(const Duration(hours: 19 - 7));
    final deadline = tomorrow.add(const Duration(days: 2, hours: 22 - 7));
    final api = _Issue196PlanningApi(
      deadline: deadline,
      oldStart: oldStart,
      oldEnd: oldEnd,
      newStart: newStart,
      newEnd: newEnd,
    );
    final task = TaskProvider(
      planningApi: api,
      calendarApi: _OfflineCalendar(),
    );
    return (
      api: api,
      task: task,
      oldStart: oldStart,
      oldEnd: oldEnd,
      newStart: newStart,
      newEnd: newEnd,
    );
  }

  testWidgets(
      'UF2 voice revision pre-selects "Dùng đề xuất mới" first with Semantics(selected: true)',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    final speaker = _SilentSpeaker();
    CandidateReviewScreen.debugDefaultSpeaker = speaker;
    addTearDown(() => CandidateReviewScreen.debugDefaultSpeaker = null);

    await fx.task.openServerDraft(fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: true,
      issues: const [],
    ));
    await fx.task.generateCandidateOnBackend(useManualAvailability: true);

    final mic = _FakeMic();
    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CandidateReviewScreen(
            speaker: speaker,
            listener: mic,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
    await tester.pump();
    mic.onWords(_voiceInstruction, true);
    await tester.pumpAndSettle();

    expect(find.byType(TaskSummaryScreen), findsOneWidget);

    final useProposedFinder =
        find.byKey(const ValueKey('review-use-proposed-button'));
    final keepCurrentFinder =
        find.byKey(const ValueKey('review-keep-current-button'));
    expect(useProposedFinder, findsOneWidget);
    expect(keepCurrentFinder, findsOneWidget);
    expect(
      find.widgetWithText(FilledButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(OutlinedButton, 'Giữ giờ rảnh hiện tại'),
      findsOneWidget,
    );

    final useProposedPos = tester.getTopLeft(useProposedFinder);
    final keepCurrentPos = tester.getTopLeft(keepCurrentFinder);
    expect(useProposedPos.dx, lessThan(keepCurrentPos.dx));

    final useSemanticsWidget = tester.widget<Semantics>(
      find.ancestor(
        of: useProposedFinder,
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.selected != null,
        ),
      ).first,
    );
    final keepSemanticsWidget = tester.widget<Semantics>(
      find.ancestor(
        of: keepCurrentFinder,
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.selected != null,
        ),
      ).first,
    );
    expect(useSemanticsWidget.properties.selected, isTrue);
    expect(keepSemanticsWidget.properties.selected, isFalse);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Tapping "Gửi xác nhận" without tapping choices applies "đồng ý dùng đề xuất" by default',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    await fx.task.openServerDraft(fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: false,
      issues: const [
        {
          'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
          'field_path': 'availability',
          'blocking': true,
          'question': _reviewQuestion,
        },
      ],
    ));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
            returnToReview: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.pumpAndSettle();

    final postRequests =
        fx.api.requests.where((r) => r.method == 'POST').toList();
    expect(postRequests, hasLength(1));
    expect(postRequests.single.body?['message'], 'đồng ý dùng đề xuất');
    expect(fx.task.canPlan, isTrue);
    expect(fx.task.availabilitySummary, contains('14:30–19:00'));
    expect(find.widgetWithText(PrimaryCta, 'Tạo phương án'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Voice confirm ("ok") on TaskSummaryScreen during availability review applies "đồng ý dùng đề xuất"',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    await fx.task.openServerDraft(fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: false,
      issues: const [
        {
          'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
          'field_path': 'availability',
          'blocking': true,
          'question': _reviewQuestion,
        },
      ],
    ));

    final mic = _FakeMic();
    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            listener: mic,
            scheduledSessions: const [],
            returnToReview: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('summary-voice-command')));
    await tester.pump();
    mic.onWords('ok', true);
    await tester.pumpAndSettle();

    final postRequests =
        fx.api.requests.where((r) => r.method == 'POST').toList();
    expect(postRequests, hasLength(1));
    expect(postRequests.single.body?['message'], 'đồng ý dùng đề xuất');
    expect(fx.task.canPlan, isTrue);
    expect(fx.task.availabilitySummary, contains('14:30–19:00'));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Tapping "Giữ giờ rảnh hiện tại" explicitly keeps current availability via PATCH',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    await fx.task.openServerDraft(fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: false,
      issues: const [
        {
          'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
          'field_path': 'availability',
          'blocking': true,
          'question': _reviewQuestion,
        },
      ],
    ));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
            returnToReview: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(
      find.byKey(const ValueKey('review-keep-current-button')),
    );
    await tester.tap(find.byKey(const ValueKey('review-keep-current-button')));
    await tester.pumpAndSettle();

    expect(fx.api.requests, hasLength(1));
    expect(fx.api.requests.single.method, 'PATCH');
    expect(fx.task.canPlan, isTrue);
    expect(fx.task.availabilitySummary, contains('09:00–11:00'));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'AI_FALLBACK_REVIEW_REQUIRED keeps "Giữ hiện tại" neutral and does not auto-apply proposal',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    await fx.task.openServerDraft(fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: false,
      issues: const [
        {
          'code': 'AI_FALLBACK_REVIEW_REQUIRED',
          'field_path': 'scope',
          'blocking': true,
          'question': 'Bạn muốn giữ phạm vi hiện tại hay cập nhật lại?',
        },
      ],
    ));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.widgetWithText(OutlinedButton, 'Giữ hiện tại'), findsOneWidget);
    expect(find.text('Dùng đề xuất mới'), findsNothing);

    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.pumpAndSettle();

    expect(fx.api.requests, isEmpty);
    expect(
      find.text('Nhập ngắn gọn hoặc chọn 1 gợi ý ở trên nhé.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'AI_TIME_REVIEW_REQUIRED with conciseDraftTitle-shortened title still auto-applies default proposed choice',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    const longRawTitle =
        'Ôn bài và chuẩn bị 10 trang tài liệu thuyết trình dự án vào chiều thứ năm trước hạn chót ngày kia nhé';
    final draftWithLongTitle = PlanningDraftModel(
      draftId: 'draft-196-concise',
      stage: 'collecting',
      inputSource: 'voice',
      rawInput: longRawTitle,
      summaryRevision: 2,
      planningInputRevision: 2,
      summary: {
        'title': longRawTitle,
        'scope': '10 bài',
        'time_constraint': {
          'kind': 'deadline',
          'deadline_at': fx.newEnd.toUtc().toIso8601String(),
        },
        'availability': fx.api._availMap(fx.oldStart, fx.oldEnd),
        'can_plan': false,
        'clarification_issues': const [
          {
            'code': 'AI_TIME_REVIEW_REQUIRED',
            'field_path': 'time_constraint',
            'blocking': true,
            'question':
                'Bạn muốn giữ hạn chót hiện tại hay sửa thành ngày kia, 18:00?',
          },
        ],
      },
    );

    await fx.task.openServerDraft(draftWithLongTitle);
    expect(fx.task.title.trim(), isNot(longRawTitle));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
            returnToReview: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final useProposedFinder =
        find.byKey(const ValueKey('review-use-proposed-button'));
    expect(
      find.widgetWithText(FilledButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );
    final useSemantics = tester.widget<Semantics>(
      find.ancestor(
        of: useProposedFinder,
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.selected != null,
        ),
      ).first,
    );
    expect(useSemantics.properties.selected, isTrue);

    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.pumpAndSettle();

    final postRequests =
        fx.api.requests.where((r) => r.method == 'POST').toList();
    expect(postRequests, hasLength(1));
    expect(postRequests.single.body?['message'], 'đồng ý dùng đề xuất');
    expect(fx.task.canPlan, isTrue);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Returning via pop to existing TaskSummaryScreen after deadline change keeps default proposed choice active',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final fx = createFixture();
    addTearDown(fx.task.dispose);

    final initialDraft = fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: true,
      issues: const [],
    );
    await fx.task.openServerDraft(initialDraft);

    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          navigatorKey: navKey,
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    navKey.currentState!.push(MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('Review placeholder')),
    ));
    await tester.pumpAndSettle();

    final updatedDeadline = fx.newEnd.add(const Duration(hours: 6));
    await fx.task.openServerDraft(
      PlanningDraftModel(
        draftId: initialDraft.draftId,
        stage: 'collecting',
        inputSource: 'voice',
        rawInput: 'Ôn bài',
        summaryRevision: initialDraft.summaryRevision + 1,
        planningInputRevision: initialDraft.planningInputRevision + 1,
        summary: {
          'title': 'Ôn bài',
          'scope': '10 bài',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': updatedDeadline.toUtc().toIso8601String(),
          },
          'availability': fx.api._availMap(fx.oldStart, fx.oldEnd),
          'can_plan': false,
          'clarification_issues': const [
            {
              'code': 'AI_TIME_REVIEW_REQUIRED',
              'field_path': 'time_constraint',
              'blocking': true,
              'question':
                  'Bạn muốn giữ thời gian cũ hay sửa theo đề xuất mới?',
            },
          ],
        },
      ),
    );
    navKey.currentState!.pop();
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(FilledButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );

    await tester.ensureVisible(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.tap(find.widgetWithText(PrimaryCta, 'Gửi xác nhận'));
    await tester.pumpAndSettle();

    final postRequests =
        fx.api.requests.where((r) => r.method == 'POST').toList();
    expect(postRequests, hasLength(1));
    expect(postRequests.single.body?['message'], 'đồng ý dùng đề xuất');
    expect(fx.task.canPlan, isTrue);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Does not render ticked FilledButton when form has changes, text is typed, or non-review blockers exist',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 1. Typing text unticks "Dùng đề xuất mới"; clearing re-ticks it.
    final fx = createFixture();
    addTearDown(fx.task.dispose);
    await fx.task.openServerDraft(fx.api.buildDraft(
      start: fx.oldStart,
      end: fx.oldEnd,
      canPlan: false,
      issues: const [
        {
          'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
          'field_path': 'availability',
          'blocking': true,
          'question': _reviewQuestion,
        },
      ],
    ));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fx.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(FilledButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );

    await tester.enterText(
      find.widgetWithText(TextField, 'Hoặc nhập giờ/giá trị mới'),
      '18:00-20:00',
    );
    await tester.pump();
    expect(
      find.widgetWithText(OutlinedButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(FilledButton, 'Dùng đề xuất mới'),
      findsNothing,
    );

    await tester.enterText(
      find.widgetWithText(TextField, 'Hoặc nhập giờ/giá trị mới'),
      '',
    );
    await tester.pump();
    expect(
      find.widgetWithText(FilledButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );

    // 2. Local deadline edit switches to unticked OutlinedButton.
    fx.task.setDeadline(fx.newEnd.add(const Duration(hours: 2)));
    await tester.pump();
    expect(
      find.widgetWithText(OutlinedButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );

    // 3. Mixed blockers (MISSING_AVAILABILITY + AI_AVAILABILITY_REVIEW_REQUIRED)
    // stays unticked OutlinedButton with Semantics(selected: false).
    final fxMixed = createFixture();
    addTearDown(fxMixed.task.dispose);
    await fxMixed.task.openServerDraft(
      PlanningDraftModel(
        draftId: 'draft-196-mixed',
        stage: 'collecting',
        inputSource: 'text',
        rawInput: 'Ôn bài',
        summaryRevision: 1,
        planningInputRevision: 1,
        summary: {
          'title': 'Ôn bài',
          'scope': '10 bài',
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': fxMixed.newEnd.toUtc().toIso8601String(),
          },
          'can_plan': false,
          'clarification_issues': const [
            {
              'code': 'MISSING_AVAILABILITY',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh vào khung giờ nào?',
            },
            {
              'code': 'AI_AVAILABILITY_REVIEW_REQUIRED',
              'field_path': 'availability_ref',
              'blocking': true,
              'question': _reviewQuestion,
            },
          ],
        },
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: fxMixed.task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: TaskSummaryScreen(
            speaker: _SilentSpeaker(),
            scheduledSessions: const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(OutlinedButton, 'Dùng đề xuất mới'),
      findsOneWidget,
    );
    final mixedSemantics = tester.widget<Semantics>(
      find.ancestor(
        of: find.byKey(const ValueKey('review-use-proposed-button')),
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.selected != null,
        ),
      ).first,
    );
    expect(mixedSemantics.properties.selected, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}

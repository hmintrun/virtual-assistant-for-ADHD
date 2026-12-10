import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';

class _Issue83SummaryTask extends TaskProvider {
  _Issue83SummaryTask({
    required PlanningDraftModel draft,
    String title = 'Hoàn thành báo cáo',
    String scope = '',
    DateTime? deadline,
    List<AvailabilitySlot> slots = const [],
    bool hasWeeklyOrRefAvailability = false,
    bool conflict = false,
  })  : _draftModel = draft,
        _titleText = title,
        _scopeText = scope,
        _deadlineValue = deadline,
        _slots = List<AvailabilitySlot>.of(slots),
        _hasWeeklyOrRef = hasWeeklyOrRefAvailability,
        _conflict = conflict;

  final PlanningDraftModel _draftModel;
  String _titleText;
  String _scopeText;
  DateTime? _deadlineValue;
  final List<AvailabilitySlot> _slots;
  final bool _hasWeeklyOrRef;
  final bool _conflict;
  bool _availModified = false;

  @override
  PlanningDraftModel? get draft => _draftModel;

  @override
  bool get canPlan => _draftModel.canPlan;

  @override
  bool get isApiBusy => false;

  @override
  bool get hasConflict => _conflict;

  @override
  String get title => _titleText;

  @override
  void setSummaryTitle(String value) {
    _titleText = value;
    notifyListeners();
  }

  @override
  String get scope => _scopeText;

  @override
  void setScope(String value) {
    _scopeText = value;
    notifyListeners();
  }

  @override
  DateTime? get deadline => _deadlineValue;

  @override
  void setDeadline(DateTime? value) {
    _deadlineValue = value;
    notifyListeners();
  }

  @override
  List<AvailabilitySlot> get editableAvailabilitySlots =>
      List<AvailabilitySlot>.unmodifiable(_slots);

  @override
  bool get hasAvailability => _slots.isNotEmpty || _hasWeeklyOrRef;

  @override
  AvailabilitySlot? get availability =>
      _availModified ? _slots.firstOrNull : null;

  @override
  void addAvailabilitySlot(AvailabilitySlot value) {
    _slots.add(value);
    _slots.sort((a, b) => a.start.compareTo(b.start));
    _availModified = true;
    notifyListeners();
  }
}

class _FakeSpeaker implements PlanSpeaker {
  final List<String> spoken = [];

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> stop() async {}
}

class _FakeListener implements PlanCommandListener {
  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async =>
      true;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

PlanningDraftModel _makeDraft({
  required List<JsonMap> issues,
  String title = 'Hoàn thành báo cáo',
  String scope = '',
  bool canPlan = false,
  int summaryRevision = 1,
}) =>
    PlanningDraftModel(
      draftId: 'draft-issue83',
      stage: 'summary',
      summary: {
        'title': title,
        'scope': scope,
        'can_plan': canPlan,
        'clarification_issues': issues,
      },
      summaryRevision: summaryRevision,
      planningInputRevision: 1,
      inputSource: 'text',
    );

Future<void> _pumpSummary(
  WidgetTester tester,
  TaskProvider task, {
  PlanSpeaker? speaker,
  Size size = const Size(430, 1200),
  double textScale = 1.0,
  bool isDark = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  TaskSummaryScreen.debugResetRecap();
  await tester.pumpWidget(
    ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: isDark),
        home: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: TaskSummaryScreen(
            speaker: speaker ?? _FakeSpeaker(),
            listener: _FakeListener(),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    TaskSummaryScreen.debugResetRecap();
    TaskSummaryScreen.debugClearUnsentClarifications();
  });

  group('Issue #83 — buildSummaryClarificationPlan unit checks', () {
    test('deduplicates field-specific + catch-all AI_CLARIFICATION and normalizes punctuation/case/whitespace', () {
      final plan = buildSummaryClarificationPlan(
        const [
          {
            'code': 'MISSING_SCOPE',
            'field_path': 'scope',
            'blocking': true,
            'question': 'Phạm vi công việc là gì?',
          },
          {
            'code': 'AI_CLARIFICATION',
            'field_path': '',
            'blocking': true,
            'question': '  phạm vi   công việc là gì  ',
          },
          {
            'code': 'AI_TIME_INCOMPLETE',
            'field_path': 'time_constraint',
            'blocking': true,
            'question': 'Hạn chót cụ thể là mấy giờ?',
          },
          {
            'code': 'MISSING_TIME_CONSTRAINT',
            'field_path': 'time_constraint',
            'blocking': true,
            'question': 'Hạn chót là khi nào?',
          },
          {
            'code': 'AI_CLARIFICATION',
            'field_path': 'summary',
            'blocking': true,
            'question': 'Phạm vi công việc là gì? Hạn chót cụ thể là mấy giờ? Bạn muốn ưu tiên phần nào trước?',
          },
        ],
        hasScope: false,
        hasAvailability: true,
        hasDeadline: false,
      );

      expect(plan.missingByField, {
        'scope': 'Phạm vi công việc là gì?',
        'time_constraint': 'Hạn chót cụ thể là mấy giờ?',
      });
      expect(plan.missingQuestions, [
        'Phạm vi công việc là gì?',
        'Hạn chót cụ thể là mấy giờ?',
      ]);
      expect(plan.otherQuestions, ['Bạn muốn ưu tiên phần nào trước?']);
    });

    test('suppresses questions for fields already filled on the form while keeping review/conflict issues', () {
      final plan = buildSummaryClarificationPlan(
        const [
          {
            'code': 'MISSING_SCOPE',
            'field_path': 'scope',
            'blocking': true,
            'question': 'Phạm vi công việc là gì?',
          },
          {
            'code': 'MISSING_AVAILABILITY',
            'field_path': 'availability',
            'blocking': true,
            'question': 'Bạn rảnh vào khung giờ nào?',
          },
          {
            'code': 'AI_CLARIFICATION',
            'field_path': '',
            'blocking': true,
            'question': 'Phạm vi là gì? Bạn rảnh lúc nào? Hạn chót là khi nào?',
          },
          {
            'code': 'CONFLICTS_WITH_BUSY_EVENT',
            'field_path': 'availability',
            'blocking': true,
            'question': 'Khung giờ rảnh trùng lịch họp 09:00–10:00.',
          },
        ],
        hasScope: true,
        hasAvailability: true,
        hasDeadline: false,
      );

      expect(plan.missingByField, {'time_constraint': 'Hạn chót là khi nào?'});
      expect(plan.conflictQuestions, [
        'Khung giờ rảnh trùng lịch họp 09:00–10:00.',
      ]);
      expect(plan.otherQuestions, isEmpty);
      expect(plan.spokenQuestions, [
        'Khung giờ rảnh trùng lịch họp 09:00–10:00.',
      ]);
    });
  });

  group('Issue #83 — PlanVoiceSummary.draftRecap conciseness & zero double-mention', () {
    final now = DateTime(2026, 12, 9, 20);

    test('does not repeat missing scope/availability/deadline already spoken in "Bạn còn thiếu..."', () {
      final recap = PlanVoiceSummary.draftRecap(
        title: 'Làm bài tập',
        scope: '',
        deadline: null,
        hasAvailability: false,
        reviewQuestions: const [
          'Phạm vi công việc là gì?',
          'Bạn rảnh vào khung giờ nào?',
          'Hạn chót là khi nào?',
          '  hạn chót là khi nào ',
        ],
        now: now,
      );

      expect(recap, contains('Bạn còn thiếu phạm vi, giờ rảnh và hạn chót.'));
      expect(recap, isNot(contains('Phạm vi công việc là gì?')));
      expect(recap, isNot(contains('Bạn rảnh vào khung giờ nào?')));
      expect(recap, isNot(contains('Hạn chót là khi nào?')));
    });

    test('deduplicates punctuation/case variants and preserves genuine conflict & review points', () {
      final recap = PlanVoiceSummary.draftRecap(
        title: 'Làm báo cáo',
        scope: '5 trang',
        deadline: DateTime(2026, 12, 10, 21),
        hasAvailability: true,
        reviewQuestions: const [
          'Khung giờ rảnh vượt quá hạn chót.',
          '  khung giờ rảnh vượt quá hạn chót ',
          'Bạn muốn giữ giờ rảnh hiện tại hay sửa lại?',
        ],
        now: now,
      );

      expect(
        'Khung giờ rảnh vượt quá hạn chót.'.allMatches(recap).length,
        1,
      );
      expect(
        recap,
        contains('Bạn muốn giữ giờ rảnh hiện tại hay sửa lại?'),
      );
    });
  });

  group('Issue #83 — TaskSummaryScreen & TimeConflictScreen UI tests', () {
    testWidgets('duplicate blocking clarification_issues are rendered once and spoken once', (tester) async {
      final speaker = _FakeSpeaker();
      final task = _Issue83SummaryTask(
        draft: _makeDraft(
          scope: '4 trang',
          issues: const [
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
              'question': 'Bạn muốn giữ giờ rảnh hiện tại hay cập nhật lại?',
            },
            {
              'code': 'AI_CLARIFICATION',
              'field_path': 'availability',
              'blocking': true,
              'question': '  bạn muốn giữ giờ rảnh hiện tại hay cập nhật lại  ',
            },
          ],
        ),
        scope: '4 trang',
        deadline: DateTime(2026, 12, 20, 21),
        hasWeeklyOrRefAvailability: true,
      );
      addTearDown(task.dispose);

      await _pumpSummary(tester, task, speaker: speaker);

      expect(find.text('Bạn rảnh vào khung giờ nào?'), findsNothing);
      expect(
        find.text('Bạn muốn giữ giờ rảnh hiện tại hay cập nhật lại?'),
        findsOneWidget,
      );
      expect(speaker.spoken, hasLength(1));
      expect(
        'Bạn muốn giữ giờ rảnh hiện tại hay cập nhật lại?'
            .allMatches(speaker.spoken.single)
            .length,
        1,
      );
    });

    testWidgets('3 missing fields shown together in one view and inline edits clear resolved prompts immediately', (tester) async {
      final speaker = _FakeSpeaker();
      final task = _Issue83SummaryTask(
        title: 'Ôn tập môn Toán',
        draft: _makeDraft(
          title: 'Ôn tập môn Toán',
          issues: const [
            {
              'code': 'MISSING_SCOPE',
              'field_path': 'scope',
              'blocking': true,
              'question': 'Phạm vi ôn tập là bao nhiêu chương?',
            },
            {
              'code': 'MISSING_AVAILABILITY',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh vào khung giờ nào?',
            },
            {
              'code': 'MISSING_TIME_CONSTRAINT',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': 'Hạn chót hoàn thành là khi nào?',
            },
            {
              'code': 'AI_CLARIFICATION',
              'field_path': '',
              'blocking': true,
              'question': 'Phạm vi ôn tập là bao nhiêu chương? Bạn rảnh vào khung giờ nào? Hạn chót hoàn thành là khi nào?',
            },
          ],
        ),
      );
      addTearDown(task.dispose);

      await _pumpSummary(tester, task, speaker: speaker);

      // All 3 missing fields visible together in ONE view, no duplicates, no auto-guessed values.
      expect(find.byKey(const ValueKey('summary-field-hint-scope')), findsOneWidget);
      expect(find.byKey(const ValueKey('summary-field-hint-availability')), findsOneWidget);
      expect(find.byKey(const ValueKey('summary-field-hint-time_constraint')), findsOneWidget);
      expect(find.text('Phạm vi ôn tập là bao nhiêu chương?'), findsOneWidget);
      expect(find.text('Bạn rảnh vào khung giờ nào?'), findsOneWidget);
      expect(find.text('Hạn chót hoàn thành là khi nào?'), findsOneWidget);

      // Voice recap summarizes the 3 missing items once without repeating individual questions.
      expect(speaker.spoken, hasLength(1));
      expect(
        speaker.spoken.single,
        contains('Bạn còn thiếu phạm vi, giờ rảnh và hạn chót.'),
      );
      expect(
        speaker.spoken.single,
        isNot(contains('Phạm vi ôn tập là bao nhiêu chương?')),
      );

      // Fill Scope inline -> scope prompt clears immediately, others remain.
      await tester.enterText(
        find.widgetWithText(TextField, 'VD: 5 trang Word'),
        'Chương 1 và 2',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('summary-field-hint-scope')), findsNothing);
      expect(find.byKey(const ValueKey('summary-field-hint-availability')), findsOneWidget);
      expect(find.byKey(const ValueKey('summary-field-hint-time_constraint')), findsOneWidget);

      // Fill Availability inline -> availability prompt clears immediately.
      final tomorrow = DateTime.now().add(const Duration(days: 1));
      task.addAvailabilitySlot(
        AvailabilitySlot(
          start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 19),
          end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('summary-field-hint-availability')), findsNothing);
      expect(find.byKey(const ValueKey('summary-field-hint-time_constraint')), findsOneWidget);

      // Fill Deadline inline -> deadline prompt clears immediately.
      task.setDeadline(
        DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 23),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('summary-field-hint-time_constraint')), findsNothing);
    });

    testWidgets('1 missing field (deadline only) does not re-ask already-provided scope or availability', (tester) async {
      final speaker = _FakeSpeaker();
      final tomorrow = DateTime.now().add(const Duration(days: 1));
      final task = _Issue83SummaryTask(
        title: 'Viết báo cáo',
        scope: '5 trang Word',
        slots: [
          AvailabilitySlot(
            start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 20),
            end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 22),
          ),
        ],
        draft: _makeDraft(
          title: 'Viết báo cáo',
          scope: '5 trang Word',
          issues: const [
            {
              'code': 'MISSING_SCOPE',
              'field_path': 'scope',
              'blocking': true,
              'question': 'Phạm vi công việc là gì?',
            },
            {
              'code': 'MISSING_AVAILABILITY',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Bạn rảnh vào khung giờ nào?',
            },
            {
              'code': 'MISSING_TIME_CONSTRAINT',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': 'Hạn chót là khi nào?',
            },
          ],
        ),
      );
      addTearDown(task.dispose);

      await _pumpSummary(tester, task, speaker: speaker);

      expect(find.byKey(const ValueKey('summary-field-hint-scope')), findsNothing);
      expect(find.byKey(const ValueKey('summary-field-hint-availability')), findsNothing);
      expect(find.byKey(const ValueKey('summary-field-hint-time_constraint')), findsOneWidget);
      expect(find.text('Hạn chót là khi nào?'), findsOneWidget);
      expect(speaker.spoken.single, contains('Bạn còn thiếu hạn chót.'));
      expect(speaker.spoken.single, isNot(contains('phạm vi và')));
    });

    testWidgets('blocking conflicts appear concisely without duplicates on TaskSummaryScreen and TimeConflictScreen', (tester) async {
      final speaker = _FakeSpeaker();
      final tomorrow = DateTime.now().add(const Duration(days: 1));
      final task = _Issue83SummaryTask(
        title: 'Soạn slide',
        scope: '10 slide',
        deadline: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 18),
        slots: [
          AvailabilitySlot(
            start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 19),
            end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21),
          ),
        ],
        conflict: true,
        draft: _makeDraft(
          title: 'Soạn slide',
          scope: '10 slide',
          issues: const [
            {
              'code': 'AVAILABILITY_OUTSIDE_TIME_CONSTRAINT',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Khung giờ rảnh nằm sau hạn chót 18:00.',
            },
            {
              'code': 'AI_CONFLICT',
              'field_path': 'time_constraint',
              'blocking': true,
              'question': '  khung giờ rảnh nằm sau hạn chót 18 00  ',
            },
            {
              'code': 'CONFLICTS_WITH_BUSY_EVENT',
              'field_path': 'availability',
              'blocking': true,
              'question': 'Giờ rảnh trùng lịch họp nhóm.',
            },
          ],
        ),
      );
      addTearDown(task.dispose);

      await _pumpSummary(tester, task, speaker: speaker);

      expect(find.byKey(const ValueKey('summary-conflict-card')), findsOneWidget);
      expect(find.text('Khung giờ rảnh nằm sau hạn chót 18:00.'), findsOneWidget);
      expect(find.text('Giờ rảnh trùng lịch họp nhóm.'), findsOneWidget);
      expect(
        find.text('  khung giờ rảnh nằm sau hạn chót 18 00  '),
        findsNothing,
      );
      expect(
        'Khung giờ rảnh nằm sau hạn chót 18:00.'
            .allMatches(speaker.spoken.single)
            .length,
        1,
      );

      await tester.ensureVisible(find.text('Điều chỉnh thời gian'));
      await tester.tap(find.text('Điều chỉnh thời gian'));
      await tester.pumpAndSettle();

      expect(find.byType(TimeConflictScreen), findsOneWidget);
      expect(
        find.text(
          'Khung giờ rảnh nằm sau hạn chót 18:00.\nGiờ rảnh trùng lịch họp nhóm.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders cleanly at 320x640 @ 1.3x in Light and Dark mode without overflow', (tester) async {
      for (final isDark in [false, true]) {
        final task = _Issue83SummaryTask(
          title: 'Ôn tập kiểm tra học kỳ môn Giải tích nâng cao',
          conflict: true,
          draft: _makeDraft(
            title: 'Ôn tập kiểm tra học kỳ môn Giải tích nâng cao',
            issues: const [
              {
                'code': 'MISSING_SCOPE',
                'field_path': 'scope',
                'blocking': true,
                'question': 'Bạn cần ôn bao nhiêu chương?',
              },
              {
                'code': 'MISSING_AVAILABILITY',
                'field_path': 'availability',
                'blocking': true,
                'question': 'Bạn rảnh vào khung giờ nào?',
              },
              {
                'code': 'MISSING_TIME_CONSTRAINT',
                'field_path': 'time_constraint',
                'blocking': true,
                'question': 'Hạn chót ôn xong là khi nào?',
              },
              {
                'code': 'AI_CONFLICT',
                'field_path': 'time_constraint',
                'blocking': true,
                'question': 'Khung giờ rảnh đang vượt quá hạn chót.',
              },
            ],
          ),
        );
        await _pumpSummary(
          tester,
          task,
          size: const Size(320, 640),
          textScale: 1.3,
          isDark: isDark,
        );
        expect(tester.takeException(), isNull);
        task.dispose();
      }
    });
  });
}

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/settings_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/auth_service.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_habitat_banner.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:proplan_va/widgets/streak_widgets.dart';

class _UxSummaryTask extends TaskProvider {
  _UxSummaryTask(this._testDraft, {List<AvailabilitySlot>? slots})
      : _slots = List<AvailabilitySlot>.of(slots ?? const []);

  final PlanningDraftModel _testDraft;
  final List<AvailabilitySlot> _slots;
  bool _availChanged = false;
  String _localScope = '';
  DateTime? _localDeadline;

  @override
  PlanningDraftModel? get draft => _testDraft;

  @override
  bool get canPlan => _testDraft.canPlan;

  @override
  bool get isApiBusy => false;

  @override
  String get title => 'Ôn tập kiểm tra giữa kỳ';

  @override
  String get scope => _localScope;

  @override
  void setScope(String value) {
    _localScope = value;
    notifyListeners();
  }

  @override
  DateTime? get deadline => _localDeadline;

  @override
  void setDeadline(DateTime? value) {
    _localDeadline = value;
    notifyListeners();
  }

  @override
  List<AvailabilitySlot> get editableAvailabilitySlots =>
      List<AvailabilitySlot>.unmodifiable(_slots);

  @override
  bool get hasAvailability => _slots.isNotEmpty;

  @override
  AvailabilitySlot? get availability => _availChanged ? _slots.firstOrNull : null;

  @override
  void addAvailabilitySlot(AvailabilitySlot value) {
    _slots.add(value);
    _slots.sort((a, b) => a.start.compareTo(b.start));
    _availChanged = true;
    notifyListeners();
  }

  @override
  void removeAvailabilitySlotAt(int index) {
    if (index < 0 || index >= _slots.length) return;
    _slots.removeAt(index);
    _availChanged = true;
    notifyListeners();
  }
}

class _UxFocusProvider extends FocusProvider {
  _UxFocusProvider({
    required this.testStage,
    required this.testSession,
    this.testCanUndoSkip = false,
  });

  final FocusStage testStage;
  final FocusSessionInfo testSession;
  final bool testCanUndoSkip;
  bool showMicroCalled = false;

  @override
  FocusStage get stage => testStage;

  @override
  FocusSessionInfo? get session => testSession;

  @override
  bool get canUndoSkip => testCanUndoSkip;

  @override
  bool get canAnswerCheckIn => testStage == FocusStage.ended;

  @override
  bool get runCommandBusy => false;

  @override
  void showMicroTask() {
    showMicroCalled = true;
  }
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  group('UX Audit P0 & P1 Fixes', () {
    test(
      'TaskProvider.generateCandidateOnBackend auto-confirms bumped summary revision',
      () async {
        final calls = <String>[];
        var summaryRev = 1;
        final dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                calls.add('${options.method} ${options.path}');
                if (options.method == 'GET' &&
                    options.path == '/calendar/connections') {
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 200,
                      data: {'data': const <JsonMap>[]},
                    ),
                  );
                  return;
                }
                if (options.method == 'POST' && options.path == '/drafts') {
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 201,
                      data: {
                        'data': {
                          'draft_id': 'draft-p0',
                          'client_draft_id': 'client-p0',
                          'stage': 'summary_confirmed',
                          'summary_revision': 1,
                          'planning_input_revision': 1,
                          'summary_confirmed_revision': 1,
                          'input_source': 'text',
                          'raw_input': 'Ôn thi 2 chương',
                          'summary': {
                            'title': 'Ôn thi 2 chương',
                            'scope': '2 chương',
                            'can_plan': true,
                            'clarification_issues': const <JsonMap>[],
                          },
                        },
                      },
                    ),
                  );
                  return;
                }
                if (options.method == 'POST' &&
                    options.path == '/drafts/draft-p0/analyze') {
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 200,
                      data: {
                        'data': {
                          'draft_id': 'draft-p0',
                          'stage': 'summary',
                          'summary_revision': 1,
                          'planning_input_revision': 1,
                          'summary_confirmed_revision': 0,
                          'summary': {
                            'title': 'Ôn thi 2 chương',
                            'scope': '2 chương',
                            'can_plan': true,
                            'clarification_issues': const <JsonMap>[],
                          },
                        },
                      },
                    ),
                  );
                  return;
                }
                if (options.method == 'PATCH' &&
                    options.path == '/drafts/draft-p0') {
                  summaryRev = 2;
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 200,
                      data: {
                        'data': {
                          'draft_id': 'draft-p0',
                          'client_draft_id': 'client-p0',
                          'stage': 'summary',
                          'summary_revision': summaryRev,
                          'planning_input_revision': 2,
                          'summary_confirmed_revision': 1,
                          'input_source': 'text',
                          'raw_input': 'Ôn thi 2 chương',
                          'user_step_proposal': '2 phiên nhẹ nhàng (15p)',
                          'summary': {
                            'title': 'Ôn thi 2 chương',
                            'scope': '2 chương',
                            'can_plan': true,
                            'clarification_issues': const <JsonMap>[],
                          },
                        },
                      },
                    ),
                  );
                  return;
                }
                if (options.method == 'POST' &&
                    options.path == '/drafts/draft-p0/confirm-summary') {
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 200,
                      data: {
                        'data': {'ok': true},
                      },
                    ),
                  );
                  return;
                }
                if (options.method == 'POST' &&
                    options.path == '/drafts/draft-p0/candidates') {
                  handler.resolve(
                    Response(
                      requestOptions: options,
                      statusCode: 201,
                      data: {
                        'data': {
                          'candidate_id': 'cand-p0',
                          'draft_id': 'draft-p0',
                          'source_summary_revision': summaryRev,
                          'source_planning_input_revision': 2,
                          'review_revision': 1,
                          'feasibility_status': 'feasible',
                          'feasibility': const <String, dynamic>{},
                          'steps': const <JsonMap>[],
                          'sessions': const <JsonMap>[],
                        },
                      },
                    ),
                  );
                  return;
                }
                handler.resolve(
                  Response(
                    requestOptions: options,
                    statusCode: 200,
                    data: {'data': const <String, dynamic>{}},
                  ),
                );
              },
            ),
          );

        final api = ApiClient(dio: dio);
        final task = TaskProvider(
          planningApi: PlanningApi(client: api),
          calendarApi: CalendarApi(client: api),
        );
        addTearDown(task.dispose);
        task.setTitle('Ôn thi 2 chương');
        task.setScope('2 chương');
        task.setDeadline(DateTime(2027, 3, 1, 18));
        await task.prepareDraftAndAnalyze();
        await task.generateCandidateOnBackend(
          stepProposal: '2 phiên nhẹ nhàng (15p)',
        );
        expect(task.candidate?.candidateId, 'cand-p0');
        expect(
          calls
              .where((c) => c == 'POST /drafts/draft-p0/confirm-summary')
              .length,
          2,
        );
      },
    );

    testWidgets(
      'DecompositionChoiceScreen(returnToReview: true) renders Tạo theo ý tôi as visible PrimaryCta',
      (tester) async {
        final task = TaskProvider()
          ..setTitle('Ôn thi 2 chương')
          ..setScope('2 chương')
          ..setDeadline(DateTime(2027, 3, 1, 18));
        addTearDown(task.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<TaskProvider>.value(
            value: task,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const DecompositionChoiceScreen(returnToReview: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.widgetWithText(PrimaryCta, 'Tạo theo ý tôi'),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(SecondaryCta, 'Để AI đề xuất lại'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'TaskSummaryScreen deduplicates availability questions, shows top Còn thiếu chips, switches CTA to Tạo phương án when locally filled, and supports slot undo',
      (tester) async {
        tester.view.physicalSize = const Size(430, 1200);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tomorrow = DateTime.now().add(const Duration(days: 1));
        final slot1 = AvailabilitySlot(
          start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 19, 0),
          end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 20, 0),
        );
        final slot2 = AvailabilitySlot(
          start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 20, 30),
          end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21, 30),
        );

        const draft = PlanningDraftModel(
          draftId: 'draft-ux1',
          stage: 'summary',
          summaryRevision: 1,
          planningInputRevision: 1,
          inputSource: 'text',
          summary: {
            'title': 'Ôn tập kiểm tra giữa kỳ',
            'scope': '',
            'can_plan': false,
            'clarification_issues': [
              {
                'code': 'MISSING_SCOPE',
                'field_path': 'scope',
                'blocking': true,
                'question': 'Phạm vi công việc là gì?',
              },
              {
                'code': 'AI_MISSING_TIME_CONSTRAINT',
                'field_path': 'time_constraint.deadline_at',
                'blocking': true,
                'question': 'Hạn chót hoàn tất là khi nào?',
              },
              {
                'code': 'AI_AMBIGUOUS_AVAILABILITY',
                'field_path': 'free_time',
                'blocking': true,
                'question': 'Khi nào bạn rảnh trong tuần?',
              },
              {
                'code': 'MISSING_AVAILABILITY',
                'field_path': '',
                'blocking': true,
                'question': 'Bạn có thể làm vào khung giờ nào?',
              },
            ],
          },
        );
        final task = _UxSummaryTask(draft, slots: [slot1, slot2]);
        addTearDown(task.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<TaskProvider>.value(
            value: task,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const TaskSummaryScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Redundant "Còn thiếu:" & "Cần bổ sung" chrome are removed; slot controls stay clear.
        expect(find.text('Còn thiếu:'), findsNothing);
        expect(find.text('Cần bổ sung'), findsNothing);

        // Slot count badge + single-slot delete + Undo SnackBar.
        expect(find.text('2 khung giờ'), findsOneWidget);
        expect(find.text('Xóa tất cả giờ rảnh'), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(InputChip).first,
            matching: find.byType(Icon),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('1 khung giờ'), findsOneWidget);
        expect(find.text('Hoàn tác'), findsOneWidget);

        await tester.tap(find.text('Hoàn tác'));
        await tester.pumpAndSettle();
        expect(find.text('2 khung giờ'), findsOneWidget);

        // Fill remaining missing fields locally (scope + deadline) -> CTA turns into 1-tap 'Tạo phương án'.
        await tester.enterText(
          find.widgetWithText(TextField, 'VD: 5 trang Word'),
          '3 chương đầu',
        );
        task.setDeadline(DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 23, 0));
        await tester.pumpAndSettle();

        expect(find.text('Lưu nháp'), findsOneWidget);
        expect(
          find.widgetWithText(PrimaryCta, 'Tạo phương án'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'FeasibilityScreen updates CTA per choice and supports Giữ giờ rảnh hiện tại',
      (tester) async {
        FeasibilityAdjustment? popped;
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      popped = await Navigator.push<FeasibilityAdjustment>(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              const FeasibilityScreen(deficitMinutes: 30),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.text('Nới hạn chót'), findsOneWidget);
        expect(find.text('Chọn hạn chót mới'), findsNothing);
        expect(
          find.widgetWithText(PrimaryCta, 'Thêm giờ rảnh trước hạn'),
          findsOneWidget,
        );
        await tester.tap(find.text('Nới hạn chót'));
        await tester.pumpAndSettle();
        expect(
          find.widgetWithText(PrimaryCta, 'Chọn hạn chót mới'),
          findsOneWidget,
        );
        await tester.tap(find.text('Giảm phạm vi'));
        await tester.pumpAndSettle();
        expect(
          find.widgetWithText(PrimaryCta, 'Sửa phạm vi cần làm'),
          findsOneWidget,
        );
        await tester.dragUntilVisible(
          find.text('Lưu phương án chưa chốt'),
          find.byType(ListView),
          const Offset(0, -150),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lưu phương án chưa chốt'));
        await tester.pumpAndSettle();

        await tester.tap(find.widgetWithText(PrimaryCta, 'Lưu phương án chưa chốt'));
        await tester.pumpAndSettle();
        expect(popped, FeasibilityAdjustment.keepCurrent);
      },
    );

    testWidgets(
      'SettingsScreen renders Quyền thiết bị section cleanly without platform channel crashes',
      (tester) async {
        final dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) => handler.resolve(
                Response(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'data': {
                      'effective_revision': 1,
                      'revision': 1,
                      'work_interval_seconds': 1500,
                      'rest_interval_seconds': 300,
                      'buffer_multiplier': 1.2,
                      'reminder_offsets': [600, 300],
                      'reminder_style': 'gentle',
                    },
                  },
                ),
              ),
            ),
          );
        final api = ApiClient(dio: dio);
        final theme = ThemeProvider();
        try {
          await tester.pumpWidget(
            ChangeNotifierProvider<ThemeProvider>.value(
              value: theme,
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: false),
                home: SettingsScreen(api: api),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.scrollUntilVisible(
            find.text('Quyền thiết bị'),
            200,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.pumpAndSettle();
          expect(find.text('Quyền thiết bị'), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          theme.dispose();
        }
      },
    );

    testWidgets(
      'FocusScreen renders Khởi động 2 phút on ready and Về trang chủ on post-skip ended',
      (tester) async {
        final start = DateTime.now().add(const Duration(minutes: 5));
        final session = FocusSessionInfo(
          sessionId: 'sess-ux',
          taskTitle: 'Viết báo cáo',
          stepTitle: 'Mở file',
          scheduledStart: start,
          scheduledEnd: start.add(const Duration(minutes: 25)),
          workSeconds: 1500,
          restSeconds: 300,
          microTaskText: 'Mở tài liệu nháp',
          segments: const [],
        );
        final task = TaskProvider();
        final streak = StreakProvider(ownerId: 'ux-focus-ready');
        final readyFocus = _UxFocusProvider(
          testStage: FocusStage.ready,
          testSession: session,
        );
        final skippedFocus = _UxFocusProvider(
          testStage: FocusStage.ended,
          testSession: session,
          testCanUndoSkip: true,
        );
        addTearDown(task.dispose);
        addTearDown(streak.dispose);
        addTearDown(readyFocus.dispose);
        addTearDown(skippedFocus.dispose);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<FocusProvider>.value(value: readyFocus),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const FocusScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.widgetWithText(SecondaryCta, 'Khởi động 2 phút'),
          findsOneWidget,
        );
        await tester.tap(find.widgetWithText(SecondaryCta, 'Khởi động 2 phút'));
        expect(readyFocus.showMicroCalled, isTrue);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<FocusProvider>.value(value: skippedFocus),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const FocusScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.widgetWithText(SecondaryCta, 'Hoàn tác bỏ qua'),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(PrimaryCta, 'Về trang chủ'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Nhật ký collapses 12-month closet for 0/3 users and expands on Mở xem tap',
      (tester) async {
        final streak = StreakProvider(ownerId: 'ux-05-new-user');
        await streak.restore();

        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Scaffold(
              body: MelbelStreakJournalBody(
                streak: streak,
                padding: const EdgeInsets.all(16),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Nhịp tuần này'), findsNothing);
        expect(find.text('Hiện thẻ ở Trang chủ'), findsNothing);

        await tester.scrollUntilVisible(
          find.text('Huy chương'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text('Huy chương'), findsOneWidget);
        expect(find.text('3n'), findsNothing);

        await tester.scrollUntilVisible(
          find.text('Tủ đồ của Melbel'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('Mỗi 30 ngày giữ chuỗi'), findsNothing);
        expect(find.text('Mở xem'), findsNWidgets(2));
        expect(find.text('Th1 · 30n'), findsNothing);

        await tester.tap(find.text('Mở xem').first);
        await tester.pumpAndSettle();
        expect(find.text('3n'), findsOneWidget);

        await tester.tap(find.text('Mở xem').last);
        await tester.pumpAndSettle();

        expect(find.text('Thu gọn'), findsNWidgets(2));
        expect(find.text('Th1 · 30n'), findsOneWidget);
      },
    );

    testWidgets(
      'UX-08 TaskEntryScreen places Gõ phím below voice and renders lively quick presets without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final task = TaskProvider();
        addTearDown(task.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<TaskProvider>.value(
            value: task,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const TaskEntryScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Chạm để nói'), findsNothing);
        expect(find.text('Gõ phím'), findsNothing);
        expect(find.byTooltip('Bắt đầu nói'), findsOneWidget);
        expect(find.byTooltip('Nhập bằng bàn phím'), findsOneWidget);
        expect(
          tester.getCenter(find.byTooltip('Nhập bằng bàn phím')).dy,
          greaterThan(tester.getCenter(find.byTooltip('Bắt đầu nói')).dy),
        );
        expect(find.text('Gợi ý nhanh'), findsNothing);
        expect(find.text('Chọn nhanh'), findsOneWidget);
        expect(find.text('Viết báo cáo'), findsOneWidget);
        expect(find.text('Ôn bài 1 tiếng'), findsOneWidget);
        expect(find.text('Dọn bàn làm việc'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'UX-08 & UX-03 CandidateReviewScreen uses unified Tùy chỉnh kế hoạch sheet and revision note',
      (tester) async {
        final candidate = PlanCandidateModel(
          raw: {
            'candidate_id': 'cand-ux8',
            'draft_id': 'draft-ux8',
            'review_revision': 2,
            'source_summary_revision': 2,
            'source_planning_input_revision': 2,
            'stale': false,
            'feasibility': {'status': 'feasible'},
            'steps': [
              {
                'client_step_key': 'step-1',
                'title': 'Soạn đề cương',
                'expected_output': '3 mục chính',
                'estimated_base_seconds': 1500,
              },
            ],
            'sessions': [
              {
                'client_step_key': 'step-1',
                'scheduled_start':
                    DateTime.now().add(const Duration(hours: 2)).toIso8601String(),
                'scheduled_end': DateTime.now()
                    .add(const Duration(hours: 2, minutes: 25))
                    .toIso8601String(),
                'work_seconds': 1500,
                'rest_seconds': 300,
                'micro_task_text': 'Mở tài liệu',
              },
            ],
          },
        );
        final customTask = _UxCandidateTask(candidate);
        addTearDown(customTask.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<TaskProvider>.value(
            value: customTask,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const CandidateReviewScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Phiên bản 2'), findsNothing);
        expect(
          find.text('Đã tính lại theo thay đổi mới nhất'),
          findsOneWidget,
        );
        // Sửa/chốt bằng giọng ngay trên thanh đáy (đã bỏ nút sửa tay).
        expect(find.text('Chỉnh sửa'), findsOneWidget);
        expect(find.byKey(const ValueKey('plan-customize')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'UX-07 showMelbelAvailabilityRangeSheet hides presets when hasExistingSlots is true',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => showMelbelAvailabilityRangeSheet(
                    context: context,
                    hasExistingSlots: true,
                  ),
                  child: const Text('Pick'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Pick'));
        await tester.pumpAndSettle();

        expect(find.text('Xem giờ gợi ý'), findsOneWidget);
        expect(find.text('Sáng 09:00–11:00'), findsNothing);

        await tester.tap(find.text('Xem giờ gợi ý'));
        await tester.pumpAndSettle();
        expect(find.text('Sáng 09:00–11:00'), findsOneWidget);
      },
    );

    testWidgets(
      'UX-09 UnconfirmedPlanScreen states remaining deficit minutes without changing schedule',
      (tester) async {
        const candidate = PlanCandidateModel(
          raw: {
            'candidate_id': 'cand-ux9',
            'draft_id': 'draft-ux9',
            'review_revision': 1,
            'source_summary_revision': 1,
            'source_planning_input_revision': 1,
            'stale': false,
            'feasibility': {'status': 'infeasible', 'deficit_seconds': 1800},
            'steps': <JsonMap>[],
            'sessions': <JsonMap>[],
          },
        );
        final task = _UxCandidateTask(candidate);
        addTearDown(task.dispose);

        await tester.pumpWidget(
          ChangeNotifierProvider<TaskProvider>.value(
            value: task,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              home: const UnconfirmedPlanScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text(
            'Còn thiếu 30 phút trước hạn — bạn có thể nới hạn hoặc giảm phạm vi sau.',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'UX-04 MelbelHabitatBanner(compact: true) renders cleanly without overflow at 320x640',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Scaffold(
              body: MelbelHabitatBanner(
                greeting: 'Chào buổi chiều',
                compactDate: '07/12/2026',
                expression: CatExpression.happy,
                onPetted: (_) {},
                compact: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Pre-session reminder, microTask, and lockPreview render MelbelMascot, suppress boilerplate sessionGoal, and fit 320x640 @ 1.3x without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final start = DateTime(2027, 4, 1, 19, 30);
        final session = FocusSessionInfo(
          sessionId: 'sess-redesign-test',
          taskTitle: 'Làm slide thuyết trình AI',
          stepTitle: 'Lên ý tưởng cấu trúc 8 slide',
          sessionGoal: 'Hoàn thành trọn vẹn bước: Lên ý tưởng cấu trúc 8 slide',
          expectedOutput: 'Hoàn thành văn bản thô cho 8 slide',
          scheduledStart: start,
          scheduledEnd: start.add(const Duration(minutes: 72)),
          workSeconds: 4320,
          restSeconds: 300,
          microTaskText: 'Mở ứng dụng ghi chú và gõ tiêu đề 8 slide.',
          segments: const [],
        );
        final task = TaskProvider();
        final streak = StreakProvider(ownerId: 'ux-redesign-pre');
        final reminderFocus = _UxFocusProvider(
          testStage: FocusStage.reminder,
          testSession: session,
        );
        final microFocus = _UxFocusProvider(
          testStage: FocusStage.microTask,
          testSession: session,
        );
        final lockFocus = _UxFocusProvider(
          testStage: FocusStage.lockPreview,
          testSession: session,
        );
        addTearDown(task.dispose);
        addTearDown(streak.dispose);
        addTearDown(reminderFocus.dispose);
        addTearDown(microFocus.dispose);
        addTearDown(lockFocus.dispose);

        Widget wrapFocus(FocusProvider provider) => MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 640),
                textScaler: TextScaler.linear(1.3),
              ),
              child: MultiProvider(
                providers: [
                  ChangeNotifierProvider<TaskProvider>.value(value: task),
                  ChangeNotifierProvider<FocusProvider>.value(value: provider),
                  ChangeNotifierProvider<StreakProvider>.value(value: streak),
                ],
                child: MaterialApp(
                  theme: MelbelTheme.themeFor(isDark: false),
                  home: const FocusScreen(),
                ),
              ),
            );

        for (final stageFocus in [reminderFocus, microFocus, lockFocus]) {
          await tester.pumpWidget(wrapFocus(stageFocus));
          await tester.pumpAndSettle();
          expect(find.byType(MelbelMascot), findsWidgets);
          expect(
            find.text('Hoàn thành trọn vẹn bước: Lên ý tưởng cấu trúc 8 slide'),
            findsNothing,
          );
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'MelbelAppBar renders warm calm background with crisp ink title in Light mode',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const Scaffold(
              appBar: MelbelAppBar(
                title: 'Việc mới',
                showBack: true,
              ),
              body: SizedBox.shrink(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final box = tester.widget<ColoredBox>(
          find
              .descendant(
                of: find.byType(MelbelAppBar),
                matching: find.byType(ColoredBox),
              )
              .first,
        );
        expect(box.color, MelbelCalmSurface.canvas(false));

        final titleWidget = tester.widget<Text>(
          find.descendant(
            of: find.byType(MelbelAppBar),
            matching: find.text('Việc mới'),
          ),
        );
        expect(titleWidget.style?.color, MelbelCalmSurface.ink(false));

        bool circlePredicate(Widget w) =>
            w is Container &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).shape == BoxShape.circle;
        expect(
          find.descendant(
            of: find.byTooltip('Quay lại'),
            matching: find.byWidgetPredicate(circlePredicate),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byTooltip('Trợ giúp & Hướng dẫn'),
            matching: find.byWidgetPredicate(circlePredicate),
          ),
          findsNothing,
        );
      },
    );

    testWidgets(
      'MelbelFloatingNavBar keeps accessible names and tooltips without captions',
      (tester) async {
        var selected = 0;
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Scaffold(
              bottomNavigationBar: MelbelFloatingNavBar(
                selectedIndex: 0,
                onSelected: (index) => selected = index,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        for (final label
            in const ['Hôm nay', 'Lịch', 'Thêm việc', 'Nhật ký', 'Tài khoản']) {
          expect(find.text(label), findsNothing);
          expect(find.bySemanticsLabel(label), findsOneWidget);
          expect(find.byTooltip(label), findsOneWidget);
        }
        await tester.tap(find.byTooltip('Thêm việc'));
        expect(selected, 2);
      },
    );

    testWidgets(
      'AccountScreen omits appearance toggle, initial setup, and companion card while keeping sign-out at bottom',
      (tester) async {
        final auth = AuthService();
        final theme = ThemeProvider();
        final focus = FocusProvider();
        final task = TaskProvider();

        try {
          await tester.pumpWidget(
            MultiProvider(
              providers: [
                ChangeNotifierProvider<AuthService>.value(value: auth),
                ChangeNotifierProvider<ThemeProvider>.value(value: theme),
                ChangeNotifierProvider<FocusProvider>.value(value: focus),
                ChangeNotifierProvider<TaskProvider>.value(value: task),
              ],
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: false),
                home: const AccountScreen(),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 500));

          expect(find.text('Giao diện'), findsNothing);
          expect(find.text('Thiết lập ban đầu'), findsNothing);
          expect(find.text('Nhịp đồng hành'), findsNothing);
          expect(find.text('Trợ giúp & Hướng dẫn'), findsOneWidget);

          final signOut = find.text('Đăng xuất');
          if (signOut.evaluate().isNotEmpty) {
            expect(
              tester.getTopLeft(signOut).dy,
              greaterThan(
                  tester.getBottomLeft(find.text('Trợ giúp & Hướng dẫn')).dy),
            );
          }
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 200));
          auth.dispose();
          theme.dispose();
          focus.dispose();
          task.dispose();
        }
      },
    );
  });
}

class _UxCandidateTask extends TaskProvider {
  _UxCandidateTask(this._candidate);

  final PlanCandidateModel _candidate;

  @override
  PlanCandidateModel? get candidate => _candidate;

  @override
  String get title => 'Viết báo cáo môn học';

  @override
  bool get isApiBusy => false;
}

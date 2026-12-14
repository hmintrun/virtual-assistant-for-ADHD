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
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/widgets/countdown_timer_widget.dart';
import 'package:proplan_va/widgets/focus_stage_widgets.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

class _TestSummaryTask extends TaskProvider {
  _TestSummaryTask({
    required this.testDraft,
    required this.mayPlan,
  });

  final PlanningDraftModel testDraft;
  final bool mayPlan;

  @override
  String get title => 'Hoàn thành slide báo cáo';

  @override
  String get scope => '8 slide tóm tắt dự án';

  @override
  DateTime? get deadline => DateTime(2027, 2, 1, 18);

  @override
  String get availabilitySummary => '14:00–17:00 hôm nay';

  @override
  PlanningDraftModel? get draft => testDraft;

  @override
  bool get canPlan => mayPlan;

  @override
  bool get isApiBusy => false;
}

class _TestCandidateTask extends TaskProvider {
  _TestCandidateTask(this._candidate);

  final PlanCandidateModel _candidate;

  @override
  PlanCandidateModel? get candidate => _candidate;

  @override
  String get title => 'Ôn thi cuối kỳ';

  @override
  bool get isApiBusy => false;
}

// Không khởi tạo loa hay gọi HTTP thật khi kiểm tra bố cục Check-in.
class _LayoutVoice extends Fake implements VoicePlaybackService {
  @override
  bool get isSpeaking => false;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<CheckInPromptPlayback> speakCheckInPrompt({
    required String fallbackText,
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async =>
      CheckInPromptPlayback(
        prompt: const {},
        playback: VoicePlaybackResult(
          VoicePlaybackSource.textOnly,
          text: fallbackText,
        ),
      );
}

class _TestFocusProvider extends FocusProvider {
  _TestFocusProvider({
    required FocusStage testStage,
    required FocusSessionInfo testSession,
    this.testHasOpenCheckIn = false,
    this.testDndApplied = false,
    this.testServerRunId,
    this.testIsMicroTaskRunning = false,
    this.testMicroTaskRemaining = 120,
    this.testMicroTaskProgress = 0.0,
  })  : _testStage = testStage,
        _testSession = testSession,
        super(voicePlayback: _LayoutVoice());

  final FocusStage _testStage;
  final FocusSessionInfo _testSession;
  final bool testHasOpenCheckIn;
  final bool testDndApplied;
  final String? testServerRunId;
  final bool testIsMicroTaskRunning;
  final int testMicroTaskRemaining;
  final double testMicroTaskProgress;

  @override
  FocusStage get stage => _testStage;

  @override
  FocusSessionInfo? get session => _testSession;

  @override
  String? get serverRunId => testServerRunId;

  @override
  int get remainingSeconds => _testStage == FocusStage.active ? 900 : 0;

  @override
  double get progress => _testStage == FocusStage.active ? 0.4 : 1.0;

  @override
  bool get isMicroTaskRunning => testIsMicroTaskRunning;

  @override
  int get microTaskRemainingSeconds => testMicroTaskRemaining;

  @override
  double get microTaskProgress => testMicroTaskProgress;

  @override
  bool get dndApplied => testDndApplied;

  @override
  bool get hasOpenCheckIn => testHasOpenCheckIn;

  @override
  bool get canAnswerCheckIn => testHasOpenCheckIn;

  @override
  bool get timerRunning => _testStage == FocusStage.active;

  @override
  bool get runCommandBusy => false;
}

FocusSessionInfo _sampleSession() {
  final start = DateTime(2027, 1, 15, 9, 0);
  return FocusSessionInfo(
    sessionId: 'sess-ui-v2',
    taskTitle: 'Thiết kế giao diện mới',
    stepTitle: 'Rà soát màn hình Focus',
    scheduledStart: start,
    scheduledEnd: start.add(const Duration(minutes: 25)),
    workSeconds: 1500,
    restSeconds: 300,
    microTaskText: 'Mở Figma và xem lại flow chính',
    segments: const [],
    expectedOutput: 'Danh sách điểm cần tinh giản',
    sessionGoal: 'Giảm chữ mô tả trên màn hình',
  );
}

void _setPhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'MelbelFloatingNavBar uses distinct tab icons and >= 48dp hit targets',
      (tester) async {
    _setPhoneViewport(tester);
    var selected = 0;

    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: StatefulBuilder(
        builder: (context, setState) => Scaffold(
          bottomNavigationBar: MelbelFloatingNavBar(
            selectedIndex: selected,
            onSelected: (index) => setState(() => selected = index),
          ),
        ),
      ),
    ));

    expect(find.byIcon(Icons.home_rounded), findsOneWidget);
    expect(find.byIcon(Icons.calendar_month_outlined), findsOneWidget);
    expect(find.byIcon(Icons.add_circle_outline_rounded), findsOneWidget);
    expect(find.byIcon(Icons.auto_stories_outlined), findsOneWidget);
    expect(find.byIcon(Icons.person_outline_rounded), findsOneWidget);

    for (final inkWell in tester.widgetList<InkWell>(find.byType(InkWell))) {
      expect(
        tester.getSize(find.byWidget(inkWell)).height,
        greaterThanOrEqualTo(48),
      );
    }

    expect(find.text('Lịch'), findsNothing);
    expect(find.bySemanticsLabel('Lịch'), findsOneWidget);
    await tester.tap(find.byTooltip('Lịch'));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.home_outlined), findsOneWidget);
    expect(find.byIcon(Icons.calendar_month_rounded), findsOneWidget);
    expect(find.text('Lịch'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TaskEntryScreen shows Gõ phím toggle, ListTile samples, and Lưu vào Hộp nháp on edit',
      (tester) async {
    _setPhoneViewport(tester);
    final task = TaskProvider();
    addTearDown(task.dispose);

    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const TaskEntryScreen(),
      ),
    ));
    await tester.pump();

    expect(find.byTooltip('Nhập bằng bàn phím'), findsOneWidget);
    await tester.tap(find.byTooltip('Nhập bằng bàn phím'));
    await tester.pumpAndSettle();

    expect(find.text('Dùng câu mẫu'), findsOneWidget);
    await tester.tap(find.text('Dùng câu mẫu'));
    await tester.pumpAndSettle();

    final sampleTiles = find.byType(ListTile);
    expect(sampleTiles, findsWidgets);

    await tester.tap(sampleTiles.first);
    await tester.pumpAndSettle();

    expect(find.byType(TextField), findsWidgets);
    await tester.ensureVisible(find.byTooltip('Lưu vào Hộp nháp'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Lưu vào Hộp nháp'), findsOneWidget);
    expect(find.text('Phân tích'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TaskSummaryScreen displays four actual fields without duplicate status pills',
      (tester) async {
    _setPhoneViewport(tester);
    const draft = PlanningDraftModel(
      draftId: 'draft-ui-v2',
      stage: 'summary',
      summary: <String, dynamic>{
        'title': 'Hoàn thành slide báo cáo',
        'scope': '8 slide tóm tắt dự án',
        'can_plan': true,
        'clarification_issues': <JsonMap>[],
      },
      summaryRevision: 1,
      planningInputRevision: 1,
      inputSource: 'text',
    );
    final task = _TestSummaryTask(testDraft: draft, mayPlan: true);
    addTearDown(task.dispose);

    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const TaskSummaryScreen(),
      ),
    ));
    await tester.pump();

    expect(find.text('Tóm tắt công việc'), findsOneWidget);
    expect(find.text('Kiểm tra thông tin'), findsOneWidget);
    expect(find.text('Đủ thông tin để chia việc'), findsNothing);
    expect(find.text('Tên công việc'), findsOneWidget);
    expect(find.text('Phạm vi'), findsOneWidget);
    expect(find.text('Giờ rảnh'), findsOneWidget);
    expect(find.text('Hạn chót'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'CandidateReviewScreen removes lock icon, pins adjust action & duration presets',
      (tester) async {
    _setPhoneViewport(tester);
    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-ui-v2',
      'review_revision': 1,
      'stale': false,
      'feasibility': {
        'status': 'infeasible',
        'deficit_seconds': 900,
      },
      'steps': [
        {
          'client_step_key': 'step-1',
          'title': 'Đọc tài liệu nền',
          'estimated_base_seconds': 1500,
          'expected_output': '3 gạch đầu dòng chính',
          'micro_task_text': 'Mở PDF chương 1',
        },
      ],
      'sessions': [
        {
          'client_session_key': 'sess-1',
          'client_step_key': 'step-1',
          'scheduled_start': '2027-01-15T09:00:00Z',
          'scheduled_end': '2027-01-15T09:25:00Z',
          'work_seconds': 1500,
          'rest_seconds': 300,
        },
      ],
    });
    final task = _TestCandidateTask(candidate);
    addTearDown(task.dispose);

    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
      value: task,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const CandidateReviewScreen(),
      ),
    ));
    await tester.pump();

    expect(find.text('Kế hoạch đề xuất'), findsOneWidget);
    // Thiếu giờ → nút chính ghim đáy dẫn thẳng tới điều chỉnh (thay chip cũ).
    expect(find.text('Nới hạn hoặc thêm giờ rảnh'), findsOneWidget);
    expect(find.text('Khởi động 2 phút cùng Melbel'), findsNothing);
    expect(find.byIcon(Icons.lock_outline_rounded), findsNothing);

    // Nút bút chì trên dòng bước mở sheet có preset thời lượng.
    await tester.drag(find.byType(ListView).first, const Offset(0, -900));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
    await tester.pumpAndSettle();

    expect(find.text('Chỉnh bước kế hoạch'), findsOneWidget);
    expect(find.text('Tên bước'), findsOneWidget);
    expect(find.text('15p'), findsOneWidget);
    expect(find.text('30p'), findsOneWidget);
    await tester.tap(find.text('30p'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  for (final embedded in [true, false]) {
    testWidgets(
        'CalendarScreen (embedded=$embedded) keeps legend & avoids duplicate CTA in shell',
        (tester) async {
      _setPhoneViewport(tester);
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(
          onRequest: (options, handler) => handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: {
              'data': {'items': <Map<String, dynamic>>[]}
            },
          )),
        ));
      final api = ApiClient(dio: dio, bindSession: false);
      final task = TaskProvider();
      final focus = FocusProvider();
      final streak = StreakProvider(ownerId: 'ui-v2-test');
      addTearDown(task.dispose);
      addTearDown(focus.dispose);
      addTearDown(streak.dispose);

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CalendarScreen(
            client: api,
            embeddedInShell: embedded,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final today = DateTime.now();
      expect(
        find.text('Tháng ${today.month}, ${today.year}'),
        findsOneWidget,
      );
      expect(find.text('Tháng này chưa có phiên.'), findsOneWidget);
      expect(find.text('Google Calendar'), findsOneWidget);
      expect(find.text('Khiên ngủ nướng'), findsOneWidget);
      expect(find.byType(CustomPaint), findsWidgets);
      expect(find.text('Thêm việc'), embedded ? findsNothing : findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'FocusScreen active and ended states fit cleanly without overflow',
      (tester) async {
    _setPhoneViewport(tester);
    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'ui-v2-focus');
    addTearDown(task.dispose);
    addTearDown(streak.dispose);

    final activeFocus = _TestFocusProvider(
      testStage: FocusStage.active,
      testSession: _sampleSession(),
      testDndApplied: false,
    );
    addTearDown(activeFocus.dispose);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: activeFocus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pump();

    expect(find.text('15:00'), findsOneWidget);
    expect(find.byType(MelbelFocusTimerRing), findsOneWidget);
    expect(find.text('Tập trung chuyên sâu'), findsNothing);
    expect(find.text('Cất suy nghĩ'), findsNothing);
    expect(tester.takeException(), isNull);

    final breakFocus = _TestFocusProvider(
      testStage: FocusStage.breakTime,
      testSession: _sampleSession(),
    );
    addTearDown(breakFocus.dispose);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: breakFocus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pump();

    expect(find.byType(MelbelFocusTimerRing), findsOneWidget);
    expect(find.text('Nghỉ giữa phiên'), findsNothing);
    expect(find.text('Nghỉ một chút nhé'), findsNothing);
    expect(tester.takeException(), isNull);

    final endedFocus = _TestFocusProvider(
      testStage: FocusStage.ended,
      testSession: _sampleSession(),
      testHasOpenCheckIn: true,
      testServerRunId: 'run-ui-v2',
    );
    addTearDown(endedFocus.dispose);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: endedFocus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pump();

    expect(find.text('Chọn kết quả phiên vừa rồi nhé.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('checkin-more-menu')));
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate(
        (w) => w is Text && (w.data == 'Nghe lại' || w.data == 'Dừng đọc'),
      ),
      findsOneWidget,
    );
    expect(find.text('Sửa giờ'), findsOneWidget);
    expect(find.byTooltip('Sửa thời gian thực tế'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'FocusThoughtTile shows lightbulb badge for text-only thought & fires convert',
      (tester) async {
    var converted = false;
    final thought = ThoughtRecord(
      clientThoughtId: 't-text-only',
      createdAt: DateTime(2027, 1, 15, 10, 0),
      undoDeadlineAt: DateTime(2027, 1, 15, 10, 0, 5),
      inputType: 'text',
      textContent: 'Nhớ nộp bài thực hành tuần này',
    );

    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: Scaffold(
        body: FocusThoughtTile(
          thought: thought,
          isPlaying: false,
          onPlay: () {},
          onDelete: () {},
          onConvert: () => converted = true,
        ),
      ),
    ));

    expect(find.byIcon(Icons.inbox_outlined), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
    final convertBtn = find.text('Tạo công việc →');
    expect(convertBtn, findsOneWidget);
    await tester.tap(convertBtn);
    expect(converted, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'FocusRestScreen runs live 5-minute countdown without +1 minute extension (#86)',
      (tester) async {
    _setPhoneViewport(tester);

    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: const FocusRestScreen(),
    ));

    expect(find.text('Nghỉ giải lao'), findsOneWidget);
    expect(find.text('Nghỉ một chút'), findsOneWidget);
    expect(find.text('05:00'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('04:57'), findsOneWidget);

    expect(find.text('+1 phút nghỉ'), findsNothing);
    expect(find.text('Về trang chủ'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Pre-focus reminder restores GitHub HEAD layout with summary card and 3 quick action buttons',
      (tester) async {
    _setPhoneViewport(tester);
    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'ui-v2-pre-rem');
    final focus = _TestFocusProvider(
      testStage: FocusStage.reminder,
      testSession: _sampleSession(),
    );
    addTearDown(task.dispose);
    addTearDown(streak.dispose);
    addTearDown(focus.dispose);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: focus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Sắp đến phiên'), findsOneWidget);
    expect(find.text('Nhắc trước phiên'), findsOneWidget);
    expect(find.text('Sắp đến lúc bắt đầu'), findsOneWidget);
    expect(find.byType(FocusSessionSummaryCard), findsOneWidget);
    expect(find.byType(FocusInfoCard), findsOneWidget);
    expect(find.text('Nhắc chuẩn bị lúc 08:45'), findsOneWidget);
    expect(find.text('Khởi động 2 phút'), findsOneWidget);
    expect(find.text('Bắt đầu phiên chính'), findsOneWidget);
    expect(find.text('Xem màn khóa'), findsNothing);
    expect(find.text('Xem phiên'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Pre-focus microTask & lockPreview restore GitHub HEAD layout and copy cleanly',
      (tester) async {
    _setPhoneViewport(tester);
    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'ui-v2-pre-micro');
    final microFocus = _TestFocusProvider(
      testStage: FocusStage.microTask,
      testSession: _sampleSession(),
    );
    final runningMicroFocus = _TestFocusProvider(
      testStage: FocusStage.microTask,
      testSession: _sampleSession(),
      testIsMicroTaskRunning: true,
      testMicroTaskRemaining: 84,
      testMicroTaskProgress: 0.3,
    );
    final lockFocus = _TestFocusProvider(
      testStage: FocusStage.lockPreview,
      testSession: _sampleSession(),
    );
    addTearDown(task.dispose);
    addTearDown(streak.dispose);
    addTearDown(microFocus.dispose);
    addTearDown(runningMicroFocus.dispose);
    addTearDown(lockFocus.dispose);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: microFocus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Khởi động 2 phút'), findsOneWidget);
    expect(find.text('Mở Figma và xem lại flow chính'), findsOneWidget);
    expect(find.byType(FocusSessionSummaryCard), findsOneWidget);
    expect(find.text('Bắt đầu 2 phút'), findsOneWidget);
    expect(find.text('Bắt đầu phiên chính'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: runningMicroFocus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Thời gian khởi động'), findsOneWidget);
    expect(find.text('01:24'), findsOneWidget);
    expect(find.text('Đang khởi động…'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: lockFocus),
        ChangeNotifierProvider<StreakProvider>.value(value: streak),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const FocusScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Thông báo phiên'), findsOneWidget);
    expect(find.text('Bản xem trước thông báo'), findsOneWidget);
    expect(find.text('Melbel · Sắp đến phiên'), findsOneWidget);
    expect(find.text('Quay lại chuẩn bị'), findsOneWidget);
    expect(
      find.textContaining('Khởi động 2 phút: Mở Figma và xem lại flow chính'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Pre-focus ready & lateStart restore GitHub HEAD layout without overflow at 320x640 1.3x',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'ui-v2-pre-ready');
    final readyFocus = _TestFocusProvider(
      testStage: FocusStage.ready,
      testSession: _sampleSession(),
    );
    final lateFocus = _TestFocusProvider(
      testStage: FocusStage.lateStart,
      testSession: _sampleSession(),
    );
    addTearDown(task.dispose);
    addTearDown(streak.dispose);
    addTearDown(readyFocus.dispose);
    addTearDown(lateFocus.dispose);

    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(
        size: Size(320, 640),
        textScaler: TextScaler.linear(1.3),
      ),
      child: MultiProvider(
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
    ));
    await tester.pumpAndSettle();

    expect(find.text('Bắt đầu phiên'), findsOneWidget);
    expect(find.text('Phiên đã sẵn sàng'), findsOneWidget);
    expect(find.byType(FocusSessionSummaryCard), findsOneWidget);
    expect(find.text('Bắt đầu đếm giờ 25 phút'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(
        size: Size(320, 640),
        textScaler: TextScaler.linear(1.3),
      ),
      child: MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: lateFocus),
          ChangeNotifierProvider<StreakProvider>.value(value: streak),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: true),
          home: const FocusScreen(),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Phiên đã trễ giờ'), findsOneWidget);
    expect(find.text('Bắt đầu khi bạn sẵn sàng'), findsOneWidget);
    expect(find.text('Phiên này đã qua giờ bắt đầu.'), findsOneWidget);
    expect(find.text('Bắt đầu phiên ngay'), findsOneWidget);
    expect(find.text('Quay lại chuẩn bị'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

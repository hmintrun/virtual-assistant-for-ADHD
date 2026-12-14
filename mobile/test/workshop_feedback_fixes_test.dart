import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/responsive_layout.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/models/task_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/google_calendar_screen.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/screens/onboarding_screens.dart';
import 'package:proplan_va/screens/settings_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/screens/uf2_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/auth_service.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/countdown_timer_widget.dart';
import 'package:proplan_va/widgets/focus_stage_widgets.dart';
import 'package:proplan_va/widgets/melbel_artwork.dart';
import 'package:proplan_va/widgets/melbel_habitat_banner.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:proplan_va/widgets/streak_widgets.dart';

ApiClient _mockApi() {
  final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/schedule') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {
                'data': {'items': <Map<String, dynamic>>[]}
              },
            ));
            return;
          }
          if (options.path == '/health') {
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'status': 'ok', 'database': 'ok'},
            ));
            return;
          }
          handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: const {'data': null},
          ));
        },
      ),
    );
  return ApiClient(dio: dio, bindSession: false);
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
      'HomeScreen places 1-tap Light/Dark theme toggle in trailing action cluster',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _mockApi();
    final theme = ThemeProvider();
    final selectedTabs = <int>[];
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'home-trailing-toggle'),
      ownerId: 'home-trailing-toggle',
    );
    final focus = FocusProvider(api: api, ownerId: 'home-trailing-toggle');

    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ],
          child: Consumer<ThemeProvider>(
            builder: (context, tp, _) => MaterialApp(
              theme: MelbelTheme.themeFor(isDark: tp.isDark),
              home: HomeScreen(
                api: api,
                embeddedInShell: true,
                onSwitchTab: selectedTabs.add,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Hôm nay'), findsOneWidget);
      final darkToggle = find.byTooltip('Bật chế độ tối');
      expect(darkToggle, findsOneWidget);
      expect(
        tester.getTopLeft(darkToggle).dx,
        greaterThan(tester.getTopRight(find.text('Hôm nay')).dx),
      );

      await tester.tap(darkToggle);
      await tester.pumpAndSettle();
      expect(theme.appearance, 'dark');
      expect(find.byTooltip('Bật chế độ sáng'), findsOneWidget);

      await tester.tap(find.byTooltip('Bật chế độ sáng'));
      await tester.pumpAndSettle();
      expect(theme.appearance, 'light');
      expect(find.text('Nói/Gõ'), findsNothing);
      expect(find.text('Chưa có phiên'), findsOneWidget);
      await tester.ensureVisible(find.text('Thêm việc'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Thêm việc'));
      expect(selectedTabs, [2]);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      task.dispose();
      focus.dispose();
    }
  });

  testWidgets(
      'AccountScreen uses flat inline Sáng/Tối/Tự động selector without MelbelDisclosure cards',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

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
            home: AccountScreen(api: _mockApi(), embeddedInShell: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(MelbelDisclosure), findsNothing);
      expect(find.text('Giao diện'), findsNothing);
      expect(find.text('Sáng'), findsNothing);
      expect(find.text('Tối'), findsNothing);
      expect(find.text('Tự động'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      auth.dispose();
      theme.dispose();
      focus.dispose();
      task.dispose();
    }
  });

  testWidgets(
      'showMelbelTimePicker provides stepper buttons, wraps 23 -> 00, applies presets, and distinguishes Start vs End',
      (tester) async {
    TimeOfDay? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                ElevatedButton(
                  onPressed: () async {
                    picked = await showMelbelTimePicker(
                      context: context,
                      helpText: 'Giờ bắt đầu',
                      initialTime: const TimeOfDay(hour: 23, minute: 0),
                    );
                  },
                  child: const Text('Start'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    picked = await showMelbelTimePicker(
                      context: context,
                      helpText: 'Giờ kết thúc',
                      initialTime: const TimeOfDay(hour: 21, minute: 0),
                    );
                  },
                  child: const Text('End'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byTooltip('Tăng giờ'), findsOneWidget);
    expect(find.byTooltip('Giảm giờ'), findsOneWidget);
    expect(find.byTooltip('Tăng phút'), findsOneWidget);
    expect(find.byTooltip('Giảm phút'), findsOneWidget);

    await tester.tap(find.byTooltip('Tăng giờ'));
    await tester.pumpAndSettle();
    expect(find.text('00'), findsNWidgets(2));

    await tester.tap(find.text('14:00'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(picked, const TimeOfDay(hour: 14, minute: 0));

    await tester.tap(find.text('End'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
    await tester.tap(find.text('Hủy'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'showMelbelAvailabilityRangeSheet defaults to valid start < end and returns UTC range',
      (tester) async {
    ({DateTime start, DateTime end})? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                picked =
                    await showMelbelAvailabilityRangeSheet(context: context);
              },
              child: const Text('Open Range'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Range'));
    await tester.pumpAndSettle();

    expect(find.text('Giờ bắt đầu'), findsOneWidget);
    expect(find.text('Giờ kết thúc'), findsOneWidget);
    expect(find.text('Hôm nay'), findsOneWidget);
    expect(find.text('Ngày mai'), findsOneWidget);
    expect(find.text('Ngày khác'), findsOneWidget);
    expect(find.text('Ngày kia'), findsNothing);
    expect(find.text('+1 giờ'), findsOneWidget);
    expect(find.text('-1 giờ'), findsOneWidget);
    expect(find.text('+2 giờ'), findsNothing);
    expect(find.text('+3 giờ'), findsNothing);
    expect(find.text('Thời lượng: 2 giờ'), findsOneWidget);

    await tester.tap(find.text('Ngày mai'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Chiều 14:00–16:00'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+1 giờ'));
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 3 giờ'), findsOneWidget);
    await tester.tap(find.text('-1 giờ'));
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 2 giờ'), findsOneWidget);
    await tester.tap(find.text('+1 giờ'));
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 3 giờ'), findsOneWidget);

    await tester.tap(find.text('Thêm khung giờ'));
    await tester.pumpAndSettle();

    expect(picked, isNotNull);
    expect(picked!.end.difference(picked!.start), const Duration(hours: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'TaskSummaryScreen supports adding multiple availability slots and removing individual slots',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = TaskProvider();
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-multi-ui',
        stage: 'collecting',
        summary: {'title': 'Ôn thi CTDL', 'scope': '3 chương'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Ôn thi CTDL',
      ),
    );
    task.setDeadline(DateTime.now().add(const Duration(days: 5)));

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

    await tester.ensureVisible(find.text('Thêm khung giờ'));
    await tester.tap(find.text('Thêm khung giờ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ngày mai'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sáng 09:00–11:00'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PrimaryCta, 'Thêm khung giờ'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Thêm khung giờ'));
    await tester.tap(find.text('Thêm khung giờ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ngày mai'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xem giờ gợi ý'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tối 19:30–21:30'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PrimaryCta, 'Thêm khung giờ'));
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(find.byType(InputChip), findsNWidgets(2));

    task.removeAvailabilitySlotAt(0);
    await tester.pumpAndSettle();
    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(find.byType(InputChip), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
      'TaskProvider parses 5h tối, bare 5h-7h, day-omitted 19h-21h, hạn 5h ngày mai, and quick defaults',
      () {
    final now = DateTime.utc(2026, 12, 1, 1, 0); // 08:00 VN 01/12/2026
    final task = TaskProvider();
    addTearDown(task.dispose);

    // 1. "5h tối" -> 17:00
    expect(
      task.applyExplicitAvailabilityAnswer('tối nay 5h-7h tối', now: now),
      isTrue,
    );
    expect(task.availability!.start, DateTime.utc(2026, 12, 1, 10, 0));
    expect(task.availability!.end, DateTime.utc(2026, 12, 1, 12, 0));

    // 2. Bare "5h-7h" -> 17:00–19:00 today
    expect(
      task.applyExplicitAvailabilityAnswer('5h-7h', now: now),
      isTrue,
    );
    expect(task.availability!.start, DateTime.utc(2026, 12, 1, 10, 0));
    expect(task.availability!.end, DateTime.utc(2026, 12, 1, 12, 0));

    // 3. Day-omitted "19h-21h" -> advances to tomorrow if today already passed
    final lateNow = DateTime.utc(2026, 12, 1, 15, 0); // 22:00 VN
    expect(
      task.applyExplicitAvailabilityAnswer('19h-21h', now: lateNow),
      isTrue,
    );
    expect(task.availability!.start, DateTime.utc(2026, 12, 2, 12, 0));
    expect(task.availability!.end, DateTime.utc(2026, 12, 2, 14, 0));

    // 4. "Hạn 5h ngày mai" in fillExplicitPlanningInput
    task.clearDraft();
    task.setTitle('Nộp bài thực hành. Hạn 5h ngày mai.');
    task.fillExplicitPlanningInput(now: now);
    expect(task.deadline, isNotNull);
    expect(task.deadline!.toUtc(), DateTime.utc(2026, 12, 2, 10, 0));

    // 5. applyQuickDefaultsIfMissing fills missing fields but respects text hints
    final tWithHint = TaskProvider();
    addTearDown(tWithHint.dispose);
    tWithHint.setTitle('Làm báo cáo hạn tối nay');
    expect(
      tWithHint.applyQuickDefaultsIfMissing(now: now, respectTextHints: true),
      isTrue,
    );
    expect(tWithHint.deadline, isNull); // Respected 'tối nay' hint
    expect(tWithHint.availabilitySlots, hasLength(1));

    final tPlain = TaskProvider();
    addTearDown(tPlain.dispose);
    tPlain.setTitle('Làm bài tập môn Hệ điều hành');
    expect(
      tPlain.applyQuickDefaultsIfMissing(now: now, respectTextHints: true),
      isTrue,
    );
    expect(tPlain.deadline, isNotNull);
    expect(tPlain.availabilitySlots, hasLength(1));
  });

  testWidgets('SetupFlowScreen exposes Dùng mặc định quick skip button',
      (tester) async {
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => ThemeProvider(),
        child: const MaterialApp(home: SetupFlowScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Dùng mặc định'), findsOneWidget);
    expect(find.byType(MelbelThemeTogglePill), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'CandidateReviewScreen removes buffer jargon & planning window pill and renders step rows & pinned confirm cleanly at 320x640 1.3x',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final candidate = PlanCandidateModel.fromJson({
      'candidate_id': 'cand-clean',
      'review_revision': 3,
      'stale': false,
      'planning_horizon': {
        'start_at': '2027-01-15T08:00:00Z',
        'end_at': '2027-01-17T22:00:00Z',
      },
      'feasibility': {'status': 'feasible'},
      'steps': [
        {
          'client_step_key': 'step-1',
          'title': 'Đọc tài liệu nền',
          'estimated_base_seconds': 1500,
          'buffer_multiplier': 1.2,
          'expected_output': '3 ý chính',
        },
        {
          'client_step_key': 'step-2',
          'title': 'Viết tóm tắt',
          'estimated_base_seconds': 1500,
          'buffer_multiplier': 1.3,
          'expected_output': '1 trang nháp',
        },
      ],
      'sessions': [
        {
          'client_session_key': 's1',
          'client_step_key': 'step-1',
          'scheduled_start': '2027-01-15T09:00:00Z',
          'scheduled_end': '2027-01-15T09:25:00Z',
          'work_seconds': 1500,
          'rest_seconds': 300,
          'micro_task_text': 'Mở PDF chương 1',
        },
      ],
    });
    final task = _WorkshopTaskProvider(
      testCandidate: candidate,
    );
    addTearDown(task.dispose);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 640),
          textScaler: TextScaler.linear(1.3),
        ),
        child: ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const CandidateReviewScreen(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Phiên bản 3'), findsNothing);
    await tester.dragUntilVisible(
      find.textContaining('1 phiên'),
      find.byType(ListView),
      const Offset(0, -200),
    );
    expect(find.textContaining('1 phiên'), findsOneWidget);
    expect(find.textContaining('đệm ×'), findsNothing);
    expect(find.textContaining('Khoảng lập lịch:'), findsNothing);
    // Mọi bước hiện thẳng thành dòng (không còn gập "Xem N bước còn lại").
    expect(find.textContaining('bước còn lại'), findsNothing);
    await tester.dragUntilVisible(
      find.byKey(const ValueKey('plan-step-1')),
      find.byType(ListView),
      const Offset(0, -240),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('plan-step-1')), findsOneWidget);
    // Nút chốt ghim đáy luôn thấy ở 320x640 1.3x.
    expect(find.byKey(const ValueKey('plan-primary-action')).hitTestable(),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'PlanLockedScreen & FeasibilityScreen render flattened rows without prototype links at 320x640 1.3x',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final start = DateTime.now().add(const Duration(hours: 2));
    final confirmedTask = TaskModel(
      taskId: 'task-locked-ui',
      title: 'Ôn thi Hệ điều hành',
      steps: [
        const StepModel(
          stepId: 'step-1',
          taskId: 'task-locked-ui',
          planningPartId: 'part-1',
          title: 'Đọc chương bộ nhớ',
          expectedOutput: 'Tóm tắt 1 trang',
          orderIndex: 0,
          estimatedBaseSeconds: 1500,
        ),
      ],
      sessions: [
        SessionModel(
          sessionId: 'sess-locked-1',
          stepId: 'step-1',
          scheduledStart: start,
          scheduledEnd: start.add(const Duration(minutes: 25)),
          microTaskText: 'Mở slide bài giảng',
        ),
      ],
    );
    final task = _WorkshopTaskProvider(testConfirmedTask: confirmedTask);
    addTearDown(task.dispose);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 640),
          textScaler: TextScaler.linear(1.3),
        ),
        child: ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const PlanLockedScreen(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Kế hoạch đã sẵn sàng!'), findsOneWidget);
    await tester.dragUntilVisible(
      find.text('Chi tiết lịch'),
      find.byType(ListView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(find.text('Chi tiết lịch'), findsOneWidget);
    expect(find.text('Bắt đầu phiên đầu tiên'), findsOneWidget);
    await tester.dragUntilVisible(
      find.text('Hạn chót'),
      find.byType(ListView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(find.text('Google Calendar'), findsOneWidget);
    expect(find.text('Hạn chót'), findsOneWidget);
    expect(find.byType(MelbelFlatRow), findsWidgets);
    expect(find.text('Xem thử nhắc phiên'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 640),
          textScaler: TextScaler.linear(1.3),
        ),
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: true),
          home: const FeasibilityScreen(deficitMinutes: 20),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Chọn cách điều chỉnh'), findsOneWidget);
    expect(find.text('Nới hạn chót'), findsOneWidget);
    expect(find.text('Chọn hạn chót mới'), findsNothing);
    await tester.dragUntilVisible(
      find.text('Bổ sung giờ rảnh'),
      find.byType(ListView),
      const Offset(0, -150),
    );
    await tester.pumpAndSettle();
    expect(find.text('Bổ sung giờ rảnh'), findsOneWidget);
    await tester.dragUntilVisible(
      find.text('Giảm phạm vi'),
      find.byType(ListView),
      const Offset(0, -150),
    );
    await tester.pumpAndSettle();
    expect(find.text('Giảm phạm vi'), findsOneWidget);
    expect(find.text('Thêm giờ rảnh trước hạn'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'FocusScreen active, recovery, and ended check-in render streamlined layout without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final start = DateTime(2027, 2, 1, 9, 0);
    final session = FocusSessionInfo(
      sessionId: 'sess-streamline',
      taskTitle: 'Ôn thi cuối kỳ',
      stepTitle: 'Làm đề mẫu số 1',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 25)),
      workSeconds: 1500,
      restSeconds: 300,
      microTaskText: 'Mở đề thi số 1',
      segments: const [],
    );

    final task = TaskProvider();
    final activeFocus = _WorkshopFocusProvider(
      testStage: FocusStage.active,
      testSession: session,
    );
    final recoveryFocus = _WorkshopFocusProvider(
      testStage: FocusStage.recovery,
      testSession: session,
    );
    final endedFocus = _WorkshopFocusProvider(
      testStage: FocusStage.ended,
      testSession: session,
      testHasOpenCheckIn: true,
      testServerRunId: 'run-clean-ui',
    );
    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: activeFocus),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Làm đề mẫu số 1'), findsOneWidget);
      expect(find.text('15:00'), findsOneWidget);
      expect(find.text('Kết thúc'), findsNothing);
      expect(find.text('Suy nghĩ'), findsNothing);
      expect(find.byKey(const ValueKey('focus-hold-to-end')), findsOneWidget);
      expect(find.byTooltip('Mở Kho lưu trữ'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: recoveryFocus),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Đã khôi phục phiên'), findsOneWidget);
      expect(find.text('Quay lại phiên đang làm'), findsOneWidget);
      expect(find.text('Mở Kho lưu trữ đã cất'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: endedFocus),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const FocusScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ReviewHeader), findsOneWidget);
      expect(find.byType(MelbelChatBlock), findsNothing);
      expect(find.text('Hoàn thành'), findsOneWidget);
      expect(find.text('Chưa xong'), findsOneWidget);
      expect(find.text('Đột xuất'), findsOneWidget);
      expect(find.text('Bỏ qua'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('checkin-more-menu')));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Sửa thời gian thực tế'), findsOneWidget);
      expect(find.text('Sửa giờ'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      task.dispose();
      activeFocus.dispose();
      recoveryFocus.dispose();
      endedFocus.dispose();
    }
  });

  testWidgets('FocusScreen shows the full step title at 320dp and 2x text scale',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const longStepTitle =
        'Thu thập tài liệu tham khảo, đọc và ghi chú các ý chính cho báo cáo khoa học lượng tử';
    final start = DateTime(2027, 2, 1, 9);
    final session = FocusSessionInfo(
      sessionId: 'sess-long-step-title',
      taskTitle: 'Viết báo cáo khoa học lượng tử',
      stepTitle: longStepTitle,
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 25)),
      workSeconds: 1500,
      restSeconds: 300,
      microTaskText: 'Mở tài liệu đầu tiên',
      segments: const [],
    );
    final task = TaskProvider();
    final focus = _WorkshopFocusProvider(
      testStage: FocusStage.active,
      testSession: session,
    );
    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(2),
                ),
                child: const FocusScreen(),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final title = tester.renderObject<RenderParagraph>(find.text(longStepTitle));
      expect(title.didExceedMaxLines, isFalse);
      expect(find.text('15:00'), findsOneWidget);
      expect(find.byKey(const ValueKey('focus-hold-to-end')), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      task.dispose();
      focus.dispose();
    }
  });

  testWidgets(
      'MelbelCard uses soft shadow and no decorative border in normal contrast and keeps >= 1.5 border in highContrast',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: const Scaffold(
          body: MelbelCard(child: Text('Normal Finch Card')),
        ),
      ),
    );

    final normalMaterial = tester.widget<Material>(
      find.descendant(
        of: find.byType(MelbelCard),
        matching: find.byType(Material),
      ),
    );
    final normalShape = normalMaterial.shape as RoundedRectangleBorder;
    expect(normalShape.side, BorderSide.none);

    final boxDecorations = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(MelbelCard),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((d) => d.decoration)
        .whereType<BoxDecoration>();
    expect(
      boxDecorations.any((dec) =>
          dec.boxShadow?.any(
            (s) => s.blurRadius == 4 && s.offset == const Offset(0, 2),
          ) ??
          false),
      isTrue,
    );

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(highContrast: true),
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const Scaffold(
            body: MelbelCard(child: Text('HC Finch Card')),
          ),
        ),
      ),
    );
    final hcMaterial = tester.widget<Material>(
      find.descendant(
        of: find.byType(MelbelCard),
        matching: find.byType(Material),
      ),
    );
    final hcShape = hcMaterial.shape as RoundedRectangleBorder;
    expect(hcShape.side.width, greaterThanOrEqualTo(1.5));
  });

  testWidgets(
      'HomeScreen & MelbelHabitatBanner render cleanly across Light 390x844 and Dark 320x640 1.3x',
      (tester) async {
    for (final (isDark, size, scale) in const [
      (false, Size(390, 844), 1.0),
      (true, Size(320, 640), 1.3),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;

      final task = TaskProvider();
      final focus = FocusProvider();
      final themeProvider = ThemeProvider();
      final streak = StreakProvider(ownerId: 'habitat_$isDark');
      await streak.restore();

      try {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
            ),
            child: MultiProvider(
              providers: [
                ChangeNotifierProvider<TaskProvider>.value(value: task),
                ChangeNotifierProvider<FocusProvider>.value(value: focus),
                ChangeNotifierProvider<ThemeProvider>.value(
                  value: themeProvider,
                ),
              ],
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: isDark),
                home: HomeScreen(api: _mockApi(), embeddedInShell: true),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(MelbelHabitatBanner), findsOneWidget);
        expect(find.byKey(const ValueKey('melbel_room_scene')), findsOneWidget);
        expect(find.byType(MelbelMascot), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
            ),
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: Scaffold(
                body: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    MelbelHabitatBanner(
                      greeting: 'Chào buổi sáng',
                      compactDate: '02/12/2026',
                      expression: CatExpression.happy,
                      streak: streak,
                      onPetted: (_) {},
                      onTapStreak: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Mở chuỗi tập trung'), findsNothing);
        expect(find.byIcon(Icons.local_fire_department_rounded), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        task.dispose();
        focus.dispose();
        themeProvider.dispose();
        streak.dispose();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    }
  });

  testWidgets('MelbelDashedCard & MelbelStickerBadge render and fire onTap',
      (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: Column(
            children: [
              const MelbelStickerBadge(
                icon: Icons.bolt_rounded,
                backgroundColor: Color(0xFFEAE1FC),
                iconColor: Color(0xFF5A38B0),
              ),
              MelbelDashedCard(
                label: 'Bắt đầu mảng mới',
                onTap: () => tapped = true,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(MelbelStickerBadge), findsOneWidget);
    expect(find.text('Bắt đầu mảng mới'), findsOneWidget);
    await tester.tap(find.text('Bắt đầu mảng mới'));
    expect(tapped, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'HomeScreen full-bleed Finch layout omits MelbelAppBar, renders sticker cards & Remaining Today uncollapsed without overflow',
      (tester) async {
    final now = DateTime.now();
    final s1Start = now.add(const Duration(minutes: 45));
    final s2Start = now.add(const Duration(hours: 2));
    final sameDay2 = DateUtils.isSameDay(now, s2Start);
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/schedule') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'items': [
                      {
                        'session_id': 'sess-finch-1',
                        'task_id': 'task-f1',
                        'task_title': 'Ôn thi cuối kỳ môn Hệ điều hành',
                        'step_title': 'Đọc lướt lý thuyết 3 trang',
                        'status': 'scheduled',
                        'scheduled_start': s1Start.toUtc().toIso8601String(),
                        'scheduled_end': s1Start
                            .add(const Duration(minutes: 15))
                            .toUtc()
                            .toIso8601String(),
                        'work_seconds': 900,
                        'rest_seconds': 300,
                        'micro_task_text': 'Mở slide',
                      },
                      {
                        'session_id': 'sess-finch-2',
                        'task_id': 'task-f1',
                        'task_title': 'Ôn thi cuối kỳ môn Hệ điều hành',
                        'step_title': 'Làm bài tập chương bộ nhớ',
                        'status': 'scheduled',
                        'scheduled_start': s2Start.toUtc().toIso8601String(),
                        'scheduled_end': s2Start
                            .add(const Duration(minutes: 25))
                            .toUtc()
                            .toIso8601String(),
                        'work_seconds': 1500,
                        'rest_seconds': 300,
                        'micro_task_text': 'Mở vở bài tập',
                      },
                    ],
                  },
                },
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': null},
            ));
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);

    for (final (isDark, size, scale) in const [
      (false, Size(390, 844), 1.0),
      (true, Size(320, 640), 1.3),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      final task = TaskProvider();
      final focus = FocusProvider();
      final streak = StreakProvider(ownerId: 'finch_home_$isDark');
      await streak.restore();

      try {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
            ),
            child: MultiProvider(
              providers: [
                ChangeNotifierProvider<TaskProvider>.value(value: task),
                ChangeNotifierProvider<FocusProvider>.value(value: focus),
                ChangeNotifierProvider<StreakProvider>.value(value: streak),
              ],
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: isDark),
                home: HomeScreen(api: api, embeddedInShell: true),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(MelbelAppBar), findsNothing);
        expect(find.byType(MelbelHabitatBanner), findsOneWidget);
        expect(find.text('Hôm nay'), findsOneWidget);
        expect(find.text('Đọc lướt lý thuyết 3 trang'), findsOneWidget);
        for (final label in ['Hỏi lịch', 'Kho lưu trữ']) {
          expect(
            tester.getTopLeft(find.byTooltip(label)).dy,
            lessThan(tester.getTopLeft(find.text('Đọc lướt lý thuyết 3 trang')).dy),
          );
        }
        expect(find.text('Bắt đầu · 15p'), findsOneWidget);
        if (sameDay2) {
          expect(find.text('Làm bài tập chương bộ nhớ'), findsOneWidget);
          expect(find.text('Còn lại hôm nay'), findsOneWidget);
        }
        expect(find.byIcon(Icons.play_circle_outline_rounded), findsOneWidget);
        if (sameDay2) {
          expect(find.byIcon(Icons.schedule_rounded), findsWidgets);
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        task.dispose();
        focus.dispose();
        streak.dispose();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    }
  });

  testWidgets(
      'AccountScreen renders handoff Personal card with MelbelAvatarFrame, omits peeking cat, and preserves 4 utility rows',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final auth = AuthService();
    final theme = ThemeProvider();
    final focus = FocusProvider();
    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'acc_finch');
    await streak.restore();

    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AuthService>.value(value: auth),
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: AccountScreen(api: _mockApi(), embeddedInShell: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('personal-reminder')), findsNothing);
      expect(find.byKey(const ValueKey('account-card')), findsOneWidget);
      expect(find.byType(MelbelAvatarFrame), findsOneWidget);
      expect(find.text('Kho lưu trữ'), findsOneWidget);
      expect(find.text('Google Calendar'), findsOneWidget);
      expect(find.text('Cài đặt trợ lý'), findsOneWidget);
      expect(find.text('Thiết lập ban đầu'), findsNothing);
      expect(find.text('Nhịp đồng hành'), findsNothing);
      expect(find.text('Giao diện'), findsNothing);
      expect(find.text('Trợ giúp & Hướng dẫn'), findsOneWidget);
      expect(find.byWidgetPredicate(
        (w) => w is MelbelMascot && w.pose == MelbelPose.peeking,
      ), findsNothing);
      expect(find.text('Chuỗi ngày'), findsNothing);
      expect(find.text('Trạng thái kết nối'), findsNothing);
      expect(find.text('Tự động đổi màu tối từ 18:00–06:00.'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      auth.dispose();
      theme.dispose();
      focus.dispose();
      task.dispose();
      streak.dispose();
    }
  });

  testWidgets(
      'FocusLaunchpadHero & FocusWarmupDeck are borderless in normal contrast and keep >= 1.5 border in highContrast',
      (tester) async {
    final start = DateTime(2027, 2, 1, 9, 0);
    final session = FocusSessionInfo(
      sessionId: 'sess-border-check',
      taskTitle: 'Thiết kế',
      stepTitle: 'Kiểm tra thẻ',
      scheduledStart: start,
      scheduledEnd: start.add(const Duration(minutes: 25)),
      workSeconds: 1500,
      restSeconds: 300,
      microTaskText: 'Mở app',
      segments: const [],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          body: ListView(
            children: [
              FocusLaunchpadHero(
                session: session,
                mode: FocusLaunchpadMode.ready,
              ),
              FocusWarmupDeck(
                session: session,
                isRunning: false,
                remainingSeconds: 120,
                progress: 0.0,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final normalHeroDec = tester
        .widget<Container>(
          find
              .descendant(
                of: find.byType(FocusLaunchpadHero),
                matching: find.byType(Container),
              )
              .first,
        )
        .decoration as BoxDecoration;
    expect(normalHeroDec.border, isNull);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(highContrast: true),
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: Scaffold(
            body: ListView(
              children: [
                FocusLaunchpadHero(
                  session: session,
                  mode: FocusLaunchpadMode.ready,
                ),
                FocusWarmupDeck(
                  session: session,
                  isRunning: false,
                  remainingSeconds: 120,
                  progress: 0.0,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final hcHeroDec = tester
        .widget<Container>(
          find
              .descendant(
                of: find.byType(FocusLaunchpadHero),
                matching: find.byType(Container),
              )
              .first,
        )
        .decoration as BoxDecoration;
    expect((hcHeroDec.border as Border).top.width, greaterThanOrEqualTo(1.5));
    expect(tester.takeException(), isNull);
  });

  test(
      'MelbelFinchColors matches exact CAT STUDY Handoff v1.0 Light & Dark tokens',
      () {
    expect(MelbelFinchColors.bg(false), const Color(0xFFF3E7FC));
    expect(MelbelFinchColors.bg(true), const Color(0xFF251C33));
    expect(MelbelFinchColors.wall(false), const Color(0xFFEFDEFC));
    expect(MelbelFinchColors.wall(true), const Color(0xFF30213E));
    expect(MelbelFinchColors.surface(false), const Color(0xFFFFFCF6));
    expect(MelbelFinchColors.surface(true), const Color(0xFF35283F));
    expect(MelbelFinchColors.text(false), const Color(0xFF321344));
    expect(MelbelFinchColors.text(true), const Color(0xFFF4EDF9));
    expect(MelbelFinchColors.secondary(false), const Color(0xFF705582));
    expect(MelbelFinchColors.secondary(true), const Color(0xFFC5B3D6));
    expect(MelbelFinchColors.primary(false), const Color(0xFF7040CB));
    expect(MelbelFinchColors.primary(true), const Color(0xFFD0ACF5));
    expect(MelbelFinchColors.onPrimary(false), const Color(0xFFFFFFFF));
    expect(MelbelFinchColors.onPrimary(true), const Color(0xFF28153D));
    expect(MelbelFinchColors.soft(false), const Color(0xFFE8DAFA));
    expect(MelbelFinchColors.soft(true), const Color(0xFF49335F));
    expect(MelbelFinchColors.gold(false), const Color(0xFFF5B923));
    expect(MelbelFinchColors.gold(true), const Color(0xFFDDB661));
    expect(MelbelFinchColors.goldSoft(false), const Color(0xFFFFF0C8));
    expect(MelbelFinchColors.goldSoft(true), const Color(0xFF594424));
    expect(MelbelFinchColors.onGold(false), const Color(0xFF7A4B08));
    expect(MelbelFinchColors.onGold(true), const Color(0xFFFFE09A));
    expect(MelbelFinchColors.track(false), const Color(0xFFE5DDE9));
    expect(MelbelFinchColors.track(true), const Color(0xFF241D30));
    expect(MelbelFinchColors.line(false), const Color(0xFFD4C2E2));
    expect(MelbelFinchColors.line(true), const Color(0xFF665174));

    for (final isDark in [false, true]) {
      final canvas = MelbelFinchColors.homeCanvasTop(isDark);
      final cta = MelbelFinchColors.homeCtaFill(isDark);
      expect(canvas.g,
          lessThanOrEqualTo(canvas.r > canvas.b ? canvas.r : canvas.b));
      expect((cta.g * 255).round(), lessThan((cta.b * 255).round()));
      for (var i = 0; i < 4; i++) {
        final (bg, fg) = MelbelFinchColors.stickerPair(i, isDark: isDark);
        expect(bg.g, lessThanOrEqualTo(bg.r > bg.b ? bg.r : bg.b));
        expect(fg.g, lessThanOrEqualTo(fg.r > fg.b ? fg.r : fg.b));
      }
    }
  });

  testWidgets(
      'CAT STUDY Handoff v1.0: 390x844 geometry, 5/7 streak ratio, 0-shift Light/Dark toggle, and 360/430 1.3x/2.0x stress QA',
      (tester) async {
    final now = DateTime.now();
    final todayBase = DateTime(now.year, now.month, now.day);
    final s1 = todayBase.add(const Duration(hours: 21, minutes: 0));
    final s2 = todayBase.add(const Duration(hours: 21, minutes: 30));
    final s3 = todayBase.add(const Duration(hours: 22, minutes: 30));
    final useSafeHours = now.isBefore(s1);
    final start1 = useSafeHours ? s1 : now.add(const Duration(minutes: 10));
    final start2 = useSafeHours ? s2 : now.add(const Duration(minutes: 40));
    final start3 = useSafeHours ? s3 : now.add(const Duration(minutes: 95));

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/schedule') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'items': [
                      {
                        'session_id': 'sess-qa-1',
                        'task_id': 'task-qa',
                        'task_title': 'Học thuyết học máy',
                        'step_title':
                            'Đọc lý thuyết & tóm tắt chương rất dài để kiểm tra co giãn',
                        'status': 'scheduled',
                        'scheduled_start': start1.toUtc().toIso8601String(),
                        'scheduled_end': start1
                            .add(const Duration(minutes: 15))
                            .toUtc()
                            .toIso8601String(),
                        'work_seconds': 900,
                        'rest_seconds': 300,
                      },
                      {
                        'session_id': 'sess-qa-2',
                        'task_id': 'task-qa',
                        'task_title': 'Mạng Bayes',
                        'step_title':
                            'Tổng hợp mạng Bayes và công thức xác suất',
                        'status': 'scheduled',
                        'scheduled_start': start2.toUtc().toIso8601String(),
                        'scheduled_end': start2
                            .add(const Duration(minutes: 45))
                            .toUtc()
                            .toIso8601String(),
                        'work_seconds': 2700,
                        'rest_seconds': 300,
                      },
                      {
                        'session_id': 'sess-qa-3',
                        'task_id': 'task-qa',
                        'task_title': 'Ôn tập',
                        'step_title': 'Ôn tập kiến thức',
                        'status': 'scheduled',
                        'scheduled_start': start3.toUtc().toIso8601String(),
                        'scheduled_end': start3
                            .add(const Duration(minutes: 30))
                            .toUtc()
                            .toIso8601String(),
                        'work_seconds': 1800,
                        'rest_seconds': 300,
                      },
                    ],
                  },
                },
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': null},
            ));
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);

    SharedPreferences.setMockInitialValues({
      'proplan.streak.v1.qa_handoff': jsonEncode({
        'current_streak': 5,
        'longest_streak': 5,
        'last_active_date_key': StreakProvider.dateKey(now),
      }),
    });

    // 1. Strict 390x844 Light & Dark geometry + 5/7 ratio + 0 layout shift
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    final task = TaskProvider();
    final focus = FocusProvider();
    final streak = StreakProvider(ownerId: 'qa_handoff');
    final theme = ThemeProvider();
    await streak.restore();

    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
          ],
          child: AnimatedBuilder(
            animation: theme,
            builder: (context, _) => MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 844),
                padding: EdgeInsets.only(top: 44, bottom: 20),
                textScaler: TextScaler.linear(1.0),
              ),
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: theme.isDark),
                home: HomeScreen(api: api, embeddedInShell: false),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final roomFinder = find.byKey(const ValueKey('melbel_room_scene'));
      expect(roomFinder, findsOneWidget);
      final roomRectLight = tester.getRect(roomFinder);
      expect(roomRectLight.width, 390.0);
      expect((roomRectLight.height - 206.143).abs(), lessThanOrEqualTo(1.0));
      expect((roomRectLight.top - 100.0).abs(), lessThanOrEqualTo(1.0));

      expect(find.text('Chuỗi 5 ngày'), findsOneWidget);
      expect(find.byIcon(Icons.local_fire_department_rounded), findsOneWidget);
      expect(find.text('5 / 7'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(MelbelHabitatBanner),
          matching: find.byIcon(Icons.chevron_right_rounded),
        ),
        findsNothing,
      );
      expect(
        find.ancestor(
          of: find.text('Chuỗi 5 ngày'),
          matching: find.byType(InkWell),
        ),
        findsNothing,
      );

      final navRect = tester.getRect(find.byType(MelbelFloatingNavBar));
      expect(navRect.width, 390.0);
      expect(tester.takeException(), isNull);

      // Toggle Light -> Dark and verify zero layout shift
      await tester.tap(find.byType(MelbelThemeTogglePill));
      await tester.pumpAndSettle();

      final roomRectDark = tester.getRect(roomFinder);
      expect(
          (roomRectDark.top - roomRectLight.top).abs(), lessThanOrEqualTo(0.1));
      expect((roomRectDark.height - roomRectLight.height).abs(),
          lessThanOrEqualTo(0.1));
      expect(tester.takeException(), isNull);

      // 2. Stress QA across 360/430px widths and 1.3x / 2.0x text scales
      for (final (size, scale) in const [
        (Size(360, 640), 1.3),
        (Size(430, 932), 2.0),
      ]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ],
            child: MediaQuery(
              data: MediaQueryData(
                size: size,
                textScaler: TextScaler.linear(scale),
              ),
              child: MaterialApp(
                theme: MelbelTheme.themeFor(isDark: scale > 1.5),
                home: HomeScreen(api: api, embeddedInShell: false),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(HomeScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      task.dispose();
      focus.dispose();
      streak.dispose();
      theme.dispose();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    }
  });

  testWidgets(
      'Universal Melbel pet animation & outfit sync across Home, Account, Help, ThoughtInbox, Settings, and TaskSummary',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final now = DateTime.now();
    SharedPreferences.setMockInitialValues({
      'proplan.streak.v1.universal_pet': jsonEncode({
        'current_streak': 30,
        'longest_streak': 30,
        'equipped_outfit_month': 1,
        'last_active_date_key': StreakProvider.dateKey(now),
      }),
    });

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/schedule') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {'items': <Map<String, dynamic>>[]}
                },
              ));
              return;
            }
            if (options.path == '/health') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {'status': 'ok', 'database': 'ok'},
              ));
              return;
            }
            if (options.path == '/preferences') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {
                    'work_interval_seconds': 1500,
                    'rest_interval_seconds': 300,
                    'buffer_multiplier': 1.2,
                    'reminder_offsets': [15, 5],
                    'reminder_style': 'gentle',
                    'revision': 1,
                  },
                },
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': null},
            ));
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;

    final auth = AuthService();
    final theme = ThemeProvider();
    final focus = FocusProvider();
    final task = TaskProvider();
    final streak = StreakProvider(ownerId: 'universal_pet');
    await streak.restore();
    expect(streak.equippedOutfitMonth, 1);

    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-universal-pet',
        stage: 'collecting',
        summary: {'title': 'Ôn thi CTDL', 'scope': '3 chương'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Ôn thi CTDL',
      ),
    );
    task.setDeadline(now.add(const Duration(days: 5)));

    Finder outfitOneSvgInMascot(Finder mascotFinder) => find.descendant(
          of: mascotFinder,
          matching: find.byWidgetPredicate(
            (w) =>
                w is SvgPicture &&
                w.bytesLoader is SvgAssetLoader &&
                (w.bytesLoader as SvgAssetLoader).assetName ==
                    'assets/melbel_outfits/outfit_01.svg',
          ),
        );

    Widget wrapProviders(Widget home) => MultiProvider(
          providers: [
            ChangeNotifierProvider<AuthService>.value(value: auth),
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: home,
          ),
        );

    try {
      // 1. HomeScreen: room scene greeting, tap, horizontal stroke, long-press cuddle, outfit_01 sync
      await tester.pumpWidget(
        wrapProviders(HomeScreen(api: api, embeddedInShell: false)),
      );
      await tester.pumpAndSettle();

      final homeMascot = find.byType(MelbelMascot);
      expect(find.byKey(const ValueKey('melbel_room_scene')), findsOneWidget);
      expect(homeMascot, findsOneWidget);
      expect(find.text('Chưa có phiên đã chốt'), findsOneWidget);
      expect(outfitOneSvgInMascot(homeMascot), findsOneWidget);

      await tester.tap(homeMascot);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('meo~'), findsOneWidget);
      expect(
        MelbelMascot.companionWhispers
            .any((w) => find.text(w).evaluate().isNotEmpty),
        isFalse,
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 2. AccountScreen renders MelbelAvatarFrame (no peeking MelbelMascot).
      await tester.pumpWidget(
        wrapProviders(AccountScreen(api: api, embeddedInShell: true)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(MelbelAvatarFrame), findsOneWidget);
      expect(find.byType(MelbelMascot), findsNothing);
      expect(tester.takeException(), isNull);

      // 3. HelpScreen, TaskSummaryScreen keep non-interactive MelbelMascot
      for (final screen in [
        const HelpScreen(),
        const TaskSummaryScreen(),
      ]) {
        await tester.pumpWidget(wrapProviders(screen));
        await tester.pumpAndSettle();

        final mascots = find.byType(MelbelMascot);
        expect(mascots, findsAtLeastNWidgets(1));
        expect(outfitOneSvgInMascot(mascots.first), findsOneWidget);
        expect(tester.widget<MelbelMascot>(mascots.first).interactive, isFalse);

        await tester.ensureVisible(mascots.first);
        await tester.tap(mascots.first);
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('meo~'), findsNothing);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      Finder findBundledPng(String assetPath) => find.byWidgetPredicate((w) {
            if (w is! Image) return false;
            var provider = w.image;
            if (provider is ResizeImage) {
              provider = provider.imageProvider;
            }
            return provider is AssetImage && provider.assetName == assetPath;
          });

      // 3b. ThoughtInboxScreen uses handoff cat_in_box PNG; SettingsScreen uses clock_and_cat PNG
      await tester.pumpWidget(wrapProviders(const ThoughtInboxScreen()));
      await tester.pumpAndSettle();
      expect(findBundledPng(MelbelAssets.catInBox), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(wrapProviders(SettingsScreen(api: api)));
      await tester.pumpAndSettle();
      expect(findBundledPng(MelbelAssets.clockAndCat), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      auth.dispose();
      theme.dispose();
      focus.dispose();
      task.dispose();
      streak.dispose();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    }
  });

  testWidgets(
      '13-screen UI overhaul renders cleanly in Light & Dark modes with interactive controls',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/preferences') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {
                    'work_interval_seconds': 900,
                    'rest_interval_seconds': 300,
                    'buffer_multiplier': 1.2,
                    'reminder_offsets': [600, 300],
                    'reminder_style': 'gentle',
                    'revision': 1,
                  },
                },
              ));
              return;
            }
            if (options.path == '/suggestions/current') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {
                    'suggestion_id': 'sug-ui-overhaul',
                    'suggestion_revision': 1,
                    'kind': 'buffer_multiplier',
                    'current_value': 1.2,
                    'suggested_value': 1.4,
                    'reason': 'Giúp lịch nhẹ thở hơn.',
                    'status': 'pending',
                  },
                },
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': null},
            ));
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final theme = ThemeProvider();

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;

    try {
      for (final isDark in [false, true]) {
        // 1. SettingsScreen steppers + peeking Melbel
        await tester.pumpWidget(
          ChangeNotifierProvider<ThemeProvider>.value(
            value: theme,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: SettingsScreen(api: api),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Thêm thời gian dự phòng'), findsOneWidget);
        expect(find.text('15 phút'), findsOneWidget);
        expect(find.text('5 phút'), findsOneWidget);
        await tester.tap(find.byTooltip('Tăng Tập trung'));
        await tester.pumpAndSettle();
        expect(find.text('20 phút'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 2. HelpScreen live search & 2x2 shortcut cards
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: isDark),
            home: const HelpScreen(),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Kho lưu trữ'), findsOneWidget);
        expect(find.text('Chuỗi ngày'), findsOneWidget);
        await tester.enterText(
          find.byWidgetPredicate(
            (w) =>
                w is TextField && w.decoration?.hintText == 'Bạn cần tìm gì?',
          ),
          'trễ giờ',
        );
        await tester.pumpAndSettle();
        expect(find.text('Nếu tôi trễ giờ hẹn thì sao?'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 3. CalendarVoiceQuestionScreen restored GitHub layout
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: isDark),
            home: const CalendarVoiceQuestionScreen(),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Chạm để hỏi lịch'), findsOneWidget);
        expect(find.text('Hỏi lịch theo ngày'), findsOneWidget);
        expect(find.text('Xem lịch ngày này'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 4. ScheduleComparisonScreen restored GitHub layout
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: isDark),
            home: ScheduleComparisonScreen(
              reason: 'Xem lại lịch',
              api: AdaptationApi(api),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('LỊCH ĐỀ XUẤT'), findsOneWidget);
        expect(find.text('Chưa có đề xuất đổi lịch.'), findsOneWidget);
        expect(find.text('Mở lịch hiện tại'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 5. SetupFlowScreen step 0 live room scene preview & radio options
        await tester.pumpWidget(
          ChangeNotifierProvider<ThemeProvider>.value(
            value: theme,
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: const SetupFlowScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Chọn không gian của bạn'), findsOneWidget);
        expect(find.text('Chuyển tối từ 18:00 đến 06:00.'), findsOneWidget);
        expect(find.text('Bạn có thể đổi sau.'), findsOneWidget);
        expect(find.byType(MelbelMascot), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    }
  });

  testWidgets(
      'Restores Be Vietnam Pro typography and animates all 5 active custom Melbel poses on pet in Light & Dark modes',
      (tester) async {
    expect(
      MelbelTheme.themeFor(isDark: false).textTheme.bodyMedium?.fontFamily,
      'Be Vietnam Pro',
    );
    expect(
      MelbelTheme.themeFor(isDark: true).textTheme.bodyMedium?.fontFamily,
      'Be Vietnam Pro',
    );

    const expectedBaseAssets = <(MelbelPose, String)>[
      (MelbelPose.peeking, 'assets/melbel_svg/cat_pose_peeking_neutral.svg'),
      (MelbelPose.boxPeek, 'assets/melbel_svg/cat_pose_box_neutral.svg'),
      (MelbelPose.perched, 'assets/melbel_svg/cat_pose_perched_neutral.svg'),
      (
        MelbelPose.curiousRight,
        'assets/melbel_svg/cat_pose_curious_neutral.svg'
      ),
      (MelbelPose.proudScarf, 'assets/melbel_svg/cat_pose_scarf_neutral.svg'),
    ];
    const expectedHappyAssets = <(MelbelPose, String)>[
      (MelbelPose.peeking, 'assets/melbel_svg/cat_pose_peeking_happy.svg'),
      (MelbelPose.boxPeek, 'assets/melbel_svg/cat_pose_box_happy.svg'),
      (MelbelPose.perched, 'assets/melbel_svg/cat_pose_perched_happy.svg'),
      (MelbelPose.curiousRight, 'assets/melbel_svg/cat_pose_curious_happy.svg'),
      (MelbelPose.proudScarf, 'assets/melbel_svg/cat_pose_scarf_happy.svg'),
    ];

    bool hasSvgAsset(String assetName) => find
        .byWidgetPredicate(
          (w) =>
              w is SvgPicture &&
              w.bytesLoader is SvgAssetLoader &&
              (w.bytesLoader as SvgAssetLoader).assetName == assetName,
        )
        .evaluate()
        .isNotEmpty;

    for (final isDark in [false, true]) {
      for (var i = 0; i < expectedBaseAssets.length; i++) {
        final (pose, baseAsset) = expectedBaseAssets[i];
        final (_, happyAsset) = expectedHappyAssets[i];
        String? whisper;

        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: isDark),
            home: Scaffold(
              body: Center(
                child: MelbelMascot(
                  pose: pose,
                  expression: CatExpression.neutral,
                  interactive: true,
                  showBackdrop: false,
                  onPetted: (msg) => whisper = msg,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(hasSvgAsset(baseAsset), isTrue, reason: 'Base $pose $isDark');

        await tester.tap(find.byType(MelbelMascot));
        await tester.pump(const Duration(milliseconds: 220));
        expect(whisper, isNotNull);
        expect(hasSvgAsset(happyAsset), isTrue, reason: 'Petted $pose $isDark');

        // Let the 1700ms pet relax timer expire cleanly before next iteration.
        await tester.pump(const Duration(milliseconds: 1800));
        expect(tester.takeException(), isNull);
      }

      // Equipping a monthly outfit still overlays cleanly on base sitting cat.
      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: isDark),
          home: const Scaffold(
            body: Center(
              child: MelbelMascot(
                pose: MelbelPose.proudScarf,
                outfitMonth: 1,
                showBackdrop: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(hasSvgAsset('assets/melbel_svg/cat_light_neutral.svg'), isTrue);
      expect(hasSvgAsset('assets/melbel_outfits/outfit_01.svg'), isTrue);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
      'Protruding MelbelPose.peeking head responds to pet() across AccountScreen, SettingsScreen, and CalendarScreen',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test'))
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (options.path == '/preferences') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {
                    'work_interval_seconds': 900,
                    'rest_interval_seconds': 300,
                    'buffer_multiplier': 1.2,
                    'reminder_offsets': [600, 300],
                    'reminder_style': 'gentle',
                    'revision': 1,
                  },
                },
              ));
              return;
            }
            if (options.path == '/suggestions/current') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {
                    'suggestion_id': 'sug-peeking-pet',
                    'suggestion_revision': 1,
                    'kind': 'buffer_multiplier',
                    'current_value': 1.2,
                    'suggested_value': 1.4,
                    'reason': 'Giúp lịch nhẹ thở hơn.',
                    'status': 'pending',
                  },
                },
              ));
              return;
            }
            if (options.path == '/schedule') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {
                  'data': {'items': <Map<String, dynamic>>[]}
                },
              ));
              return;
            }
            if (options.path == '/health') {
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {'status': 'ok', 'database': 'ok'},
              ));
              return;
            }
            handler.resolve(Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': null},
            ));
          },
        ),
      );
    final api = ApiClient(dio: dio, bindSession: false);
    final theme = ThemeProvider();
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'peeking-pet-test'),
      ownerId: 'peeking-pet-test',
    );
    final focus = FocusProvider(api: api, ownerId: 'peeking-pet-test');

    bool hasSvgAsset(String asset) {
      return tester
          .widgetList<SvgPicture>(find.byType(SvgPicture))
          .any((svg) => svg.bytesLoader.toString().contains(asset));
    }

    Widget wrapScreen(Widget child) {
      return MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>.value(value: theme),
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: child,
        ),
      );
    }

    try {
      final screens = <(String, Widget)>[
        ('SettingsScreen', SettingsScreen(api: api)),
      ];

      for (final (label, screen) in screens) {
        await tester.pumpWidget(wrapScreen(screen));
        await tester.pumpAndSettle();

        final peekingFinder = find.byWidgetPredicate(
          (w) => w is MelbelMascot && w.pose == MelbelPose.peeking,
        );
        expect(peekingFinder, findsOneWidget, reason: '$label peeking finder');
        expect(
          tester.widget<MelbelMascot>(peekingFinder).interactive,
          isFalse,
          reason: '$label Melbel must stay static outside HomeScreen',
        );

        final rect = tester.getRect(peekingFinder);
        await tester.tapAt(Offset(rect.center.dx, rect.top + 10));
        await tester.pump(const Duration(milliseconds: 220));

        expect(
          hasSvgAsset('assets/melbel_svg/cat_pose_peeking_happy.svg'),
          isFalse,
          reason: '$label tap should not switch Melbel to happy pose',
        );
        expect(find.text('meo~'), findsNothing, reason: '$label no meo~ badge');
        expect(tester.takeException(), isNull, reason: '$label no exceptions');

        await tester.pump(const Duration(milliseconds: 200));
      }

      await tester.pumpWidget(
        wrapScreen(CalendarScreen(client: api, embeddedInShell: true)),
      );
      await tester.pumpAndSettle();
      final calendarCat = find.byType(MelbelMascot);
      expect(calendarCat, findsOneWidget);
      expect(tester.widget<MelbelMascot>(calendarCat).interactive, isFalse);
      final calRect = tester.getRect(calendarCat);
      await tester.tapAt(Offset(calRect.center.dx, calRect.top + 10));
      await tester.pump(const Duration(milliseconds: 220));
      expect(hasSvgAsset('assets/melbel_svg/cat_light_happy.svg'), isFalse);
      expect(find.text('meo~'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      task.dispose();
      focus.dispose();
    }
  });

  testWidgets(
      'unified Home metrics, MelbelMorphSegmentedControl, and restored GitHub Calendar/Voice contracts hold',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final api = _mockApi();
    final theme = ThemeProvider();
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'unified-ui-test'),
      ownerId: 'unified-ui-test',
    );
    final focus = FocusProvider(api: api, ownerId: 'unified-ui-test');

    Widget wrap(Widget child) {
      return MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>.value(value: theme),
          ChangeNotifierProvider<TaskProvider>.value(value: task),
          ChangeNotifierProvider<FocusProvider>.value(value: focus),
        ],
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          darkTheme: MelbelTheme.themeFor(isDark: true),
          themeMode: theme.appearance == 'dark'
              ? ThemeMode.dark
              : theme.appearance == 'light'
                  ? ThemeMode.light
                  : ThemeMode.system,
          home: child,
        ),
      );
    }

    try {
      double? measuredGutter;
      await tester.pumpWidget(wrap(Builder(
        builder: (context) {
          measuredGutter = MelbelLayout.pageGutter(context);
          return const SizedBox.shrink();
        },
      )));
      expect(measuredGutter, 16.0);

      await tester.pumpWidget(
        wrap(AccountScreen(api: api, embeddedInShell: true)),
      );
      await tester.pumpAndSettle();

      expect(find.byType(MelbelGroupedListCard), findsOneWidget);
      expect(find.byType(MelbelListRow), findsWidgets);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: Center(
              child: MelbelMorphSegmentedControl<String>(
                options: const [
                  (value: 'light', label: 'Sáng', icon: Icons.light_mode_rounded),
                  (value: 'dark', label: 'Tối', icon: Icons.dark_mode_rounded),
                  (
                    value: 'system',
                    label: 'Tự động',
                    icon: Icons.brightness_auto_rounded,
                  ),
                ],
                selected: theme.appearance,
                onChanged: theme.setAppearance,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byType(MelbelMorphSegmentedControl<String>),
        findsOneWidget,
      );
      await tester.tap(find.text('Tối'));
      await tester.pumpAndSettle();
      expect(theme.appearance, 'dark');

      await tester.tap(find.text('Sáng'));
      await tester.pumpAndSettle();
      expect(theme.appearance, 'light');
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(wrap(const TaskEntryScreen()));
      await tester.pumpAndSettle();
      expect(find.byType(PlanningStageHeader), findsOneWidget);
      expect(find.byType(MelbelChatBlock), findsOneWidget);
      expect(find.byTooltip('Bắt đầu nói'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(wrap(const CalendarVoiceQuestionScreen()));
      await tester.pumpAndSettle();
      expect(find.text('Chạm để hỏi lịch'), findsOneWidget);
      expect(find.text('Xem lịch ngày này'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      task.dispose();
      focus.dispose();
    }
  });

  testWidgets(
      'MelbelFloatingNavBar clips every tab InkWell strictly inside antiAlias Material >= 48dp',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Scaffold(
          bottomNavigationBar: MelbelFloatingNavBar(
            selectedIndex: 0,
            onSelected: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final inkWells = find.descendant(
      of: find.byType(MelbelFloatingNavBar),
      matching: find.byType(InkWell),
    );
    expect(inkWells, findsNWidgets(5));

    for (final inkWell in tester.widgetList<InkWell>(inkWells)) {
      final wellFinder = find.byWidget(inkWell);
      final size = tester.getSize(wellFinder);
      expect(size.height, greaterThanOrEqualTo(48));

      final parentMaterial = tester.widget<Material>(
        find.ancestor(of: wellFinder, matching: find.byType(Material)).first,
      );
      expect(parentMaterial.clipBehavior, Clip.antiAlias);

      final innerContainers = tester.widgetList<Container>(
        find.descendant(of: wellFinder, matching: find.byType(Container)),
      );
      expect(innerContainers, isEmpty);
    }
  });

  for (final isDark in [false, true]) {
    testWidgets(
        'AccountScreen (MelbelAvatarFrame) & MelbelJournalTab render cleanly in Light/Dark (dark=$isDark)',
        (tester) async {
      tester.view.physicalSize = const Size(402, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final api = _mockApi();
      final auth = AuthService();
      final theme = ThemeProvider();
      final task = TaskProvider(
        planningApi: PlanningApi(client: api, ownerId: 'jp_smoke_$isDark'),
        ownerId: 'jp_smoke_$isDark',
      );
      final focus = FocusProvider(api: api, ownerId: 'jp_smoke_$isDark');
      final streak = StreakProvider(ownerId: 'jp_smoke_$isDark');
      await streak.restore();

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<AuthService>.value(value: auth),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: AccountScreen(api: api, embeddedInShell: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(MelbelAvatarFrame), findsOneWidget);
        expect(find.byKey(const ValueKey('personal-reminder')), findsNothing);
        expect(find.byKey(const ValueKey('account-card')), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<AuthService>.value(value: auth),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: const MelbelJournalTab(embeddedInShell: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Kỷ lục'), findsOneWidget);
        expect(find.text('Khiên'), findsOneWidget);
        expect(find.text('Tháng này'), findsOneWidget);
        expect(find.text('Các chặng tiến hoá cùng Melbel'), findsOneWidget);
        expect(find.text('Huy chương'), findsOneWidget);
        expect(find.text('Tủ đồ của Melbel'), findsOneWidget);
        expect(find.text('Trang phục 12 tháng'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        auth.dispose();
        theme.dispose();
        task.dispose();
        focus.dispose();
        streak.dispose();
      }
    });
  }

  testWidgets(
    'ThoughtInbox, GoogleCalendar, and Settings handoff UI render cleanly in Light & Dark',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final dio = Dio(BaseOptions(baseUrl: 'http://localhost:8000/api/v1'))
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              if (options.path == '/preferences') {
                handler.resolve(Response(
                  requestOptions: options,
                  statusCode: 200,
                  data: const {
                    'data': {
                      'work_interval_seconds': 1500,
                      'rest_interval_seconds': 300,
                      'buffer_multiplier': 1.2,
                      'reminder_offsets': [15, 5],
                      'reminder_style': 'gentle',
                      'revision': 1,
                    },
                  },
                ));
                return;
              }
              handler.resolve(Response(
                requestOptions: options,
                statusCode: 200,
                data: const {'data': null},
              ));
            },
          ),
        );
      final api = ApiClient(dio: dio, bindSession: false);

      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final auth = AuthService();
      final theme = ThemeProvider();
      final focus = FocusProvider();
      final task = TaskProvider();
      final streak = StreakProvider(ownerId: 'tcs_handoff_test');
      await streak.restore();

      Finder assetImageFinder(String assetPath) => find.byWidgetPredicate((w) {
            if (w is! Image) return false;
            var provider = w.image;
            if (provider is ResizeImage) {
              provider = provider.imageProvider;
            }
            return provider is AssetImage && provider.assetName == assetPath;
          });

      Widget wrapThemed(Widget child, {required bool isDark}) => MultiProvider(
            providers: [
              ChangeNotifierProvider<AuthService>.value(value: auth),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: child,
            ),
          );

      try {
        for (final isDark in [false, true]) {
          await theme.setAppearance(isDark ? 'dark' : 'light');

          // 1. ThoughtInboxScreen
          await tester.pumpWidget(
            wrapThemed(const ThoughtInboxScreen(), isDark: isDark),
          );
          await tester.pumpAndSettle();
          expect(find.text('Kho lưu trữ'), findsOneWidget);
          expect(find.text('Cất ý tưởng'), findsOneWidget);
          expect(find.byTooltip('Cất suy nghĩ'), findsOneWidget);
          expect(assetImageFinder(MelbelAssets.catInBox), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 2. GoogleCalendarScreen hero + copy (plus standalone empty-state hero check)
          await tester.pumpWidget(
            wrapThemed(const GoogleCalendarScreen(), isDark: isDark),
          );
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('Google Calendar'), findsOneWidget);
          expect(tester.takeException(), isNull);

          await tester.pumpWidget(
            wrapThemed(
              const Scaffold(
                body: Column(
                  children: [
                    MelbelWaveHeroBand(
                      height: 173,
                      child: Row(
                        children: [
                          Expanded(child: Text('Đồng bộ lịch\nGoogle')),
                          MelbelCalendarHeroArt(
                            width: 184,
                            height: 142,
                            assetPath: MelbelAssets.calendarCat,
                          ),
                        ],
                      ),
                    ),
                    Text('ProPlan VA'),
                  ],
                ),
              ),
              isDark: isDark,
            ),
          );
          await tester.pump();
          expect(find.text('Đồng bộ lịch\nGoogle'), findsOneWidget);
          expect(find.text('ProPlan VA'), findsOneWidget);
          expect(assetImageFinder(MelbelAssets.calendarCat), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 3. SettingsScreen
          await tester.pumpWidget(
            wrapThemed(SettingsScreen(api: api), isDark: isDark),
          );
          await tester.pumpAndSettle();
          expect(find.text('Cài đặt'), findsOneWidget);
          expect(find.text('Nhịp làm việc'), findsOneWidget);
          expect(find.text('Thẻ nhịp tập trung ở Trang chủ'), findsOneWidget);
          expect(find.byTooltip('Tăng Tập trung'), findsOneWidget);
          expect(find.byTooltip('Giảm Tập trung'), findsOneWidget);
          expect(find.text('Giao diện'), findsNothing);
          expect(assetImageFinder(MelbelAssets.clockAndCat), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        auth.dispose();
        theme.dispose();
        task.dispose();
        focus.dispose();
        streak.dispose();
      }
    },
  );

  testWidgets(
    'NavBar Dark shell removes outer card, labeled tabs have equal touch areas, ThemeTogglePill aligns across all screens, and Calendar paws render unclipped',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final api = _mockApi();
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final auth = AuthService();
      final theme = ThemeProvider();
      await theme.setAppearance('dark');
      final task = TaskProvider(
        planningApi: PlanningApi(client: api, ownerId: 'nav_pill_polish'),
        ownerId: 'nav_pill_polish',
      );
      final focus = FocusProvider(api: api, ownerId: 'nav_pill_polish');
      final streak = StreakProvider(ownerId: 'nav_pill_polish');
      await streak.restore();

      Widget wrapScreen(Widget child, {required bool isDark}) => MultiProvider(
            providers: [
              ChangeNotifierProvider<AuthService>.value(value: auth),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<TaskProvider>.value(value: task),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: isDark),
              home: child,
            ),
          );

      try {
        // 1. Dark Mode NavBar: transparent outer Material + uniform hit targets
        await tester.pumpWidget(
          wrapScreen(
            Scaffold(
              bottomNavigationBar: MelbelFloatingNavBar(
                selectedIndex: 0,
                onSelected: (_) {},
              ),
              body: const SizedBox.shrink(),
            ),
            isDark: true,
          ),
        );
        await tester.pumpAndSettle();

        final navMaterials = tester.widgetList<Material>(
          find.descendant(
            of: find.byType(MelbelFloatingNavBar),
            matching: find.byType(Material),
          ),
        );
        expect(navMaterials.first.type, MaterialType.transparency);

        final navInkWells = find.descendant(
          of: find.byType(MelbelFloatingNavBar),
          matching: find.byType(InkWell),
        );
        expect(navInkWells, findsNWidgets(5));
        for (final inkWell in tester.widgetList<InkWell>(navInkWells)) {
          final size = tester.getSize(find.byWidget(inkWell));
          expect(size.width, greaterThanOrEqualTo(48.0));
          expect(size.height, greaterThanOrEqualTo(48.0));
          expect(size.width, closeTo(tester.getSize(navInkWells.first).width, 0.01));
          expect(size.height, tester.getSize(navInkWells.first).height);
        }
        expect(tester.takeException(), isNull);

        // 2. ThemeTogglePill stays at exact same Rect across Home, Calendar, Journal, Account, TaskEntry, ThoughtInbox, GoogleCalendar, Settings
        await theme.setAppearance('light');
        Rect? baselineSlotRect;
        Rect? baselineVisualRect;

        final screens = <Widget>[
          HomeScreen(api: api, embeddedInShell: true),
          CalendarScreen(client: api, embeddedInShell: true),
          const MelbelJournalTab(embeddedInShell: true),
          AccountScreen(api: api, embeddedInShell: true),
          const TaskEntryScreen(),
          const ThoughtInboxScreen(),
          const GoogleCalendarScreen(),
          SettingsScreen(api: api),
        ];

        for (final screen in screens) {
          await tester.pumpWidget(wrapScreen(screen, isDark: false));
          await tester.pump(const Duration(milliseconds: 350));

          final pillFinder = find.byType(MelbelThemeTogglePill);
          expect(pillFinder, findsOneWidget);
          final slotRect = tester.getRect(pillFinder);
          final visualRect = tester.getRect(
            find
                .descendant(
                  of: pillFinder,
                  matching: find.byType(Material),
                )
                .first,
          );
          expect(visualRect.width, 88.0);
          expect(visualRect.height, 40.0);

          if (baselineSlotRect == null) {
            baselineSlotRect = slotRect;
            baselineVisualRect = visualRect;
          } else {
            expect((slotRect.left - baselineSlotRect.left).abs(),
                lessThanOrEqualTo(0.5));
            expect((slotRect.top - baselineSlotRect.top).abs(),
                lessThanOrEqualTo(0.5));
            expect((visualRect.left - baselineVisualRect!.left).abs(),
                lessThanOrEqualTo(0.5));
            expect((visualRect.top - baselineVisualRect.top).abs(),
                lessThanOrEqualTo(0.5));
          }
          expect(tester.takeException(), isNull);
        }

        // 3. CalendarScreen renders paws cleanly in Light & Dark
        for (final isDark in [false, true]) {
          await theme.setAppearance(isDark ? 'dark' : 'light');
          await tester.pumpWidget(
            wrapScreen(
              CalendarScreen(client: api, embeddedInShell: true),
              isDark: isDark,
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.byWidgetPredicate(
              (w) => w is CustomPaint && w.painter is MelbelPawPainter,
            ),
            findsAtLeastNWidgets(1),
          );
          expect(tester.takeException(), isNull);
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        auth.dispose();
        theme.dispose();
        task.dispose();
        focus.dispose();
        streak.dispose();
      }
    },
  );

  testWidgets(
    'FocusScreen renders flat zero-gradient MelbelFocusTimerRing in active, breakTime, and recovery across Light & Dark',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      tester.view.physicalSize = const Size(430, 932);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final now = DateTime.now();
      final session = FocusSessionInfo(
        sessionId: 'sess-flat-ring',
        taskId: 'task-flat-ring',
        taskTitle: 'Ôn tập cuối kỳ môn Trí tuệ nhân tạo (CS106)',
        stepTitle: 'Tóm tắt thuật toán A* và tìm kiếm đối kháng',
        scheduledStart: now,
        scheduledEnd: now.add(const Duration(minutes: 25)),
        workSeconds: 1500,
        restSeconds: 300,
        microTaskText: 'Mở ghi chú chương 3',
        segments: const [
          SessionSegmentModel(
            orderIndex: 0,
            kind: 'work',
            durationSeconds: 1500,
          ),
          SessionSegmentModel(
            orderIndex: 1,
            kind: 'rest',
            durationSeconds: 300,
          ),
        ],
      );

      final task = TaskProvider();
      final theme = ThemeProvider();
      final streak = StreakProvider(ownerId: 'flat_ring_qa');
      await streak.restore();

      try {
        for (final isDark in [false, true]) {
          await theme.setAppearance(isDark ? 'dark' : 'light');
          for (final stage in const [
            FocusStage.active,
            FocusStage.breakTime,
            FocusStage.recovery,
          ]) {
            final focus = _WorkshopFocusProvider(
              testStage: stage,
              testSession: session,
            );
            await tester.pumpWidget(
              MultiProvider(
                providers: [
                  ChangeNotifierProvider<ThemeProvider>.value(value: theme),
                  ChangeNotifierProvider<TaskProvider>.value(value: task),
                  ChangeNotifierProvider<FocusProvider>.value(value: focus),
                  ChangeNotifierProvider<StreakProvider>.value(value: streak),
                ],
                child: MaterialApp(
                  theme: MelbelTheme.themeFor(isDark: isDark),
                  home: const FocusScreen(),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 200));
            expect(find.byType(MelbelFocusTimerRing), findsOneWidget);
            if (stage == FocusStage.recovery) {
              expect(find.text('Quay lại phiên đang làm'), findsOneWidget);
              expect(find.text('Mở Kho lưu trữ đã cất'), findsNothing);
            }
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
            focus.dispose();
          }
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        theme.dispose();
        task.dispose();
        streak.dispose();
      }
    },
  );

  testWidgets(
    'Digital clock time picker, TaskEntryScreen, TaskSummaryScreen, and CandidateReviewScreen render cleanly in Light & Dark at 320x640 @ 1.3x without overflow or Melbel inside picker',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final api = _mockApi();
      final theme = ThemeProvider();
      final task = _WorkshopTaskProvider(
        testCandidate: const PlanCandidateModel(
          raw: {
            'candidate_id': 'cand-rule-check',
            'draft_id': 'draft-rule-check',
            'review_revision': 1,
            'source_summary_revision': 1,
            'source_planning_input_revision': 1,
            'stale': false,
            'feasibility': {'status': 'feasible'},
            'source_revisions': {'summary_revision': 1},
            'steps': [
              {
                'client_step_key': 'step-1',
                'title': 'Đọc tài liệu trọng tâm',
                'estimated_base_seconds': 1500,
                'buffered_work_seconds': 1800,
              },
              {
                'client_step_key': 'step-2',
                'title': 'Làm bài tập mẫu',
                'estimated_base_seconds': 1500,
                'buffered_work_seconds': 1800,
              },
            ],
            'sessions': [
              {
                'client_step_key': 'step-1',
                'work_seconds': 1800,
                'rest_seconds': 300,
                'scheduled_start': '2099-05-01T09:00:00Z',
                'scheduled_end': '2099-05-01T09:30:00Z',
              },
              {
                'client_step_key': 'step-2',
                'work_seconds': 1800,
                'rest_seconds': 300,
                'scheduled_start': '2099-05-01T10:00:00Z',
                'scheduled_end': '2099-05-01T10:30:00Z',
              },
            ],
          },
        ),
      );
      final focus = _WorkshopFocusProvider(
        testStage: FocusStage.ready,
        testSession: FocusSessionInfo(
          sessionId: 'sess-rule-check',
          taskId: 'task-rule-check',
          taskTitle: 'Ôn thi Hệ điều hành',
          stepTitle: 'Đọc tài liệu trọng tâm',
          scheduledStart: DateTime(2099, 5, 1, 9, 0),
          scheduledEnd: DateTime(2099, 5, 1, 9, 30),
          workSeconds: 1500,
          restSeconds: 300,
          microTaskText: 'Mở slide bài 1',
          segments: const [],
        ),
      );
      final streak = StreakProvider(api: api, ownerId: 'rule_check_owner');

      try {
        for (final (isDark, size, scale) in const [
          (false, Size(430, 932), 1.0),
          (true, Size(320, 640), 1.3),
        ]) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          await theme.setAppearance(isDark ? 'dark' : 'light');

          Widget wrap(Widget child) => MultiProvider(
                providers: [
                  ChangeNotifierProvider<ThemeProvider>.value(value: theme),
                  ChangeNotifierProvider<TaskProvider>.value(value: task),
                  ChangeNotifierProvider<FocusProvider>.value(value: focus),
                  ChangeNotifierProvider<StreakProvider>.value(value: streak),
                ],
                child: MediaQuery(
                  data: MediaQueryData(
                    size: size,
                    textScaler: TextScaler.linear(scale),
                  ),
                  child: MaterialApp(
                    theme: MelbelTheme.themeFor(isDark: isDark),
                    home: child,
                  ),
                ),
              );

          // 1. Digital clock time picker (no Melbel, 24h steppers & validation work)
          await tester.pumpWidget(
            wrap(
              Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () => showMelbelTimePicker(
                        context: context,
                        helpText: 'Giờ bắt đầu',
                        initialTime: const TimeOfDay(hour: 9, minute: 30),
                      ),
                      child: const Text('Open Picker'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Picker'));
          await tester.pumpAndSettle();
          expect(find.byType(MelbelMascot), findsNothing);
          expect(find.text('09'), findsAtLeastNWidgets(1));
          expect(find.text('30'), findsAtLeastNWidgets(1));
          await tester.tap(find.text('OK'));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          // 2. TaskEntryScreen compact Chọn nhanh & flat 2D mic
          await tester.pumpWidget(wrap(const TaskEntryScreen()));
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.text('Chọn nhanh'), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 3. TaskSummaryScreen grouped sections
          await tester.pumpWidget(wrap(const TaskSummaryScreen()));
          await tester.pump(const Duration(milliseconds: 250));
          expect(find.text('Tên công việc'), findsOneWidget);
          expect(find.text('Phạm vi'), findsOneWidget);
          expect(tester.takeException(), isNull);

          // 4. CandidateReviewScreen grouped step list
          await tester.pumpWidget(
            wrap(CandidateReviewScreen(speaker: _SilentPlanSpeaker())),
          );
          await tester.pump(const Duration(milliseconds: 250));
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('plan-step-1')),
            160,
            scrollable: find.byType(Scrollable).last,
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byKey(const ValueKey('plan-step-0')), findsOneWidget);
          expect(find.byKey(const ValueKey('plan-step-1')), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
        theme.dispose();
        task.dispose();
        focus.dispose();
        streak.dispose();
      }
    },
  );
}

class _SilentPlanSpeaker implements PlanSpeaker {
  @override
  Future<void> prefetch(String text) async {}

  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}
}

class _WorkshopTaskProvider extends TaskProvider {
  _WorkshopTaskProvider({
    this.testCandidate,
    this.testConfirmedTask,
  });

  final PlanCandidateModel? testCandidate;
  final TaskModel? testConfirmedTask;

  @override
  PlanCandidateModel? get candidate => testCandidate;

  @override
  TaskModel? get confirmedTask => testConfirmedTask;

  @override
  String get title => 'Ôn thi Hệ điều hành';

  @override
  bool get isApiBusy => false;
}

class _WorkshopFocusProvider extends FocusProvider {
  _WorkshopFocusProvider({
    required this.testStage,
    required this.testSession,
    this.testHasOpenCheckIn = false,
    this.testServerRunId,
  });

  final FocusStage testStage;
  final FocusSessionInfo testSession;
  final bool testHasOpenCheckIn;
  final String? testServerRunId;

  @override
  FocusStage get stage => testStage;

  @override
  FocusSessionInfo? get session => testSession;

  @override
  String? get serverRunId => testServerRunId;

  @override
  int get remainingSeconds => testStage == FocusStage.active ? 900 : 600;

  @override
  double get progress => 0.4;

  @override
  bool get hasOpenCheckIn => testHasOpenCheckIn;

  @override
  bool get canAnswerCheckIn => testHasOpenCheckIn;

  @override
  bool get timerRunning => testStage == FocusStage.active;

  @override
  bool get runCommandBusy => false;
}

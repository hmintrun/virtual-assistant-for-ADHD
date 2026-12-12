import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/timer_service.dart';

void main() {
  final start = DateTime.utc(2026, 12, 12, 12, 30);
  final session = FocusSessionInfo(
    sessionId: 'session-146',
    scheduleRevision: 1,
    taskTitle: 'Ôn thi',
    stepTitle: 'Đọc đề',
    scheduledStart: start,
    scheduledEnd: start.add(const Duration(minutes: 25)),
    workSeconds: 1500,
    restSeconds: 0,
    microTaskText: 'Mở đề thi',
    segments: const [],
  );
  late FakeClock clock;
  late FocusProvider focus;
  late int requests;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    clock = FakeClock(start.subtract(const Duration(minutes: 15, seconds: 1)));
    requests = 0;
    final dio = Dio()
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          requests++;
          handler.reject(DioException(
            requestOptions: options,
            response: Response(
              requestOptions: options,
              statusCode: 409,
              data: const {
                'error': {
                  'code': 'START_REQUIRES_REPLAN',
                  'message': 'Cần xếp lại lịch.',
                },
              },
            ),
          ));
        },
      ));
    focus = FocusProvider(
      clock: clock,
      api: ApiClient(dio: dio),
      repository: InMemoryRunRepository(),
    );
    addTearDown(focus.dispose);
  });

  Future<void> open(WidgetTester tester, {bool ready = true}) async {
    final task = TaskProvider();
    addTearDown(task.dispose);
    await tester
        .runAsync(() => focus.startSession(session, skipReminder: ready));
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<TaskProvider>.value(value: task),
        ChangeNotifierProvider<FocusProvider>.value(value: focus),
      ],
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: !ready),
        home: const FocusScreen(),
      ),
    ));
    await tester.pumpAndSettle();
  }

  test(
      'provider checks both entry and timer against the exact 15-minute boundary',
      () async {
    await focus.startSession(session, skipReminder: true);
    focus.showMicroTask();
    expect(focus.stage, FocusStage.ready);
    clock.advance(const Duration(seconds: 1));
    focus.showMicroTask();
    expect(focus.stage, FocusStage.microTask);
    clock.advance(const Duration(seconds: -1));
    focus.continueFromMicroTask();
    expect(focus.isMicroTaskRunning, isFalse);
    clock.advance(const Duration(seconds: 1));
    focus.continueFromMicroTask();
    expect(focus.isMicroTaskRunning, isTrue);
    expect(requests, 0);
  });

  for (final ready in [true, false]) {
    testWidgets(
        'early warmup blocked on ${ready ? "ready" : "reminder"}, opens at 15 minutes without reloading',
        (tester) async {
      await open(tester, ready: ready);
      final button = ready
          ? find.text('Khởi động 2 phút')
          : find.byTooltip('Xem việc khởi động 2 phút');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(focus.stage, ready ? FocusStage.ready : FocusStage.reminder);
      expect(find.textContaining('15 phút trước giờ hẹn'), findsOneWidget);
      expect(focus.isMicroTaskRunning, isFalse);
      expect(requests, 0);
      clock.advance(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(focus.stage, FocusStage.microTask);
      expect(find.text('Bắt đầu 2 phút'), findsOneWidget);
    });
  }

  testWidgets('server replan blocks warmup even inside the time window',
      (tester) async {
    clock.setTime(start);
    await open(tester);
    await tester.runAsync(() => focus.startRun());
    await tester.pumpAndSettle();
    expect(focus.runErrorCode, 'START_REQUIRES_REPLAN');
    expect(find.text('Mở đề xuất xếp lại lịch'), findsOneWidget);
    final button = find.text('Khởi động 2 phút');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.textContaining('trước khi khởi động'), findsOneWidget);
    focus.showMicroTask();
    expect(focus.stage, FocusStage.ready);
    expect(focus.isMicroTaskRunning, isFalse);
    expect(requests, 1);
  });
}

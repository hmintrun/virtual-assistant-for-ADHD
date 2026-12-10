import 'dart:io';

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
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const defineProofPath = String.fromEnvironment('PROOF_LOG_PATH');
  final proofLogPath = (defineProofPath.isNotEmpty
          ? defineProofPath
          : (Platform.environment['PROOF_LOG_PATH'] ?? ''))
      .trim();
  final proofEntries = <String>[];

  void logProof(String message) {
    if (proofLogPath.isEmpty) return;
    proofEntries.add(message);
  }

  tearDownAll(() async {
    if (proofLogPath.isEmpty || proofEntries.isEmpty) return;
    final file = File(proofLogPath);
    await file.parent.create(recursive: true);
    await file.writeAsString('${proofEntries.join('\n')}\n');
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
      'expandDailyAvailabilitySlots expands consecutive days, clamps final day to deadline, skips past slots, and caps at 30 days',
      () {
    final now = DateTime(2026, 12, 11, 12, 0);
    final multi = expandDailyAvailabilitySlots(
      startDay: DateTime(2026, 12, 12),
      endDay: DateTime(2026, 12, 15),
      startTime: const TimeOfDay(hour: 9, minute: 0),
      endTime: const TimeOfDay(hour: 11, minute: 0),
      now: now,
    );
    expect(multi, hasLength(4));
    for (final slot in multi) {
      expect(slot.end.difference(slot.start), const Duration(hours: 2));
    }

    // Deadline clamping: 14:00-16:00 capped by deadline 2026-12-13 15:00 -> day 12 full, day 13 14:00-15:00, day 14 skipped.
    final clamped = expandDailyAvailabilitySlots(
      startDay: DateTime(2026, 12, 12),
      endDay: DateTime(2026, 12, 15),
      startTime: const TimeOfDay(hour: 14, minute: 0),
      endTime: const TimeOfDay(hour: 16, minute: 0),
      now: now,
      deadline: DateTime(2026, 12, 13, 15, 0),
    );
    expect(clamped, hasLength(2));
    expect(clamped[1].end.toLocal(), DateTime(2026, 12, 13, 15, 0));

    // Past skip: 09:00-11:00 on 2026-12-11 when now is 12:00 -> skipped.
    final skipPast = expandDailyAvailabilitySlots(
      startDay: DateTime(2026, 12, 11),
      endDay: DateTime(2026, 12, 12),
      startTime: const TimeOfDay(hour: 9, minute: 0),
      endTime: const TimeOfDay(hour: 11, minute: 0),
      now: now,
    );
    expect(skipPast, hasLength(1));
    expect(skipPast.first.start.toLocal(), DateTime(2026, 12, 12, 9, 0));

    // 30-day cap
    final capped = expandDailyAvailabilitySlots(
      startDay: DateTime(2026, 12, 12),
      endDay: DateTime(2027, 2, 15),
      startTime: const TimeOfDay(hour: 9, minute: 0),
      endTime: const TimeOfDay(hour: 11, minute: 0),
      now: now,
    );
    expect(capped, hasLength(30));

    logProof(
      '[unit] expandDailyAvailabilitySlots: multi=4, deadlineClamped=2 (last 14:00-15:00), skipPast=1, cap=30 PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen: enabling Lặp lại hàng ngày displays editable date range bar and adds multi-day slots manually',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = TaskProvider();
    addTearDown(task.dispose);
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day)
        .add(const Duration(days: 1));
    final deadline = tomorrow.add(const Duration(days: 2, hours: 18));

    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-78-ui',
        stage: 'collecting',
        summary: {'title': 'Đọc tài liệu nghiên cứu', 'scope': '3 bài báo'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Đọc tài liệu nghiên cứu',
      ),
    );
    task.setDeadline(deadline);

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

    // Daily repeat toggle is OFF initially -> single-slot CTA.
    expect(find.byKey(const ValueKey('availability-repeat-range-bar')),
        findsNothing);
    expect(find.widgetWithText(PrimaryCta, 'Thêm khung giờ'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('availability-repeat-daily-toggle')),
    );
    await tester.pumpAndSettle();

    // Toggled ON -> visible date range bar (tomorrow .. tomorrow+2 = 3 days) & editable end-date button.
    expect(find.byKey(const ValueKey('availability-repeat-range-bar')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('availability-repeat-end-date-btn')),
        findsOneWidget);
    expect(find.textContaining('(3 ngày)'), findsOneWidget);
    expect(find.widgetWithText(PrimaryCta, 'Thêm 3 khung giờ'), findsOneWidget);

    // Verify end-date picker is interactive and keeps selected end date cleanly.
    await tester.tap(
      find.byKey(const ValueKey('availability-repeat-end-date-btn')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(PrimaryCta, 'Thêm 3 khung giờ'));
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(3));
    expect(find.byType(InputChip), findsNWidgets(3));
    expect(find.text('3 khung giờ'), findsOneWidget);
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] Lặp lại hàng ngày toggled ON -> showed 3-day range bar + editable Đến ngày picker -> added 3 InputChips PASS',
    );
  });

  test(
      'addAvailabilitySlots serializes repeated days cleanly to date_overrides via PATCH /drafts/draft-78 without weekly_rules collision',
      () async {
    Map<String, dynamic>? capturedBody;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PATCH' && options.path == '/drafts/draft-78') {
            capturedBody = Map<String, dynamic>.from(options.data as Map);
            final rawSummary =
                (capturedBody!['changes'] as Map?)?['summary'] as Map?;
            final summary = rawSummary == null
                ? const <String, dynamic>{}
                : Map<String, dynamic>.from(rawSummary);
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: <String, dynamic>{
                  'data': <String, dynamic>{
                    'draft_id': 'draft-78',
                    'stage': 'collecting',
                    'summary': <String, dynamic>{
                      'title': 'Đọc tài liệu nghiên cứu',
                      'scope': '3 bài báo',
                      ...summary,
                    },
                    'summary_revision': 2,
                    'planning_input_revision': 2,
                    'input_source': 'text',
                    'raw_input': 'Đọc tài liệu nghiên cứu',
                  },
                },
              ),
            );
            return;
          }
          handler.resolve(
            Response<Map<String, dynamic>>(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': {}},
            ),
          );
        },
      ),
    );

    final planningApi = PlanningApi(
      client: ApiClient(dio: dio, bindSession: false),
      ownerId: 'test-78-api',
    );
    final task = TaskProvider(planningApi: planningApi, ownerId: 'test-78-api');
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-78',
        stage: 'collecting',
        summary: {'title': 'Đọc tài liệu nghiên cứu', 'scope': '3 bài báo'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Đọc tài liệu nghiên cứu',
      ),
    );

    final expanded = expandDailyAvailabilitySlots(
      startDay: DateTime(2026, 12, 12),
      endDay: DateTime(2026, 12, 14),
      startTime: const TimeOfDay(hour: 9, minute: 0),
      endTime: const TimeOfDay(hour: 11, minute: 0),
    );
    task.addAvailabilitySlots([
      for (final item in expanded)
        AvailabilitySlot(start: item.start, end: item.end),
    ]);

    await task.updateDraftOnBackend();
    expect(capturedBody, isNotNull);
    final sentAvail =
        ((capturedBody!['changes'] as Map)['summary'] as Map)['availability']
            as Map;
    expect(sentAvail.containsKey('weekly_rules'), isFalse);
    expect(sentAvail['date_overrides'], hasLength(3));
    logProof(
      '[api] PATCH /drafts/draft-78 date_overrides=${sentAvail['date_overrides']} (weekly_rules omitted) PASS',
    );
  });
}

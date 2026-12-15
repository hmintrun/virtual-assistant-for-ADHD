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

  test('roundUpToMinuteStep aligns odd timestamps up cleanly to 5-min marks',
      () {
    expect(
      roundUpToMinuteStep(DateTime(2026, 12, 11, 21, 57, 14)),
      DateTime(2026, 12, 11, 22, 0),
    );
    expect(
      roundUpToMinuteStep(DateTime(2026, 12, 11, 21, 55, 0)),
      DateTime(2026, 12, 11, 21, 55),
    );
    expect(
      roundUpToMinuteStep(DateTime(2026, 12, 11, 21, 55, 12)),
      DateTime(2026, 12, 11, 22, 0),
    );
    expect(
      roundUpToMinuteStep(DateTime(2026, 12, 11, 23, 58)),
      DateTime(2026, 12, 12, 0, 0),
    );
    logProof(
      '[unit] roundUpToMinuteStep: 21:57:14->22:00, 21:55:00->21:55, 21:55:12->22:00, 23:58->next-day 00:00 PASS',
    );
  });

  testWidgets(
      'showMelbelTimePicker(minuteStep: 5) preserves saved odd initial time unless stepped, snaps +/- to 5-min, and blocks unaligned manual minutes',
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
                      helpText: 'Giờ hạn chót',
                      initialTime: const TimeOfDay(hour: 21, minute: 57),
                      minuteStep: 5,
                    );
                  },
                  child: const Text('Open Odd'),
                ),
                ElevatedButton(
                  onPressed: () async {
                    picked = await showMelbelTimePicker(
                      context: context,
                      helpText: 'Giờ hạn chót',
                      initialTime: const TimeOfDay(hour: 15, minute: 15),
                      minuteStep: 5,
                    );
                  },
                  child: const Text('Open Step'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    // 1. Existing user-saved odd time 21:57 stays intact if confirmed directly.
    await tester.tap(find.text('Open Odd'));
    await tester.pumpAndSettle();
    expect(find.text('57'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(picked, const TimeOfDay(hour: 21, minute: 57));

    // 2. Incrementing from odd 57 snaps to 00; decrementing from 57 snaps to 55.
    await tester.tap(find.text('Open Odd'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Tăng phút'));
    await tester.pumpAndSettle();
    expect(find.text('00'), findsOneWidget);

    await tester.tap(find.byTooltip('Giảm phút'));
    await tester.pumpAndSettle();
    expect(find.text('55'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(picked, const TimeOfDay(hour: 21, minute: 55));

    // 3. Typing an invalid odd minute (17) shows step validation and disables OK.
    await tester.tap(find.text('Open Step'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Tăng phút'));
    await tester.pumpAndSettle();
    expect(find.text('20'), findsOneWidget);

    final minuteField = find.byType(TextField).last;
    await tester.enterText(minuteField, '17');
    await tester.pumpAndSettle();
    expect(
      find.text('Chọn phút theo bước 5 phút (00, 05, ..., 55)'),
      findsOneWidget,
    );
    final okBtn = tester.widget<ElevatedButton>(
      find.widgetWithText(ElevatedButton, 'OK'),
    );
    expect(okBtn.onPressed, isNull);

    await tester.enterText(minuteField, '25');
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(picked, const TimeOfDay(hour: 15, minute: 25));
    logProof(
      '[widget] showMelbelTimePicker(minuteStep: 5): kept 21:57 when untouched, 57->00->55 via steppers, blocked odd manual 17, saved 15:25 PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen initializes empty deadline on 5-min boundary and updates displayed & provider deadline identically',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = TaskProvider();
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-79-ui',
        stage: 'collecting',
        summary: {'title': 'Học Flutter', 'scope': '2 chương'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Học Flutter',
      ),
    );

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

    final pickDeadlineBtn = find.text('Chọn ngày');
    await tester.ensureVisible(pickDeadlineBtn);
    await tester.tap(pickDeadlineBtn);
    await tester.pumpAndSettle();

    // Confirm date picker with its default future date.
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    // Time picker should initialize on an exact 5-minute multiple.
    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    final initialMinute = int.parse(fields.last.controller!.text);
    expect(initialMinute % 5, 0);

    // Pick preset 14:00 and confirm.
    await tester.tap(find.text('14:00'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(task.deadline, isNotNull);
    expect(task.deadline!.hour, 14);
    expect(task.deadline!.minute, 0);
    expect(find.textContaining('14:00'), findsOneWidget);
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] TaskSummaryScreen deadline picker: initMin=$initialMinute (% 5 == 0), picked 14:00 == displayed 14:00 PASS',
    );
  });

  test(
      'TaskProvider.updateDraftOnBackend serializes selected 5-min deadline identically to PATCH /drafts/draft-79',
      () async {
    Map<String, dynamic>? capturedPatchBody;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PATCH' &&
              options.path == '/drafts/draft-79') {
            capturedPatchBody =
                Map<String, dynamic>.from(options.data as Map);
            final changesSummary = ((capturedPatchBody!['changes']
                    as Map)['summary'] as Map?) ??
                const {};
            handler.resolve(
              Response<Map<String, dynamic>>(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'draft_id': 'draft-79',
                    'stage': 'collecting',
                    'summary': {
                      'title': 'Học Flutter',
                      'scope': '2 chương',
                      if (changesSummary['time_constraint'] != null)
                        'time_constraint': changesSummary['time_constraint'],
                    },
                    'summary_revision': 2,
                    'planning_input_revision': 2,
                    'input_source': 'text',
                    'raw_input': 'Học Flutter',
                    'can_plan': false,
                    'clarification_issues': const [],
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
      ownerId: 'test-79-api',
    );
    final task = TaskProvider(planningApi: planningApi, ownerId: 'test-79-api');
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-79',
        stage: 'collecting',
        summary: {'title': 'Học Flutter', 'scope': '2 chương'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Học Flutter',
      ),
    );

    final now = DateTime.now();
    final targetDeadline = DateTime(now.year, now.month, now.day, 14, 0)
        .add(const Duration(days: 2));
    task.setDeadline(targetDeadline);
    await task.updateDraftOnBackend();

    expect(capturedPatchBody, isNotNull);
    final sentSummary =
        (capturedPatchBody!['changes'] as Map)['summary'] as Map;
    final sentDeadlineStr =
        (sentSummary['time_constraint'] as Map)['deadline_at'] as String;
    expect(
      DateTime.parse(sentDeadlineStr).toUtc(),
      targetDeadline.toUtc(),
    );
    expect(task.deadline!.toUtc(), targetDeadline.toUtc());
    logProof(
      '[api] PATCH /drafts/draft-79 time_constraint.deadline_at=$sentDeadlineStr == selected ${targetDeadline.toIso8601String()} PASS',
    );
  });
}

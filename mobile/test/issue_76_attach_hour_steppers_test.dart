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

  testWidgets(
      '+1 giờ and -1 giờ steppers sit inside availability-time-range-frame directly below End time and above presets without overflow at 320px',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    ({DateTime start, DateTime end})? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1.2),
          ),
          child: child!,
        ),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                picked = await showMelbelAvailabilityRangeSheet(
                  context: context,
                  hasExistingSlots: false,
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    final frameFinder = find.byKey(const ValueKey('availability-time-range-frame'));
    final barFinder = find.byKey(const ValueKey('availability-end-stepper-bar'));
    final plusFinder = find.text('+1 giờ');
    final minusFinder = find.text('-1 giờ');
    final presetFinder = find.text('Chiều 14:00–16:00');

    expect(frameFinder, findsOneWidget);
    expect(barFinder, findsOneWidget);
    expect(find.descendant(of: frameFinder, matching: barFinder), findsOneWidget);
    expect(find.descendant(of: frameFinder, matching: plusFinder), findsOneWidget);
    expect(find.descendant(of: frameFinder, matching: minusFinder), findsOneWidget);
    expect(find.descendant(of: frameFinder, matching: presetFinder), findsNothing);
    expect(find.text('Chỉnh giờ kết thúc'), findsOneWidget);
    expect(find.text('Giờ kết thúc'), findsOneWidget);

    final endTop = tester.getTopLeft(find.text('Giờ kết thúc')).dy;
    final plusTop = tester.getTopLeft(plusFinder).dy;
    final presetTop = tester.getTopLeft(presetFinder).dy;
    expect(plusTop, greaterThan(endTop));
    expect(presetTop, greaterThan(plusTop));

    await tester.ensureVisible(find.text('Ngày mai'));
    await tester.tap(find.text('Ngày mai'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Sáng 09:00–11:00'));
    await tester.tap(find.text('Sáng 09:00–11:00'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(plusFinder);
    await tester.tap(plusFinder);
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 3 giờ'), findsOneWidget);

    await tester.ensureVisible(minusFinder);
    await tester.tap(minusFinder);
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 2 giờ'), findsOneWidget);

    await tester.ensureVisible(minusFinder);
    await tester.tap(minusFinder);
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 1 giờ'), findsOneWidget);
    final minusChip = tester.widget<ActionChip>(
      find.byKey(const ValueKey('availability-step-minus-1h')),
    );
    expect(minusChip.onPressed, isNull);

    await tester.ensureVisible(plusFinder);
    await tester.tap(plusFinder);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Thêm khung giờ'));
    await tester.tap(find.text('Thêm khung giờ'));
    await tester.pumpAndSettle();

    expect(picked, isNotNull);
    expect(picked!.start.toLocal().hour, 9);
    expect(picked!.end.toLocal().hour, 11);
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] Frame hierarchy: endTop=$endTop < plusTop=$plusTop < presetTop=$presetTop, 320px @1.2x zero overflow PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen: adjusting +1 giờ affects only the newly opened slot without altering startTime or existing slots',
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
    final existingSlot = AvailabilitySlot(
      start: tomorrow.add(const Duration(hours: 9)).toUtc(),
      end: tomorrow.add(const Duration(hours: 11)).toUtc(),
    );
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-76-ui',
        stage: 'collecting',
        summary: {'title': 'Làm báo cáo', 'scope': '3 phần'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Làm báo cáo',
      ),
    );
    task.setDeadline(tomorrow.add(const Duration(days: 3)));
    task.setAvailability(existingSlot);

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

    // Presets collapsed when existing slots exist -> stepper sits right inside frame above Xem giờ gợi ý.
    final frameFinder = find.byKey(const ValueKey('availability-time-range-frame'));
    final plusFinder = find.text('+1 giờ');
    final togglePresetsFinder = find.text('Xem giờ gợi ý');
    expect(find.descendant(of: frameFinder, matching: plusFinder), findsOneWidget);
    expect(
      tester.getTopLeft(togglePresetsFinder).dy,
      greaterThan(tester.getTopLeft(plusFinder).dy),
    );

    await tester.tap(find.text('Ngày mai'));
    await tester.pumpAndSettle();
    await tester.tap(togglePresetsFinder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tối 19:30–21:30'));
    await tester.pumpAndSettle();
    await tester.tap(plusFinder);
    await tester.pumpAndSettle();
    expect(find.text('Thời lượng: 3 giờ'), findsOneWidget);

    await tester.tap(find.widgetWithText(PrimaryCta, 'Thêm khung giờ'));
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(task.editableAvailabilitySlots[0].start, existingSlot.start);
    expect(task.editableAvailabilitySlots[0].end, existingSlot.end);
    expect(task.editableAvailabilitySlots[1].start.toLocal().hour, 19);
    expect(task.editableAvailabilitySlots[1].start.toLocal().minute, 30);
    expect(task.editableAvailabilitySlots[1].end.toLocal().hour, 22);
    expect(task.editableAvailabilitySlots[1].end.toLocal().minute, 30);
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] Existing slot 09:00-11:00 untouched; second slot preset 19:30-21:30 +1h -> 19:30-22:30 PASS',
    );
  });

  test('PATCH /drafts/draft-76 persists stepped slot intervals accurately',
      () async {
    Map<String, dynamic>? capturedBody;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PATCH' && options.path == '/drafts/draft-76') {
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
                    'draft_id': 'draft-76',
                    'stage': 'collecting',
                    'summary': <String, dynamic>{
                      'title': 'Làm báo cáo',
                      'scope': '3 phần',
                      ...summary,
                    },
                    'summary_revision': 2,
                    'planning_input_revision': 2,
                    'input_source': 'text',
                    'raw_input': 'Làm báo cáo',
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
      ownerId: 'test-76-api',
    );
    final task = TaskProvider(planningApi: planningApi, ownerId: 'test-76-api');
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-76',
        stage: 'collecting',
        summary: {'title': 'Làm báo cáo', 'scope': '3 phần'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Làm báo cáo',
      ),
    );

    task.setAvailabilitySlots([
      AvailabilitySlot(
        start: DateTime.utc(2026, 12, 12, 2, 0),
        end: DateTime.utc(2026, 12, 12, 4, 0),
      ),
      AvailabilitySlot(
        start: DateTime.utc(2026, 12, 12, 12, 30),
        end: DateTime.utc(2026, 12, 12, 15, 30),
      ),
    ]);
    await task.updateDraftOnBackend();

    expect(capturedBody, isNotNull);
    final sentAvail =
        ((capturedBody!['changes'] as Map)['summary'] as Map)['availability']
            as Map;
    expect(sentAvail['date_overrides'], [
      {
        'date': '2026-12-12',
        'intervals': [
          {'start_local': '09:00', 'end_local': '11:00'},
          {'start_local': '19:30', 'end_local': '22:30'},
        ],
      },
    ]);
    logProof(
      '[api] PATCH /drafts/draft-76 date_overrides=${sentAvail['date_overrides']} PASS',
    );
  });
}

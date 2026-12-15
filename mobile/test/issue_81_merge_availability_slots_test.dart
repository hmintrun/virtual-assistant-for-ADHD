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
      'normalizeAvailabilitySlots merges overlapping, contiguous, contained, and out-of-order intervals while keeping disjoint slots separate',
      () {
    DateTime vn(int day, int hour, [int minute = 0]) =>
        DateTime.utc(2026, 12, day, hour, minute)
            .subtract(const Duration(hours: 7));

    // Overlapping
    final overlapping = TaskProvider.normalizeAvailabilitySlots([
      AvailabilitySlot(start: vn(12, 9), end: vn(12, 11)),
      AvailabilitySlot(start: vn(12, 10), end: vn(12, 13)),
    ]);
    expect(overlapping, hasLength(1));
    expect(overlapping.first.start, vn(12, 9));
    expect(overlapping.first.end, vn(12, 13));

    // Contiguous
    final contiguous = TaskProvider.normalizeAvailabilitySlots([
      AvailabilitySlot(start: vn(12, 9), end: vn(12, 11)),
      AvailabilitySlot(start: vn(12, 11), end: vn(12, 13)),
    ]);
    expect(contiguous, hasLength(1));
    expect(contiguous.first.start, vn(12, 9));
    expect(contiguous.first.end, vn(12, 13));

    // Contained
    final contained = TaskProvider.normalizeAvailabilitySlots([
      AvailabilitySlot(start: vn(12, 9), end: vn(12, 14)),
      AvailabilitySlot(start: vn(12, 10), end: vn(12, 12)),
    ]);
    expect(contained, hasLength(1));
    expect(contained.first.start, vn(12, 9));
    expect(contained.first.end, vn(12, 14));

    // Out-of-order bridge + disjoint same-day + different day
    final bridge = TaskProvider.normalizeAvailabilitySlots([
      AvailabilitySlot(start: vn(12, 13), end: vn(12, 15)),
      AvailabilitySlot(start: vn(12, 9), end: vn(12, 11)),
      AvailabilitySlot(start: vn(12, 10, 30), end: vn(12, 13, 30)),
      AvailabilitySlot(start: vn(12, 18), end: vn(12, 20)),
      AvailabilitySlot(start: vn(13, 9), end: vn(13, 11)),
    ]);
    expect(bridge, hasLength(3));
    expect(bridge[0].start, vn(12, 9));
    expect(bridge[0].end, vn(12, 15));
    expect(bridge[1].start, vn(12, 18));
    expect(bridge[1].end, vn(12, 20));
    expect(bridge[2].start, vn(13, 9));
    expect(bridge[2].end, vn(13, 11));

    logProof(
      '[unit] normalizeAvailabilitySlots: overlap, contiguous, contained, bridge+disjoint PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen merges overlapping slot immediately on UI chips and notifies user',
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
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-81-ui',
        stage: 'collecting',
        summary: {'title': 'Tổng hợp tài liệu', 'scope': '5 phần'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Tổng hợp tài liệu',
      ),
    );
    task.setDeadline(tomorrow.add(const Duration(days: 4)));
    task.setAvailability(
      AvailabilitySlot(
        start:
            DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 9, 0).toUtc(),
        end:
            DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 11, 0).toUtc(),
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

    expect(find.byType(InputChip), findsOneWidget);
    expect(find.text('1 khung giờ'), findsOneWidget);

    await tester.ensureVisible(find.text('Thêm khung giờ'));
    await tester.tap(find.text('Thêm khung giờ'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Ngày mai'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Xem giờ gợi ý'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sáng 09:00–11:00'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+1 giờ'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PrimaryCta, 'Thêm khung giờ'));
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(task.editableAvailabilitySlots.first.start.toLocal().hour, 9);
    expect(task.editableAvailabilitySlots.first.end.toLocal().hour, 12);
    expect(find.byType(InputChip), findsOneWidget);
    expect(find.text('1 khung giờ'), findsOneWidget);
    expect(find.textContaining('09:00–12:00'), findsOneWidget);
    expect(find.text('Đã gộp khung giờ trùng lặp.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] 09:00-11:00 + overlapping 09:00-12:00 -> immediately 1 InputChip 09:00-12:00 + SnackBar PASS',
    );
  });

  test(
      'Merged UI slots match persisted draft state and outgoing PATCH /drafts/draft-81 1-to-1',
      () async {
    Map<String, dynamic>? capturedBody;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PATCH' && options.path == '/drafts/draft-81') {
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
                    'draft_id': 'draft-81',
                    'stage': 'collecting',
                    'summary': <String, dynamic>{
                      'title': 'Tổng hợp tài liệu',
                      'scope': '5 phần',
                      ...summary,
                    },
                    'summary_revision': 2,
                    'planning_input_revision': 2,
                    'input_source': 'text',
                    'raw_input': 'Tổng hợp tài liệu',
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
      ownerId: 'test-81-api',
    );
    final task = TaskProvider(planningApi: planningApi, ownerId: 'test-81-api');
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-81',
        stage: 'collecting',
        summary: {'title': 'Tổng hợp tài liệu', 'scope': '5 phần'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Tổng hợp tài liệu',
      ),
    );

    DateTime vn(int hour) =>
        DateTime.utc(2026, 12, 12, hour).subtract(const Duration(hours: 7));

    task.addAvailabilitySlot(AvailabilitySlot(start: vn(9), end: vn(11)));
    task.addAvailabilitySlot(AvailabilitySlot(start: vn(11), end: vn(13)));
    task.addAvailabilitySlot(AvailabilitySlot(start: vn(19), end: vn(21)));
    expect(task.editableAvailabilitySlots, hasLength(2));

    await task.updateDraftOnBackend();
    expect(capturedBody, isNotNull);
    final sentAvail =
        ((capturedBody!['changes'] as Map)['summary'] as Map)['availability']
            as Map;
    expect(sentAvail['date_overrides'], [
      {
        'date': '2026-12-12',
        'intervals': [
          {'start_local': '09:00', 'end_local': '13:00'},
          {'start_local': '19:00', 'end_local': '21:00'},
        ],
      },
    ]);
    expect(task.editableAvailabilitySlots, hasLength(2));
    logProof(
      '[api] PATCH /drafts/draft-81 date_overrides=${sentAvail['date_overrides']} == 2 merged UI slots PASS',
    );
  });

  testWidgets(
      'TaskSummaryScreen merges slots and shows snackbar when editing an existing slot to overlap',
      (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final task = TaskProvider();
    addTearDown(task.dispose);
    final now = DateTime.now();
    final tomorrow =
        DateTime(now.year, now.month, now.day).add(const Duration(days: 1));
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-81-edit-merge',
        stage: 'collecting',
        summary: {'title': 'Tổng hợp tài liệu', 'scope': '5 phần'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Tổng hợp tài liệu',
      ),
    );
    task.setDeadline(tomorrow.add(const Duration(days: 4)));
    task.setAvailabilitySlots([
      AvailabilitySlot(
        start:
            DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 9, 0).toUtc(),
        end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 11, 0)
            .toUtc(),
      ),
      AvailabilitySlot(
        start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 12, 0)
            .toUtc(),
        end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 14, 0)
            .toUtc(),
      ),
    ]);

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

    final chip0Finder = find.byKey(const ValueKey('availability-slot-chip-0'));
    await tester.ensureVisible(chip0Finder);
    await tester.tap(chip0Finder);
    await tester.pumpAndSettle();

    await tester.tap(find.text('+1 giờ'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PrimaryCta, 'Lưu thay đổi'));
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(1));
    expect(task.editableAvailabilitySlots.first.start.toLocal().hour, 9);
    expect(task.editableAvailabilitySlots.first.end.toLocal().hour, 14);
    expect(find.byType(InputChip), findsOneWidget);
    expect(find.text('Đã gộp khung giờ trùng lặp.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

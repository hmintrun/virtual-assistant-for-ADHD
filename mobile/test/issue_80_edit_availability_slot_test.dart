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
      'Tapping existing availability InputChip edits that slot in place without duplicating or dropping siblings, and delete+undo stays intact',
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
    final slot0 = AvailabilitySlot(
      start: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 9, 0).toUtc(),
      end: DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 11, 0).toUtc(),
    );
    final slot1 = AvailabilitySlot(
      start:
          DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 19, 30).toUtc(),
      end:
          DateTime(tomorrow.year, tomorrow.month, tomorrow.day, 21, 30).toUtc(),
    );
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-80-ui',
        stage: 'collecting',
        summary: {'title': 'Ôn thi hệ điều hành', 'scope': '4 chương'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Ôn thi hệ điều hành',
      ),
    );
    task.setDeadline(tomorrow.add(const Duration(days: 4)));
    task.setAvailabilitySlots([slot0, slot1]);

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
    expect(chip0Finder, findsOneWidget);
    expect(find.text('Chạm vào khung giờ để sửa'), findsOneWidget);

    // 1. Open edit sheet -> verify existing start/end preloaded, then cancel.
    await tester.ensureVisible(chip0Finder);
    await tester.tap(chip0Finder);
    await tester.pumpAndSettle();

    expect(find.text('Sửa khung giờ rảnh'), findsOneWidget);
    expect(find.text('Lưu thay đổi'), findsOneWidget);
    expect(find.text('09:00'), findsOneWidget);
    expect(find.text('11:00'), findsOneWidget);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(task.editableAvailabilitySlots[0].end, slot0.end);

    // 2. Re-open edit sheet, bump +1 giờ (11:00 -> 12:00), and save.
    await tester.ensureVisible(chip0Finder);
    await tester.tap(chip0Finder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('+1 giờ'));
    await tester.pumpAndSettle();
    expect(find.text('12:00'), findsOneWidget);

    await tester.tap(find.widgetWithText(PrimaryCta, 'Lưu thay đổi'));
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(find.byType(InputChip), findsNWidgets(2));
    expect(task.editableAvailabilitySlots[0].start.toLocal().hour, 9);
    expect(task.editableAvailabilitySlots[0].end.toLocal().hour, 12);
    expect(task.editableAvailabilitySlots[1].start, slot1.start);
    expect(task.editableAvailabilitySlots[1].end, slot1.end);
    expect(find.textContaining('09:00–12:00'), findsOneWidget);

    // 3. Delete chip 1 and Undo to ensure existing delete flow remains intact.
    final chip1 = tester.widget<InputChip>(
      find.byKey(const ValueKey('availability-slot-chip-1')),
    );
    chip1.onDeleted!.call();
    await tester.pumpAndSettle();
    expect(task.editableAvailabilitySlots, hasLength(1));
    await tester.tap(find.text('Hoàn tác'));
    await tester.pumpAndSettle();
    expect(task.editableAvailabilitySlots, hasLength(2));
    expect(tester.takeException(), isNull);
    logProof(
      '[widget] Edited chip 0 inline 09:00-11:00 -> 09:00-12:00, sibling 19:30-21:30 untouched, delete+undo intact PASS',
    );
  });

  test(
      'TaskProvider.updateAvailabilitySlotAt updates edited interval and persists exact payload via PATCH /drafts/draft-80',
      () async {
    Map<String, dynamic>? capturedBody;
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.method == 'PATCH' && options.path == '/drafts/draft-80') {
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
                    'draft_id': 'draft-80',
                    'stage': 'collecting',
                    'summary': <String, dynamic>{
                      'title': 'Ôn thi hệ điều hành',
                      'scope': '4 chương',
                      ...summary,
                    },
                    'summary_revision': 2,
                    'planning_input_revision': 2,
                    'input_source': 'text',
                    'raw_input': 'Ôn thi hệ điều hành',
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
      ownerId: 'test-80-api',
    );
    final task = TaskProvider(planningApi: planningApi, ownerId: 'test-80-api');
    addTearDown(task.dispose);
    await task.openServerDraft(
      const PlanningDraftModel(
        draftId: 'draft-80',
        stage: 'collecting',
        summary: {'title': 'Ôn thi hệ điều hành', 'scope': '4 chương'},
        summaryRevision: 1,
        planningInputRevision: 1,
        inputSource: 'text',
        rawInput: 'Ôn thi hệ điều hành',
      ),
    );

    task.setAvailabilitySlots([
      AvailabilitySlot(
        start: DateTime.utc(2026, 12, 12, 2, 0),
        end: DateTime.utc(2026, 12, 12, 4, 0),
      ),
      AvailabilitySlot(
        start: DateTime.utc(2026, 12, 12, 12, 30),
        end: DateTime.utc(2026, 12, 12, 14, 30),
      ),
    ]);
    task.updateAvailabilitySlotAt(
      0,
      AvailabilitySlot(
        start: DateTime.utc(2026, 12, 12, 2, 0),
        end: DateTime.utc(2026, 12, 12, 5, 0),
      ),
    );
    await task.updateDraftOnBackend();

    expect(capturedBody, isNotNull);
    final sentAvail =
        ((capturedBody!['changes'] as Map)['summary'] as Map)['availability']
            as Map;
    expect(sentAvail['date_overrides'], [
      {
        'date': '2026-12-12',
        'intervals': [
          {'start_local': '09:00', 'end_local': '12:00'},
          {'start_local': '19:30', 'end_local': '21:30'},
        ],
      },
    ]);
    logProof(
      '[api] PATCH /drafts/draft-80 updated date_overrides=${sentAvail['date_overrides']} PASS',
    );
  });
}

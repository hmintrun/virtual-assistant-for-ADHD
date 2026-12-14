import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/calendar_screen.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/services/calendar_api.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SilentSpeaker implements PlanSpeaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> prefetch(String text) async {}
}

class _OfflineCalendarClient extends ApiClient {
  _OfflineCalendarClient() : super(bindSession: false);

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async =>
      {'items': <Map<String, dynamic>>[]};
}

class _NoopCalendarApi extends Fake implements CalendarApi {
  @override
  Future<List<CalendarConnection>> listConnections() async => const [];
}

class _SummaryDefaultPlanningApi extends Fake implements PlanningApi {
  @override
  Future<PlanningDraftModel> createDraft({
    required String clientDraftId,
    required String rawInput,
    required String title,
    required String scope,
    required DateTime? deadline,
    JsonMap? availability,
    List<JsonMap>? calendarSelections,
    String inputSource = 'text',
  }) async {
    return PlanningDraftModel(
      draftId: 'draft-197',
      clientDraftId: clientDraftId,
      stage: 'collecting',
      inputSource: inputSource,
      rawInput: rawInput,
      summaryRevision: 1,
      planningInputRevision: 1,
      summary: {
        'title': title.isEmpty ? rawInput : title,
        'scope': scope,
        if (deadline != null)
          'time_constraint': {
            'kind': 'deadline',
            'deadline_at': deadline.toUtc().toIso8601String(),
          },
        if (availability != null) 'availability': availability,
        'can_plan': false,
        'clarification_issues': const <JsonMap>[],
      },
    );
  }

  @override
  Future<PlanningDraftModel> analyzeDraft(
    PlanningDraftModel draft, {
    String? message,
  }) async =>
      PlanningDraftModel(
        draftId: draft.draftId,
        clientDraftId: draft.clientDraftId,
        stage: 'ready',
        inputSource: draft.inputSource,
        rawInput: draft.rawInput,
        summaryRevision: draft.summaryRevision + 1,
        planningInputRevision: draft.planningInputRevision + 1,
        summary: {
          ...draft.summary,
          'can_plan': true,
          'clarification_issues': const <JsonMap>[],
        },
      );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test(
      'defaultQuickAvailability uses preferredDay instead of today and fits before deadline',
      () {
    final now = DateTime.utc(2026, 12, 14, 3, 0); // 10:00 VN on 14/12
    final selectedDay = DateTime(2026, 12, 18);
    final deadline = DateTime.utc(2026, 12, 18, 11, 0); // 18:00 VN on 18/12

    final slot = TaskProvider.defaultQuickAvailability(
      deadline: deadline,
      now: now,
      preferredDay: selectedDay,
    );

    final startVn = slot.start.toUtc().add(const Duration(hours: 7));
    final endVn = slot.end.toUtc().add(const Duration(hours: 7));
    expect(startVn.year, 2026);
    expect(startVn.month, 12);
    expect(startVn.day, 18);
    expect(startVn.hour, 9);
    expect(startVn.minute, 0);
    expect(endVn.hour, 11);
    expect(endVn.minute, 0);
    expect(slot.end.isAfter(deadline), isFalse);
  });

  test(
      'applyQuickDefaultsIfMissing uses preferredDay for availability and clearDraft resets preferredDay',
      () {
    final now = DateTime.utc(2026, 12, 14, 3, 0);
    final selectedDay = DateTime(2026, 12, 18);
    final task = TaskProvider();
    addTearDown(task.dispose);

    task.setTitle('Đọc tài liệu chương 4');
    task.setPreferredDay(selectedDay);
    task.setDeadline(DateTime.utc(2026, 12, 18, 11, 0));

    expect(task.applyQuickDefaultsIfMissing(now: now, fillScopeFromTitle: true),
        isTrue);
    expect(task.preferredDay, DateTime(2026, 12, 18));
    expect(task.availabilitySlots, hasLength(1));

    final slotVn =
        task.availabilitySlots.single.start.toUtc().add(const Duration(hours: 7));
    expect(slotVn.year, 2026);
    expect(slotVn.month, 12);
    expect(slotVn.day, 18);
    expect(slotVn.hour, 9);
    expect(task.hasConflict, isFalse);

    task.clearDraft();
    expect(task.preferredDay, isNull);
  });

  testWidgets(
      'showMelbelAvailabilitySlotsSheet offers "Ngày đã chọn" chip selected by default with valid time',
      (tester) async {
    final today = DateUtils.dateOnly(DateTime.now());
    final selectedDay = today.add(const Duration(days: 4));
    final deadline = DateTime(
      selectedDay.year,
      selectedDay.month,
      selectedDay.day,
      18,
      0,
    );
    final shortSelected =
        '${selectedDay.day.toString().padLeft(2, '0')}/${selectedDay.month.toString().padLeft(2, '0')}';

    List<({DateTime start, DateTime end})>? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                picked = await showMelbelAvailabilitySlotsSheet(
                  context: context,
                  deadline: deadline,
                  preferredDay: selectedDay,
                );
              },
              child: const Text('Mở chọn giờ'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Mở chọn giờ'));
    await tester.pumpAndSettle();

    final prefChipFinder =
        find.byKey(const ValueKey('availability-preferred-day-chip'));
    expect(prefChipFinder, findsOneWidget);
    expect(find.text('Ngày đã chọn ($shortSelected)'), findsOneWidget);
    final prefChip = tester.widget<ChoiceChip>(prefChipFinder);
    expect(prefChip.selected, isTrue);

    expect(find.textContaining('vượt hạn chót'), findsNothing);
    expect(find.text('09:00'), findsOneWidget);
    expect(find.text('11:00'), findsOneWidget);

    await tester.tap(find.text('Thêm khung giờ'));
    await tester.pumpAndSettle();

    expect(picked, isNotNull);
    expect(picked!, hasLength(1));
    final pickedStartLocal = picked!.single.start.toLocal();
    final pickedEndLocal = picked!.single.end.toLocal();
    expect(DateUtils.dateOnly(pickedStartLocal), selectedDay);
    expect(pickedEndLocal.isAfter(deadline), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'switching to "Ngày đã chọn" auto-adjusts invalid evening time, while explicit 19:30 on selected day still warns',
      (tester) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final today = DateUtils.dateOnly(DateTime.now());
    final selectedDay = today.add(const Duration(days: 4));
    final deadline = DateTime(
      selectedDay.year,
      selectedDay.month,
      selectedDay.day,
      18,
      0,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showMelbelAvailabilitySlotsSheet(
                context: context,
                deadline: deadline,
                preferredDay: selectedDay,
              ),
              child: const Text('Mở chọn giờ'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Mở chọn giờ'));
    await tester.pumpAndSettle();

    // Switch to Hôm nay and select 19:30–21:30 preset
    await tester.ensureVisible(find.text('Hôm nay'));
    await tester.tap(find.text('Hôm nay'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Tối 19:30–21:30'));
    await tester.tap(find.text('Tối 19:30–21:30'));
    await tester.pumpAndSettle();

    // Switch back to Ngày đã chọn (deadline 18:00) -> auto-adjusts to valid morning slot
    await tester.ensureVisible(
      find.byKey(const ValueKey('availability-preferred-day-chip')),
    );
    await tester.tap(find.byKey(const ValueKey('availability-preferred-day-chip')));
    await tester.pumpAndSettle();
    expect(find.textContaining('vượt hạn chót'), findsNothing);
    expect(find.text('09:00'), findsOneWidget);
    expect(find.text('11:00'), findsOneWidget);

    // Explicitly choosing 19:30–21:30 while on Ngày đã chọn MUST still warn
    await tester.ensureVisible(find.text('Tối 19:30–21:30'));
    await tester.tap(find.text('Tối 19:30–21:30'));
    await tester.pumpAndSettle();
    expect(find.textContaining('vượt hạn chót'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Calendar "Thêm việc ngày này" sets preferredDay so "Mặc định" picks availability on that day',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final task = TaskProvider(
      planningApi: _SummaryDefaultPlanningApi(),
      calendarApi: _NoopCalendarApi(),
    );
    addTearDown(task.dispose);

    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    final bool useNextMonth = today.day > 20;
    final DateTime expectedDay = useNextMonth
        ? DateTime(today.year, today.month + 1, 5)
        : today.add(const Duration(days: 4));

    await tester.pumpWidget(
      ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: CalendarScreen(client: _OfflineCalendarClient()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    if (useNextMonth) {
      await tester.tap(find.byTooltip('Tháng sau'));
      await tester.pumpAndSettle();
    }

    await tester.tap(
      find.descendant(
        of: find.byType(GridView),
        matching: find.text('${expectedDay.day}'),
      ).first,
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Thêm việc ngày này'));
    await tester.pumpAndSettle();

    expect(find.byType(TaskEntryScreen), findsOneWidget);
    expect(task.preferredDay, expectedDay);
    expect(DateUtils.dateOnly(task.deadline!.toLocal()), expectedDay);

    task.setTitle('Hoàn thành bài tập chương 5');

    // Navigate directly to TaskSummaryScreen with the active draft context and tap "Mặc định".
    final nav = Navigator.of(tester.element(find.byType(TaskEntryScreen)));
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => TaskSummaryScreen(speaker: _SilentSpeaker()),
      ),
    );
    await tester.pumpAndSettle();

    final defaultsBtn = find.text('Mặc định');
    expect(defaultsBtn, findsOneWidget);
    await tester.ensureVisible(defaultsBtn);
    await tester.tap(defaultsBtn);
    await tester.pumpAndSettle();

    expect(task.editableAvailabilitySlots, hasLength(1));
    final slotDay = DateUtils.dateOnly(
      task.editableAvailabilitySlots.single.start.toLocal(),
    );
    expect(slotDay, expectedDay);
    expect(task.hasConflict, isFalse);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}

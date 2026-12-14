import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/screens/uf2_screens.dart';

void main() {
  final current = DateTime(DateTime.now().year + 1, 6, 2, 12);
  final later = DateTime(current.year, 6, 3, 17, 30);
  final expected = '17:30 03/06/${current.year}';

  Finder inOption(String name, String text) => find.descendant(
        of: find.byKey(ValueKey('feasibility-$name')),
        matching: find.textContaining(text),
      );

  testWidgets('Each suggestion appears once under the relevant choice',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: FeasibilityScreen(
        currentDeadline: current,
        earliestFeasibleEndAt: later.toUtc(),
        requiredMinutes: 120,
        availableMinutes: 80,
        deficitMinutes: 40,
        suggestedExtraFreeMinutesPerDay: 20,
        unscheduledStepTitles: const ['Đọc lại bài', 'Gửi bản thảo'],
        breakdownSummaryLines: const ['Gợi ý cũ'],
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Cần 120 phút · Rảnh 80 phút · Thiếu 40 phút'),
        findsOneWidget);
    expect(find.textContaining('Gợi ý cũ'), findsNothing);
    expect(inOption('deadline', 'Gợi ý đủ giờ · $expected'), findsOneWidget);
    expect(inOption('availability', '20 phút rảnh/ngày'), findsOneWidget);
    expect(inOption('availability', 'Tổng thiếu 40 phút'), findsOneWidget);
    expect(inOption('scope', 'Đọc lại bài, Gửi bản thảo'), findsOneWidget);
    for (final hint in [expected, '20 phút rảnh/ngày', 'Gửi bản thảo']) {
      expect(find.textContaining(hint), findsOneWidget);
    }
  });

  testWidgets('Missing or unusable deadlines explain the need for later slots',
      (tester) async {
    for (final date in [
      null,
      DateTime(2020),
      current,
      current.subtract(const Duration(hours: 1))
    ]) {
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: FeasibilityScreen(
          currentDeadline: current,
          earliestFeasibleEndAt: date,
          deficitMinutes: 0,
          suggestedExtraFreeMinutesPerDay: 0,
        ),
      ));
      await tester.pumpAndSettle();

      expect(inOption('deadline', 'khung giờ rảnh sau hạn'), findsOneWidget);
      expect(find.textContaining('Gợi ý đủ giờ'), findsNothing);
      expect(find.textContaining('0 phút'), findsNothing);
      expect(inOption('availability', 'đủ dài'), findsOneWidget);
    }
  });

  testWidgets('Long hints stay scrollable at 320 dp and double text scale',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const lastStep = 'Kiểm tra nội dung lần cuối và gửi bản tổng hợp cho nhóm';
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: true),
      builder: (context, child) => MediaQuery.withClampedTextScaling(
        minScaleFactor: 2,
        maxScaleFactor: 2,
        child: child!,
      ),
      home: FeasibilityScreen(
        currentDeadline: current,
        earliestFeasibleEndAt: later,
        requiredMinutes: 1480,
        availableMinutes: 20,
        deficitMinutes: 1460,
        suggestedExtraFreeMinutesPerDay: 365,
        unscheduledStepTitles: const ['Tổng hợp tài liệu', lastStep],
      ),
    ));
    await tester.pumpAndSettle();

    for (final target in [
      find.textContaining(expected),
      find.textContaining('365 phút rảnh/ngày'),
      find.text('Giảm phạm vi'),
    ]) {
      await tester.scrollUntilVisible(target, 120);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    expect(inOption('scope', lastStep), findsOneWidget);
    await tester.tap(find.text('Giảm phạm vi'));
    await tester.pumpAndSettle();
    expect(find.text('Sửa phạm vi cần làm'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Future<void> openSheet(
    WidgetTester tester, {
    bool verified = false,
    String? Function(DateTime)? warningFor,
    required ValueChanged<DateTime?> onResult,
  }) async {
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              onResult(await showMelbelExtendDeadlineSheet(
                context,
                currentDeadline: current,
                suggestedDeadline: later,
                verifiedSuggestion: verified,
                warningFor: warningFor,
                formatDeadline: (value) => '${value?.hour} giờ',
              ));
            },
            child: const Text('Chọn hạn'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Chọn hạn'));
    await tester.pumpAndSettle();
  }

  testWidgets('Unverified suggestions are marked as reference only',
      (tester) async {
    DateTime? result;
    await openSheet(tester, onResult: (date) => result = date);
    expect(find.textContaining('Gợi ý đủ giờ'), findsNothing);
    final suggestion = find.text('Mốc tham khảo · $expected');
    expect(tester.getTopLeft(suggestion).dy,
        lessThan(tester.getTopLeft(find.text('Tự chọn hạn')).dy));
    await tester.tap(suggestion);
    await tester.pumpAndSettle();
    expect(result, later);
  });

  testWidgets('Quick picks wait for confirmation and allow picking again',
      (tester) async {
    final results = <DateTime?>[];
    await openSheet(
      tester,
      verified: true,
      warningFor: (date) => date.isBefore(later) ? 'Chưa đủ giờ' : null,
      onResult: results.add,
    );
    expect(find.text('Gợi ý đủ giờ · $expected'), findsOneWidget);
    for (final button in ['Chọn lại hạn chót', 'Vẫn dùng mốc này']) {
      await tester.tap(find.text('Thêm 2 giờ'));
      await tester.pumpAndSettle();
      expect(find.text('Chưa đủ giờ'), findsOneWidget);
      expect(results, isEmpty);
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
    }
    expect(results, [current.add(const Duration(hours: 2))]);
  });

  testWidgets('A custom day and time also require confirmation after warning',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final results = <DateTime?>[];
    final checked = <DateTime>[];
    await openSheet(
      tester,
      verified: true,
      warningFor: (date) {
        checked.add(date);
        return 'Chưa đủ giờ với mốc đã chọn';
      },
      onResult: results.add,
    );

    final custom = find.text('Chọn ngày & giờ khác');
    await tester.ensureVisible(custom);
    await tester.pumpAndSettle();
    await tester.tap(custom);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byType(DatePickerDialog),
      matching: find.text('3'),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Tăng phút'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    final picked = DateTime(current.year, 6, 3, 12, 5);
    expect(checked, [picked]);
    expect(results, isEmpty);
    expect(find.text('Chưa đủ giờ với mốc đã chọn'), findsOneWidget);
    await tester.tap(find.text('Vẫn dùng mốc này'));
    await tester.pumpAndSettle();
    expect(results, [picked]);
    expect(tester.takeException(), isNull);
  });
}

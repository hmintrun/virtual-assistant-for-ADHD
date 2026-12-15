import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/screens/calendar_screen.dart';

class _HighlightTestCalendarClient extends ApiClient {
  _HighlightTestCalendarClient(this.sessions) : super(bindSession: false);

  final List<Map<String, dynamic>> sessions;

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    if (path == '/schedule') {
      return {'items': sessions};
    }
    return const {'items': <Map<String, dynamic>>[]};
  }
}

void main() {
  group('CalendarScreen.upcomingHighlightSessionKey', () {
    test('skips past/completed today sessions and picks single upcoming session',
        () {
      final now = DateTime(2026, 12, 14, 22, 0);
      final sessions = [
        {
          'session_id': 'today-completed',
          'task_id': 't1',
          'status': 'completed',
          'scheduled_start': DateTime(2026, 12, 14, 11, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 12, 22).toUtc().toIso8601String(),
        },
        {
          'session_id': 'today-upcoming',
          'task_id': 't1',
          'status': 'scheduled',
          'scheduled_start': DateTime(2026, 12, 14, 22, 12).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 22, 35).toUtc().toIso8601String(),
        },
        {
          'session_id': 'future-day-1',
          'task_id': 't1',
          'status': 'scheduled',
          'scheduled_start': DateTime(2026, 12, 16, 11, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 16, 11, 31).toUtc().toIso8601String(),
        },
      ];

      final key = CalendarScreen.upcomingHighlightSessionKey(
        sessions,
        now: now,
        displayedMonth: DateTime(2026, 12, 1),
      );
      expect(key, 'today-upcoming');
    });

    test('skips past scheduled session whose end <= now', () {
      final now = DateTime(2026, 12, 14, 22, 0);
      final sessions = [
        {
          'session_id': 'today-past-scheduled',
          'task_id': 't1',
          'status': 'scheduled',
          'scheduled_start': DateTime(2026, 12, 14, 11, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 12, 22).toUtc().toIso8601String(),
        },
        {
          'session_id': 'today-next',
          'task_id': 't1',
          'status': 'scheduled',
          'scheduled_start': DateTime(2026, 12, 14, 22, 12).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 22, 35).toUtc().toIso8601String(),
        },
      ];

      expect(
        CalendarScreen.upcomingHighlightSessionKey(
          sessions,
          now: now,
          displayedMonth: DateTime(2026, 12, 1),
        ),
        'today-next',
      );
    });

    test('prefers active/in_progress session over later scheduled sessions', () {
      final now = DateTime(2026, 12, 14, 11, 30);
      final sessions = [
        {
          'session_id': 'earlier-active',
          'task_id': 't1',
          'status': 'in_progress',
          'scheduled_start': DateTime(2026, 12, 14, 11, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 12, 0).toUtc().toIso8601String(),
        },
        {
          'session_id': 'later-scheduled',
          'task_id': 't1',
          'status': 'scheduled',
          'scheduled_start': DateTime(2026, 12, 14, 20, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 21, 0).toUtc().toIso8601String(),
        },
      ];

      expect(
        CalendarScreen.upcomingHighlightSessionKey(
          sessions,
          now: now,
          displayedMonth: DateTime(2026, 12, 1),
        ),
        'earlier-active',
      );
    });

    test('returns null when all sessions are past/completed or viewing another month',
        () {
      final now = DateTime(2026, 12, 14, 22, 0);
      final completedOnly = [
        {
          'session_id': 'done',
          'task_id': 't1',
          'status': 'completed',
          'scheduled_start': DateTime(2026, 12, 14, 11, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2026, 12, 14, 12, 0).toUtc().toIso8601String(),
        },
      ];
      expect(
        CalendarScreen.upcomingHighlightSessionKey(
          completedOnly,
          now: now,
          displayedMonth: DateTime(2026, 12, 1),
        ),
        isNull,
      );

      final futureMonthSessions = [
        {
          'session_id': 'jan-1',
          'task_id': 't2',
          'status': 'scheduled',
          'scheduled_start': DateTime(2027, 1, 5, 10, 0).toUtc().toIso8601String(),
          'scheduled_end': DateTime(2027, 1, 5, 11, 0).toUtc().toIso8601String(),
        },
      ];
      expect(
        CalendarScreen.upcomingHighlightSessionKey(
          futureMonthSessions,
          now: now,
          displayedMonth: DateTime(2027, 1, 1),
        ),
        isNull,
      );
    });
  });

  testWidgets(
      'CalendarScreen highlights only upcoming session today and keeps completed & future-day first rows unhighlighted',
      (tester) async {
    tester.view.physicalSize = const Size(390, 845);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    final daysInMonth = DateTime(today.year, today.month + 1, 0).day;
    final todayPastStart = today.add(const Duration(minutes: 5));
    final todayPastEnd = today.add(const Duration(minutes: 25));

    final endOfToday = DateTime(today.year, today.month, today.day, 23, 59);
    final hasRoomToday = endOfToday.difference(now).inMinutes >= 5;
    final todayUpcomingStart = hasRoomToday
        ? now.add(const Duration(minutes: 2))
        : today.add(const Duration(hours: 23, minutes: 50));
    final todayUpcomingEnd = hasRoomToday
        ? endOfToday
        : today.add(const Duration(hours: 23, minutes: 58));

    final futureDay = today.day < daysInMonth
        ? DateTime(today.year, today.month, today.day + 1)
        : DateTime(today.year, today.month, today.day - 1);
    final futureStart = DateTime(futureDay.year, futureDay.month, futureDay.day, 11, 0);
    final futureEnd = DateTime(futureDay.year, futureDay.month, futureDay.day, 11, 30);

    final sessions = <Map<String, dynamic>>[
      {
        'session_id': 's-past-done',
        'task_id': 't1',
        'step_title': 'Phiên sáng đã xong',
        'task_title': 'Viết báo cáo 20 trang',
        'status': 'completed',
        'scheduled_start': todayPastStart.toUtc().toIso8601String(),
        'scheduled_end': todayPastEnd.toUtc().toIso8601String(),
      },
      if (hasRoomToday)
        {
          'session_id': 's-today-upcoming',
          'task_id': 't1',
          'step_title': 'Phiên tối sắp tới',
          'task_title': 'Viết báo cáo 20 trang',
          'status': 'scheduled',
          'scheduled_start': todayUpcomingStart.toUtc().toIso8601String(),
          'scheduled_end': todayUpcomingEnd.toUtc().toIso8601String(),
        },
      if (today.day < daysInMonth)
        {
          'session_id': 's-future-first',
          'task_id': 't1',
          'step_title': 'Phiên đầu ngày mai',
          'task_title': 'Viết báo cáo 20 trang',
          'status': 'scheduled',
          'scheduled_start': futureStart.toUtc().toIso8601String(),
          'scheduled_end': futureEnd.toUtc().toIso8601String(),
        },
    ];

    final client = _HighlightTestCalendarClient(sessions);
    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarScreen(client: client),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Open today's sheet.
    await tester.tap(find.byTooltip('Xem hôm nay'));
    await tester.pumpAndSettle();

    final sheet = find.byType(BottomSheet);
    expect(sheet, findsOneWidget);

    final pastRowMaterialFinder = find.ancestor(
      of: find.descendant(of: sheet, matching: find.text('Phiên sáng đã xong')),
      matching: find.byType(Material),
    );
    final pastRowMaterial = tester.widget<Material>(pastRowMaterialFinder.first);
    expect(pastRowMaterial.color, Colors.transparent);
    expect(
      find.descendant(
        of: pastRowMaterialFinder.first,
        matching: find.byIcon(Icons.play_circle_outline_rounded),
      ),
      findsNothing,
    );

    if (hasRoomToday) {
      final upcomingRowMaterialFinder = find.ancestor(
        of: find.descendant(of: sheet, matching: find.text('Phiên tối sắp tới')),
        matching: find.byType(Material),
      );
      final upcomingRowMaterial =
          tester.widget<Material>(upcomingRowMaterialFinder.first);
      expect(upcomingRowMaterial.color, isNot(Colors.transparent));
      expect(
        find.descendant(
          of: upcomingRowMaterialFinder.first,
          matching: find.byIcon(Icons.play_circle_outline_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: upcomingRowMaterialFinder.first,
          matching: find.text('Sắp tới'),
        ),
        findsOneWidget,
      );
      final upcomingTimeText = tester.widget<Text>(
        find
            .descendant(
              of: upcomingRowMaterialFinder.first,
              matching: find.textContaining('–'),
            )
            .first,
      );
      expect(upcomingTimeText.style?.color, const Color(0xFF6A3AB2));
    }

    // Close sheet and open future day if within month.
    if (today.day < daysInMonth && hasRoomToday) {
      Navigator.of(tester.element(sheet)).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.text('${futureDay.day}').first);
      await tester.pumpAndSettle();

      final futureSheet = find.byType(BottomSheet);
      expect(futureSheet, findsOneWidget);

      final futureRowMaterialFinder = find.ancestor(
        of: find.descendant(
          of: futureSheet,
          matching: find.text('Phiên đầu ngày mai'),
        ),
        matching: find.byType(Material),
      );
      final futureRowMaterial =
          tester.widget<Material>(futureRowMaterialFinder.first);
      expect(futureRowMaterial.color, Colors.transparent);
      expect(
        find.descendant(
          of: futureRowMaterialFinder.first,
          matching: find.byIcon(Icons.play_circle_outline_rounded),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: futureRowMaterialFinder.first,
          matching: find.text('Sắp tới'),
        ),
        findsNothing,
      );
      final futureTimeText = tester.widget<Text>(
        find
            .descendant(
              of: futureRowMaterialFinder.first,
              matching: find.textContaining('–'),
            )
            .first,
      );
      expect(futureTimeText.style?.color, const Color(0xFF8A5A10));
    }
  });

  testWidgets(
      'CalendarScreen marks overdue unstarted scheduled session with Đã qua giờ and allows rescheduling without start CTA',
      (tester) async {
    tester.view.physicalSize = const Size(390, 845);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    final elapsedMs = now.difference(today).inMilliseconds;
    final DateTime overdueStart;
    final DateTime overdueEnd;
    if (elapsedMs >= 45 * 60 * 1000) {
      overdueStart = now.subtract(const Duration(minutes: 45));
      overdueEnd = now.subtract(const Duration(minutes: 15));
    } else {
      overdueStart = today;
      overdueEnd = today.add(
        Duration(milliseconds: elapsedMs > 1 ? elapsedMs ~/ 2 : 1),
      );
    }

    final client = _HighlightTestCalendarClient([
      {
        'session_id': 's-overdue-scheduled',
        'task_id': 't-overdue',
        'step_title': 'Phiên bị lỡ giờ',
        'task_title': 'Viết báo cáo 20 trang',
        'status': 'scheduled',
        'scheduled_start': overdueStart.toUtc().toIso8601String(),
        'scheduled_end': overdueEnd.toUtc().toIso8601String(),
      },
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarScreen(client: client),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Xem hôm nay'));
    await tester.pumpAndSettle();

    final daySheet = find.byType(BottomSheet);
    expect(daySheet, findsOneWidget);
    expect(
      find.descendant(of: daySheet, matching: find.text('Đã qua giờ')),
      findsOneWidget,
    );

    final overdueRowMaterial = find.ancestor(
      of: find.descendant(of: daySheet, matching: find.text('Phiên bị lỡ giờ')),
      matching: find.byType(Material),
    );
    expect(
      tester.widget<Material>(overdueRowMaterial.first).color,
      Colors.transparent,
    );
    expect(
      find.descendant(
        of: overdueRowMaterial.first,
        matching: find.byIcon(Icons.play_circle_outline_rounded),
      ),
      findsNothing,
    );

    await tester.tap(
      find.descendant(of: daySheet, matching: find.text('Phiên bị lỡ giờ')),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bắt đầu phiên này'), findsNothing);
    expect(find.text('Chỉnh giờ hoặc lùi hạn'), findsOneWidget);
    expect(find.text('Xóa công việc'), findsOneWidget);
  });
}

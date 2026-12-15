import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/screens/settings_screen.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/widgets/melbel_habitat_banner.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

class _TestToggleApiClient extends ApiClient {
  _TestToggleApiClient() : super(bindSession: false);

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    throw const ApiException('Offline');
  }
}

Widget _wrapBanner({
  required ThemeProvider theme,
  required StreakProvider streak,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<ThemeProvider>.value(value: theme),
      ChangeNotifierProvider<StreakProvider>.value(value: streak),
    ],
    child: MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: Scaffold(
        body: ListView(
          children: [
            MelbelHabitatBanner(
              greeting: 'Chào buổi tối',
              compactDate: '14/12/2026',
              expression: CatExpression.neutral,
              streak: streak,
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _wrapSettings({
  required ThemeProvider theme,
  required StreakProvider streak,
  required ApiClient api,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<ThemeProvider>.value(value: theme),
      ChangeNotifierProvider<StreakProvider>.value(value: streak),
    ],
    child: MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: SettingsScreen(
        api: api,
        adaptation: AdaptationApi(api),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets(
      'Thẻ nhịp toggle in Settings controls compact warmup badge on Home when locked (0/3)',
      (tester) async {
    final theme = ThemeProvider();
    final streak = StreakProvider(ownerId: 'toggle_locked');
    await streak.restore();
    final api = _TestToggleApiClient();

    try {
      expect(streak.isUnlocked, isFalse);
      expect(streak.introDismissed, isFalse);

      // 1. Default ON -> Home shows 0/3 rhythm pill (without flame icon).
      await tester.pumpWidget(_wrapBanner(theme: theme, streak: streak));
      await tester.pumpAndSettle();
      expect(find.text('Nhịp tập trung · 0/3 ngày'), findsOneWidget);
      expect(find.byIcon(Icons.eco_outlined), findsOneWidget);
      expect(find.byIcon(Icons.local_fire_department_rounded), findsNothing);

      // 2. Open Settings -> toggle OFF -> Home hides the pill.
      await tester.pumpWidget(
        _wrapSettings(theme: theme, streak: streak, api: api),
      );
      await tester.pumpAndSettle();
      final switchTitle = find.text('Thẻ nhịp tập trung ở Trang chủ');
      expect(switchTitle, findsOneWidget);
      expect(
        find.text('Hiện tiến độ 0/3 ngày trên Trang chủ'),
        findsOneWidget,
      );
      await tester.ensureVisible(switchTitle);
      await tester.tap(switchTitle);
      await tester.pumpAndSettle();
      expect(streak.introDismissed, isTrue);

      await tester.pumpWidget(_wrapBanner(theme: theme, streak: streak));
      await tester.pumpAndSettle();
      expect(find.text('Nhịp tập trung · 0/3 ngày'), findsNothing);
      expect(find.byIcon(Icons.eco_outlined), findsNothing);

      // 3. Toggle back ON -> Home shows the pill again.
      await tester.pumpWidget(
        _wrapSettings(theme: theme, streak: streak, api: api),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(switchTitle);
      await tester.tap(switchTitle);
      await tester.pumpAndSettle();
      expect(streak.introDismissed, isFalse);

      await tester.pumpWidget(_wrapBanner(theme: theme, streak: streak));
      await tester.pumpAndSettle();
      expect(find.text('Nhịp tập trung · 0/3 ngày'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      streak.dispose();
    }
  });

  testWidgets(
      'Thẻ nhịp toggle remains visible and controls Chuỗi pill when unlocked (>= 3 days)',
      (tester) async {
    var clock = DateTime(2026, 12, 12, 10);
    final theme = ThemeProvider();
    final streak = StreakProvider(ownerId: 'toggle_unlocked', now: () => clock);
    await streak.restore();
    await streak.recordFocusActivity(seconds: 600);
    clock = DateTime(2026, 12, 13, 10);
    await streak.recordFocusActivity(seconds: 600);
    clock = DateTime(2026, 12, 14, 10);
    await streak.recordFocusActivity(seconds: 600);
    final api = _TestToggleApiClient();

    try {
      expect(streak.isUnlocked, isTrue);
      expect(streak.effectiveDisplayStreak, 3);
      expect(streak.introDismissed, isFalse);

      await tester.pumpWidget(_wrapBanner(theme: theme, streak: streak));
      await tester.pumpAndSettle();
      expect(find.text('Chuỗi 3 ngày'), findsOneWidget);
      expect(find.byIcon(Icons.local_fire_department_rounded), findsOneWidget);

      await tester.pumpWidget(
        _wrapSettings(theme: theme, streak: streak, api: api),
      );
      await tester.pumpAndSettle();
      final switchTitle = find.text('Thẻ nhịp tập trung ở Trang chủ');
      expect(switchTitle, findsOneWidget);
      expect(find.text('Hiện chuỗi 3 ngày trên Trang chủ'), findsOneWidget);

      await tester.ensureVisible(switchTitle);
      await tester.tap(switchTitle);
      await tester.pumpAndSettle();
      expect(streak.introDismissed, isTrue);

      await tester.pumpWidget(_wrapBanner(theme: theme, streak: streak));
      await tester.pumpAndSettle();
      expect(find.text('Chuỗi 3 ngày'), findsNothing);
      expect(find.byIcon(Icons.local_fire_department_rounded), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 200));
      theme.dispose();
      streak.dispose();
    }
  });
}

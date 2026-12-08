import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/screens/main_shell_screen.dart';
import 'package:proplan_va/services/auth_service.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/widgets/melbel_ui.dart';

class _PolishFakeApiClient extends ApiClient {
  _PolishFakeApiClient() : super(bindSession: false);

  @override
  Future<Map<String, dynamic>> checkHealth() async =>
      {'status': 'ok', 'database': 'ok'};

  @override
  Future<List<Map<String, dynamic>>> getListData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async =>
      const [];

  @override
  Future<Map<String, dynamic>?> getOptionalData(String path) async => null;

  @override
  Future<Map<String, dynamic>> getData(
    String path, {
    Map<String, dynamic>? queryParameters,
  }) async {
    if (path == '/schedule') {
      return {'items': <Map<String, dynamic>>[]};
    }
    if (path == '/streak') {
      return {
        'current_streak': 1,
        'longest_streak': 2,
        'freeze_count': 1,
        'last_active_date': null,
        'today_done': false,
      };
    }
    if (path == '/preferences') {
      return {
        'work_interval_seconds': 1500,
        'rest_interval_seconds': 300,
        'buffer_multiplier': 1.2,
        'reminder_offsets': [600, 300],
        'reminder_style': 'gentle',
        'revision': 1,
      };
    }
    return {};
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('Light and Dark themes use InkRipple and rounded dialog/tooltip shapes',
      () {
    for (final isDark in [false, true]) {
      final theme = MelbelTheme.themeFor(isDark: isDark);
      expect(theme.splashFactory, same(InkRipple.splashFactory));

      final dialogShape = theme.dialogTheme.shape as RoundedRectangleBorder?;
      expect(dialogShape, isNotNull);
      expect(dialogShape!.borderRadius, BorderRadius.circular(24));

      final tooltipDecoration = theme.tooltipTheme.decoration as BoxDecoration?;
      expect(tooltipDecoration, isNotNull);
      expect(tooltipDecoration!.borderRadius, BorderRadius.circular(12));
    }
  });

  testWidgets(
      'HomeScreen ListView inside RefreshIndicator keeps AlwaysScrollableScrollPhysics',
      (tester) async {
    final api = _PolishFakeApiClient();
    final auth = AuthService();
    final theme = ThemeProvider();
    final focus = FocusProvider(api: api, ownerId: 'polish_home');
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'polish_home'),
      ownerId: 'polish_home',
    );
    final streak = StreakProvider(api: api, ownerId: 'polish_home');
    await streak.restore();

    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AuthService>.value(value: auth),
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: HomeScreen(api: api, embeddedInShell: true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final listView = tester.widget<ListView>(
        find.descendant(
          of: find.byType(RefreshIndicator),
          matching: find.byType(ListView),
        ),
      );
      expect(listView.physics, isA<AlwaysScrollableScrollPhysics>());
    } finally {
      auth.dispose();
      theme.dispose();
      focus.dispose();
      task.dispose();
      streak.dispose();
    }
  });

  testWidgets(
      'MainShellScreen isolates IndexedStack tabs and MelbelFloatingNavBar with RepaintBoundary',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _PolishFakeApiClient();
    final auth = AuthService();
    final theme = ThemeProvider();
    final focus = FocusProvider(api: api, ownerId: 'polish_shell');
    final task = TaskProvider(
      planningApi: PlanningApi(client: api, ownerId: 'polish_shell'),
      ownerId: 'polish_shell',
    );
    final streak = StreakProvider(api: api, ownerId: 'polish_shell');
    await streak.restore();

    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AuthService>.value(value: auth),
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<FocusProvider>.value(value: focus),
            ChangeNotifierProvider<TaskProvider>.value(value: task),
            ChangeNotifierProvider<StreakProvider>.value(value: streak),
          ],
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: MainShellScreen(api: api),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final stack = tester.widget<IndexedStack>(find.byType(IndexedStack));
      expect(stack.children, hasLength(4));
      for (final child in stack.children) {
        expect(child, isA<RepaintBoundary>());
      }

      expect(
        find.descendant(
          of: find.byType(MelbelFloatingNavBar),
          matching: find.byType(RepaintBoundary),
        ),
        findsWidgets,
      );
    } finally {
      auth.dispose();
      theme.dispose();
      focus.dispose();
      task.dispose();
      streak.dispose();
    }
  });
}

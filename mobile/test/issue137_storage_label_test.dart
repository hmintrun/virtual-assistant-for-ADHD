// #137: "Hộp suy nghĩ" đổi thành "Kho lưu trữ" ở mọi lối vào; hai nhóm
// Việc nháp / Đã cất vẫn mở đúng dữ liệu.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/streak_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/home_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/services/auth_service.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OfflineApi extends ApiClient {
  _OfflineApi() : super(bindSession: false);

  @override
  Future<Map<String, dynamic>> getData(String path,
      {Map<String, dynamic>? queryParameters}) async {
    throw const ApiException('Offline');
  }
}

/// Một lối vào Kho lưu trữ: màn gốc + cách bấm để mở.
class _Entry {
  const _Entry(this.name, this.build, this.open);

  final String name;
  final Widget Function(ApiClient api) build;
  final Future<void> Function(WidgetTester tester) open;
}

final _entries = [
  _Entry(
    'Trang chủ',
    (api) => HomeScreen(api: api, embeddedInShell: true),
    (tester) async {
      final link = find.byTooltip('Kho lưu trữ');
      expect(link, findsOneWidget);
      await tester.ensureVisible(link);
      await tester.tap(link);
    },
  ),
  _Entry(
    'Tài khoản',
    (api) => AccountScreen(api: api, embeddedInShell: true),
    (tester) async {
      final row = find.text('Kho lưu trữ');
      expect(row, findsOneWidget);
      await tester.ensureVisible(row);
      await tester.tap(row);
    },
  ),
  _Entry(
    'Trợ giúp',
    (_) => const HelpScreen(),
    (tester) async {
      await tester.tap(find.text('Kho lưu trữ').first);
      await tester.pumpAndSettle();
      expect(find.text('Cách dùng Kho lưu trữ'), findsOneWidget);
      final open = find.text('Mở Kho lưu trữ');
      await tester.ensureVisible(open);
      await tester.pumpAndSettle();
      await tester.tap(open);
    },
  ),
];

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('không còn nhãn "Hộp suy nghĩ" nào người dùng nhìn thấy', () {
    // Nhãn hiển thị nằm trong chuỗi '...'; comment trong code không tính.
    final label = RegExp(r"'[^'\n]*[Hh]ộp suy nghĩ[^'\n]*'");
    for (final path in const [
      'lib/screens/home_screen.dart',
      'lib/screens/focus_screen.dart',
      'lib/screens/support_screens.dart',
      'lib/widgets/focus_stage_widgets.dart',
    ]) {
      final source = File(path).readAsStringSync();
      expect(label.hasMatch(source), isFalse, reason: path);
    }
  });

  for (final entry in _entries) {
    testWidgets(
        '${entry.name} → Kho lưu trữ: đúng tiêu đề, Việc nháp và Đã cất mở đúng dữ liệu',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final owner = 'issue137_${entry.name}';
      final api = _OfflineApi();
      final auth = AuthService();
      final theme = ThemeProvider();
      final streak = StreakProvider(ownerId: owner);
      final focus = FocusProvider(
        api: api,
        ownerId: owner,
        repository: InMemoryRunRepository(),
        thoughtRepository: InMemoryThoughtRepository(),
        outboxRepository: InMemoryOutboxRepository(),
      );
      final task = TaskProvider(
        planningApi: PlanningApi(client: api, ownerId: owner),
        ownerId: owner,
      );
      await tester.runAsync(() => focus.saveQuickThought('Mua sữa cho mèo'));

      try {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<AuthService>.value(value: auth),
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<StreakProvider>.value(value: streak),
              ChangeNotifierProvider<FocusProvider>.value(value: focus),
              ChangeNotifierProvider<TaskProvider>.value(value: task),
            ],
            child: MaterialApp(
              theme: MelbelTheme.themeFor(isDark: false),
              routes: {'/thoughts': (_) => const ThoughtInboxScreen()},
              home: entry.build(api),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await entry.open(tester);
        await tester.pumpAndSettle();

        expect(find.byType(ThoughtInboxScreen), findsOneWidget);
        final inbox = find.byType(ThoughtInboxScreen);
        expect(
          find.descendant(of: inbox, matching: find.text('Kho lưu trữ')),
          findsOneWidget,
        );
        expect(find.text('Hộp suy nghĩ'), findsNothing);
        expect(find.text('Việc nháp'), findsOneWidget);
        expect(find.text('Đã cất'), findsOneWidget);

        await tester.tap(find.text('Đã cất'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Mua sữa cho mèo'), findsOneWidget);

        await tester.tap(find.text('Việc nháp'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Mua sữa cho mèo'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
        task.dispose();
        focus.dispose();
        streak.dispose();
        theme.dispose();
      }
    });
  }
}

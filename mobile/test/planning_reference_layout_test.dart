import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';

void main() {
  for (final editing in [false, true]) {
    testWidgets(
        'voice page adapts at 320dp and large text, editing=$editing',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      const channel = MethodChannel('plugin.csdcorp.com/speech_to_text');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => false);
      final task = TaskProvider();
      if (editing) task.setTitle('Soạn 3 slide giới thiệu dự án, hạn ngày mai');
      try {
        await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
          value: task,
          child: MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: const MediaQuery(
                data: MediaQueryData(
                    size: Size(320, 640), textScaler: TextScaler.linear(2)),
                child: TaskEntryScreen()),
          ),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (editing) {
          await tester.scrollUntilVisible(find.byType(TextField), 160,
              scrollable: find.byType(Scrollable).first);
          expect(find.byType(TextField), findsOneWidget);
          await tester.scrollUntilVisible(find.text('Phân tích'), 160,
              scrollable: find.byType(Scrollable).first);
          expect(find.text('Phân tích'), findsOneWidget);
        } else {
          await tester.scrollUntilVisible(
              find.byTooltip('Nhập bằng bàn phím'), 160,
              scrollable: find.byType(Scrollable).first);
          await tester.ensureVisible(find.byTooltip('Nhập bằng bàn phím'));
          await tester.pumpAndSettle();
          expect(find.byTooltip('Nhập bằng bàn phím').hitTestable(),
              findsOneWidget);
          await tester.tap(find.byTooltip('Nhập bằng bàn phím'));
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(find.byType(TextField), 160,
              scrollable: find.byType(Scrollable).first);
          expect(find.byType(TextField), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        messenger.setMockMethodCallHandler(channel, null);
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        task.dispose();
      }
    });
  }
}

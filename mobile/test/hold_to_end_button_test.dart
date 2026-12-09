import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/widgets/hold_to_end_button.dart';

Future<int Function()> _pump(WidgetTester tester) async {
  var ended = 0;
  await tester.pumpWidget(MaterialApp(
    theme: MelbelTheme.themeFor(isDark: false),
    home: Scaffold(
      body: Center(child: HoldToEndButton(onConfirmed: () => ended++)),
    ),
  ));
  return () => ended;
}

Offset _center(WidgetTester tester) =>
    tester.getCenter(find.byKey(const ValueKey('focus-hold-to-end')));

void main() {
  testWidgets('chạm nhanh → không kết thúc, hiện lời nhắc giữ 2 giây',
      (tester) async {
    final ended = await _pump(tester);
    await tester.tap(find.byKey(const ValueKey('focus-hold-to-end')));
    await tester.pumpAndSettle();
    expect(ended(), 0);
    expect(find.byKey(const ValueKey('focus-hold-hint')), findsOneWidget);
  });

  testWidgets('giữ 1 giây rồi thả → không kết thúc (lỡ tay)', (tester) async {
    final ended = await _pump(tester);
    final g = await tester.startGesture(_center(tester));
    await tester.pump(const Duration(seconds: 1));
    await g.up();
    await tester.pumpAndSettle();
    expect(ended(), 0);
  });

  testWidgets('giữ đủ 2 giây → kết thúc đúng 1 lần, kể cả giữ thêm',
      (tester) async {
    final ended = await _pump(tester);
    final g = await tester.startGesture(_center(tester));
    await tester.pump(); // khung đầu: hoạt ảnh bắt đầu tính giờ
    await tester.pump(const Duration(milliseconds: 600)); // qua mốc nhấn giữ
    expect(ended(), 0, reason: 'chưa đủ 2 giây');
    await tester.pump(const Duration(milliseconds: 1450));
    expect(ended(), 1);
    await tester.pump(const Duration(seconds: 2));
    await g.up();
    await tester.pumpAndSettle();
    expect(ended(), 1, reason: 'không gọi lặp');
  });

  testWidgets('kéo ngón tay ra ngoài / bị hủy chạm → không kết thúc',
      (tester) async {
    final ended = await _pump(tester);
    final g = await tester.startGesture(_center(tester));
    await tester.pump(const Duration(milliseconds: 800));
    await g.cancel();
    await tester.pump(const Duration(seconds: 3));
    expect(ended(), 0);
  });

  testWidgets('TalkBack: hành động nhấn giữ của trình đọc màn hình kết thúc được',
      (tester) async {
    final semantics = tester.ensureSemantics();
    final ended = await _pump(tester);
    tester.semantics.longPress(find.semantics.byLabel('Kết thúc phiên sớm, giữ 2 giây'));
    await tester.pump();
    expect(ended(), 1);
    semantics.dispose();
  });
}

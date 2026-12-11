import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/widgets/focus_stage_widgets.dart';

/// #91: Hộp suy nghĩ phải phân biệt ghi chú chữ (đồng bộ theo tài khoản) với
/// ghi âm (chỉ lưu trên máy), dựa trên trạng thái thực tế của từng mục.
ThoughtRecord _thought({
  required String id,
  String inputType = 'text',
  bool pending = false,
  String? serverId = 'srv',
}) {
  final created = DateTime(2026, 12, 11, 9, 30);
  return ThoughtRecord(
    clientThoughtId: id,
    createdAt: created,
    undoDeadlineAt: created.add(const Duration(seconds: 5)),
    inputType: inputType,
    textContent: inputType == 'text' ? 'Ghi chú $id' : null,
    localAudioPath: inputType == 'audio' ? '/thoughts/$id.m4a' : null,
    isPendingSync: pending,
    serverThoughtId: serverId,
  );
}

void main() {
  group('ThoughtRecord.storageLabel', () {
    test('ghi âm luôn báo chỉ lưu trên máy, kể cả khi metadata đã lên server',
        () {
      expect(_thought(id: 'a', inputType: 'audio').storageLabel,
          'Ghi âm đã được lưu vào máy');
      expect(
          _thought(id: 'b', inputType: 'audio', pending: true, serverId: null)
              .storageLabel,
          'Ghi âm đã được lưu vào máy');
    });

    test('ghi chú chữ chỉ báo đã đồng bộ khi có ID server và hết cờ chờ', () {
      expect(_thought(id: 'c').storageLabel, 'Đã đồng bộ');
      expect(_thought(id: 'd', pending: true).storageLabel, 'Đang chờ đồng bộ');
      expect(_thought(id: 'e', serverId: null).storageLabel, 'Đang chờ đồng bộ');
    });
  });

  testWidgets('FocusThoughtTile hiển thị phạm vi lưu cạnh giờ cất',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: Scaffold(
        body: Column(
          children: [
            FocusThoughtTile(
              thought: _thought(id: 'audio', inputType: 'audio'),
              isPlaying: false,
              onPlay: () {},
              onDelete: () {},
            ),
            FocusThoughtTile(
              thought: _thought(id: 'text', pending: true, serverId: null),
              isPlaying: false,
              onPlay: null,
              onDelete: () {},
            ),
          ],
        ),
      ),
    ));

    expect(find.textContaining('Ghi âm đã được lưu vào máy'), findsOneWidget);
    expect(find.textContaining('Đang chờ đồng bộ'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Sheet hướng dẫn Hộp suy nghĩ cuộn được, không tràn ở 320dp chữ 2×',
      (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: const TextScaler.linear(2)),
        child: child!,
      ),
      home: const HelpScreen(),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Hộp suy nghĩ').first);
    await tester.pumpAndSettle();

    expect(find.text('Cách dùng Hộp suy nghĩ'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final scroll = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);
    await tester.drag(scroll, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('Mở Hộp suy nghĩ'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

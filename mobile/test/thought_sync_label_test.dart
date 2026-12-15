import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:proplan_va/widgets/focus_stage_widgets.dart';
import 'package:provider/provider.dart';

/// #91: Kho lưu trữ phải phân biệt ghi chú chữ (đồng bộ theo tài khoản) với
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

class _Archive extends FocusProvider {
  final note = _thought(id: 'audio', inputType: 'audio');
  final result = Completer<String>();
  int calls = 0;
  bool busy = false;

  @override
  List<ThoughtRecord> get thoughts => [note];

  @override
  Future<void> loadThoughts() async {}

  @override
  bool get isRecording => busy;

  @override
  Future<String> transcribeThought(
    ThoughtRecord thought, {
    TwoTierSttService? stt,
  }) {
    expect(thought, same(note));
    calls++;
    return result.future;
  }
}

Future<_Archive> _openArchive(WidgetTester tester, {bool busy = false}) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  FlutterSecureStorage.setMockInitialValues({});
  final focus = _Archive()..busy = busy;
  final task = TaskProvider();
  addTearDown(focus.dispose);
  addTearDown(task.dispose);
  await tester.pumpWidget(MultiProvider(
    providers: [
      ChangeNotifierProvider<FocusProvider>.value(value: focus),
      ChangeNotifierProvider<TaskProvider>.value(value: task),
    ],
    child: MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: const ThoughtInboxScreen(),
    ),
  ));
  await tester.pumpAndSettle();
  expect(find.text('Ghi âm suy nghĩ'), findsOneWidget);
  expect(focus.calls, 0);
  return focus;
}

void main() {
  const send = 'Gửi ghi âm để chuyển thành chữ →';
  for (final action in ['accept', 'edit', 'clear', 'pause', 'back', 'cancel']) {
    testWidgets('D12 · explicit audio action sends once, then $action',
        (tester) async {
      final focus = await _openArchive(tester);
      await tester.ensureVisible(find.text(send));
      await tester.tap(find.text(send));
      await tester.tap(find.text(send), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('Tạo việc từ suy nghĩ'), findsOneWidget);
      expect(focus.calls, 1);
      if (action == 'edit' || action == 'clear') {
        await tester.enterText(find.byType(TextField), 'Nội dung tự nhập');
        if (action == 'clear') {
          await tester.enterText(find.byType(TextField), '');
        }
      } else if (action == 'pause') {
        for (final state in const [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
          await tester.pump();
        }
      } else if (action == 'back') {
        await tester.binding.handlePopRoute();
      } else if (action == 'cancel') {
        await tester.tap(find.text('Hủy'));
      }
      await tester.pumpAndSettle();
      focus.result.complete('Soạn báo cáo');
      await tester.pumpAndSettle();
      expect(find.text('Soạn báo cáo'),
          action == 'accept' ? findsOneWidget : findsNothing);
      if (action == 'edit') {
        expect(find.text('Nội dung tự nhập'), findsOneWidget);
      }
      if (action == 'back') {
        expect(find.text('Kho lưu trữ'), findsOneWidget);
      }
      expect(focus.calls, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('D12 · manual entry never sends the file', (tester) async {
    final focus = await _openArchive(tester);
    await tester.tap(find.byTooltip('Tùy chọn ghi chú'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tự nhập công việc'));
    await tester.pumpAndSettle();
    expect(find.text('Tạo việc từ suy nghĩ'), findsOneWidget);
    expect(focus.calls, 0);
  });

  testWidgets('D12 · no transcription while recording', (tester) async {
    final focus = await _openArchive(tester, busy: true);
    expect(find.text(send), findsNothing);
    expect(focus.calls, 0);
  });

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
      'Sheet hướng dẫn Kho lưu trữ cuộn được, không tràn ở 320dp chữ 2×',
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

    await tester.tap(find.text('Kho lưu trữ').first);
    await tester.pumpAndSettle();

    expect(find.text('Cách dùng Kho lưu trữ'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final scroll = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);
    await tester.drag(scroll, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('Mở Kho lưu trữ'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

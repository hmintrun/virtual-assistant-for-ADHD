import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/plan_command_listener.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';

class _Turn {
  _Turn(this.words, this.error, this.done);
  final void Function(String, bool) words;
  final void Function(String) error;
  final void Function() done;
  final ready = Completer<bool>();
}

class _Mic extends Fake implements PlanCommandListener, OnDeviceSpeechService {
  final turns = <_Turn>[];
  int cancels = 0;

  @override
  final ValueNotifier<String?> statusNotice = ValueNotifier<String?>(null);
  @override
  bool get isProcessing => statusNotice.value != null;

  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required void Function() onDone,
    void Function(double)? onSoundLevel,
  }) {
    final turn = _Turn(onWords, onError, onDone);
    turns.add(turn);
    return turn.ready.future;
  }

  @override
  Future<void> cancel() async => cancels++;
  @override
  Future<void> stop() async {}
  @override
  Future<void> finishListening() async {}
  @override
  Future<void> dispose() async {}
}

Future<void> _open(WidgetTester tester, bool thought, _Mic mic,
    {Completer<String>? transcription}) async {
  tester.view.physicalSize = const Size(800, 1550);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(
    theme: MelbelTheme.themeFor(isDark: false),
    home: thought
        ? debugThoughtDraftEntry(
            speech: mic,
            transcribe: (_) async => transcription == null
                ? throw const SttNeedsOnDeviceFallback('network')
                : transcription.future,
          )
        : UnfinishedReviewScreen(
            session: FocusSessionInfo(
              sessionId: 'note',
              taskTitle: 'Ôn thi',
              stepTitle: 'Đọc sách',
              scheduledStart: DateTime(2026, 12, 14, 14),
              scheduledEnd: DateTime(2026, 12, 14, 14, 30),
              workSeconds: 1800,
              restSeconds: 0,
              microTaskText: 'Mở sách',
              segments: const [],
            ),
            listener: mic,
          ),
  ));
  if (thought) {
    await tester.tap(find.text('Chuyển ghi âm thành chữ'));
    await tester.pump();
  }
}

void main() {
  final field = find.byType(TextField);
  for (final terminal in ['final', 'error', 'done']) {
    testWidgets('UF6 · $terminal sớm không khóa hoặc ghi đè yêu cầu dời lịch',
        (tester) async {
      final mic = _Mic();
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  debugAskReschedulePreference(context, listener: mic),
              child: const Text('Mở'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('Mở'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Nói yêu cầu'));
      await tester.pump();
      final turn = mic.turns.single;
      mic.statusNotice.value = 'Đang xử lý';
      switch (terminal) {
        case 'final':
          turn.words('Dời sang tuần sau', true);
        case 'error':
          turn.error('error_no_match');
        case 'done':
          turn.done();
      }
      await tester.pump();
      expect(tester.widget<TextField>(field).enabled, isFalse);
      mic.statusNotice.value = null;
      await tester.pump();
      expect(tester.widget<TextField>(field).enabled, isTrue);
      if (terminal == 'final') {
        expect(find.text('Dời sang tuần sau'), findsOneWidget);
      }
      if (terminal == 'error') {
        expect(find.textContaining('Chưa nghe rõ.'), findsOneWidget);
      }
      await tester.enterText(field, 'Giữ giờ cũ');
      turn.ready.complete(true);
      turn.words('Dời sang chiều', false);
      turn.words('Dời sang tối', true);
      await tester.pump();
      expect(find.text('Giữ giờ cũ'), findsOneWidget);
      expect(find.byTooltip('Dừng mic'), findsNothing);
      expect(tester.widget<TextField>(field).enabled, isTrue);
    });
  }
  for (final thought in [false, true]) {
    final button =
        find.text(thought ? 'Nói lại bằng mic trên máy' : 'Nói nhanh ghi chú');
    final stop = find.text(thought ? 'Dừng nói trên máy' : 'Dừng nghe');
    group(thought ? 'UF4 chuyển suy nghĩ' : 'UF5 ghi chú', () {
      for (final terminal in ['final', 'error', 'done']) {
        testWidgets('$terminal trước start không mở lại mic hoặc ghi đè chữ',
            (tester) async {
          final mic = _Mic();
          await _open(tester, thought, mic);
          await tester.tap(button);
          await tester.pump();
          final turn = mic.turns.single;
          switch (terminal) {
            case 'final':
              turn.words('Bản cuối', true);
            case 'error':
              turn.error('no_match');
            case 'done':
              turn.done();
          }
          await tester.pump();
          expect(tester.widget<TextField>(field).enabled, isTrue);
          if (terminal == 'final') {
            expect(find.text('Bản cuối'), findsOneWidget);
          }
          await tester.enterText(field, 'Người dùng gõ');
          turn.ready.complete(true);
          turn.words('Bản tạm cũ', false);
          turn.words('Bản cuối cũ', true);
          await tester.pump();
          expect(find.text('Người dùng gõ'), findsOneWidget);
          expect(stop, findsNothing);
          expect(tester.widget<TextField>(field).enabled, isTrue);
        });
      }

      testWidgets('lượt cũ trả start muộn không hủy lượt mới sau overlay',
          (tester) async {
        final mic = _Mic();
        await _open(tester, thought, mic);
        await tester.tap(button);
        await tester.pump();
        final first = mic.turns.single;
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        unawaited(navigator.push<void>(MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('Màn khác')),
        )));
        await tester.pumpAndSettle();
        first.words('ẩn', true);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(find.text('ẩn'), findsNothing);
        await tester.tap(button);
        await tester.pump();
        expect(mic.turns, hasLength(2));
        final cancels = mic.cancels;
        first.ready.complete(true);
        mic.turns.last.ready.complete(true);
        await tester.pump();
        expect(mic.cancels, cancels);
        expect(stop, findsOneWidget);
        mic.turns.last.words('Mới', true);
        await tester.pump();
        expect(find.text('Mới'), findsOneWidget);
      });

      testWidgets('khi đã dừng, bản chép đến muộn không sửa ghi chú',
          (tester) async {
        final mic = _Mic();
        await _open(tester, thought, mic);
        await tester.tap(button);
        await tester.pump();
        final turn = mic.turns.single;
        turn.ready.complete(true);
        await tester.pump();
        await tester.tap(stop);
        await tester.pump();
        await tester.enterText(field, 'Bản người dùng');
        turn.words('Cũ', true);
        await tester.pump();
        expect(find.text('Bản người dùng'), findsOneWidget);
      });
    });
  }

  testWidgets('ghi chú mở lại sau khi bộ nghe dọn tệp STT xong',
      (tester) async {
    final mic = _Mic();
    await _open(tester, false, mic);
    await tester.tap(find.text('Nói nhanh ghi chú'));
    await tester.pump();
    final turn = mic.turns.single;
    turn.ready.complete(true);
    await tester.pump();
    mic.statusNotice.value = 'Đang xử lý';
    turn.words('Ghi chú', true);
    await tester.pump();
    expect(tester.widget<TextField>(field).enabled, isFalse);
    mic.statusNotice.value = null;
    await tester.pump();
    expect(tester.widget<TextField>(field).enabled, isTrue);
  });

  testWidgets('hủy chép tệp rồi nhập tay, kết quả cũ không ghi đè',
      (tester) async {
    final mic = _Mic();
    final transcription = Completer<String>();
    await _open(tester, true, mic, transcription: transcription);
    await tester.tap(find.text('Hủy'));
    await tester.pump();
    await tester.enterText(field, 'Nhập tay');
    transcription.complete('Xử lý muộn');
    await tester.pump();
    expect(find.text('Nhập tay'), findsOneWidget);
  });
}

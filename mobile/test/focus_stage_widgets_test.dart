import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/widgets/countdown_timer_widget.dart';
import 'package:proplan_va/widgets/focus_stage_widgets.dart';

void main() {
  testWidgets(
      'focus countdown stays readable without live ticking announcements',
      (tester) async {
    for (final time in ['24:59', '24:58']) {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
        body: MelbelFocusTimerRing(
            timeText: time,
            progress: 0.9,
            subtitle: 'Đang tập trung',
            isOffline: true),
      )));
      final node = tester
          .getSemantics(find.bySemanticsLabel('Đang tập trung · Ngoại tuyến'));
      expect(
          node, containsSemantics(value: 'Còn lại $time', isLiveRegion: false));
    }
  });

  Widget toggleButton(List<String> calls, {bool minimal = false}) {
    var recording = false;
    return MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => FocusHoldToRecord(
            isRecording: recording,
            minimal: minimal,
            onStart: () async {
              calls.add('start');
              setState(() => recording = true);
            },
            onStop: () async {
              calls.add('save');
              setState(() => recording = false);
            },
            onCancel: () async {
              calls.add('cancel');
              setState(() => recording = false);
            },
          ),
        ),
      ),
    );
  }

  for (final minimal in [false, true]) {
    testWidgets('#142 bấm 1 lần là thu, bấm lần nữa là lưu (minimal=$minimal)',
        (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(toggleButton(calls, minimal: minimal));

      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await tester.pumpAndSettle();
      expect(calls, ['start']);
      expect(find.byIcon(Icons.graphic_eq_rounded), findsOneWidget);
      expect(
        find.textContaining(RegExp('bấm để (?:dừng và )?lưu', caseSensitive: false)),
        findsOneWidget,
      );

      await tester.tap(find.byIcon(Icons.graphic_eq_rounded));
      await tester.pumpAndSettle();
      expect(calls, ['start', 'save']);
      expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
    });
  }

  testWidgets('#142 nhấn giữ rồi thả không tự lưu: vẫn đang thu chờ 4 giây im',
      (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(toggleButton(calls, minimal: true));
    final gesture = await tester
        .startGesture(tester.getCenter(find.byIcon(Icons.mic_none_rounded)));
    await tester.pump(const Duration(milliseconds: 800));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(calls, isNot(contains('save')));
    expect(calls, isNot(contains('cancel')));
  });

  testWidgets('#142 bấm lần hai khi micro đang bật: bỏ qua, không bật/tắt chồng',
      (tester) async {
    final started = Completer<void>();
    final calls = <String>[];
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: FocusHoldToRecord(
      isRecording: false,
      onStart: () {
        calls.add('start');
        return started.future;
      },
      onStop: () async => calls.add('save'),
      onCancel: () async => calls.add('cancel'),
    ))));
    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pump();
    expect(calls, ['start']);
    started.complete();
    await tester.pump();
    expect(calls, ['start']);
  });

  testWidgets('keyboard capture can start and save without a held gesture',
      (tester) async {
    var recording = false;
    final calls = <String>[];
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: StatefulBuilder(
      builder: (context, setState) => FocusHoldToRecord(
        isRecording: recording,
        onStart: () async {
          calls.add('start');
          setState(() => recording = true);
        },
        onStop: () async {
          calls.add('save');
          setState(() => recording = false);
        },
        onCancel: () async {
          calls.add('cancel');
        },
      ),
    ))));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(calls, ['start']);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(calls, ['start', 'save']);
  });

  testWidgets('bật mic lỗi không làm kẹt nút: bấm lại vẫn thu được',
      (tester) async {
    var attempts = 0;
    var recording = false;
    final calls = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => FocusHoldToRecord(
            isRecording: recording,
            minimal: true,
            onStart: () async {
              attempts++;
              calls.add('start:$attempts');
              if (attempts == 1) throw Exception('mic busy');
              setState(() => recording = true);
            },
            onStop: () async {
              calls.add('stop:$attempts');
              setState(() => recording = false);
            },
            onCancel: () async => calls.add('cancel:$attempts'),
          ),
        ),
      ),
    ));

    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq_rounded));
    await tester.pumpAndSettle();

    expect(calls, ['start:1', 'start:2', 'stop:2']);
  });
}

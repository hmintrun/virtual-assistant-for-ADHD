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

  testWidgets(
      'releasing capture while the microphone starts still saves the audio',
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
      onStop: () async {
        calls.add('save');
      },
      onCancel: () async {
        calls.add('cancel');
      },
    ))));
    final gesture = await tester
        .startGesture(tester.getCenter(find.byIcon(Icons.mic_none_rounded)));
    await tester.pump(const Duration(milliseconds: 600));
    await gesture.up();
    expect(calls, ['start']);
    started.complete();
    await tester.pump();
    expect(calls, ['start', 'save']);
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

  testWidgets(
      'minimal mode long-press triggers onStart and onStop without Tooltip stealing gesture',
      (tester) async {
    var recording = false;
    final calls = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => FocusHoldToRecord(
            isRecording: recording,
            minimal: true,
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
    ));

    final gesture = await tester
        .startGesture(tester.getCenter(find.byIcon(Icons.mic_none_rounded)));
    await tester.pump(const Duration(milliseconds: 650));
    expect(calls, ['start']);
    expect(find.text('Đang thu · thả tay để lưu'), findsOneWidget);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(calls, ['start', 'save']);
  });

  testWidgets('quick tap in minimal mode shows hold hint without stuck state',
      (tester) async {
    var startCalls = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: FocusHoldToRecord(
          isRecording: false,
          minimal: true,
          onStart: () async => startCalls++,
          onStop: () async {},
          onCancel: () async {},
        ),
      ),
    ));

    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pump();
    expect(startCalls, 0);
    expect(find.byKey(const ValueKey('focus-record-tap-hint')), findsOneWidget);
    expect(find.text('Nhấn giữ nút mic để cất suy nghĩ'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(const ValueKey('focus-record-tap-hint')), findsNothing);
  });

  testWidgets('errored onStart does not wedge subsequent hold attempts',
      (tester) async {
    var attempts = 0;
    final calls = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: FocusHoldToRecord(
          isRecording: false,
          minimal: true,
          onStart: () async {
            attempts++;
            calls.add('start:$attempts');
            if (attempts == 1) {
              throw Exception('mic busy');
            }
          },
          onStop: () async => calls.add('stop:$attempts'),
          onCancel: () async => calls.add('cancel:$attempts'),
        ),
      ),
    ));

    final g1 = await tester
        .startGesture(tester.getCenter(find.byIcon(Icons.mic_none_rounded)));
    await tester.pump(const Duration(milliseconds: 650));
    await g1.up();
    await tester.pumpAndSettle();

    final g2 = await tester
        .startGesture(tester.getCenter(find.byIcon(Icons.mic_none_rounded)));
    await tester.pump(const Duration(milliseconds: 650));
    await g2.up();
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(calls, containsAllInOrder(['start:1', 'start:2', 'stop:2']));
  });
}

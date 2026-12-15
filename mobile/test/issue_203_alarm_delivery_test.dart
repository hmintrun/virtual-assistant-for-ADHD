import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/alarm_service.dart';
import 'package:proplan_va/services/session_end_chime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const chime = MethodChannel('proplan/session_chime');
  const plugin = MethodChannel('dexterous.com/flutter/local_notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final native = <MethodCall>[];
  final legacy = <MethodCall>[];
  final alarm = AlarmService.instance;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(plugin, (call) async {
      legacy.add(call);
      return null;
    });
    messenger.setMockMethodCallHandler(chime, (call) async {
      native.add(call);
      return true;
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(plugin, null);
    messenger.setMockMethodCallHandler(chime, null);
    native.clear();
    legacy.clear();
  });

  test('#203 native alarm keeps milliseconds and cancels legacy alarm',
      () async {
    final due = DateTime.now()
        .add(const Duration(minutes: 5))
        .copyWith(millisecond: 451, microsecond: 0);
    final actual =
        await alarm.scheduleEnd(due, stepTitle: 'Báo cáo', runId: 'r');
    expect(actual, due);
    expect(native.single.method, 'scheduleEnd');
    expect(native.single.arguments, {
      'runId': 'r',
      'stepTitle': 'Báo cáo',
      'endsAtMs': due.millisecondsSinceEpoch,
    });
    expect(legacy.map((c) => c.method), ['cancel']);
    await alarm.cancelEnd();
    expect(native.last.method, 'cancelEnd');
    expect(legacy.where((c) => c.method == 'zonedSchedule'), isEmpty);
  });

  test('#203 cancellation cannot overtake scheduling or erase its successor',
      () async {
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(chime, (call) async {
      native.add(call);
      return native.length == 1 ? pending.future : true;
    });
    final due = DateTime.now().add(const Duration(minutes: 3));
    final a = alarm.scheduleEnd(due, stepTitle: 'A', runId: 'a');
    final b = alarm.cancelEnd();
    final c = alarm.scheduleEnd(due, stepTitle: 'C', runId: 'c');
    await Future<void>.delayed(Duration.zero);
    expect(native, hasLength(1));
    pending.complete(true);
    await a;
    await b;
    await c;
    expect(native.map((e) => e.method),
        ['scheduleEnd', 'cancelEnd', 'scheduleEnd']);
    expect(native.last.arguments['runId'], 'c');
  });

  for (final reason in ['missing', 'denied', 'error']) {
    test('#203 fallback when native receiver is $reason', () async {
      messenger.setMockMethodCallHandler(
          chime,
          reason == 'missing'
              ? null
              : (call) async {
                  if (reason == 'error') throw PlatformException(code: 'alarm');
                  return false;
                });
      final due = DateTime.now()
          .add(const Duration(minutes: 3))
          .copyWith(millisecond: 432, microsecond: 0);
      final actual = await alarm.scheduleEnd(due, stepTitle: 'A', runId: 'a');
      expect(actual, AlarmService.alignToSecond(due));
      final request = legacy.singleWhere((c) => c.method == 'zonedSchedule');
      expect(request.arguments['payload'], 'focus_end:a');
    });
  }

  test('#203 mic may silence alarm before the first Flutter ring', () async {
    final player = SessionEndChime.withChannel(chime);
    await player.stop(runId: 'before');
    expect(native.single.method, 'stop');
    expect(native.single.arguments['runId'], 'before');
    expect(await player.ring(runId: 'before'), isFalse);
    expect(await player.ring(runId: 'next'), isTrue);
    expect(native.last.arguments['runId'], 'next');
  });

  test('#203 a fractional millisecond never moves an alarm earlier', () async {
    final due = DateTime.now()
        .add(const Duration(minutes: 5))
        .copyWith(millisecond: 451, microsecond: 251);
    await alarm.scheduleEnd(due, stepTitle: 'Báo cáo', runId: 'ceil');
    expect(native.single.arguments['endsAtMs'], due.millisecondsSinceEpoch + 1);
  });

  testWidgets('#203 stop late playback before check-in voice on timeout',
      (tester) async {
    // The fake channel is platform independent. Restore the widget binding
    // before its end-of-test invariant checks run.
    debugDefaultTargetPlatformOverride = null;
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(chime, (call) async {
      native.add(call);
      return call.method == 'ring' ? pending.future : true;
    });
    final player = SessionEndChime.withChannel(chime);
    final result = player.ring(runId: 'slow');
    await tester.pump(SessionEndChime.maxWait);
    expect(await result, isFalse);
    expect(native.map((call) => call.method), ['ring', 'stop']);
    expect(native.last.arguments['runId'], 'slow');
    pending.complete(true);
    await tester.pump();
    expect(await player.ring(runId: 'slow'), isFalse);
  });

  test('#203 stale stop does not interrupt a newer alarm', () async {
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(chime, (call) async {
      native.add(call);
      return call.method == 'ring' ? pending.future : true;
    });
    final player = SessionEndChime.withChannel(chime);
    final result = player.ring(runId: 'current');
    await player.stop(runId: 'previous');
    expect(native.map((c) => c.method), ['ring']);
    await player.stop(runId: 'current');
    expect(await result, isFalse);
    expect(native.last.arguments['runId'], 'current');
    pending.complete(true);
  });
}

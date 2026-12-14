import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:proplan_va/services/timer_service.dart' as focus;
import 'package:shared_preferences/shared_preferences.dart';

class _TestClock extends focus.Clock {
  _TestClock(this.tester);

  final WidgetTester tester;

  @override
  DateTime now() => tester.binding.clock.now();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ms = Duration(milliseconds: 1);

  for (final delayMs in [1, 125, 999, 1000, 1001, 2456]) {
    testWidgets('#203 deadline at +$delayMs ms fires exactly once',
        (tester) async {
      final clock = _TestClock(tester);
      final timer = focus.FocusTimerService(clock: clock);
      addTearDown(timer.dispose);
      final elapsed = <DateTime>[];
      timer.onElapsed = () => elapsed.add(clock.now());
      final delay = Duration(milliseconds: delayMs);
      final target = clock.now().add(delay);
      timer.start(3, deadline: target);
      await tester.pump(delay - ms);
      expect(elapsed, isEmpty);
      expect(timer.remainingSeconds, 1);
      await tester.pump(ms);
      expect(elapsed, [target]);
      expect(timer.isCompleted, isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(elapsed, hasLength(1));
    });
  }

  testWidgets('#203 positive fraction of a millisecond is never expired early',
      (tester) async {
    final clock = _TestClock(tester);
    final timer = focus.FocusTimerService(clock: clock);
    addTearDown(timer.dispose);
    final target = clock.now().add(const Duration(microseconds: 1000400));
    timer.restore(target, 30);
    await tester.pump(const Duration(seconds: 1));
    expect(timer.remainingSeconds, 1);
    expect(timer.isCompleted, isFalse);
    await tester.pump(ms);
    expect(timer.isCompleted, isTrue);
  });

  testWidgets('#203 pause keeps the remaining fraction of a second',
      (tester) async {
    final clock = _TestClock(tester);
    final timer = focus.FocusTimerService(clock: clock);
    addTearDown(timer.dispose);
    var count = 0;
    timer.onElapsed = () => count++;
    timer.start(1);
    await tester.pump(const Duration(milliseconds: 870));
    timer.pause();
    await tester.pump(const Duration(seconds: 2));
    expect(count, 0);
    timer.resume();
    await tester.pump(const Duration(milliseconds: 129));
    expect(count, 0);
    await tester.pump(ms);
    expect(count, 1);
  });

  testWidgets('#203 replacing or cancelling a timer cancels the old deadline',
      (tester) async {
    final clock = _TestClock(tester);
    final timer = focus.FocusTimerService(clock: clock);
    addTearDown(timer.dispose);
    var count = 0;
    timer.onElapsed = () => count++;
    timer.start(1, deadline: clock.now().add(ms));
    timer.restore(clock.now().add(const Duration(milliseconds: 550)), 30);
    await tester.pump(ms);
    expect(count, 0);
    timer.stop();
    await tester.pump(const Duration(seconds: 1));
    expect(count, 0);
    timer.restore(clock.now().subtract(ms), 30);
    expect(count, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(count, 1);
  });

  group('#203 native deadline', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const alarms = 'dev.fluttercommunity.plus/android_alarm_manager';
    const notifications =
        MethodChannel('dexterous.com/flutter/local_notifications');
    const device = MethodChannel('proplan/device_state');
    const dnd = MethodChannel('flutter_dnd');

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SharedPreferences.setMockInitialValues({});
      messenger.setMockMethodCallHandler(notifications, (_) async => null);
      messenger.setMockMethodCallHandler(device, (_) async => true);
      messenger.setMockMethodCallHandler(dnd, (_) async => false);
      messenger.setMockMessageHandler(alarms,
          (_) async => const JSONMethodCodec().encodeSuccessEnvelope(true));
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(notifications, null);
      messenger.setMockMethodCallHandler(device, null);
      messenger.setMockMethodCallHandler(dnd, null);
      messenger.setMockMessageHandler(alarms, null);
    });

    for (final handover in [false, true]) {
      test('preserves the absolute server deadline, handover=$handover',
          () async {
        final native = FocusNativeController.instance;
        final target =
            DateTime.now().toUtc().add(const Duration(minutes: 10)).copyWith(
                  millisecond: 237,
                  microsecond: 0,
                );
        // Time has passed since the server sent the duration.
        const duration = Duration(minutes: 11);
        final result = handover
            ? await native.continueToNextRun(
                previousRunId: 'previous',
                runId: 'current',
                stepTitle: 'Test',
                duration: duration,
                deadline: target,
              )
            : await native.start(
                runId: 'current',
                stepTitle: 'Test',
                duration: duration,
                deadline: target,
              );
        expect(result.endsAt, target);
        final prefs = await SharedPreferences.getInstance();
        final active = jsonDecode(prefs.getString('focus_active_run')!) as Map;
        expect(active['ends_at'], target.toIso8601String());
        expect(active['run_id'], 'current');
      });
    }
  });
}

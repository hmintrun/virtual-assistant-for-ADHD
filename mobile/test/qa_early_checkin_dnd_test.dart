import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = 'dev.fluttercommunity.plus/android_alarm_manager';
  const notifications =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const device = MethodChannel('proplan/device_state');
  const json = JSONMethodCodec();
  final calls = <MethodCall>[];
  late DateTime tap;
  var allowAlarm = true;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    allowAlarm = true;
    tap = DateTime.now().toUtc().subtract(const Duration(seconds: 5));
    SharedPreferences.setMockInitialValues({
      'focus_active_run': jsonEncode({
        'run_id': 'qa-run',
        'ends_at': tap.add(const Duration(minutes: 20)).toIso8601String(),
        'step_title': 'Soạn báo cáo',
        'phases': [],
      }),
    });
    messenger.setMockMethodCallHandler(notifications, (call) async => null);
    messenger.setMockMethodCallHandler(device, (call) async => true);
    messenger.setMockMessageHandler(channel, (message) async {
      calls.add(json.decodeMethodCall(message!));
      return json.encodeSuccessEnvelope(allowAlarm);
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(notifications, null);
    messenger.setMockMethodCallHandler(device, null);
    messenger.setMockMessageHandler(channel, null);
  });
  final native = FocusNativeController.instance;
  test('QA A2 · early stop keeps the run only for the final five minutes',
      () async {
    expect(
        await native.beginEarlyCheckIn(runId: 'qa-run', endedAt: tap), isTrue);
    expect(calls, hasLength(1));
    expect(calls.single.arguments.toString(), contains('9002'));
    expect(
        calls.single.arguments.toString(),
        contains(tap
            .add(const Duration(minutes: 5))
            .millisecondsSinceEpoch
            .toString()));
    final restored = await native.recoverOnAppStart();
    expect(restored.state, FocusRecoveryState.awaitingCheckIn);
    expect(restored.endsAt!.toUtc(), tap);
    for (final seconds in [0, 1, 120, 299, 300]) {
      expect(
          await native.releaseIfCheckInExpired(
              runId: 'qa-run', now: tap.add(Duration(seconds: seconds))),
          seconds >= 300);
    }
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('focus_active_run'), isFalse);
  });
  test('QA A2 · stale early stop cannot cancel or shorten another run',
      () async {
    expect(await native.beginEarlyCheckIn(runId: 'old-run', endedAt: tap),
        isFalse);
    expect(calls, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('focus_active_run'),
        contains(tap.add(const Duration(minutes: 20)).toIso8601String()));
  });
  test('QA A2 · failed safety alarm does not report protected check-in',
      () async {
    allowAlarm = false;
    expect(
        await native.beginEarlyCheckIn(runId: 'qa-run', endedAt: tap), isFalse);
  });
}

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/alarm_service.dart';
import 'package:proplan_va/services/focus_native_controller.dart';
import 'package:proplan_va/services/lock_screen_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// UF3/UF5 — chuông hết phiên toàn màn hình & hiện phiên trên màn khóa.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const deviceChannel = MethodChannel('proplan/device_state');
  const notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const alarmManagerChannel = MethodChannel(
    'dev.fluttercommunity.plus/android_alarm_manager',
    JSONMethodCodec(),
  );

  late List<MethodCall> deviceCalls;

  setUp(() {
    deviceCalls = [];
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(deviceChannel, (call) async {
      deviceCalls.add(call);
      return call.method == 'canUseFullScreenIntent' ? false : true;
    });
    messenger.setMockMethodCallHandler(notificationsChannel, (_) async => null);
    messenger.setMockMethodCallHandler(alarmManagerChannel, (_) async => true);
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(deviceChannel, null);
    messenger.setMockMethodCallHandler(notificationsChannel, null);
    messenger.setMockMethodCallHandler(alarmManagerChannel, null);
  });

  List<bool> lockScreenToggles() => [
        for (final call in deviceCalls)
          if (call.method == 'setLockScreenVisible')
            (call.arguments as Map)['visible'] as bool,
      ];

  void seedActiveRun(DateTime endsAt) {
    SharedPreferences.setMockInitialValues({
      'focus_active_run': jsonEncode({
        'run_id': 'run-1',
        'ends_at': endsAt.toUtc().toIso8601String(),
        'step_title': 'Đọc chương 1',
      }),
    });
  }

  group('payload chuông hết phiên', () {
    test('tạo & đọc lại runId', () {
      final payload = AlarmService.focusEndPayload('run-42');
      expect(payload, 'focus_end:run-42');
      expect(AlarmService.focusEndRunId(payload), 'run-42');
    });

    test('payload khác loại hoặc rỗng → null (không mở nhầm màn Focus)', () {
      expect(AlarmService.focusEndRunId(null), isNull);
      expect(AlarmService.focusEndRunId('focus_end:  '), isNull);
      expect(AlarmService.focusEndRunId('pre_session:s1'), isNull);
    });

    test('tiền tố khớp với MainActivity.kt', () {
      // MainActivity chỉ bật hiện-trên-màn-khóa khi payload bắt đầu bằng chuỗi này.
      expect(AlarmService.focusEndPayloadPrefix, 'focus_end:');
    });
  });

  group('LockScreenService', () {
    test('gửi đúng tham số; không tự bật sáng màn hình', () async {
      expect(await LockScreenService.instance.setVisible(true), isTrue);
      expect(deviceCalls.single.method, 'setLockScreenVisible');
      expect(deviceCalls.single.arguments,
          {'visible': true, 'turnScreenOn': false});
    });

    test('gửi hạn tự tắt cho native (phòng báo thức nền không chạm được UI)',
        () async {
      final expiresAt = DateTime.utc(2026, 12, 4, 10, 30);
      await LockScreenService.instance.setVisible(true, expiresAt: expiresAt);
      expect((deviceCalls.single.arguments as Map)['expiresAtMs'],
          expiresAt.millisecondsSinceEpoch);
    });

    test('native lỗi → nuốt lỗi, timer không bị ảnh hưởng', () async {
      messenger.setMockMethodCallHandler(deviceChannel, (_) async {
        throw PlatformException(code: 'boom');
      });
      expect(await LockScreenService.instance.setVisible(true), isFalse);
      expect(await LockScreenService.instance.canUseFullScreenIntent(), isNull);
    });

    test('không phải Android → không gọi native', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(await LockScreenService.instance.setVisible(true), isFalse);
      expect(deviceCalls, isEmpty);
    });

    test('đọc quyền full-screen intent (Android 14+)', () async {
      expect(
          await LockScreenService.instance.canUseFullScreenIntent(), isFalse);
    });
  });

  group('FocusNativeController giữ cờ màn khóa đúng vòng đời', () {
    test('mở app trong 5 phút Check-in → vẫn hiện trên màn khóa', () async {
      final endsAt = DateTime.now().subtract(const Duration(minutes: 2));
      seedActiveRun(endsAt);
      final recovery = await FocusNativeController.instance.recoverOnAppStart();
      expect(recovery.state, FocusRecoveryState.awaitingCheckIn);
      expect(lockScreenToggles(), [true]);
      // Hạn tự tắt = hết phiên + 5 phút Check-in.
      final args = deviceCalls.last.arguments as Map;
      final expectedMs = AlarmService.alignToSecond(endsAt)
          .add(FocusNativeController.checkInDndTimeout)
          .millisecondsSinceEpoch;
      expect((args['expiresAtMs'] as int) - expectedMs,
          inInclusiveRange(-1000, 1000));
    });

    test('mở app không còn phiên → tắt cờ màn khóa', () async {
      SharedPreferences.setMockInitialValues({});
      final recovery = await FocusNativeController.instance.recoverOnAppStart();
      expect(recovery.state, FocusRecoveryState.none);
      expect(lockScreenToggles(), [false]);
    });

    test('quá hạn Check-in → tắt cờ màn khóa, KHÔNG đánh dấu hoàn thành',
        () async {
      seedActiveRun(DateTime.now().subtract(const Duration(minutes: 6)));
      final released =
          await FocusNativeController.instance.releaseIfCheckInExpired(
        runId: 'run-1',
      );
      expect(released, isTrue);
      expect(lockScreenToggles(), [false]);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('focus_active_run'), isNull);
    });

    test('stop() phiên khác → không đụng cờ của phiên đang chạy', () async {
      seedActiveRun(DateTime.now().add(const Duration(minutes: 10)));
      await FocusNativeController.instance.stop(runId: 'run-khac');
      expect(lockScreenToggles(), isEmpty);
    });
  });
}

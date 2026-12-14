import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/session_end_chime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final end = DateTime(2026, 12, 14, 17, 22, 23);

  group('#203 · chỉ rung chuông khi phiên vừa tự hết giờ', () {
    test('người dùng giữ nút kết thúc thì không có mốc, không rung', () {
      expect(
        SessionEndChime.shouldRing(naturalEndAt: null, now: end),
        isFalse,
      );
    });

    for (final seconds in [0, 1, 5, 15]) {
      test('màn check-in mở sau $seconds giây thì rung', () {
        expect(
          SessionEndChime.shouldRing(
            naturalEndAt: end,
            now: end.add(Duration(seconds: seconds)),
          ),
          isTrue,
        );
      });
    }

    for (final seconds in [16, 60, 3600]) {
      test('mở lại app sau $seconds giây thì không rung lại', () {
        expect(
          SessionEndChime.shouldRing(
            naturalEndAt: end,
            now: end.add(Duration(seconds: seconds)),
          ),
          isFalse,
        );
      });
    }

    test('mốc trong tương lai (lệch giờ máy) thì không rung', () {
      expect(
        SessionEndChime.shouldRing(
          naturalEndAt: end,
          now: end.subtract(const Duration(seconds: 1)),
        ),
        isFalse,
      );
    });
  });

  test('#203 · có file chuông và ngắn hơn thời gian chờ tối đa', () {
    final file = File(SessionEndChime.asset);
    expect(file.existsSync(), isTrue);
    expect(file.lengthSync(), lessThan(64 * 1024));
    expect(SessionEndChime.maxWait, greaterThan(const Duration(seconds: 2)));
  });

  test('#203 · màn check-in không còn hủy chuông trước khi tự rung', () {
    final source = File('lib/screens/focus_screen.dart').readAsStringSync();
    final ring = source.indexOf('SessionEndChime.instance.ring(runId: runId)');
    final speak = source.indexOf('_speakCheckInPrompt(currentFocus, session)');
    expect(ring, isNonNegative);
    expect(speak, greaterThan(ring),
        reason: 'Melbel chỉ hỏi check-in sau khi chuông đã kêu xong');
  });

  group('#203 · kênh Android phát chuông', () {
    const channel = MethodChannel('test/session_chime');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      calls.clear();
    });

    test('mỗi lượt hết giờ chỉ rung một lần, gửi đúng file chuông', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final chime = SessionEndChime.withChannel(channel);
      expect(await chime.ring(runId: 'run-1'), isTrue);
      expect(await chime.ring(runId: 'run-1'), isFalse);
      expect(await chime.ring(runId: 'run-2'), isTrue);
      expect(calls.map((c) => c.method), ['ring', 'ring']);
      expect(calls.first.arguments, {
        'asset': SessionEndChime.asset,
        'runId': 'run-1',
      });
      expect(calls.last.arguments['runId'], 'run-2');
    });

    test('máy không có kênh chuông thì không chặn check-in', () async {
      final chime = SessionEndChime.withChannel(channel);
      expect(await chime.ring(runId: 'run-x'), isFalse);
    });
  });
}

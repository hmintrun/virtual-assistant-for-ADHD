import 'package:flutter/services.dart';
import 'package:flutter_dnd/flutter_dnd.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/dnd_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_dnd');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'isNotificationPolicyAccessGranted':
          return true;
        case 'getCurrentInterruptionFilter':
          return FlutterDnd.INTERRUPTION_FILTER_ALL;
        default:
          return true;
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('#200 · DND của phiên cho giọng Melbel (media) và chuông đi qua', () {
    expect(FlutterDnd.PRIORITY_CATEGORY_MEDIA, 64);
    expect(focusDndPriorityCategories & FlutterDnd.PRIORITY_CATEGORY_MEDIA,
        isNonZero);
    expect(focusDndPriorityCategories & FlutterDnd.PRIORITY_CATEGORY_ALARMS,
        isNonZero);
    expect(focusDndPriorityCategories & FlutterDnd.PRIORITY_CATEGORY_CALLS,
        isNonZero);
  });

  test('#200 · bật DND gửi chính sách có media trước khi bật Priority',
      () async {
    expect(await DndService.instance.enable(runId: 'run-200'), isTrue);
    final names = calls.map((c) => c.method).toList();
    final policy = names.indexOf('setAppNotificationPolicy');
    final filter = names.indexOf('setInterruptionFilter');
    expect(policy, isNonNegative);
    expect(filter, greaterThan(policy));
    final args = calls[policy].arguments as Map;
    expect(args['priorityCategories'], focusDndPriorityCategories);
    await DndService.instance.restore(runId: 'run-200');
  });
}

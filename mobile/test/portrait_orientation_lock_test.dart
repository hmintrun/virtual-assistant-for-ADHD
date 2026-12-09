import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/main.dart';

File _resolveMobileFile(String relativePath) {
  final direct = File(relativePath);
  if (direct.existsSync()) {
    return direct;
  }
  final fromRepoRoot = File('mobile/$relativePath');
  if (fromRepoRoot.existsSync()) {
    return fromRepoRoot;
  }
  return direct;
}

void main() {
  test('kProPlanPreferredOrientations only allows upright portraitUp', () {
    expect(
      kProPlanPreferredOrientations,
      equals(const <DeviceOrientation>[DeviceOrientation.portraitUp]),
    );
    expect(
      kProPlanPreferredOrientations,
      isNot(contains(DeviceOrientation.landscapeLeft)),
    );
    expect(
      kProPlanPreferredOrientations,
      isNot(contains(DeviceOrientation.landscapeRight)),
    );
  });

  test('lockPortraitOrientation enforces portraitUp via SystemChrome',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await lockPortraitOrientation();

    final orientationCalls = calls
        .where((c) => c.method == 'SystemChrome.setPreferredOrientations')
        .toList();
    expect(orientationCalls, hasLength(1));
    expect(
      orientationCalls.single.arguments,
      equals(const <String>['DeviceOrientation.portraitUp']),
    );
  });

  test('AndroidManifest locks MainActivity to portrait orientation', () {
    final manifest =
        _resolveMobileFile('android/app/src/main/AndroidManifest.xml');
    expect(manifest.existsSync(), isTrue);

    final xml = manifest.readAsStringSync();
    final activityMatch = RegExp(
      r'<activity\b[^>]*android:name="\.MainActivity"[^>]*>',
      multiLine: true,
      dotAll: true,
    ).firstMatch(xml);
    expect(activityMatch, isNotNull);

    final mainActivityTag = activityMatch!.group(0)!;
    expect(
      mainActivityTag,
      contains('android:screenOrientation="portrait"'),
    );
    expect(mainActivityTag, contains('orientation|'));
  });

  test('web manifest preserves portrait-primary orientation', () {
    final manifest = _resolveMobileFile('web/manifest.json');
    expect(manifest.existsSync(), isTrue);

    final parsed = jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>;
    expect(parsed['orientation'], equals('portrait-primary'));
  });
}

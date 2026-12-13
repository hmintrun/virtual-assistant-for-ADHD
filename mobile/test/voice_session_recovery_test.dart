import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/core/theme.dart';

class PendingRecorder extends Fake implements Uf1VoiceRecorderService {
  final gate = Completer<void>();
  int attempts = 0;
  bool recording = false;
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<void> start(
      {Duration maxDuration = const Duration(seconds: 45)}) async {
    attempts++;
    await gate.future;
    recording = true;
  }

  @override
  bool get isRecording => recording;
  @override
  bool get isFinalizing => false;
  @override
  Future<void> cancel() async {
    recording = false;
  }

  @override
  Future<void> dispose() async {
    await cancel();
  }

  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.isSetter) return null;
    return super.noSuchMethod(i);
  }
}

class _SlowStopRecorder extends PendingRecorder {
  final stopped = Completer<ThoughtRecording>();
  final deleted = <String>[];

  @override
  Future<ThoughtRecording> stopAndFinalize() => stopped.future;

  @override
  Future<void> deleteRecording(String path) async {
    deleted.add(path);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Calendar mic recovers when paused while stopping a recording',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final recorder = _SlowStopRecorder()..gate.complete();
    await tester.pumpWidget(MaterialApp(
      theme: MelbelTheme.themeFor(isDark: false),
      home: CalendarVoiceQuestionScreen(recorder: recorder),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Bắt đầu nói'));
    await tester.pump();
    expect(recorder.attempts, 1);
    await tester.tap(find.byTooltip('Dừng nghe'));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    recorder.stopped.complete(const ThoughtRecording(
        path: 'stale.m4a', duration: Duration(seconds: 2), sizeBytes: 100));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(recorder.deleted, ['stale.m4a']);
    await tester.tap(find.byTooltip('Bắt đầu nói'));
    await tester.pump();
    expect(recorder.attempts, 2);
    expect(find.byTooltip('Dừng nghe'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(recorder.recording, isFalse);
  });
  testWidgets('UF1 pause is received while recorder is still starting',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final task = TaskProvider();
    final rec = PendingRecorder();
    await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task, child: MaterialApp(home: TaskEntryScreen(recorder: rec))));
    await tester.pump();
    await tester.tap(find.byTooltip('Bắt đầu nói'));
    await tester.pump();
    expect(rec.attempts, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    rec.gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final active = rec.recording;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    task.dispose();
    expect(active, isFalse,
        reason:
            'A delayed start must not re-enable capture when the screen is paused.');
  });

  testWidgets('Only the current screen receives native errors and completion',
      (tester) async {
    const channel = MethodChannel('plugin.csdcorp.com/speech_to_text');
    final messenger = tester.binding.defaultBinaryMessenger;
    final plugin = SpeechToText.withMethodChannel();
    final first = OnDeviceSpeechService(speech: plugin);
    final second = OnDeviceSpeechService(speech: plugin);
    final events = <String>[];
    var cancels = 0;
    Future<void> send(String name, String payload) =>
        messenger.handlePlatformMessage(channel.name,
            channel.codec.encodeMethodCall(MethodCall(name, payload)), null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'initialize':
        case 'has_permission':
          return true;
        case 'locales':
          return ['vi_VN:Tiếng Việt'];
        case 'listen':
          await send('notifyStatus', 'listening');
          return true;
        case 'cancel':
          cancels++;
      }
      return null;
    });
    addTearDown(() async {
      await second.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    });
    Future<bool> begin(
            OnDeviceSpeechService service, String name) =>
        service.start(
            onWords: (words, finalResult) =>
                events.add('$name:$words:$finalResult'),
            onError: (error) => events.add('$name:$error'),
            onDone: () => events.add('$name:done'));
    expect(await begin(first, 'first'), isTrue);
    await first.stop();
    expect(await begin(second, 'second'), isTrue);
    final before = cancels;
    await first.dispose();
    expect(cancels, before);
    expect(await begin(first, 'disposed'), isFalse);
    expect(cancels, before);
    await send(
        'textRecognition',
        jsonEncode({
          'alternates': [
            {'recognizedWords': 'chốt', 'confidence': 0.94}
          ],
          'resultType': 0
        }));
    await send('notifyError',
        jsonEncode({'errorMsg': 'error_no_match', 'permanent': false}));
    await send('notifyStatus', 'doneNoResult');
    await tester.pump(const Duration(seconds: 5));
    expect(events, ['second:chốt:false', 'second:error_no_match']);
    expect(await begin(second, 'retry'), isTrue);
    await send('notifyStatus', 'doneNoResult');
    expect(events.last, 'retry:done');
    await second.dispose();
  });
}

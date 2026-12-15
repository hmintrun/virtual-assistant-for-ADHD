import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _session = FocusSessionInfo(
  sessionId: 'session',
  taskTitle: 'Ôn tập',
  stepTitle: 'Đọc bài',
  scheduledStart: DateTime(2026, 12, 12, 8),
  scheduledEnd: DateTime(2026, 12, 12, 8, 25),
  workSeconds: 1500,
  restSeconds: 0,
  microTaskText: 'Mở vở',
  segments: const [],
);

class _CheckInApi extends ApiClient {
  _CheckInApi(this.events) : super(bindSession: false);
  final List<String> events;

  @override
  Future<Map<String, dynamic>> putData(
    String path, {
    required Object data,
    String? idempotencyKey,
  }) async {
    events.add(path);
    return {'response_state': 'answered'};
  }
}

class _VoiceFocus extends FocusProvider {
  _VoiceFocus() : super(repository: InMemoryRunRepository());

  @override
  FocusSessionInfo get session => _session;

  @override
  bool get canAnswerCheckIn => true;
}

class _Recorder extends Fake implements Uf1VoiceRecorderService {
  @override
  bool isRecording = false;
  @override
  bool isFinalizing = false;
  @override
  void Function(ThoughtRecording)? onAutoStopped;
  @override
  void Function(RecorderException)? onAutoStopFailed;

  int manualStops = 0;
  final deleted = <String>[];

  @override
  Future<void> start({Duration? maxDuration}) async => isRecording = true;

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    manualStops++;
    throw const RecorderException('Đang dừng ghi âm.');
  }

  @override
  Future<void> cancel() async => isRecording = false;

  @override
  Future<void> dispose() async {}

  @override
  Future<void> deleteRecording(String path) async => deleted.add(path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('Completed Check-in restores its DND snapshot before PUT', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final events = <String>[];
    final repository = InMemoryRunRepository();
    await repository.saveActiveRun({
      'session': _session.toJson(),
      'stage': FocusStage.ended.name,
      'server_run': {
        'run_id': 'run',
        'run_revision': 1,
        'check_in': {
          'checkin_id': 'ck',
          'response_state': 'open',
          'response_revision': 1,
        },
      },
    });
    final focus = FocusProvider(
      repository: repository,
      api: _CheckInApi(events),
    );
    addTearDown(focus.dispose);
    await focus.restore();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('dnd_snapshot', '{"run_id":"run","previous":1}');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('flutter_dnd');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getCurrentInterruptionFilter') return 2;
      if (call.method == 'setInterruptionFilter') {
        events.add('restore ${call.arguments}');
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await focus.answerCheckIn('completed');
    expect(events, ['restore 1', '/check-ins/ck/response']);
    expect(prefs.getString('dnd_snapshot'), isNull);
    expect(focus.canAnswerCheckIn, isFalse);
  });

  testWidgets('Auto-stop owns the file and stale callbacks cannot submit',
      (tester) async {
    final focus = _VoiceFocus();
    addTearDown(focus.dispose);
    final recorder = _Recorder();
    final sent = <String>[];
    final stt = TwoTierSttService(
      backend: (path, {required recordingId, thoughtId}) async {
        sent.add(path);
        return const TwoTierTranscript(text: 'Hoàn thành 2 trong 5 câu');
      },
    );
    await tester.pumpWidget(
      ChangeNotifierProvider<FocusProvider>.value(
        value: focus,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: FocusScreen(checkInRecorder: recorder, checkInStt: stt),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nói'));
    await tester.pumpAndSettle();
    const recording = ThoughtRecording(
      path: 'auto.aac',
      duration: Duration(seconds: 1),
      sizeBytes: 10,
    );
    recorder.isRecording = false;
    recorder.isFinalizing = true;
    await tester.tap(find.text('Dừng'));
    await tester.pump();
    expect(recorder.manualStops, 0);
    recorder.isFinalizing = false;
    recorder.onAutoStopped!(recording);
    await tester.pumpAndSettle();
    expect(sent, ['auto.aac']);
    expect(recorder.deleted, ['auto.aac']);
    expect(find.textContaining('Hoàn thành 2 trong 5 câu'), findsOneWidget);

    await tester.tap(find.text('Nói'));
    await tester.pumpAndSettle();
    final lateResult = recorder.onAutoStopped!;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(recorder.isRecording, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nói'));
    await tester.pumpAndSettle();
    lateResult(const ThoughtRecording(
      path: 'stale.aac',
      duration: Duration(seconds: 1),
      sizeBytes: 10,
    ));
    await tester.pump();
    expect(sent, ['auto.aac']);
    expect(recorder.deleted, ['auto.aac', 'stale.aac']);
    expect(find.text('Dừng'), findsOneWidget);
  });
}

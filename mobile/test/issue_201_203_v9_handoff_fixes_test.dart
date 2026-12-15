import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/lock_screen_service.dart';
import 'package:proplan_va/services/session_end_chime.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePlayback extends Fake implements VoicePlaybackService {
  final spoken = <String>[];

  @override
  bool get isSpeaking => false;

  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async {
    spoken.add(text);
    return VoicePlaybackResult(VoicePlaybackSource.device, text: text);
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _FakeSpeech extends Fake implements OnDeviceSpeechService {
  late void Function(String, bool) _onWords;

  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required VoidCallback onDone,
    void Function(double)? onSoundLevel,
  }) async {
    _onWords = onWords;
    return true;
  }

  void emitFinal(String words) => _onWords(words, true);

  @override
  Future<void> dispose() async {}

  @override
  Future<void> cancel() async {}
}

class _CheckInFocus extends FocusProvider {
  _CheckInFocus({
    required FocusStage stageOverride,
    VoicePlaybackService? playback,
  })  : _stageOverride = stageOverride,
        super(repository: InMemoryRunRepository(), voicePlayback: playback);

  final FocusStage _stageOverride;
  final answers = <(String, String?, bool?)>[];

  @override
  FocusStage get stage => _stageOverride;

  @override
  bool get canAnswerCheckIn => _stageOverride == FocusStage.ended;

  @override
  bool get supportsDnd => false;

  @override
  int get actualWorkSeconds => 174;

  @override
  final FocusSessionInfo session = FocusSessionInfo(
    sessionId: 'qa-v9',
    taskTitle: 'Ôn thi',
    stepTitle: 'Làm bài tập',
    scheduledStart: DateTime(2026, 12, 14, 14, 30),
    scheduledEnd: DateTime(2026, 12, 14, 15, 11),
    workSeconds: 36 * 60,
    restSeconds: 5 * 60,
    microTaskText: 'Mở vở',
    segments: const [],
  );

  @override
  Future<void> answerCheckIn(
    String outcome, {
    String? skipScope,
    String? remainingNote,
    bool? stepCompleted,
  }) async {
    answers.add((outcome, remainingNote, stepCompleted));
  }
}

Future<(_CheckInFocus, _FakeSpeech, _FakePlayback)> _pumpFocusScreen(
  WidgetTester tester, {
  FocusStage stage = FocusStage.ended,
}) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(390, 845);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final playback = _FakePlayback();
  final focus = _CheckInFocus(stageOverride: stage, playback: playback);
  final speech = _FakeSpeech();
  addTearDown(focus.dispose);

  await tester.pumpWidget(
    ChangeNotifierProvider<FocusProvider>.value(
      value: focus,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: true),
        home: FocusScreen(checkInSpeech: speech),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (focus, speech, playback);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('#201 parseCheckInVoiceOutcome v9 handoff regression', () {
    const cases = <String, String>{
      'Có cuộc gọi khẩn, mình phải dừng lại': 'busy',
      'Nhà có việc, mình phải đi ngay': 'busy',
      'Mình có việc đột xuất phải đi, chưa làm xong': 'busy',
      'Có cuộc họp gấp nên mình phải nghỉ': 'busy',
      'Mình có việc gấp phải về, chưa xong': 'busy',
      'Tôi bận đột xuất, chưa làm xong': 'busy',
      'Có việc gấp nên phải dừng': 'busy',
      'Mình bị cúp điện nên chưa xong': 'incomplete',
      'Mình mới làm được một nửa': 'half',
      'Mình làm được 50% rồi': 'half',
      'Chưa làm xong': 'incomplete',
      'Hoàn thành 100%': 'completed',
      'Mình chưa làm được một nửa': 'ask',
      'Chưa tới một nửa': 'ask',
      'Mình có việc gấp không': 'ask',
      'Chưa quyết định có bỏ qua': 'ask',
      'Mình đã hoàn thành trang đầu, vẫn thiếu trang hai': 'ask',
      'Tôi hoàn thành 2 trong 3 phần': 'ask',
      'Có người khác đã xong': 'ask',
      'Bạn cùng nhóm mình đã xong rồi': 'ask',
      'Bạn mình có việc đột xuất': 'ask',
      'Hôm qua mình có việc đột xuất': 'ask',
      'Sáng mai mình bận việc': 'ask',
      'Từ đột xuất nghĩa là gì': 'ask',
      'Tôi nói ví dụ là đã xong': 'ask',
      'Lúc nãy mình nói bỏ qua là nhầm': 'ask',
      'Mình định bỏ qua': 'ask',
      'Chưa xong, có nên bỏ qua': 'ask',
      'Đừng ghi là đã xong': 'ask',
      'Bỏ qua câu hỏi này thôi, mình vẫn làm tiếp': 'ask',
      'Mình có việc đột xuất hay chưa xong': 'ask',
      'Mình chưa xong, còn khoảng 30%': 'ask',
      'Hoãn lại lát làm tiếp': 'skipped',
      'Tôi đã hoàn thành bước 2': 'completed',
    };

    for (final entry in cases.entries) {
      test(entry.key, () {
        final actual = isExplicitHalfProgress(entry.key)
            ? 'half'
            : parseCheckInVoiceOutcome(entry.key) ?? 'ask';
        expect(actual, entry.value);
      });
    }
  });

  group('#201 FocusScreen widget check-in probes', () {
    const falsePositives = <String>[
      'Mình đã hoàn thành trang đầu, vẫn thiếu trang hai',
      'Có người khác đã xong',
      'Bạn cùng nhóm mình đã xong rồi',
      'Bạn mình có việc đột xuất',
      'Hôm qua mình có việc đột xuất',
      'Sáng mai mình bận việc',
      'Bỏ qua câu hỏi này thôi, mình vẫn làm tiếp',
    ];

    for (final phrase in falsePositives) {
      testWidgets('asks again without committing: $phrase', (tester) async {
        final (focus, speech, playback) = await _pumpFocusScreen(tester);
        await tester.tap(find.text('Nói'));
        await tester.pumpAndSettle();

        speech.emitFinal(phrase);
        await tester.pumpAndSettle();

        expect(focus.answers, isEmpty);
        expect(playback.spoken, contains(checkInVoiceRetryPrompt));
        expect(find.text('Bạn muốn bỏ qua thế nào?'), findsNothing);
        expect(find.textContaining('Đã làm 50%'), findsNothing);
        expect(find.textContaining('Nghe được: "$phrase"'), findsOneWidget);
      });
    }

    for (final phrase in [
      'Có cuộc gọi khẩn, mình phải dừng lại',
      'Nhà có việc, mình phải đi ngay',
      'Có cuộc họp gấp nên mình phải nghỉ',
    ]) {
      testWidgets('recognizes natural urgent interruption: $phrase',
          (tester) async {
        final (focus, speech, _) = await _pumpFocusScreen(tester);
        await tester.tap(find.text('Nói'));
        await tester.pumpAndSettle();

        speech.emitFinal(phrase);
        await tester.pumpAndSettle();

        expect(focus.answers, hasLength(1));
        expect(focus.answers.single.$1, 'busy');
      });
    }
  });

  group('#203 & lockscreen wake contracts', () {
    const deviceChannel = MethodChannel('proplan/device_state');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(deviceChannel, null);
      calls.clear();
    });

    test('SessionEndChime.maxWait leaves audio completion headroom', () {
      expect(
        SessionEndChime.maxWait,
        greaterThanOrEqualTo(const Duration(milliseconds: 4000)),
      );
    });

    test('LockScreenService passes explicit turnScreenOn flag cleanly',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      messenger.setMockMethodCallHandler(deviceChannel, (call) async {
        calls.add(call);
        return true;
      });
      final expiry = DateTime.utc(2026, 12, 15, 10, 0, 0);

      expect(
        await LockScreenService.instance.setVisible(
          true,
          expiresAt: expiry,
          turnScreenOn: true,
        ),
        isTrue,
      );
      expect(
        await LockScreenService.instance.setVisible(true, expiresAt: expiry),
        isTrue,
      );

      expect(calls, hasLength(2));
      expect(calls[0].method, 'setLockScreenVisible');
      expect(calls[0].arguments, {
        'visible': true,
        'turnScreenOn': true,
        'expiresAtMs': expiry.millisecondsSinceEpoch,
      });
      expect(calls[1].arguments, {
        'visible': true,
        'turnScreenOn': false,
        'expiresAtMs': expiry.millisecondsSinceEpoch,
      });
    });

    testWidgets(
        'FocusStage.ready warns when Android 14+ full-screen intent is denied',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        messenger.setMockMethodCallHandler(deviceChannel, (call) async {
          if (call.method == 'canUseFullScreenIntent') return false;
          return null;
        });

        await _pumpFocusScreen(tester, stage: FocusStage.ready);
        expect(find.text('Chưa bật hiện trên màn hình khóa'), findsOneWidget);
        expect(find.text('Bật hiện trên màn hình khóa'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets(
        'FocusStage.ready hides lockscreen warning when full-screen intent is granted',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        messenger.setMockMethodCallHandler(deviceChannel, (call) async {
          if (call.method == 'canUseFullScreenIntent') return true;
          return null;
        });

        await _pumpFocusScreen(tester, stage: FocusStage.ready);
        expect(find.text('Chưa bật hiện trên màn hình khóa'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}

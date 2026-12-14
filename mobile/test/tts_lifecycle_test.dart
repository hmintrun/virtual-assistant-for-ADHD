import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:proplan_va/services/melbel_sound_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _Meow extends Fake implements AudioPlayer {
  @override
  PlayerState state = PlayerState.stopped;
  Completer<void>? playGate;
  @override
  Future<void> setAudioContext(AudioContext context) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> play(Source source,
      {double? volume,
      double? balance,
      AudioContext? ctx,
      Duration? position,
      PlayerMode? mode}) async {
    await playGate?.future;
    state = PlayerState.playing;
  }

  @override
  Future<void> stop() async => state = PlayerState.stopped;
}

class _Engine extends Fake implements FlutterTts {
  bool supportsStart = true;
  VoidCallback? started;
  VoidCallback? finished;
  VoidCallback? cancelled;
  void Function(dynamic)? failed;
  @override
  Future<dynamic> isLanguageAvailable(String language) async => true;
  @override
  Future<dynamic> setLanguage(String language) async => 1;
  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;
  @override
  Future<dynamic> setSpeechRate(double rate) async => 1;
  @override
  void setCompletionHandler(VoidCallback callback) => finished = callback;
  @override
  void setStartHandler(VoidCallback callback) {
    if (!supportsStart) throw UnimplementedError();
    started = callback;
  }

  @override
  void setCancelHandler(VoidCallback callback) => cancelled = callback;
  @override
  void setErrorHandler(void Function(dynamic) callback) => failed = callback;
  @override
  Future<dynamic> speak(String text, {bool focus = true}) async => 1;
  @override
  Future<dynamic> stop() async => 1;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final pending in [false, true]) {
    test('mic interrupts an existing meow without TTS, pending=$pending',
        () async {
      final stop = VoicePlaybackService.onStopExternalSounds;
      final playing = VoicePlaybackService.isExternalSoundPlaying;
      final cue = _Meow();
      if (pending) cue.playGate = Completer<void>();
      final meow = MelbelSoundService.withPlayer(cue);
      final initial = meow.playMeow(bypassThrottle: true);
      await pumpEventQueue();
      final audible = VoicePlaybackService.hasAudibleOutput;
      VoicePlaybackService.beginRecordingActivity();
      try {
        cue.playGate?.complete();
        await initial;
        await pumpEventQueue();
        expect(audible, isTrue);
        expect(cue.state, PlayerState.stopped);
        expect(VoicePlaybackService.hasAudibleOutput, isFalse);
      } finally {
        VoicePlaybackService.endRecordingActivity();
        VoicePlaybackService.onStopExternalSounds = stop;
        VoicePlaybackService.isExternalSoundPlaying = playing;
      }
      await meow.playMeow(bypassThrottle: true);
      expect(cue.state, PlayerState.playing);
    });
  }
  for (final event in ['complete', 'error', 'cancel']) {
    testWidgets('late $event before start does not finish the next utterance',
        (tester) async {
      final engine = _Engine();
      final speaker = FlutterTtsSpeaker(tts: engine);
      final first = speaker.speak('Câu cũ');
      await tester.pump();
      engine.started!();
      await speaker.stop();
      expect(await first, isFalse);
      final results = <bool>[];
      final second = speaker.speak('Câu mới').then(results.add);
      await tester.pump();
      switch (event) {
        case 'cancel':
          engine.cancelled!();
          break;
        case 'complete':
          engine.finished!();
          break;
        case 'error':
          engine.failed!('đã dừng');
          break;
      }
      await tester.pump(const Duration(milliseconds: 25));
      expect(results, isEmpty);
      engine.started!();
      await tester.pump(const Duration(milliseconds: 600));
      expect(results, isEmpty);
      engine.finished!();
      await second;
      expect(results, [true]);
    });
    testWidgets(
        'old plugin without onStart still resolves $event after replacement',
        (tester) async {
      final engine = _Engine()..supportsStart = false;
      final speaker = FlutterTtsSpeaker(tts: engine);
      final first = speaker.speak('Một');
      await tester.pump();
      await speaker.stop();
      expect(await first, isFalse);
      final results = <bool>[];
      final second = speaker.speak('Hai').then(results.add);
      await tester.pump();
      switch (event) {
        case 'cancel':
          engine.cancelled!();
          break;
        case 'complete':
          engine.finished!();
          break;
        case 'error':
          engine.failed!('lỗi');
          break;
      }
      await tester.pump(const Duration(milliseconds: 600));
      expect(results, [event == 'complete']);
      await second;
    });
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/services/candidate_timing.dart';
import 'package:proplan_va/services/melbel_sound_service.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  _FakeAudioPlayer({this.throwOnContext = false});

  final bool throwOnContext;
  AudioContext? lastContext;
  Source? lastSource;
  @override
  PlayerState state = PlayerState.stopped;

  @override
  Future<void> setAudioContext(AudioContext context) async {
    lastContext = context;
    if (throwOnContext) {
      throw StateError('audio_context_rejected');
    }
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    lastSource = source;
    state = PlayerState.playing;
  }

  @override
  Future<void> stop() async {
    state = PlayerState.stopped;
  }
}

class _FallbackViEngine extends Fake implements FlutterTts {
  String? setLangCalled;
  VoidCallback? _complete;

  @override
  Future<dynamic> isLanguageAvailable(String language) async =>
      language == 'vi';

  @override
  Future<dynamic> setLanguage(String language) async {
    setLangCalled = language;
    return 1;
  }

  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;

  @override
  Future<dynamic> setSpeechRate(double rate) async => 1;

  @override
  void setStartHandler(VoidCallback callback) {}

  @override
  void setCompletionHandler(VoidCallback callback) => _complete = callback;

  @override
  void setCancelHandler(VoidCallback callback) {}

  @override
  void setErrorHandler(void Function(dynamic) callback) {}

  @override
  Future<dynamic> speak(String text, {bool focus = true}) async {
    Future<void>.microtask(() => _complete?.call());
    return 1;
  }

  @override
  Future<dynamic> stop() async => 1;
}

class _SlowFailStreamSource implements PcmStreamSource {
  _SlowFailStreamSource(this.delay);
  final Duration delay;

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    await Future<void>.delayed(delay);
    throw StateError('gemini_unavailable');
  }
}

class _RecordingAudioSink implements VoiceAudioSink {
  int playCount = 0;
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {
    playCount++;
  }

  @override
  Future<void> stop() async {}
}

class _RecordingDeviceSpeaker implements DeviceSpeaker {
  final List<String> spoken = [];
  @override
  Future<bool> speak(String text) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}
}

class _ManualAudioRecorder extends Fake implements AudioRecorder {
  String? _path;
  final StreamController<Amplitude> _amp =
      StreamController<Amplitude>.broadcast();
  final StreamController<RecordState> _state =
      StreamController<RecordState>.broadcast();

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    _path = path;
  }

  @override
  Future<bool> isRecording() async => _path != null;

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) => _amp.stream;

  @override
  Stream<RecordState> onStateChanged() => _state.stream;

  void emitAmp(double db) {
    _amp.add(Amplitude(current: db, max: db));
  }

  @override
  Future<String?> stop() async {
    final p = _path!;
    _path = null;
    await File(p).writeAsBytes(const [1, 2, 3, 4]);
    return p;
  }

  @override
  Future<void> cancel() async {
    _path = null;
  }

  @override
  Future<void> dispose() async {
    await _amp.close();
    await _state.close();
  }
}

class _SilentSpeechToText extends Fake implements SpeechToText {
  void Function(SpeechRecognitionResult result)? _onResult;
  bool cancelled = false;

  @override
  bool get isListening => _onResult != null && !cancelled;

  @override
  Future<bool> get hasPermission async => true;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async =>
      true;

  @override
  Future<List<LocaleName>> locales() async => [LocaleName('vi_VN', 'Tiếng Việt')];

  @override
  Future listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    cancelOnError = false,
    partialResults = true,
    onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    _onResult = onResult;
  }

  void emitPartial(String words) {
    _onResult?.call(SpeechRecognitionResult(
      const [SpeechRecognitionWords('tạm thời', null, 0.9)],
      ResultType.partial.value,
    ));
  }

  @override
  Future<void> stop() async {
    _onResult?.call(SpeechRecognitionResult(
      const [SpeechRecognitionWords('dừng thủ công', null, 0.9)],
      ResultType.finalResult.value,
    ));
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('v12 silence auto-stop disabled by default', () {
    test('Uf1VoiceRecorderService stays active through prolonged silence',
        () async {
      final dir = await Directory.systemTemp.createTemp('v12_uf1_manual_');
      addTearDown(() => dir.delete(recursive: true));
      final fakeRec = _ManualAudioRecorder();
      final service = Uf1VoiceRecorderService(
        recorder: fakeRec,
        silenceTimeout: const Duration(milliseconds: 50),
        noSpeechTimeout: const Duration(milliseconds: 50),
        tempDirectoryProvider: () async => dir,
      );
      addTearDown(service.dispose);

      expect(service.autoStopOnSilence, isFalse);
      var autoStopped = false;
      service.onAutoStopped = (_) => autoStopped = true;
      await service.start();
      fakeRec.emitAmp(-70.0);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      fakeRec.emitAmp(-18.0);
      fakeRec.emitAmp(-18.0);
      fakeRec.emitAmp(-75.0);
      await Future<void>.delayed(const Duration(milliseconds: 220));

      expect(service.isRecording, isTrue);
      expect(autoStopped, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 260));
      final rec = await service.stopAndFinalize();
      expect(rec.sizeBytes, 4);
      await Uf1VoiceRecorderService.deleteLocalAudioFile(rec.path);
    });

    test('OnDeviceSpeechService stays listening until user stops', () async {
      final fakeSpeech = _SilentSpeechToText();
      final service = OnDeviceSpeechService(
        speech: fakeSpeech,
        silenceTimeout: const Duration(milliseconds: 40),
        noSpeechTimeout: const Duration(milliseconds: 40),
        maxListen: const Duration(seconds: 10),
      );
      addTearDown(service.dispose);

      expect(service.autoStopOnSilence, isFalse);
      var done = false;
      final wordsSeen = <String>[];
      final ok = await service.start(
        onWords: (words, isFinal) => wordsSeen.add('$words|$isFinal'),
        onError: (_) {},
        onDone: () => done = true,
      );
      expect(ok, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(done, isFalse);

      fakeSpeech.emitPartial('tạm thời');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(done, isFalse);

      await service.finishListening();
      expect(wordsSeen.last, 'dừng thủ công|true');
    });

    test('FocusProvider defaults to manual stop without discarding silence',
        () async {
      SharedPreferences.setMockInitialValues({});
      final provider = FocusProvider(
        api: ApiClient(),
        repository: InMemoryRunRepository(),
        thoughtRepository: InMemoryThoughtRepository(),
        outboxRepository: InMemoryOutboxRepository(),
      );
      addTearDown(provider.dispose);
      expect(provider.autoStopOnSilence, isFalse);
    });
  });

  group('v12 Melbel sound & TTS fixes', () {
    test('MelbelSoundService uses AndroidUsageType.media and tolerates context failure',
        () async {
      final stopHook = VoicePlaybackService.onStopExternalSounds;
      final playingHook = VoicePlaybackService.isExternalSoundPlaying;
      try {
        final player = _FakeAudioPlayer();
        final service = MelbelSoundService.withPlayer(player);
        await service.playMeow(bypassThrottle: true);
        expect(player.state, PlayerState.playing);
        expect(player.lastContext?.android.usageType, AndroidUsageType.media);
        expect(
          player.lastContext?.android.contentType,
          AndroidContentType.music,
        );
        expect(player.lastContext?.android.audioFocus, AndroidAudioFocus.none);

        final fallbackPlayer = _FakeAudioPlayer(throwOnContext: true);
        final fallbackService = MelbelSoundService.withPlayer(fallbackPlayer);
        await fallbackService.playMeow(bypassThrottle: true);
        expect(fallbackPlayer.state, PlayerState.playing);
      } finally {
        VoicePlaybackService.onStopExternalSounds = stopHook;
        VoicePlaybackService.isExternalSoundPlaying = playingHook;
      }
    });

    test('ttsStartupBudget is >= 3000ms and Edge-TTS receives own budget after Gemini timeout',
        () async {
      expect(
        ttsStartupBudget.inMilliseconds,
        greaterThanOrEqualTo(3000),
      );

      final sink = _RecordingAudioSink();
      final speaker = _RecordingDeviceSpeaker();
      final streaming = StreamingTtsPlayer(
        source: _SlowFailStreamSource(const Duration(milliseconds: 80)),
        firstChunkTimeout: const Duration(milliseconds: 60),
      );
      final service = VoicePlaybackService(
        streaming: streaming,
        audioSink: sink,
        deviceSpeaker: speaker,
        cache: MemoryTtsAudioCache(),
        backendTimeout: const Duration(milliseconds: 100),
        post: (path, body) async {
          if (path == '/voice/uf5-checkin-prompt') {
            return {
              'prompt': {'prompt_text': 'Xong bước chưa bạn?'},
            };
          }
          if (path == '/voice/tts') {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            return {
              'audio_base64': base64Encode(const [1, 2, 3, 4]),
              'mime_type': 'audio/mpeg',
            };
          }
          return {};
        },
      );
      addTearDown(service.dispose);

      final textRes = await service.speakText('Thử đọc câu một.');
      expect(textRes.source, VoicePlaybackSource.backend);
      expect(sink.playCount, 1);
      expect(speaker.spoken, isEmpty);

      final checkInRes = await service.speakCheckInPrompt(
        fallbackText: 'Mặc định',
      );
      expect(checkInRes.playback.source, VoicePlaybackSource.backend);
      expect(sink.playCount, 2);
      expect(speaker.spoken, isEmpty);
    });

    test('FlutterTtsSpeaker falls back to generic vi locale when vi-VN unavailable',
        () async {
      final engine = _FallbackViEngine();
      final speaker = FlutterTtsSpeaker(tts: engine);
      final ok = await speaker.speak('Xin chào');
      expect(ok, isTrue);
      expect(engine.setLangCalled, 'vi');
    });
  });

  group('v12 session duration rounded to whole minutes', () {
    test('CandidateTiming.label avoids per-second strings and rounds up', () {
      expect(CandidateTiming.label(0), 'Chưa có thời lượng');
      expect(CandidateTiming.label(2), '1 phút');
      expect(CandidateTiming.label(60), '1 phút');
      expect(CandidateTiming.label(810), '14 phút');
      expect(CandidateTiming.label(1082), '19 phút');
      for (final s in [1, 15, 59, 61, 810, 1082, 1540, 1590]) {
        expect(CandidateTiming.label(s), isNot(contains('giây')));
      }
    });
  });
}

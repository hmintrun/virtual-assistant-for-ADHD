import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _EngineSwitchingTts extends Fake implements FlutterTts {
  _EngineSwitchingTts({
    required this.engines,
    this.throwOnGetEngines = false,
    this.availableWhenGoogle = const {'vi-VN': true},
    this.defaultAvailable = const {},
  });

  final List<String> engines;
  final bool throwOnGetEngines;
  final Map<String, Object?> defaultAvailable;
  final Map<String, Object?> availableWhenGoogle;

  String currentEngine = 'com.oem.tts';
  final List<String> engineSelections = [];
  String? languageSet;
  double? volumeSet;
  final List<String> spoken = [];
  VoidCallback? _complete;

  @override
  Future<dynamic> get getEngines async {
    if (throwOnGetEngines) {
      throw UnimplementedError('getEngines');
    }
    return engines;
  }

  @override
  Future<dynamic> setEngine(String engine) async {
    currentEngine = engine;
    engineSelections.add(engine);
    return 1;
  }

  @override
  Future<dynamic> isLanguageAvailable(String language) async {
    final map = currentEngine.contains('google')
        ? availableWhenGoogle
        : defaultAvailable;
    return map[language] ?? false;
  }

  @override
  Future<dynamic> setLanguage(String language) async {
    languageSet = language;
    return 1;
  }

  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;

  @override
  Future<dynamic> setSpeechRate(double rate) async => 1;

  @override
  Future<dynamic> setVolume(double volume) async {
    volumeSet = volume;
    return 1;
  }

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
    spoken.add(text);
    Future<void>.microtask(() => _complete?.call());
    return 1;
  }

  @override
  Future<dynamic> stop() async => 1;
}

class _FakeSink implements VoiceAudioSink {
  int plays = 0;

  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {
    plays++;
  }

  @override
  Future<void> stop() async {}
}

class _FakeDevice implements DeviceSpeaker {
  final List<String> spoken = [];

  @override
  Future<bool> speak(String text) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('v15 FlutterTtsSpeaker Google engine & locale fallback', () {
    test('switches OEM engine without Vietnamese to com.google.android.tts and speaks',
        () async {
      final engine = _EngineSwitchingTts(
        engines: const ['com.samsung.SMT', 'com.google.android.tts'],
        defaultAvailable: const {},
        availableWhenGoogle: const {'vi-VN': true},
      );
      final speaker = FlutterTtsSpeaker(tts: engine);

      final ok = await speaker.speak('Xin chào bạn');
      expect(ok, isTrue);
      expect(engine.engineSelections, ['com.google.android.tts']);
      expect(engine.languageSet, 'vi-VN');
      expect(engine.volumeSet, 1.0);
      expect(engine.spoken, ['Xin chào bạn']);
    });

    test('accepts vi_VN and numeric 1 return value from isLanguageAvailable',
        () async {
      final engine = _EngineSwitchingTts(
        engines: const [],
        defaultAvailable: const {'vi-VN': 0, 'vi_VN': 1},
      );
      final speaker = FlutterTtsSpeaker(tts: engine);

      final ok = await speaker.speak('Thử nghiệm tiếng Việt');
      expect(ok, isTrue);
      expect(engine.engineSelections, isEmpty);
      expect(engine.languageSet, 'vi_VN');
      expect(engine.spoken, ['Thử nghiệm tiếng Việt']);
    });

    test('returns false cleanly when getEngines throws UnimplementedError',
        () async {
      final engine = _EngineSwitchingTts(
        engines: const ['com.google.android.tts'],
        throwOnGetEngines: true,
        defaultAvailable: const {},
      );
      final speaker = FlutterTtsSpeaker(tts: engine);

      final ok = await speaker.speak('Không có gói tiếng Việt');
      expect(ok, isFalse);
      expect(engine.spoken, isEmpty);
    });
  });

  group('v15 TtsRetryWindow exponential backoff & VoicePlaybackService resilience',
      () {
    test('backs off 1x -> 2x -> 4x capped by maxDuration and resets on recordSuccess',
        () async {
      final retry = TtsRetryWindow(
        const Duration(milliseconds: 25),
        maxDuration: const Duration(milliseconds: 60),
      );

      // Cancelled / non-retriable 400 do not trip retry window.
      retry.record(
        DioException.requestCancelled(
          requestOptions: RequestOptions(path: '/voice/tts/stream'),
          reason: 'cancel',
        ),
      );
      expect(retry.paused, isFalse);

      retry.record(const ApiException('bad', statusCode: 400));
      expect(retry.paused, isFalse);

      // 1st failure: ~25ms cooldown.
      retry.record(const ApiException('quota', statusCode: 429));
      expect(retry.paused, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(retry.paused, isFalse);

      // 2nd consecutive failure: 2x (~50ms) -> still paused after 30ms, unpaused after 65ms.
      retry.record(const ApiException('quota', statusCode: 429));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(retry.paused, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(retry.paused, isFalse);

      // 3rd consecutive failure: 4x=100ms capped to maxDuration=60ms -> still paused after 40ms.
      retry.record(const ApiException('quota', statusCode: 503));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(retry.paused, isTrue);

      // recordSuccess immediately clears pause and resets backoff multiplier back to 1x.
      retry.recordSuccess();
      expect(retry.paused, isFalse);

      retry.record(const ApiException('quota', statusCode: 503));
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(retry.paused, isFalse);

      // Zero duration never pauses even across repeated failures.
      final zeroRetry = TtsRetryWindow(Duration.zero);
      zeroRetry.record(const ApiException('down', statusCode: 503));
      expect(zeroRetry.paused, isFalse);
    });

    test('VoicePlaybackService falls back immediately while paused and resets backoff after 200 OK',
        () async {
      var calls = 0;
      var fail = true;
      final sink = _FakeSink();
      final device = _FakeDevice();
      final svc = VoicePlaybackService(
        cache: MemoryTtsAudioCache(),
        audioSink: sink,
        deviceSpeaker: device,
        outageCooldown: const Duration(milliseconds: 40),
        post: (_, __) async {
          calls++;
          if (fail) {
            throw const ApiException('edge down', statusCode: 503);
          }
          return {
            'audio_base64': base64Encode(const [1, 2, 3, 4]),
            'mime_type': 'audio/mpeg',
          };
        },
      );
      addTearDown(svc.dispose);

      // 1st failure trips 40ms window -> next call skips network immediately -> device TTS.
      final r1 = await svc.speakText('Câu 1');
      final r2 = await svc.speakText('Câu 2');
      expect(r1.source, VoicePlaybackSource.device);
      expect(r2.source, VoicePlaybackSource.device);
      expect(calls, 1);
      expect(device.spoken, ['Câu 1', 'Câu 2']);

      // Wait for cooldown to expire, then succeed -> resets backoff back to 1x (40ms, not 80ms).
      await Future<void>.delayed(const Duration(milliseconds: 55));
      fail = false;
      final r3 = await svc.speakText('Câu 3');
      expect(r3.source, VoicePlaybackSource.backend);
      expect(sink.plays, 1);

      // Fail once more -> should be 1x (~40ms), NOT 2x (80ms).
      fail = true;
      final r4 = await svc.speakText('Câu 4');
      expect(r4.source, VoicePlaybackSource.device);
      await Future<void>.delayed(const Duration(milliseconds: 55));

      fail = false;
      final r5 = await svc.speakText('Câu 5');
      expect(r5.source, VoicePlaybackSource.backend);
      expect(sink.plays, 2);
    });
  });
}

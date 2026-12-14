import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/services/melbel_voice.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _Output implements VoiceAudioSink, DeviceSpeaker {
  final List<String> heard = [];
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {
    heard.add('edge');
  }

  @override
  Future<bool> speak(String text) async {
    heard.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}
}

Map<String, dynamic> _audio() => {
      'audio_base64': base64Encode([1, 2, 3, 4]),
      'mime_type': 'audio/mpeg',
      'audio_mime_type': 'audio/mpeg',
      'prompt': {'prompt_text': 'Bạn đã làm đến đâu?'},
    };

VoicePlaybackService _voice(_Output out, VoicePost post) =>
    VoicePlaybackService(
      cache: MemoryTtsAudioCache(),
      audioSink: out,
      deviceSpeaker: out,
      outageCooldown: Duration.zero,
      post: post,
    );

class _GatedTts extends Fake implements FlutterTts {
  VoidCallback? completed;
  void Function(dynamic)? failed;
  int stops = 0;
  final first = Completer<int>();
  @override
  Future<dynamic> isLanguageAvailable(String language) async => true;
  @override
  Future<dynamic> setLanguage(String language) async => 1;
  @override
  Future<dynamic> awaitSpeakCompletion(bool awaitCompletion) async => 1;
  @override
  Future<dynamic> setSpeechRate(double rate) async => 1;
  @override
  void setCompletionHandler(VoidCallback callback) => completed = callback;
  @override
  void setStartHandler(VoidCallback callback) {}
  @override
  void setCancelHandler(VoidCallback callback) {}
  @override
  void setErrorHandler(void Function(dynamic) callback) => failed = callback;
  @override
  Future<dynamic> speak(String text, {bool focus = true}) =>
      text == 'A' ? first.future : Future.value(1);
  @override
  Future<dynamic> stop() async => ++stops;
}

class _Source implements PcmStreamSource {
  _Source(this.parts);
  List<List<int>> parts;
  int calls = 0;
  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(String text,
      {CancelToken? cancelToken}) async {
    calls++;
    return (
      chunks: Stream.fromIterable(parts.map(Uint8List.fromList)),
      sampleRate: 24000,
    );
  }
}

class _Pcm implements PcmSink {
  final samples = <int>[];
  @override
  Future<void> setup(int sampleRate) async {}
  @override
  Future<void> feed(Uint8List pcm16le) async => samples.addAll(pcm16le);
  @override
  Future<void> drained() async {}
  @override
  void markEnd() {}
  @override
  Future<void> release() async {}
}

BackendPcmStreamSource _response(Map<String, String> headers) {
  final dio = Dio();
  addTearDown(() => dio.close(force: true));
  dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
    handler.resolve(Response<ResponseBody>(
      requestOptions: options,
      statusCode: 200,
      headers: Headers.fromMap(headers.map((k, v) => MapEntry(k, [v]))),
      data: ResponseBody.fromBytes([1, 2, 3, 4], 200),
    ));
  }));
  return BackendPcmStreamSource(api: ApiClient(dio: dio, bindSession: false));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final mode in ['edge', 'device', 'checkin', 'cache']) {
    test('Mic owns the audio path during $mode playback', () async {
      final out = _Output();
      var calls = 0;
      final service = _voice(out, (_, __) async {
        calls++;
        return mode == 'device' ? {} : _audio();
      });
      addTearDown(service.dispose);
      if (mode == 'cache') await service.prefetchText('Chào');
      final before = calls;
      VoicePlaybackService.beginRecordingActivity();
      VoicePlaybackService.beginRecordingActivity();
      VoicePlaybackService.endRecordingActivity();
      try {
        final result = mode == 'checkin'
            ? (await service.speakCheckInPrompt(fallbackText: 'Tiếp tục?'))
                .playback
            : await service.speakText('Chào');
        expect(out.heard, isEmpty);
        expect(calls, before);
        expect(result.source, VoicePlaybackSource.cancelled);
        expect(VoicePlaybackService.isAnySpeaking, isFalse);
      } finally {
        VoicePlaybackService.endRecordingActivity();
      }
      expect((await service.speakText('Chào')).spoke, isTrue);
      expect(out.heard, hasLength(1));
    });
  }

  for (final interrupt in ['mic', 'logout', 'external sound']) {
    test('$interrupt invalidates audio arriving after cancellation', () async {
      final reply = Completer<Map<String, dynamic>>();
      final out = _Output();
      final service = _voice(out, (_, __) => reply.future);
      addTearDown(service.dispose);
      final pending = service.speakText('Kế hoạch cũ');
      await pumpEventQueue();
      final hook = VoicePlaybackService.onStopExternalSounds;
      final gate = Completer<void>();
      Future<void>? stopping;
      try {
        if (interrupt == 'mic') {
          VoicePlaybackService.beginRecordingActivity();
        } else if (interrupt == 'logout') {
          await MelbelVoice.resetForSession();
        } else {
          VoicePlaybackService.onStopExternalSounds = () => gate.future;
          stopping = VoicePlaybackService.stopAny();
        }
        reply.complete(_audio());
        await pumpEventQueue();
        expect(out.heard, isEmpty);
        expect((await pending).source, VoicePlaybackSource.cancelled);
      } finally {
        gate.complete();
        await stopping;
        VoicePlaybackService.onStopExternalSounds = hook;
        if (interrupt == 'mic') VoicePlaybackService.endRecordingActivity();
      }
    });
  }

  test('Late screen callbacks cannot revive a disposed speaker', () async {
    final out = _Output();
    final service = _voice(out, (_, __) async => _audio());
    await service.dispose();
    expect(
        (await service.speakText('A')).source, VoicePlaybackSource.cancelled);
    expect(
        (await service.speakCheckInPrompt(fallbackText: 'B')).playback.source,
        VoicePlaybackSource.cancelled);
    expect(out.heard, isEmpty);
  });

  for (final checkIn in [true, false]) {
    test('Sync failure releases request key for retry (UF5=$checkIn)',
        () async {
      final out = _Output();
      var calls = 0;
      final service = _voice(out, (_, __) {
        if (++calls == 1) throw StateError('lost_session');
        return Future.value(_audio());
      });
      addTearDown(service.dispose);
      Future<VoicePlaybackResult> speak() async => checkIn
          ? (await service.speakCheckInPrompt(fallbackText: 'Đã xong?'))
              .playback
          : await service.speakText('Đã xong?');
      expect((await speak()).source, VoicePlaybackSource.device);
      expect((await speak()).source, VoicePlaybackSource.backend);
      expect(calls, 2);
    });
  }

  test('A late native acknowledgement must not stop the next utterance',
      () async {
    final engine = _GatedTts();
    final speaker = FlutterTtsSpeaker(tts: engine);
    final old = speaker.speak('A');
    await pumpEventQueue();
    await speaker.stop();
    final next = speaker.speak('B');
    await pumpEventQueue();
    engine.first.complete(1);
    expect(await old, isFalse);
    await pumpEventQueue();
    expect(engine.stops, 1);
    engine.completed!();
    expect(await next, isTrue);
  });

  test(
      'Native error resolves even when the method channel acknowledgement stalls',
      () async {
    final engine = _GatedTts();
    final speaker = FlutterTtsSpeaker(tts: engine);
    final speaking = speaker.speak('A');
    await pumpEventQueue();
    engine.failed!('no_voice');
    expect(await speaking.timeout(const Duration(milliseconds: 500)), isFalse);
  });

  test('A truncated 16-bit PCM response must not poison replay', () async {
    final source = _Source([
      [1, 2, 3]
    ]);
    final sink = _Pcm();
    final player = StreamingTtsPlayer(source: source, sinkFactory: () => sink);
    addTearDown(player.resetSession);
    expect(await player.play('Câu đầu'), isFalse);
    source.parts = [
      [4],
      [5]
    ];
    expect(await player.play('Câu đầu'), isTrue);
    expect(source.calls, 2);
    expect(sink.samples, [4, 5]);
  });

  for (final headers in [
    {'content-type': 'Application/JSON; charset=utf-8'},
    {'content-type': 'TEXT/HTML'},
    {'content-type': 'audio/mpeg'},
    {'content-type': 'audio/pcm', 'x-audio-format': 'pcm_f32le'},
    {'content-type': 'audio/pcm', 'x-audio-channels': '2'},
    {'content-type': 'audio/pcm;channels=2'},
    {'content-type': 'audio/pcm', 'x-audio-sample-rate': '0'},
    {'content-type': 'audio/pcm', 'x-audio-sample-rate': 'invalid'},
    {'content-type': 'audio/pcm;rate=24000', 'x-audio-sample-rate': '16000'},
  ]) {
    test(
        'HTTP 200 with invalid PCM headers never reaches the speaker: $headers',
        () async {
      final sink = _Pcm();
      final player = StreamingTtsPlayer(
          source: _response(headers), sinkFactory: () => sink);
      addTearDown(player.resetSession);
      expect(await player.play('Đọc lịch'), isFalse);
      expect(sink.samples, isEmpty);
    });
  }

  for (final type in [
    'audio/pcm;rate=24000;channels=1',
    'Audio/PCM; rate=24000; channels=1',
    'audio/L16'
  ]) {
    test('Valid PCM headers work through Dio: $type', () async {
      final source = _response({
        'content-type': type,
        'x-audio-format': 'pcm_s16le',
        'x-audio-channels': '1',
        'x-audio-sample-rate': '24000',
      });
      final response = await source.open('Đọc lịch');
      expect(response.sampleRate, 24000);
      expect((await response.chunks.single).toList(), [1, 2, 3, 4]);
    });
  }

  test('Every partition of four valid PCM samples reconstructs exactly',
      () async {
    final bytes = List<int>.generate(8, (i) => i);
    for (var mask = 0; mask < 128; mask++) {
      final parts = <List<int>>[];
      var start = 0;
      for (var i = 1; i < bytes.length; i++) {
        if ((mask & (1 << (i - 1))) == 0) continue;
        parts.add(bytes.sublist(start, i));
        start = i;
      }
      parts.add(bytes.sublist(start));
      final sink = _Pcm();
      final player =
          StreamingTtsPlayer(source: _Source(parts), sinkFactory: () => sink);
      expect(await player.play('Tiếng Việt'), isTrue, reason: 'mask=$mask');
      expect(sink.samples, bytes, reason: 'mask=$mask');
      await player.resetSession();
    }
  });
}

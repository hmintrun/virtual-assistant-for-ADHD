import 'dart:async';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class TestStream implements PcmStreamSource {
  final data = StreamController<Uint8List>();
  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(String text,
          {CancelToken? cancelToken}) async =>
      (chunks: data.stream, sampleRate: 24000);
}

class ProbeSink implements PcmSink {
  final fed = Completer<void>();
  int count = 0;
  @override
  Future<void> setup(int sampleRate) async {}
  @override
  Future<void> feed(Uint8List pcm16le) async {
    count += pcm16le.length;
    if (!fed.isCompleted) fed.complete();
  }

  @override
  Future<void> drained() async {}
  @override
  void markEnd() {}
  @override
  Future<void> release() async {}
}

class ProbeSpeaker implements DeviceSpeaker {
  @override
  Future<bool> speak(String text) async => true;
  @override
  Future<void> stop() async {}
}

class AudioSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}
  @override
  Future<void> stop() async {}
}

class SlowStop extends AudioSink {
  final gate = Completer<void>();
  final entered = Completer<void>();
  int calls = 0;
  @override
  Future<void> stop() async {
    if (++calls == 1) {
      entered.complete();
      await gate.future;
    }
  }
}

class StalledSpeaker extends ProbeSpeaker {
  final started = Completer<void>();

  @override
  Future<bool> speak(String text) {
    started.complete();
    return Completer<bool>().future;
  }
}

void main() {
  test('Stop releases an unfinished device utterance', () async {
    final speaker = StalledSpeaker();
    final service = VoicePlaybackService(
      audioSink: AudioSink(),
      deviceSpeaker: speaker,
      cache: MemoryTtsAudioCache(),
      post: (_, __) async => {},
    );
    addTearDown(service.dispose);
    final playing = service.speakText('Đang đọc');
    await speaker.started.future.timeout(const Duration(seconds: 2));
    await service.stop();
    expect((await playing.timeout(const Duration(seconds: 1))).source,
        VoicePlaybackSource.cancelled);
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'No PCM should reach speaker if a request was stopped before its first byte',
      () async {
    final source = TestStream(), out = ProbeSink(), blocker = SlowStop();
    final engine = StreamingTtsPlayer(source: source, sinkFactory: () => out);
    final service = VoicePlaybackService(
        audioSink: blocker,
        deviceSpeaker: ProbeSpeaker(),
        streaming: engine,
        cache: MemoryTtsAudioCache());
    final playing = service.speakText('Câu nói đã bị hủy');
    await blocker.entered.future.timeout(const Duration(seconds: 2));
    await service.stop();
    blocker.gate.complete();
    source.data.add(Uint8List(24000));
    unawaited(source.data.close());
    final result = await playing.timeout(const Duration(seconds: 2));
    expect(result.source, VoicePlaybackSource.cancelled);
    await service.dispose();
    expect(out.count, 0);
  });

  test('Silence after the first PCM block releases playback for fallback',
      () async {
    final source = TestStream(), out = ProbeSink();
    final engine = StreamingTtsPlayer(
        source: source,
        sinkFactory: () => out,
        chunkTimeout: const Duration(milliseconds: 100));
    final playing = engine.play('Mất kết nối giữa câu');
    source.data.add(Uint8List(24000));
    await out.fed.future.timeout(const Duration(seconds: 2));
    expect(await playing.timeout(const Duration(seconds: 2)), isFalse);
    await source.data.close();
  });
  test('disposing inactive playback A must not interrupt B streaming',
      () async {
    final source = TestStream(), out = ProbeSink();
    final engine = StreamingTtsPlayer(source: source, sinkFactory: () => out);
    VoicePlaybackService make() => VoicePlaybackService(
        audioSink: AudioSink(),
        deviceSpeaker: ProbeSpeaker(),
        streaming: engine,
        cache: MemoryTtsAudioCache());
    final a = make(), b = make();
    final utterance = b.speakText('B đang nói');
    source.data.add(Uint8List(24000));
    await out.fed.future.timeout(const Duration(seconds: 1));
    await a.dispose();
    source.data.add(Uint8List(24000));
    await source.data.close();
    final result = await utterance.timeout(const Duration(seconds: 1));

    expect(result.source, VoicePlaybackSource.backend);
    await b.dispose();
    expect(out.count, 48000);
  });
}

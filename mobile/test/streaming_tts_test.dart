import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';

class _FakeSource implements PcmStreamSource {
  _FakeSource({this.error});

  final Object? error;
  int opens = 0;
  StreamController<Uint8List>? last;
  CancelToken? lastCancelToken;

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    lastCancelToken = cancelToken;
    opens++;
    if (error != null) throw error!;
    final controller = StreamController<Uint8List>();
    last = controller;
    return (chunks: controller.stream, sampleRate: 24000);
  }
}

class _FakeSink implements PcmSink {
  final List<int> fed = [];
  int? rate;
  bool released = false;
  final Completer<void> _drained = Completer<void>();

  @override
  Future<void> setup(int sampleRate) async => rate = sampleRate;

  @override
  Future<void> feed(Uint8List pcm16le) async => fed.addAll(pcm16le);

  @override
  void markEnd() {
    if (!_drained.isCompleted) _drained.complete();
  }

  @override
  Future<void> drained() => _drained.future;

  @override
  Future<void> release() async => released = true;
}

/// Nguồn mô phỏng Backend giữ header: open() chỉ trả về khi [release].
class _GatedSource implements PcmStreamSource {
  final Completer<void> _gate = Completer<void>();
  CancelToken? token;
  bool cancelled = false;

  void release() => _gate.complete();

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    token = cancelToken;
    await _gate.future;
    final controller = StreamController<Uint8List>(
      onCancel: () => cancelled = true,
    );
    return (chunks: controller.stream, sampleRate: 24000);
  }
}

class _ThrowingSink extends _FakeSink {
  @override
  Future<void> feed(Uint8List pcm16le) async =>
      throw StateError('pcm_queue_full');
}

class _FakeDevice implements DeviceSpeaker {
  final List<String> spoken = [];
  int stops = 0;

  @override
  Future<bool> speak(String text) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async => stops++;
}

class _FakeAudioSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async {}
}

Uint8List _b(List<int> bytes) => Uint8List.fromList(bytes);

void main() {
  test('phát từng mẩu theo thứ tự, ghép byte lẻ bị mạng cắt giữa mẫu 16-bit',
      () async {
    final source = _FakeSource();
    final sinks = <_FakeSink>[];
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: () => sinks.last..fed.clear(),
    );
    sinks.add(_FakeSink());

    final playing = player.play('Chào bạn');
    await pumpEventQueue();
    source.last!
      ..add(_b([1, 2, 3])) // byte 3 lẻ → giữ lại
      ..add(_b([4, 5, 6]));
    await source.last!.close();
    expect(await playing, isTrue);

    expect(sinks.single.rate, 24000);
    expect(sinks.single.fed, [1, 2, 3, 4, 5, 6]);
    expect(sinks.single.released, isTrue);
  });

  test(
      'đứt mạng giữa câu → trả false để đọc lại trọn câu bằng giọng dự phòng, '
      'không cache bản cụt', () async {
    final source = _FakeSource();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: _FakeSink.new,
      prebuffer: Duration.zero,
      minFeedBlock: Duration.zero,
    );
    final playing = player.play('Câu dài');
    await pumpEventQueue();
    source.last!
      ..add(_b([1, 0, 2, 0]))
      ..addError(StateError('read_error'));
    expect(await playing, isFalse);

    // Nghe lại → tải mới, không trúng buffer hỏng.
    final again = player.play('Câu dài');
    await pumpEventQueue();
    expect(source.opens, 2);
    source.last!.add(_b([1, 0]));
    await source.last!.close();
    expect(await again, isTrue);
  });

  test('hết giờ chờ mẩu đầu → hủy lượt tải, nghe lại thì gọi Backend mới',
      () async {
    final source = _FakeSource();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: _FakeSink.new,
      firstChunkTimeout: const Duration(milliseconds: 10),
      outageCooldown: Duration.zero,
    );
    expect(await player.play('Câu treo'), isFalse);
    expect(source.last!.hasListener, isFalse); // đã ngắt tải
    expect(source.lastCancelToken!.isCancelled, isTrue,
        reason: 'hủy cả request HTTP đang chờ header');

    final again = player.play('Câu treo');
    await pumpEventQueue();
    expect(source.opens, 2);
    source.last!.add(_b([1, 0]));
    await source.last!.close();
    expect(await again, isTrue);
  });

  test(
      'hết giờ chờ lúc Backend còn giữ header → hủy request, stream tới muộn '
      'được đóng (không rò)', () async {
    final source = _GatedSource();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: _FakeSink.new,
      firstChunkTimeout: const Duration(milliseconds: 10),
    );
    expect(await player.play('Câu chờ header'), isFalse);
    expect(source.token!.isCancelled, isTrue);
    source.release();
    await pumpEventQueue();
    expect(source.cancelled, isTrue, reason: 'stream mở muộn bị cancel ngay');
  });

  test('NativePcmSink: "onDrained" của lượt cũ không kết thúc lượt mới',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('proplan/pcm_player');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var nextSession = 6;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setup') return ++nextSession;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final sink = NativePcmSink();
    await sink.setup(24000); // lượt 7
    await sink.feed(Uint8List.fromList([1, 0]));
    sink.markEnd();
    var drained = false;
    unawaited(sink.drained().then((_) => drained = true));

    Future<void> nativeSays(Object? session) => messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall('onDrained', session)),
          (_) {},
        );
    await nativeSays(6); // lượt cũ tới muộn
    await pumpEventQueue();
    expect(drained, isFalse);
    await nativeSays(7);
    await pumpEventQueue();
    expect(drained, isTrue);
  });

  test('loa native lỗi khi feed → play() trả false, không treo', () async {
    final source = _FakeSource();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: _ThrowingSink.new,
      prebuffer: Duration.zero,
      minFeedBlock: Duration.zero,
    );
    final playing = player.play('Câu lỗi loa');
    await pumpEventQueue();
    source.last!.add(_b([1, 0]));
    await source.last!.close();
    expect(await playing.timeout(const Duration(seconds: 2)), isFalse);
  });

  test('tải sẵn lúc chuyển màn + phát khi màn hiện → chỉ gọi Backend 1 lần',
      () async {
    final source = _FakeSource();
    final player =
        StreamingTtsPlayer(source: source, sinkFactory: _FakeSink.new);
    player.prefetch('Câu A');
    await pumpEventQueue();
    source.last!.add(_b([1, 0]));
    await source.last!.close();

    expect(await player.play('Câu   A'), isTrue);
    expect(await player.play('Câu A'), isTrue); // nghe lại từ bộ nhớ
    expect(source.opens, 1);
  });

  test('Tải trước chưa đủ bộ đệm thì hết hạn, không gọi dồn dập', () async {
    final source = _FakeSource();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: _FakeSink.new,
      firstChunkTimeout: const Duration(milliseconds: 30),
    );
    expect(player.prefetch('Tải trước'), isTrue);
    await pumpEventQueue();
    source.last!.add(_b([1, 0]));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(source.lastCancelToken!.isCancelled, isTrue);
    expect(player.prefetch('Câu khác'), isFalse);
    expect(await player.play('Câu khác'), isFalse);
    expect(source.opens, 1);
  });

  test('Giới hạn chờ âm thanh không cắt câu đã bắt đầu', () async {
    final source = _FakeSource();
    final sink = _FakeSink();
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: () => sink,
      firstChunkTimeout: const Duration(milliseconds: 40),
      prebuffer: Duration.zero,
      minFeedBlock: Duration.zero,
    );
    final result = player.play('Câu dài');
    await pumpEventQueue();
    source.last!.add(_b([1, 0]));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    source.last!.add(_b([2, 0]));
    await source.last!.close();
    expect(await result, isTrue);
    expect(sink.fed, [1, 0, 2, 0]);
  });

  test('Thiếu âm thanh đầu chuyển giọng máy đúng một lần', () async {
    final source = _FakeSource();
    final device = _FakeDevice();
    final sink = _FakeSink();
    final service = VoicePlaybackService(
      post: (_, __) => Completer<Map<String, dynamic>>().future,
      audioSink: _FakeAudioSink(),
      deviceSpeaker: device,
      cache: MemoryTtsAudioCache(),
      streaming: StreamingTtsPlayer(source: source, sinkFactory: () => sink),
      backendTimeout: const Duration(milliseconds: 60),
    );
    final result = service.speakText('Đọc ngay');
    await pumpEventQueue();
    source.last!.add(_b([1, 0]));
    expect((await result.timeout(const Duration(seconds: 1))).source,
        VoicePlaybackSource.device);
    expect(device.spoken, ['Đọc ngay']);
    expect(sink.fed, isEmpty);
    expect(source.lastCancelToken!.isCancelled, isTrue);
  });

  test('Backend lỗi (hết quota) → play trả false để đọc giọng dự phòng',
      () async {
    final player = StreamingTtsPlayer(
      source: _FakeSource(error: Exception('503')),
      sinkFactory: _FakeSink.new,
    );
    expect(await player.play('Chào'), isFalse);
  });

  test('quá lâu chưa có mẩu đầu → false (không bắt người dùng chờ im lặng)',
      () async {
    final player = StreamingTtsPlayer(
      source: _FakeSource(),
      sinkFactory: _FakeSink.new,
      firstChunkTimeout: const Duration(milliseconds: 30),
    );
    expect(await player.play('Chào'), isFalse);
  });

  test('bấm dừng giữa chừng → play thoát ngay, nhả loa', () async {
    final source = _FakeSource();
    final sink = _FakeSink();
    final player = StreamingTtsPlayer(source: source, sinkFactory: () => sink);
    final playing = player.play('Câu dài');
    await pumpEventQueue();
    source.last!.add(_b([1, 0, 2, 0]));
    await pumpEventQueue();

    await player.stop();
    expect(await playing.timeout(const Duration(seconds: 1)), isTrue);
    expect(sink.released, isTrue);
  });

  group('Giọng Melbel dùng chung (VoicePlaybackService)', () {
    test('Gemini đọc được → không gọi Edge, không dùng giọng máy', () async {
      final source = _FakeSource();
      final posts = <String>[];
      final device = _FakeDevice();
      final service = VoicePlaybackService(
        post: (path, body) async {
          posts.add(path);
          return {};
        },
        audioSink: _FakeAudioSink(),
        deviceSpeaker: device,
        cache: MemoryTtsAudioCache(),
        streaming:
            StreamingTtsPlayer(source: source, sinkFactory: _FakeSink.new),
      );
      final speaking = service.speakText('Chào bạn');
      await pumpEventQueue();
      source.last!.add(_b([1, 0]));
      await source.last!.close();
      final result = await speaking;
      expect(result.source, VoicePlaybackSource.backend);
      expect(result.reason, 'gemini');
      expect(posts, isEmpty);
      expect(device.spoken, isEmpty);
    });

    test('Gemini lỗi (hết quota) → Edge → giọng máy, vẫn có tiếng', () async {
      final device = _FakeDevice();
      final service = VoicePlaybackService(
        post: (path, body) async => throw Exception('edge down'),
        audioSink: _FakeAudioSink(),
        deviceSpeaker: device,
        cache: MemoryTtsAudioCache(),
        streaming: StreamingTtsPlayer(
          source: _FakeSource(error: Exception('quota')),
          sinkFactory: _FakeSink.new,
        ),
      );
      final result = await service.speakText('Chào bạn!');
      expect(result.source, VoicePlaybackSource.device);
      expect(device.spoken, ['Chào bạn!']);
    });

    test('Check-in UF5 cũng đọc bằng Gemini (cùng giọng với UF2)', () async {
      final source = _FakeSource();
      final service = VoicePlaybackService(
        post: (path, body) async => {
          'prompt': {'prompt_text': 'Phiên vừa rồi thế nào?'},
        },
        audioSink: _FakeAudioSink(),
        deviceSpeaker: _FakeDevice(),
        cache: MemoryTtsAudioCache(),
        streaming:
            StreamingTtsPlayer(source: source, sinkFactory: _FakeSink.new),
      );
      final speaking =
          service.speakCheckInPrompt(fallbackText: 'Bạn thấy sao?');
      await pumpEventQueue();
      source.last!.add(_b([1, 0]));
      await source.last!.close();
      final result = await speaking;
      expect(result.playback.reason, 'gemini');
      expect(result.promptText, 'Phiên vừa rồi thế nào?');
    });

    test('màn khác bắt đầu đọc → câu đang đọc ở màn trước dừng', () async {
      final device = _FakeDevice();
      final first = VoicePlaybackService(
        post: (path, body) async => throw Exception('x'),
        audioSink: _FakeAudioSink(),
        deviceSpeaker: device,
        cache: MemoryTtsAudioCache(),
      );
      final second = VoicePlaybackService(
        post: (path, body) async => throw Exception('x'),
        audioSink: _FakeAudioSink(),
        deviceSpeaker: _FakeDevice(),
        cache: MemoryTtsAudioCache(),
      );
      await first.speakText('A');
      final stopsBefore = device.stops;
      await second.speakText('B');
      expect(device.stops, greaterThan(stopsBefore));
    });
  });

  test('chỉ tải sẵn mà Backend lỗi → không ném lỗi "unhandled"', () async {
    final player = StreamingTtsPlayer(
      source: _FakeSource(error: Exception('400')),
      sinkFactory: _FakeSink.new,
    );
    player.prefetch('Chào');
    await pumpEventQueue();
  });

  test('chống rè: chưa đủ 0,4s thì chưa phát; sau đó feed theo khối lớn',
      () async {
    final source = _FakeSource();
    final sink = _FakeSink();
    final feeds = <int>[];
    final player = StreamingTtsPlayer(
      source: source,
      sinkFactory: () => _CountingSink(sink, feeds),
    );
    final playing = player.play('Câu dài');
    await pumpEventQueue();
    // 24 kHz × 2 byte = 48000 B/s → 0,4s = 19200 B; mẩu 4800 B = 0,1s.
    for (var i = 0; i < 3; i++) {
      source.last!.add(Uint8List(4800));
      await pumpEventQueue();
    }
    expect(feeds, isEmpty, reason: 'mới 0,3s → còn gom');
    source.last!.add(Uint8List(4800));
    await pumpEventQueue();
    expect(feeds, [19200], reason: 'đủ 0,4s → feed 1 khối');
    source.last!.add(Uint8List(4800));
    await pumpEventQueue();
    expect(feeds, [19200], reason: 'khối sau phải >= 0,2s');
    source.last!.add(Uint8List(4800));
    await pumpEventQueue();
    expect(feeds, [19200, 9600]);
    await source.last!.close();
    expect(await playing, isTrue);
  });
}

class _CountingSink implements PcmSink {
  _CountingSink(this._inner, this.feeds);

  final _FakeSink _inner;
  final List<int> feeds;

  @override
  Future<void> setup(int sampleRate) => _inner.setup(sampleRate);

  @override
  Future<void> feed(Uint8List pcm16le) async {
    feeds.add(pcm16le.length);
    await _inner.feed(pcm16le);
  }

  @override
  void markEnd() => _inner.markEnd();

  @override
  Future<void> drained() => _inner.drained();

  @override
  Future<void> release() => _inner.release();
}

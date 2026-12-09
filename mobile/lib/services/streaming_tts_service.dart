import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';

import '../core/api_client.dart';
import 'melbel_voice.dart';

/// Nguồn PCM: mở stream Gemini TTS ở Backend (`POST /voice/tts/stream`).
/// Ném lỗi nếu Backend trả JSON lỗi (hết quota, tắt Gemini…) → người gọi đổi giọng dự phòng.
abstract class PcmStreamSource {
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(String text);
}

class BackendPcmStreamSource implements PcmStreamSource {
  BackendPcmStreamSource({ApiClient? api}) : _api = api;

  ApiClient? _api;

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(String text) async {
    final api = _api ??= ApiClient();
    final response = await api.dio.post<ResponseBody>(
      '/voice/tts/stream',
      data: {'text': text},
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(seconds: 15),
        headers: {'Accept': 'audio/L16, application/json'},
      ),
    );
    final body = response.data;
    if (body == null) throw StateError('empty_stream');
    final rate =
        int.tryParse(response.headers.value('x-audio-sample-rate') ?? '') ??
            24000;
    return (chunks: body.stream, sampleRate: rate);
  }
}

/// Đầu ra loa PCM 16-bit mono. Tách interface để test không cần plugin native.
abstract class PcmSink {
  Future<void> setup(int sampleRate);
  Future<void> feed(Uint8List pcm16le);

  /// Báo khi loa phát hết những gì đã feed (sau khi [markEnd]).
  Future<void> drained();
  void markEnd();
  Future<void> release();
}

/// Loa PCM native (`PcmStreamPlayer.kt`): bộ đệm ~0,5s, luồng ghi ưu tiên âm thanh.
/// Thay plugin flutter_pcm_sound — plugin dùng bộ đệm tối thiểu nên giọng bị rè.
class NativePcmSink implements PcmSink {
  NativePcmSink() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onDrained') _active?._completeDrained();
    });
  }

  static const MethodChannel _channel = MethodChannel('proplan/pcm_player');

  /// Chỉ 1 loa phát tại một thời điểm → callback "onDrained" về đúng sink đang mở.
  static NativePcmSink? _active;

  Completer<void> _drained = Completer<void>();
  int _fed = 0;

  void _completeDrained() {
    if (!_drained.isCompleted) _drained.complete();
  }

  @override
  Future<void> setup(int sampleRate) async {
    _active = this;
    _drained = Completer<void>();
    _fed = 0;
    final ok = await _channel.invokeMethod<bool>('setup', {
      'sampleRate': sampleRate,
      'speed': kMelbelSpeechSpeed,
    });
    if (ok != true) throw StateError('pcm_setup_failed');
  }

  @override
  Future<void> feed(Uint8List pcm16le) async {
    if (pcm16le.isEmpty) return;
    _fed += pcm16le.length;
    await _channel.invokeMethod<bool>('feed', {'bytes': pcm16le});
  }

  @override
  void markEnd() {
    if (_fed == 0) {
      _completeDrained();
      return;
    }
    unawaited(_channel.invokeMethod<bool>('end').catchError((_) => false));
  }

  @override
  Future<void> drained() => _drained.future;

  @override
  Future<void> release() async {
    _completeDrained();
    if (identical(_active, this)) _active = null;
    await _channel.invokeMethod<bool>('release');
  }
}

/// Một lượt tải stream cho 1 câu: gom mẩu PCM, cho nhiều người nghe cùng lúc
/// (tải sẵn lúc chuyển màn + phát khi màn hiện) mà chỉ gọi Backend 1 lần.
class _PcmBuffer {
  _PcmBuffer() {
    // Chỉ tải sẵn (chưa ai phát) mà Backend lỗi → không thành lỗi "unhandled".
    firstChunk.future.ignore();
  }

  final List<Uint8List> chunks = [];
  final StreamController<void> _changes = StreamController<void>.broadcast();
  final Completer<int> firstChunk = Completer<int>();
  int sampleRate = 24000;
  bool done = false;
  Object? error;
  Uint8List? _carry;

  Stream<void> get changes => _changes.stream;

  void add(Uint8List data) {
    var bytes = data;
    final carry = _carry;
    if (carry != null) {
      bytes = Uint8List(carry.length + data.length)
        ..setAll(0, carry)
        ..setAll(carry.length, data);
      _carry = null;
    }
    // Giữ byte lẻ cho lần sau: mỗi mẫu 16-bit = 2 byte.
    if (bytes.length.isOdd) {
      _carry = Uint8List.fromList(bytes.sublist(bytes.length - 1));
      bytes = Uint8List.sublistView(bytes, 0, bytes.length - 1);
    }
    if (bytes.isEmpty) return;
    chunks.add(bytes);
    if (!firstChunk.isCompleted) firstChunk.complete(sampleRate);
    _changes.add(null);
  }

  void finish([Object? failure]) {
    done = true;
    error ??= failure;
    if (!firstChunk.isCompleted) {
      firstChunk.completeError(failure ?? StateError('no_audio'));
    }
    _changes.add(null);
  }
}

/// Phát giọng Gemini TTS dạng stream: có mẩu đầu (~1–2s) là phát luôn, không đợi cả câu.
class StreamingTtsPlayer {
  StreamingTtsPlayer({
    PcmStreamSource? source,
    PcmSink Function()? sinkFactory,
    this.firstChunkTimeout = const Duration(seconds: 6),
    this.maxCachedTexts = 8,
    this.prebuffer = const Duration(milliseconds: 400),
    this.minFeedBlock = const Duration(milliseconds: 200),
  })  : _source = source ?? BackendPcmStreamSource(),
        _sinkFactory = sinkFactory ?? NativePcmSink.new;

  final PcmStreamSource _source;
  final PcmSink Function() _sinkFactory;
  final Duration firstChunkTimeout;
  final int maxCachedTexts;

  /// Âm thanh gom sẵn trước khi bắt đầu phát (đổi ~0,4s trễ lấy tiếng không rè).
  final Duration prebuffer;

  /// Khối nhỏ nhất mỗi lần feed xuống loa.
  final Duration minFeedBlock;

  /// Câu → buffer (đang tải hoặc đã đủ). Câu đã đủ nghe lại không gọi Backend.
  final LinkedHashMap<String, _PcmBuffer> _buffers = LinkedHashMap();
  PcmSink? _sink;
  int _turn = 0;

  /// Hoàn tất khi lượt phát hiện tại bị dừng → [play] thoát ngay, không treo.
  Completer<void> _cancelled = Completer<void>();

  static String _key(String text) =>
      text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');

  _PcmBuffer _bufferFor(String text) {
    final key = _key(text);
    final existing = _buffers.remove(key);
    if (existing != null && existing.error == null) {
      _buffers[key] = existing; // LRU: đưa lên cuối.
      return existing;
    }
    final buffer = _PcmBuffer();
    _buffers[key] = buffer;
    while (_buffers.length > maxCachedTexts) {
      _buffers.remove(_buffers.keys.first);
    }
    unawaited(_download(buffer, key));
    return buffer;
  }

  Future<void> _download(_PcmBuffer buffer, String text) async {
    try {
      final opened = await _source.open(text);
      buffer.sampleRate = opened.sampleRate;
      await for (final chunk in opened.chunks) {
        buffer.add(chunk);
      }
      buffer.finish(buffer.chunks.isEmpty ? StateError('no_audio') : null);
    } catch (error) {
      buffer.finish(error);
    }
  }

  /// Bắt đầu tải (không phát) để lúc mở màn có sẵn mẩu đầu.
  void prefetch(String text) {
    if (_key(text).isEmpty) return;
    _bufferFor(text);
  }

  /// Phát [text]. Trả `false` nếu không có mẩu đầu kịp [firstChunkTimeout]
  /// (hết quota, mất mạng…) → người gọi đọc bằng giọng dự phòng.
  Future<bool> play(String text) async {
    if (_key(text).isEmpty) return false;
    final turn = ++_turn;
    _cancel();
    final cancelled = _cancelled = Completer<void>();
    final buffer = _bufferFor(text);
    final int sampleRate;
    try {
      final first = await Future.any<int?>([
        buffer.firstChunk.future.timeout(firstChunkTimeout),
        cancelled.future.then((_) => null),
      ]);
      if (first == null)
        return true; // Bị dừng trong lúc chờ: không đọc dự phòng.
      sampleRate = first;
    } catch (_) {
      return false;
    }
    if (turn != _turn) return true; // Đã bị stop/lượt mới thay thế.

    await _releaseSink();
    final sink = _sinkFactory();
    _sink = sink;
    try {
      await sink.setup(sampleRate);
      // Chống rè: mạng (hotspot/4G) đưa mẩu tới không đều → nếu feed từng mẩu
      // ~80ms ngay khi tới, loa hay cạn dữ liệu (underrun) và lách tách. Gom đủ
      // [prebuffer] mới bắt đầu, sau đó feed theo khối ≥ [minFeedBlock].
      final bytesPerSecond = sampleRate * 2;
      final prebufferBytes =
          (bytesPerSecond * prebuffer.inMilliseconds / 1000).round();
      final minFeedBytes =
          (bytesPerSecond * minFeedBlock.inMilliseconds / 1000).round();
      var fed = 0;
      var started = false;
      StreamSubscription<void>? sub;
      final caughtUp = Completer<void>();
      int pendingBytes() {
        var total = 0;
        for (var i = fed; i < buffer.chunks.length; i++) {
          total += buffer.chunks[i].length;
        }
        return total;
      }

      Future<void> pump() async {
        while (fed < buffer.chunks.length) {
          if (turn != _turn) return;
          final pending = pendingBytes();
          final threshold = started ? minFeedBytes : prebufferBytes;
          if (!buffer.done && pending < threshold) return; // chờ thêm dữ liệu
          final block = BytesBuilder(copy: false);
          while (fed < buffer.chunks.length &&
              (block.length < threshold || buffer.done)) {
            block.add(buffer.chunks[fed++]);
          }
          started = true;
          await sink.feed(block.takeBytes());
        }
        if (buffer.done && !caughtUp.isCompleted) caughtUp.complete();
      }

      var pumping = Future<void>.value();
      sub = buffer.changes.listen((_) => pumping = pumping.then((_) => pump()));
      pumping = pumping.then((_) => pump());
      await Future.any([caughtUp.future, cancelled.future]);
      await sub.cancel();
      if (turn != _turn) return true;
      sink.markEnd();
      await Future.any([sink.drained(), cancelled.future]);
    } finally {
      if (identical(_sink, sink)) await _releaseSink();
    }
    return true;
  }

  Future<void> stop() async {
    _turn++;
    _cancel();
    await _releaseSink();
  }

  void _cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  Future<void> _releaseSink() async {
    final sink = _sink;
    _sink = null;
    if (sink == null) return;
    try {
      await sink.release();
    } catch (_) {}
  }
}

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';
import 'melbel_voice.dart';

/// Ngân sách chung trước khi chuyển sang giọng dự phòng, đủ cho cold start/TLS + chunk đầu.
const ttsStartupBudget = Duration(milliseconds: 3500);

class _LocalBudgetTimeoutException implements Exception {
  const _LocalBudgetTimeoutException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Chỉ tạm nghỉ nguồn đang lỗi với backoff theo số lần lỗi liên tiếp.
/// Dữ liệu đã tải vẫn được dùng bình thường.
class TtsRetryWindow {
  TtsRetryWindow(this.duration, {this.maxDuration});

  final Duration duration;
  final Duration? maxDuration;
  DateTime? _retryAt;
  int _consecutiveFailures = 0;

  bool get paused => _retryAt?.isAfter(DateTime.now()) ?? false;

  void clear() {
    _retryAt = null;
    _consecutiveFailures = 0;
  }

  void recordSuccess() {
    _retryAt = null;
    _consecutiveFailures = 0;
  }

  void record(Object error) {
    if (error is _LocalBudgetTimeoutException) return;
    if (error is DioException && error.type == DioExceptionType.cancel) return;
    if (error is ApiException && error.code == 'REQUEST_CANCELLED') return;
    final status = switch (error) {
      ApiException e => e.statusCode,
      DioException e => e.response?.statusCode,
      _ => null,
    };
    if (status != null && status < 500 && status != 408 && status != 429) {
      return;
    }
    if (error is Exception) {
      if (duration <= Duration.zero) return;
      _consecutiveFailures++;
      final multiplier = 1 << (_consecutiveFailures - 1).clamp(0, 2);
      var wait = duration * multiplier;
      if (maxDuration != null && wait > maxDuration!) {
        wait = maxDuration!;
      }
      _retryAt = DateTime.now().add(wait);
    }
  }
}

/// Nguồn PCM: mở stream Gemini TTS ở Backend (`POST /voice/tts/stream`).
/// Ném lỗi nếu Backend trả JSON lỗi (hết quota, tắt Gemini…) → người gọi đổi giọng dự phòng.
abstract class PcmStreamSource {
  /// [cancelToken] hủy cả lúc đang chờ header (Backend giữ header tới khi có
  /// mẩu audio đầu) → hết giờ chờ không để request chạy tiếp ngầm.
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  });
}

class BackendPcmStreamSource implements PcmStreamSource {
  BackendPcmStreamSource({ApiClient? api}) : _injectedApi = api;

  final ApiClient? _injectedApi;
  ApiClient? _cachedApi;
  ApiSession? _boundSession;

  ApiClient _resolveApi() {
    if (_injectedApi != null) return _injectedApi;
    final current = ApiSession.current;
    if (_cachedApi == null || !identical(_boundSession, current)) {
      _boundSession = current;
      _cachedApi = ApiClient();
    }
    return _cachedApi!;
  }

  // Android đưa thẳng từng byte vào loa PCM. Dù HTTP báo 200 vẫn phải
  // kiểm tra đúng định dạng trước khi phát, tránh đọc trang lỗi thành tiếng rè.
  static int _sampleRate(Headers headers) {
    final media = DioMediaType.parse(headers.value('content-type') ?? '');
    final format = headers.value('x-audio-format')?.trim().toLowerCase();
    final rateHeader = headers.value('x-audio-sample-rate')?.trim();
    final rateParam = media.parameters['rate'];
    final rate = int.tryParse(rateHeader ?? rateParam ?? '24000');
    if (!const {'audio/pcm', 'audio/l16'}
            .contains(media.mimeType.toLowerCase()) ||
        (format != null && format != 'pcm_s16le') ||
        (headers.value('x-audio-channels')?.trim() ?? '1') != '1' ||
        (media.parameters['channels'] ?? '1') != '1' ||
        rate == null ||
        rate < 8000 ||
        rate > 48000 ||
        (rateParam != null && int.tryParse(rateParam) != rate)) {
      throw const FormatException('unsupported_pcm');
    }
    return rate;
  }

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    final api = _resolveApi();
    final response = await api.dio.post<ResponseBody>(
      '/voice/tts/stream',
      data: {'text': text},
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(seconds: 15),
        headers: {'Accept': 'audio/pcm, audio/L16, application/json'},
      ),
    );
    final body = response.data;
    if (body == null) throw StateError('empty_stream');
    try {
      return (chunks: body.stream, sampleRate: _sampleRate(response.headers));
    } catch (_) {
      unawaited(body.stream.listen(null).cancel().catchError((_) {}));
      rethrow;
    }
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
      final active = _active;
      if (active == null) return;
      // Native gửi kèm mã lượt: callback của lượt cũ tới muộn không được kết thúc lượt mới.
      final session = call.arguments;
      if (session is! int || session <= 0 || session != active._session) return;
      if (call.method == 'onDrained') {
        active._completeDrained();
      } else if (call.method == 'onError') {
        active._completeError(StateError('pcm_native_error'));
      }
    });
  }

  static const MethodChannel _channel = MethodChannel('proplan/pcm_player');

  /// Chỉ 1 loa phát tại một thời điểm → callback "onDrained" về đúng sink đang mở.
  static NativePcmSink? _active;

  Completer<void> _drained = Completer<void>()..future.ignore();
  Object? _nativeError;
  int _fed = 0;
  int _session = 0;

  void _completeDrained() {
    if (!_drained.isCompleted) _drained.complete();
  }

  void _completeError(Object error) {
    _nativeError = error;
    if (!_drained.isCompleted) _drained.completeError(error);
  }

  @override
  Future<void> setup(int sampleRate) async {
    _session = 0;
    _active = this;
    _nativeError = null;
    _drained = Completer<void>()..future.ignore();
    _fed = 0;
    final session = await _channel.invokeMethod<Object?>('setup', {
      'sampleRate': sampleRate,
      'speed': kMelbelSpeechSpeed,
    });
    if (session is! int || session <= 0) throw StateError('pcm_setup_failed');
    _session = session;
  }

  @override
  Future<void> feed(Uint8List pcm16le) async {
    if (_nativeError != null) throw _nativeError!;
    if (pcm16le.isEmpty) return;
    _fed += pcm16le.length;
    final ok = await _channel.invokeMethod<bool>('feed', {'bytes': pcm16le});
    if (ok == false) throw StateError('pcm_queue_full');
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
  _PcmBuffer(this.prebuffer, this.retry) {
    // Chỉ tải sẵn (chưa ai phát) mà Backend lỗi → không thành lỗi "unhandled".
    firstChunk.future.ignore();
  }

  final Duration prebuffer;
  final TtsRetryWindow retry;
  Timer? _startupTimer;
  DateTime? _deadline;
  int _received = 0;

  bool get ready =>
      done ||
      (_received > 0 &&
          _received >=
              (sampleRate * 2 * prebuffer.inMilliseconds / 1000).round());

  // Một vài byte chưa đủ phát cũng có thể bị treo. Chỉ chờ đến khi
  // đủ bộ đệm ban đầu hoặc nhận trọn một câu ngắn.
  void limitStartup(Duration wait, {bool recordOutageOnTimeout = true}) {
    if (ready) return;
    final deadline = DateTime.now().add(wait);
    if (_deadline?.isBefore(deadline) == true) return;
    _deadline = deadline;
    _startupTimer?.cancel();
    _startupTimer = Timer(wait, () {
      abort(
        recordOutageOnTimeout
            ? TimeoutException('tts_startup')
            : const _LocalBudgetTimeoutException('tts_startup_budget'),
      );
    });
  }

  final List<Uint8List> chunks = [];
  final StreamController<void> _changes = StreamController<void>.broadcast();
  final Completer<int> firstChunk = Completer<int>();
  final _finished = Completer<void>();
  int sampleRate = 24000;
  bool done = false;
  Object? error;
  Uint8List? _carry;
  StreamSubscription<Uint8List>? _subscription;
  final CancelToken cancelToken = CancelToken();

  /// Bỏ lượt tải (hết giờ chờ mẩu đầu): ngắt kết nối, không tải tiếp vào RAM.
  void abort(Object reason) {
    final sub = _subscription;
    _subscription = null;
    if (sub != null) unawaited(sub.cancel().catchError((_) {}));
    if (!cancelToken.isCancelled) cancelToken.cancel('tts_aborted');
    if (!done) finish(reason);
  }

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
    _received += bytes.length;
    if (ready) _startupTimer?.cancel();
    if (!firstChunk.isCompleted) {
      retry.recordSuccess();
      firstChunk.complete(sampleRate);
    }
    _changes.add(null);
  }

  void finish([Object? failure]) {
    if (done) return;
    done = true;
    _startupTimer?.cancel();
    // Hết luồng mà còn nửa mẫu PCM thì phản hồi đã bị cắt. Không lưu
    // bản cụt vào cache, để tầng sau có thể đọc lại trọn câu.
    if (_carry != null) failure ??= StateError('truncated_pcm');
    if (failure != null) retry.record(failure);
    _finished.complete();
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
    this.firstChunkTimeout = ttsStartupBudget,
    Duration outageCooldown = const Duration(minutes: 5),
    this.chunkTimeout = const Duration(seconds: 12),
    this.maxCachedTexts = 8,
    this.prebuffer = const Duration(milliseconds: 400),
    this.minFeedBlock = const Duration(milliseconds: 200),
  })  : _retry = TtsRetryWindow(
          outageCooldown,
          maxDuration: outageCooldown * 3,
        ),
        _source = source ?? BackendPcmStreamSource(),
        _sinkFactory = sinkFactory ?? NativePcmSink.new;

  final TtsRetryWindow _retry;
  final PcmStreamSource _source;
  final PcmSink Function() _sinkFactory;
  final Duration firstChunkTimeout;

  /// Giới hạn khoảng im giữa hai mẩu, không giới hạn tổng độ dài câu.
  final Duration chunkTimeout;
  final int maxCachedTexts;

  /// Âm thanh gom sẵn trước khi bắt đầu phát (đổi ~0,4s trễ lấy tiếng không rè).
  final Duration prebuffer;

  /// Khối nhỏ nhất mỗi lần feed xuống loa.
  final Duration minFeedBlock;

  /// Câu → buffer (đang tải hoặc đã đủ). Câu đã đủ nghe lại không gọi Backend.
  final LinkedHashMap<String, _PcmBuffer> _buffers = LinkedHashMap();
  PcmSink? _sink;
  _PcmBuffer? _playing;
  int _turn = 0;
  bool _lastFailureWasAfterStart = false;

  /// `true` nếu lượt play gần nhất bị đứt/lỗi SAU khi đã nhận được mẩu đầu.
  bool get lastFailureWasAfterStart => _lastFailureWasAfterStart;

  /// `true` nếu Gemini TTS đang tạm nghỉ do lỗi gần đây.
  bool get isPaused => _retry.paused;

  /// `true` nếu [text] đã có sẵn bộ đệm PCM đủ phát ngay trong RAM.
  bool hasReadyAudio(String text) {
    final buffer = _buffers[_key(text)];
    return buffer != null && buffer.error == null && buffer.ready;
  }

  /// `true` nếu [text] đã nhận mẩu PCM đầu (hoặc đã đủ bộ đệm) trong lượt tải hiện tại.
  bool hasStartedAudio(String text) {
    final buffer = _buffers[_key(text)];
    return buffer != null &&
        buffer.error == null &&
        (buffer.ready || buffer.firstChunk.isCompleted);
  }

  /// Hoàn tất khi lượt phát hiện tại bị dừng → [play] thoát ngay, không treo.
  Completer<void> _cancelled = Completer<void>();

  static String _key(String text) =>
      text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');

  _PcmBuffer? _bufferFor(
    String text, {
    Duration? budget,
  }) {
    final key = _key(text);
    final existing = _buffers.remove(key);
    if (existing != null && existing.error == null) {
      if (budget != null) {
        existing.limitStartup(
          budget,
          recordOutageOnTimeout: budget >= firstChunkTimeout,
        );
      }
      _buffers[key] = existing; // LRU: đưa lên cuối.
      return existing;
    }
    if (_retry.paused || (budget != null && budget <= Duration.zero)) {
      return null;
    }
    final wait = budget != null && budget < firstChunkTimeout
        ? budget
        : firstChunkTimeout;
    final buffer = _PcmBuffer(prebuffer, _retry)
      ..limitStartup(
        wait,
        recordOutageOnTimeout: budget == null || budget >= firstChunkTimeout,
      );
    _buffers[key] = buffer;
    while (_buffers.length > maxCachedTexts) {
      _buffers.remove(_buffers.keys.first);
    }
    unawaited(_download(buffer, key));
    return buffer;
  }

  Future<void> _download(_PcmBuffer buffer, String text) async {
    try {
      final opened = await _source
          .open(text, cancelToken: buffer.cancelToken)
          .timeout(chunkTimeout);
      if (buffer.done) {
        // Đã bị bỏ trong lúc chờ mở → đóng stream vừa nhận, không rò kết nối.
        unawaited(opened.chunks.listen(null).cancel().catchError((_) {}));
        return;
      }
      buffer.sampleRate = opened.sampleRate;
      buffer._subscription = opened.chunks.timeout(chunkTimeout).listen(
            buffer.add,
            onError: (Object error) => buffer.abort(error),
            onDone: () => buffer
                .finish(buffer.chunks.isEmpty ? StateError('no_audio') : null),
            cancelOnError: true,
          );
      // cancel() không gọi onDone, abort cũng phải đánh thức tác vụ tải.
      await buffer._finished.future;
    } catch (error) {
      buffer.abort(error);
    } finally {
      buffer._subscription = null;
      // Lỗi → không giữ trong cache, lần sau tải lại thay vì trúng buffer hỏng.
      if (buffer.error != null && identical(_buffers[_key(text)], buffer)) {
        _buffers.remove(_key(text));
      }
    }
  }

  /// Bắt đầu tải (không phát) để lúc mở màn có sẵn mẩu đầu.
  bool prefetch(String text) =>
      _key(text).isNotEmpty && _bufferFor(text) != null;

  /// Xóa cache stream và bộ đếm tạm nghỉ khi đổi phiên đăng nhập.
  Future<void> resetSession() async {
    await stop();
    for (final buffer in _buffers.values.toList()) {
      buffer.abort(const _LocalBudgetTimeoutException('session_reset'));
    }
    _buffers.clear();
    _retry.clear();
  }

  /// Phát [text]. Trả `false` nếu không có mẩu đầu kịp [firstChunkTimeout]
  /// (hết quota, mất mạng…) hoặc stream đứt giữa câu → người gọi đọc lại
  /// bằng giọng dự phòng thay vì để câu bị cụt.
  Future<bool> play(String text, {Duration? startupBudget}) async {
    if (_key(text).isEmpty) return false;
    final turn = ++_turn;
    _lastFailureWasAfterStart = false;
    _cancel();
    final cancelled = _cancelled = Completer<void>();
    final budget = startupBudget != null && startupBudget < firstChunkTimeout
        ? startupBudget
        : firstChunkTimeout;
    final elapsed = Stopwatch()..start();
    final buffer = _playing = _bufferFor(text, budget: budget);
    if (buffer == null) return false;
    final int sampleRate;
    try {
      final first = await Future.any<int?>([
        buffer.firstChunk.future,
        cancelled.future.then((_) => null),
      ]);
      if (first == null) {
        return true; // Bị dừng trong lúc chờ: không đọc dự phòng.
      }
      sampleRate = first;
    } catch (error) {
      // Hết giờ chờ: ngắt tải + bỏ khỏi cache để lần nghe lại không trúng buffer treo.
      buffer.abort(error);
      final key = _key(text);
      if (identical(_buffers[key], buffer)) _buffers.remove(key);
      return turn != _turn;
    }
    if (turn != _turn) return true; // Đã bị stop/lượt mới thay thế.

    await _releaseSink();
    if (turn != _turn) return true; // Bị stop trong lúc nhả loa cũ.
    final sink = _sinkFactory();
    _sink = sink;
    var started = false;
    try {
      await Future.any([
        sink.setup(sampleRate).timeout(budget - elapsed.elapsed),
        cancelled.future,
      ]);
      if (turn != _turn) return true; // Bị stop trong lúc mở loa.
      // Chống rè: mạng (hotspot/4G) đưa mẩu tới không đều → nếu feed từng mẩu
      // ~80ms ngay khi tới, loa hay cạn dữ liệu (underrun) và lách tách. Gom đủ
      // [prebuffer] mới bắt đầu, sau đó feed theo khối ≥ [minFeedBlock] và ≤ 0,5s.
      final bytesPerSecond = sampleRate * 2;
      final prebufferBytes =
          (bytesPerSecond * prebuffer.inMilliseconds / 1000).round();
      final minFeedBytes =
          (bytesPerSecond * minFeedBlock.inMilliseconds / 1000).round();
      final maxFeedBytes =
          ((bytesPerSecond ~/ 2) & ~1).clamp(2048, bytesPerSecond);
      var fed = 0;
      var fedChunkOffset = 0;
      StreamSubscription<void>? sub;
      final caughtUp = Completer<void>();
      int pendingBytes() {
        var total = 0;
        for (var i = fed; i < buffer.chunks.length; i++) {
          total += i == fed
              ? buffer.chunks[i].length - fedChunkOffset
              : buffer.chunks[i].length;
        }
        return total;
      }

      Future<void> pump() async {
        while (fed < buffer.chunks.length) {
          if (turn != _turn || caughtUp.isCompleted) return;
          if (buffer.error != null) {
            caughtUp.completeError(buffer.error!);
            return;
          }
          final pending = pendingBytes();
          final threshold = started ? minFeedBytes : prebufferBytes;
          if (!buffer.done && pending < threshold) return; // chờ thêm dữ liệu
          final block = BytesBuilder(copy: false);
          while (fed < buffer.chunks.length &&
              block.length < maxFeedBytes &&
              (block.isEmpty || block.length < threshold || buffer.done)) {
            final current = buffer.chunks[fed];
            final remainingInChunk = current.length - fedChunkOffset;
            final space = maxFeedBytes - block.length;
            final take =
                remainingInChunk <= space ? remainingInChunk : (space & ~1);
            if (take <= 0) break;
            if (fedChunkOffset == 0 && take == current.length) {
              block.add(current);
            } else {
              block.add(
                Uint8List.sublistView(
                    current, fedChunkOffset, fedChunkOffset + take),
              );
            }
            fedChunkOffset += take;
            if (fedChunkOffset >= current.length) {
              fed++;
              fedChunkOffset = 0;
            }
          }
          if (block.isEmpty) break;
          final wait = started ? chunkTimeout : budget - elapsed.elapsed;
          await sink.feed(block.takeBytes()).timeout(wait);
          started = true;
        }
        if (buffer.error != null) {
          if (!caughtUp.isCompleted) caughtUp.completeError(buffer.error!);
          return;
        }
        if (buffer.done && !caughtUp.isCompleted) caughtUp.complete();
      }

      // feed() lỗi → báo lên caughtUp thay vì để chuỗi pump chết lặng và play() treo.
      Future<void> safePump() => pump().catchError((Object error) {
            if (!caughtUp.isCompleted) caughtUp.completeError(error);
          });
      var pumping = Future<void>.value();
      sub = buffer.changes
          .listen((_) => pumping = pumping.then((_) => safePump()));
      pumping = pumping.then((_) => safePump());
      try {
        await Future.any([caughtUp.future, cancelled.future]);
      } catch (_) {
        await sub.cancel();
        if (turn == _turn) _lastFailureWasAfterStart = started;
        return turn != _turn;
      }
      await sub.cancel();
      if (turn != _turn) return true;
      sink.markEnd();
      final bytes = buffer.chunks.fold<int>(0, (n, block) => n + block.length);
      final duration = Duration(seconds: (bytes / bytesPerSecond).ceil());
      await Future.any([
        sink.drained().timeout(duration + chunkTimeout),
        cancelled.future,
      ]);
    } catch (_) {
      if (turn != _turn) return true;
      _lastFailureWasAfterStart = started;
      return false; // Loa native lỗi → giọng dự phòng.
    } finally {
      if (identical(_sink, sink)) await _releaseSink();
    }
    // Đứt giữa câu: phần đã phát là cụt → đọc lại trọn câu bằng giọng dự phòng.
    final ok = buffer.error == null;
    if (!ok) _lastFailureWasAfterStart = started;
    return ok;
  }

  Future<void> stop() async {
    _turn++;
    _cancel();
    await _releaseSink();
  }

  void _cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    final buffer = _playing;
    _playing = null;
    if (buffer != null && !buffer.ready) {
      buffer.abort(StateError('stopped'));
    }
  }

  Future<void> _releaseSink() async {
    final sink = _sink;
    _sink = null;
    if (sink == null) return;
    try {
      await sink.release().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }
}

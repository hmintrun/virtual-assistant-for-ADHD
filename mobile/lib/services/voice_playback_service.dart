// Giọng Melbel DÙNG CHUNG cho cả app: UF2 đọc kế hoạch, UF5 Voice Check-in,
// màn hỏi lịch bằng giọng và các câu nhắc ngắn (MOB-05, W4-10).
//
// Tầng 0: Gemini TTS stream giọng Sulafat (`POST /voice/tts/stream`, Android) —
//          giọng chính, phát sau ~1–2s. Không có mẩu đầu kịp → xuống tầng 1.
// Tầng 1: Backend Edge-TTS (`POST /voice/tts`, `POST /voice/uf5-checkin-prompt`).
// Tầng 2: `flutter_tts` trên máy khi Backend trả 503/504, chậm quá mốc hedge,
//          mất mạng, hoặc trả `fallback_to_device_tts = true`.
// Tầng 3: Chỉ hiện chữ khi máy không có giọng đọc tiếng Việt.
//
// Cả 3 giọng đọc cùng nhịp [kMelbelSpeechSpeed] (Gemini chỉnh ở loa native,
// Edge chỉnh `rate` ở Backend, flutter_tts chỉnh `setSpeechRate`).
//
// Tối ưu thời gian (đo 23/11: Edge-TTS ~0,6s/câu nhưng có đợt chậm 4–10s khi bị gọi dồn dập):
// - Cache audio trên máy theo (giọng, câu) → câu đã nghe phát ngay, cả khi offline.
// - [VoicePlaybackService.prefetchCheckInPrompt] / [VoicePlaybackService.prefetchText]:
//   tải sẵn trong lúc phiên đang chạy → lúc hỏi Check-in phát tức thì.
// - Hedge: Backend chậm hơn [VoicePlaybackService.backendTimeout] thì đọc bằng máy
//   ngay, nhưng request vẫn chạy tiếp để lưu cache cho lần sau.
// - Request trùng (prefetch + speak cùng câu) dùng chung 1 lần gọi mạng.
//
// Quy tắc: TTS và mic không bao giờ chạy chồng nhau — gọi [VoicePlaybackService.stop]
// trước khi mở mic; audio về muộn sau khi đã stop sẽ bị bỏ, không phát.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';

import 'melbel_voice.dart';
import 'streaming_tts_service.dart';

import '../core/api_client.dart';
import '../core/api_session.dart';

/// Nguồn thực sự đã đọc câu.
enum VoicePlaybackSource {
  /// Edge-TTS từ Backend (trực tiếp hoặc từ cache trên máy).
  backend,

  /// flutter_tts trên máy.
  device,

  /// Không đọc được (máy thiếu giọng vi-VN) → UI chỉ hiện chữ.
  textOnly,

  /// Bị hủy giữa chừng (người dùng bấm mic / rời màn hình).
  cancelled,
}

class VoicePlaybackResult {
  const VoicePlaybackResult(
    this.source, {
    required this.text,
    this.reason,
    this.fromCache = false,
  });

  final VoicePlaybackSource source;

  /// Câu đã (hoặc lẽ ra đã) được đọc — UI luôn hiện chữ này song song.
  final String text;

  /// Lý do rơi xuống tầng dưới (để log), vd. `TTS_UNAVAILABLE`, `timeout`.
  final String? reason;

  /// true → audio lấy từ cache trên máy, không chờ mạng.
  final bool fromCache;

  bool get spoke =>
      source == VoicePlaybackSource.backend ||
      source == VoicePlaybackSource.device;
}

/// Kết quả câu hỏi Check-in UF5: nội dung câu hỏi từ Backend + cách đã đọc.
class CheckInPromptPlayback {
  const CheckInPromptPlayback({required this.prompt, required this.playback});

  /// Nguyên văn `data.prompt` của Backend (prompt_text, chip...). Rỗng nếu
  /// Backend lỗi/chậm và đã dùng câu dự phòng của UI.
  final Map<String, dynamic> prompt;
  final VoicePlaybackResult playback;

  String get promptText => playback.text;
}

/// Phát audio bytes (mặc định: audioplayers). Tách interface để test.
abstract class VoiceAudioSink {
  /// Hoàn thành khi phát xong HOẶC khi [stop] được gọi.
  Future<void> playBytes(Uint8List bytes, {String? mimeType});
  Future<void> stop();
}

/// Đọc chữ bằng giọng trên máy (mặc định: flutter_tts). Tách interface để test.
abstract class DeviceSpeaker {
  /// Trả về false nếu máy không có giọng `vi-VN` (khi đó không đọc gì).
  Future<bool> speak(String text);
  Future<void> stop();
}

/// Gọi Backend, trả `data` của envelope. Mặc định dùng [ApiClient.postData].
typedef VoicePost = Future<Map<String, dynamic>> Function(
  String path,
  Map<String, dynamic> body,
);

/// Audio đã tổng hợp, lưu lại để phát lại không cần mạng.
class CachedTtsAudio {
  const CachedTtsAudio(this.bytes, this.mimeType);
  final Uint8List bytes;
  final String? mimeType;
}

/// Kho audio TTS theo khóa (giọng + câu). Tách interface để test.
abstract class TtsAudioCache {
  Future<CachedTtsAudio?> get(String key);
  Future<void> put(String key, CachedTtsAudio audio);
}

/// Cache trong RAM, LRU. Dùng cho test và làm lớp nhanh phía trước cache file.
class MemoryTtsAudioCache implements TtsAudioCache {
  MemoryTtsAudioCache({this.maxEntries = 32});
  final int maxEntries;
  final LinkedHashMap<String, CachedTtsAudio> _items = LinkedHashMap();

  @override
  Future<CachedTtsAudio?> get(String key) async {
    final hit = _items.remove(key);
    if (hit != null) _items[key] = hit; // đưa lên cuối (mới dùng)
    return hit;
  }

  @override
  Future<void> put(String key, CachedTtsAudio audio) async {
    _items.remove(key);
    _items[key] = audio;
    while (_items.length > maxEntries) {
      _items.remove(_items.keys.first);
    }
  }
}

/// Cache trong thư mục cache của app (Android tự dọn khi thiếu bộ nhớ) +
/// lớp RAM phía trước. Giữ tối đa [maxFiles] file và [maxTotalBytes] bytes,
/// tự dọn file rỗng hoặc cũ hơn [maxAge].
class FileTtsAudioCache implements TtsAudioCache {
  FileTtsAudioCache({
    this.maxFiles = 80,
    this.maxTotalBytes = defaultMaxTotalBytes,
    Future<Directory> Function()? dir,
  }) : _dirProvider = dir ?? _defaultDir;

  static const int defaultMaxTotalBytes = 8 * 1024 * 1024;

  final int maxFiles;
  final int maxTotalBytes;
  final Future<Directory> Function() _dirProvider;
  final MemoryTtsAudioCache _memory = MemoryTtsAudioCache(maxEntries: 16);
  Directory? _dir;

  static Future<Directory> _defaultDir() async =>
      Directory('${(await getApplicationCacheDirectory()).path}/tts_audio');

  static const Map<String, String> _extOf = {
    'audio/mpeg': 'mp3',
    'audio/mp3': 'mp3',
    'audio/wav': 'wav',
  };

  /// Dọn file cache rỗng, quá hạn [maxAge], hoặc vượt ngưỡng [maxFiles] / [maxTotalBytes].
  static Future<int> pruneCache({
    int maxFiles = 80,
    int maxTotalBytes = defaultMaxTotalBytes,
    Duration maxAge = const Duration(days: 14),
    Directory? directoryOverride,
    DateTime? nowOverride,
  }) async {
    if (kIsWeb && directoryOverride == null) return 0;
    try {
      final dir = directoryOverride ?? await _defaultDir();
      if (!await dir.exists()) return 0;
      return await _pruneDirectory(
        dir,
        maxFiles: maxFiles,
        maxTotalBytes: maxTotalBytes,
        maxAge: maxAge,
        now: nowOverride ?? DateTime.now(),
      );
    } catch (_) {
      return 0;
    }
  }

  static Future<int> _pruneDirectory(
    Directory dir, {
    required int maxFiles,
    required int maxTotalBytes,
    Duration? maxAge,
    DateTime? now,
  }) async {
    var deleted = 0;
    final cutoff =
        maxAge != null ? (now ?? DateTime.now()).subtract(maxAge) : null;
    final kept = <({File file, DateTime modified, int size})>[];

    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      try {
        final stat = await entity.stat();
        if (stat.size == 0 ||
            (cutoff != null && stat.modified.isBefore(cutoff))) {
          await entity.delete();
          deleted++;
          continue;
        }
        kept.add((file: entity, modified: stat.modified, size: stat.size));
      } catch (_) {
        // Bỏ qua file lỗi truy cập để không làm gián đoạn phát audio.
      }
    }

    var totalBytes = kept.fold<int>(0, (sum, entry) => sum + entry.size);
    if (kept.length <= maxFiles && totalBytes <= maxTotalBytes) {
      return deleted;
    }

    kept.sort((a, b) => a.modified.compareTo(b.modified));
    var remainingCount = kept.length;
    for (final entry in kept) {
      if (remainingCount <= maxFiles && totalBytes <= maxTotalBytes) break;
      try {
        await entry.file.delete();
        deleted++;
        remainingCount--;
        totalBytes -= entry.size;
      } catch (_) {
        // Bỏ qua lỗi xóa file đơn lẻ.
      }
    }
    return deleted;
  }

  Future<Directory> _ensureDir() async {
    final dir = _dir ??= await _dirProvider();
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  @override
  Future<CachedTtsAudio?> get(String key) async {
    final mem = await _memory.get(key);
    if (mem != null) return mem;
    try {
      final dir = await _ensureDir();
      for (final (ext, mime) in const [
        ('mp3', 'audio/mpeg'),
        ('wav', 'audio/wav')
      ]) {
        final file = File('${dir.path}/$key.$ext');
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          if (bytes.isEmpty) {
            await file.delete().catchError((_) => file);
            continue;
          }
          final audio = CachedTtsAudio(bytes, mime);
          await _memory.put(key, audio);
          return audio;
        }
      }
    } catch (_) {
      // Lỗi đọc đĩa = coi như chưa có cache.
    }
    return null;
  }

  @override
  Future<void> put(String key, CachedTtsAudio audio) async {
    await _memory.put(key, audio);
    final ext = _extOf[audio.mimeType];
    if (ext == null || audio.bytes.isEmpty) return;
    File? tempFile;
    try {
      final dir = await _ensureDir();
      final target = File('${dir.path}/$key.$ext');
      final stamp = DateTime.now().microsecondsSinceEpoch;
      tempFile = File('${dir.path}/.$key.$stamp.tmp');
      await tempFile.writeAsBytes(audio.bytes, flush: true);
      if (await target.exists()) {
        await target.delete();
      }
      await tempFile.rename(target.path);
      tempFile = null;
      await _pruneDirectory(
        dir,
        maxFiles: maxFiles,
        maxTotalBytes: maxTotalBytes,
      );
    } catch (_) {
      if (tempFile != null) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } catch (_) {}
      }
      // Ghi đĩa lỗi không ảnh hưởng việc phát.
    }
  }
}

class VoicePlaybackService {
  VoicePlaybackService({
    ApiClient? api,
    VoicePost? post,
    VoiceAudioSink? audioSink,
    DeviceSpeaker? deviceSpeaker,
    TtsAudioCache? cache,
    StreamingTtsPlayer? streaming,
    this.backendTimeout = ttsStartupBudget,
    this.geminiHedgeDelay = const Duration(milliseconds: 900),
    Duration outageCooldown = const Duration(seconds: 45),
    this.promptCacheTtl = const Duration(minutes: 30),
  })  : _retry = TtsRetryWindow(
          outageCooldown,
          maxDuration: outageCooldown * 4,
        ),
        _streaming = streaming ?? MelbelVoice.sharedStreaming,
        _post = post ?? _buildDefaultPost(api),
        _ownsSink = audioSink == null,
        _sink = audioSink ?? AudioPlayersSink(),
        _device = deviceSpeaker ?? FlutterTtsSpeaker(),
        _cache = cache ?? FileTtsAudioCache();

  static VoicePost _buildDefaultPost(ApiClient? injectedApi) {
    ApiClient? cached;
    ApiSession? boundSession;
    return (path, body) {
      if (injectedApi != null) {
        return injectedApi.postData(path, data: body, idempotent: false);
      }
      final current = ApiSession.current;
      if (cached == null || !identical(boundSession, current)) {
        boundSession = current;
        cached = ApiClient();
      }
      return cached!.postData(path, data: body, idempotent: false);
    };
  }

  /// Tổng thời gian chờ giọng mạng của một lượt, kể cả khi đổi nhà cung cấp.
  final Duration backendTimeout;

  /// Độ trễ trước khi gọi song song Edge-TTS làm phương án dự phòng cho Gemini.
  final Duration geminiHedgeDelay;
  final TtsRetryWindow _retry;

  // Đọc đĩa cũng tính vào thời gian chờ. Không báo sự cố mạng khi cache
  // cục bộ chậm hoặc hỏng. Cache RAM vẫn có thể trả về ngay ở sát hạn.
  Completer<CachedTtsAudio?>? _pendingCacheRead;

  Future<CachedTtsAudio?> _readForPlayback(
    String key,
    Duration budget,
  ) async {
    final interrupted = _pendingCacheRead = Completer<CachedTtsAudio?>();
    try {
      return await Future.any([
        _cache.get(key),
        interrupted.future,
      ]).timeout(budget);
    } catch (_) {
      return null;
    } finally {
      if (identical(_pendingCacheRead, interrupted)) _pendingCacheRead = null;
    }
  }

  void _cancelCacheRead() {
    _pendingCacheRead?.complete(null);
    _pendingCacheRead = null;
  }

  // UF5, Gemini và Edge dùng chung thời gian chờ. Không giới hạn độ dài phát.
  Future<T> _waitForBackend<T>(Future<T> request, Duration remaining) async {
    try {
      return await request.timeout(remaining);
    } catch (error) {
      _retry.record(error);
      rethrow;
    }
  }

  /// Câu hỏi Check-in tải sẵn còn dùng được trong khoảng này.
  final Duration promptCacheTtl;

  /// Giọng mặc định của Backend (`vi-VN-HoaiMyNeural`) — dùng làm khóa cache.
  static const String defaultVoiceKey = 'default';

  /// Giọng chính Gemini (null trên web/iOS/test → bắt đầu từ Edge-TTS).
  final StreamingTtsPlayer? _streaming;
  final VoicePost _post;
  final bool _ownsSink;
  final VoiceAudioSink _sink;
  final DeviceSpeaker _device;
  final TtsAudioCache _cache;

  final Map<String, Future<CachedTtsAudio?>> _ttsInFlight = {};
  final Map<String, Future<_PromptEntry?>> _promptInFlight = {};
  final Map<String, _PromptEntry> _promptCache = {};

  /// Tăng mỗi lần speak/stop: audio về muộn của lượt cũ sẽ bị bỏ.
  int _generation = 0;
  bool _speaking = false;
  bool _disposed = false;

  bool get isSpeaking => _speaking;

  /// Gộp khoảng trắng giống Backend (`" ".join(text.split())`) để khóa cache khớp.
  static String normalizeText(String text) =>
      text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');

  /// Khóa cache ổn định giữa các lần mở app (FNV-1a 64-bit, không cần thư viện).
  static String cacheKey(String text, {String? voice}) {
    final input = utf8.encode('v2|${voice ?? defaultVoiceKey}|$text');
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    final mask = (BigInt.one << 64) - BigInt.one;
    for (final byte in input) {
      hash = ((hash ^ BigInt.from(byte)) * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  // ---------------------------------------------------------------------------
  // Đọc câu bất kỳ
  // ---------------------------------------------------------------------------

  /// Đọc một câu tiếng Việt bất kỳ (nhắc UF3, lời giải thích UF6...).
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async {
    final cleaned = normalizeText(text);
    if (_disposed || isAnyRecording) return _cancelled(cleaned);
    if (cleaned.isEmpty) {
      return const VoicePlaybackResult(
        VoicePlaybackSource.textOnly,
        text: '',
        reason: 'empty_text',
      );
    }
    final generation = await _beginTurn();
    try {
      final preCached = await _probePreCache(
        generation,
        cleaned,
        voice: voice,
        fromCache: true,
      );
      if (preCached != null) return preCached;
      if (generation != _generation) return _cancelled(cleaned);
      final streamed = await _speakGeminiOrHedgedEdge(
        generation,
        cleaned,
        backendTimeout,
        voice: voice,
      );
      if (streamed != null) return streamed;
      if (generation != _generation) return _cancelled(cleaned);
      final cached = await _readForPlayback(
        cacheKey(cleaned, voice: voice),
        backendTimeout,
      );
      if (generation != _generation) return _cancelled(cleaned);
      if (cached != null) {
        return await _playAudio(generation, cleaned, cached, fromCache: true);
      }
      if (_retry.paused) {
        return await _speakOnDevice(generation, cleaned, reason: 'cooldown');
      }
      final audio = await _waitForBackend(
        _fetchTts(cleaned, voice: voice),
        backendTimeout,
      );
      if (generation != _generation) return _cancelled(cleaned);
      if (audio == null) {
        return await _speakOnDevice(generation, cleaned, reason: 'empty_audio');
      }
      return await _playAudio(generation, cleaned, audio);
    } catch (error) {
      if (generation != _generation) return _cancelled(cleaned);
      return await _speakOnDevice(generation, cleaned,
          reason: _reasonOf(error));
    } finally {
      if (generation == _generation) _speaking = false;
    }
  }

  /// Tải sẵn audio của [text] vào cache (không phát). Trả về true nếu có audio.
  Future<bool> prefetchText(String text, {String? voice}) async {
    final cleaned = normalizeText(text);
    if (_disposed || cleaned.isEmpty) return false;
    final key = cacheKey(cleaned, voice: voice);
    if (await _cache.get(key) != null) return true;
    final streaming = _streaming;
    if (streaming != null) {
      if (streaming.hasReadyAudio(cleaned) || streaming.prefetch(cleaned)) {
        return true;
      }
    }
    try {
      if (_retry.paused) return false;
      return await _waitForBackend(
            _fetchTts(cleaned, voice: voice),
            backendTimeout,
          ) !=
          null;
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Check-in UF5
  // ---------------------------------------------------------------------------

  /// Tải sẵn câu hỏi Check-in + audio (gọi khi phiên đang chạy, vd. lúc
  /// Start hoặc còn ~1 phút) để lúc hết giờ [speakCheckInPrompt] phát tức thì.
  /// Không phát gì, không ảnh hưởng timer/DND. Trả về true nếu đã sẵn sàng.
  Future<bool> prefetchCheckInPrompt({
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async {
    if (_disposed) return false;
    final body = _checkInBody(
      kind: kind,
      isFinalSessionOfStep: isFinalSessionOfStep,
      expectedOutput: expectedOutput,
      sessionOutcome: sessionOutcome,
      voice: voice,
      // Có Gemini stream → không bắt Backend tổng hợp Edge kèm câu hỏi (tránh
      // chạm backendTimeout). Gemini lỗi thì mới gọi Edge riêng bên dưới.
      includeAudio: _streaming == null,
    );
    try {
      final entry = await _waitForBackend(_fetchPrompt(body), backendTimeout);
      if (entry == null) return false;
      if (entry.deviceOnly) return true;
      return await _cache.get(cacheKey(entry.text, voice: voice)) != null ||
          await prefetchText(entry.text, voice: voice);
    } catch (_) {
      return false;
    }
  }

  /// Lấy câu hỏi Check-in UF5 và đọc nó (ưu tiên bản đã tải sẵn).
  ///
  /// [fallbackText]: câu hỏi mặc định của UI, dùng khi Backend không trả được
  /// câu hỏi kịp mốc hedge (mất mạng/chậm). Khi đó đọc bằng giọng trên máy.
  Future<CheckInPromptPlayback> speakCheckInPrompt({
    required String fallbackText,
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async {
    final body = _checkInBody(
      kind: kind,
      isFinalSessionOfStep: isFinalSessionOfStep,
      expectedOutput: expectedOutput,
      sessionOutcome: sessionOutcome,
      voice: voice,
      // Có Gemini stream → không bắt Backend tổng hợp Edge kèm câu hỏi (tránh
      // chạm backendTimeout). Gemini lỗi thì mới gọi Edge riêng bên dưới.
      includeAudio: _streaming == null,
    );
    final fallback = normalizeText(fallbackText);
    if (_disposed || isAnyRecording) {
      return CheckInPromptPlayback(
        prompt: const {},
        playback: _cancelled(fallback),
      );
    }
    final generation = await _beginTurn();
    try {
      if (generation != _generation) {
        return CheckInPromptPlayback(
          prompt: const {},
          playback: _cancelled(fallback),
        );
      }
      final entry = await _waitForBackend(_fetchPrompt(body), backendTimeout);
      if (generation != _generation) {
        return CheckInPromptPlayback(
          prompt: entry?.prompt ?? const {},
          playback: _cancelled(entry?.text ?? fallback),
        );
      }
      if (entry == null) {
        return CheckInPromptPlayback(
          prompt: const {},
          playback: await _speakOnDevice(generation, fallback,
              reason: _retry.paused ? 'cooldown' : 'empty_prompt'),
        );
      }
      if (entry.deviceOnly) {
        return CheckInPromptPlayback(
          prompt: entry.prompt,
          playback: await _speakOnDevice(
            generation,
            entry.text,
            reason: 'fallback_to_device_tts',
          ),
        );
      }
      final preCached = await _probePreCache(
        generation,
        entry.text,
        voice: voice,
        fromCache: entry.wasPrefetched,
      );
      if (preCached != null) {
        return CheckInPromptPlayback(prompt: entry.prompt, playback: preCached);
      }
      if (generation != _generation) {
        return CheckInPromptPlayback(
          prompt: entry.prompt,
          playback: _cancelled(entry.text),
        );
      }
      final streamed = await _speakGeminiOrHedgedEdge(
        generation,
        entry.text,
        backendTimeout,
        voice: voice,
      );
      if (streamed != null) {
        return CheckInPromptPlayback(prompt: entry.prompt, playback: streamed);
      }
      if (generation != _generation) {
        return CheckInPromptPlayback(
          prompt: entry.prompt,
          playback: _cancelled(entry.text),
        );
      }
      var cached = await _readForPlayback(
        cacheKey(entry.text, voice: voice),
        backendTimeout,
      );
      if (cached == null &&
          _streaming != null &&
          generation == _generation &&
          !_retry.paused) {
        try {
          cached = await _waitForBackend(
            _fetchTts(entry.text, voice: voice),
            backendTimeout,
          );
        } catch (_) {}
      }
      if (generation != _generation) {
        return CheckInPromptPlayback(
          prompt: entry.prompt,
          playback: _cancelled(entry.text),
        );
      }
      final playback = cached != null
          ? await _playAudio(
              generation,
              entry.text,
              cached,
              fromCache: entry.wasPrefetched,
            )
          : await _speakOnDevice(generation, entry.text, reason: 'empty_audio');
      return CheckInPromptPlayback(prompt: entry.prompt, playback: playback);
    } catch (error) {
      final playback = generation != _generation
          ? _cancelled(fallback)
          : await _speakOnDevice(generation, fallback,
              reason: _reasonOf(error));
      return CheckInPromptPlayback(prompt: const {}, playback: playback);
    } finally {
      if (generation == _generation) _speaking = false;
    }
  }

  /// Dừng mọi giọng đọc. BẮT BUỘC gọi trước khi mở mic (không đè nhau).
  Future<void> stop() async {
    _generation++;
    _cancelCacheRead();
    _speaking = false;
    // Màn cũ bị hủy sau khi chuyển trang không được ngắt loa của màn mới.
    if (!identical(_active, this)) return;
    _active = null;
    await _stopOutputs();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
    if (_ownsSink && _sink is AudioPlayersSink) {
      await _sink.dispose();
    }
  }

  // ---------------------------------------------------------------------------

  /// Bắt đầu lượt đọc mới: đặt trạng thái ĐỒNG BỘ (UI thấy isSpeaking ngay),
  /// rồi mới dừng câu cũ → câu mới thay câu cũ, không phát chồng.
  Future<int> _beginTurn() async {
    final generation = ++_generation;
    _cancelCacheRead();
    _speaking = true;
    // Cả app chỉ 1 giọng Melbel tại một thời điểm: màn khác đang đọc thì dừng.
    final previous = _active;
    // stop() gỡ quyền phát đồng bộ, trước lần await đầu tiên.
    final stopping =
        previous != null && !identical(previous, this) ? previous.stop() : null;
    _active = this;
    await Future.wait([
      if (stopping != null) stopping,
      if (onStopExternalSounds != null) _stopExternalSounds(),
    ]);
    if (generation == _generation) await _stopOutputs();
    return generation;
  }

  static VoicePlaybackService? _active;
  static int _activeRecordingCount = 0;
  static Future<void> Function()? onStopExternalSounds;
  static bool Function()? isExternalSoundPlaying;

  static bool get isAnySpeaking => _active?.isSpeaking == true;
  static bool get hasAudibleOutput =>
      isAnySpeaking || isExternalSoundPlaying?.call() == true;
  static bool get isAnyRecording => _activeRecordingCount > 0;

  static void beginRecordingActivity() {
    _activeRecordingCount++;
    // Có thể vừa mở một lượt đọc tự động trong khi đang xin quyền mic.
    // Thu hồi ngay lượt đó, kể cả khi audio vẫn đang trên đường về.
    if (hasAudibleOutput) unawaited(stopAny());
  }

  static void endRecordingActivity() {
    if (_activeRecordingCount > 0) _activeRecordingCount--;
  }

  static Future<void> _stopExternalSounds() async {
    try {
      await onStopExternalSounds?.call().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  static Future<void> stopAny() async {
    // Dừng đúng lượt tại thời điểm chạm, không đợi âm báo xong mới tra _active.
    await Future.wait([
      if (_active != null) _active!.stop(),
      if (onStopExternalSounds != null) _stopExternalSounds(),
    ]);
  }

  Completer<bool>? _deviceStop;

  Future<void> _stopOutputs() async {
    // Một số máy không báo hoàn tất speak() khi người dùng bấm Dừng.
    final pending = _deviceStop;
    _deviceStop = null;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    await Future.wait([
      _sink.stop().catchError((_) {}),
      _device.stop().catchError((_) {}),
      if (_streaming != null) _streaming.stop().catchError((_) {}),
    ]).timeout(const Duration(seconds: 2), onTimeout: () => <void>[]);
  }

  Future<VoicePlaybackResult?> _probePreCache(
    int generation,
    String text, {
    String? voice,
    required bool fromCache,
  }) async {
    final streaming = _streaming;
    if (streaming != null && streaming.hasReadyAudio(text)) {
      return null;
    }
    final probeBudget = backendTimeout < const Duration(milliseconds: 250)
        ? backendTimeout
        : const Duration(milliseconds: 250);
    final preCached = await _readForPlayback(
      cacheKey(text, voice: voice),
      probeBudget,
    );
    if (generation != _generation) return _cancelled(text);
    if (preCached == null) return null;
    return await _playAudio(generation, text, preCached, fromCache: fromCache);
  }

  /// Thử Gemini TTS; nếu quá [geminiHedgeDelay] chưa có mẩu đầu thì gọi song song
  /// Edge-TTS để bên nào về trước phát bên đó, tránh im lặng kéo dài.
  Future<VoicePlaybackResult?> _speakGeminiOrHedgedEdge(
    int generation,
    String text,
    Duration timeout, {
    String? voice,
  }) async {
    if (generation != _generation) return _cancelled(text);
    final streaming = _streaming;
    if (streaming == null || text.isEmpty || streaming.isPaused) return null;
    if (streaming.hasReadyAudio(text)) {
      return await _speakGemini(generation, text, timeout);
    }
    final geminiFuture = _speakGemini(generation, text, timeout);
    if (_retry.paused || geminiHedgeDelay >= timeout) {
      return await geminiFuture;
    }
    final race = Completer<Object?>();
    var settled = false;
    unawaited(geminiFuture.then((res) {
      if (!settled) {
        settled = true;
        race.complete(_GeminiOutcome(res));
      }
    }, onError: (Object error, StackTrace stack) {
      if (!settled) {
        settled = true;
        race.complete(const _GeminiOutcome(null));
      }
    }));
    final hedgeTimer = Timer(geminiHedgeDelay, () {
      if (settled ||
          generation != _generation ||
          _disposed ||
          _retry.paused ||
          streaming.hasStartedAudio(text)) {
        return;
      }
      unawaited(() async {
        try {
          final audio = await _fetchTts(text, voice: voice);
          if (!settled && audio != null) {
            settled = true;
            race.complete(_EdgeOutcome(audio));
          }
        } catch (error) {
          _retry.record(error);
        }
      }());
    });
    try {
      final winner = await race.future;
      hedgeTimer.cancel();
      if (winner is _EdgeOutcome) {
        if (generation != _generation) return _cancelled(text);
        if (!streaming.hasStartedAudio(text)) {
          await streaming.stop().catchError((_) {});
          unawaited(geminiFuture.catchError((_) => null));
          if (generation != _generation) return _cancelled(text);
          return await _playAudio(generation, text, winner.audio);
        }
        return await geminiFuture;
      }
      return (winner as _GeminiOutcome).result;
    } finally {
      hedgeTimer.cancel();
    }
  }

  /// Đọc bằng Gemini (giọng chính). null → Gemini không kịp/không có, người gọi
  /// rơi xuống Edge-TTS → giọng máy.
  Future<VoicePlaybackResult?> _speakGemini(
    int generation,
    String text,
    Duration remaining,
  ) async {
    if (generation != _generation) return _cancelled(text);
    final streaming = _streaming;
    if (streaming == null || text.isEmpty) return null;
    bool played;
    try {
      played = await streaming.play(text, startupBudget: remaining);
    } catch (_) {
      played = false;
    }
    if (generation != _generation) return _cancelled(text);
    if (!played) return null;
    return VoicePlaybackResult(
      VoicePlaybackSource.backend,
      text: text,
      reason: 'gemini',
    );
  }

  /// Gọi `/voice/tts` 1 lần cho mỗi câu (dùng chung giữa prefetch và speak),
  /// lưu cache khi xong — kể cả khi người gọi đã hết kiên nhẫn (hedge).
  Future<CachedTtsAudio?> _fetchTts(String text, {String? voice}) {
    final key = cacheKey(text, voice: voice);
    return _ttsInFlight[key] ??= () async {
      try {
        // Bắt cả lỗi đồng bộ khi dựng request, để finally chạy sau khi
        // Future đã được đăng ký vào bảng dùng chung.
        final data = await Future.sync(() => _post('/voice/tts', {
              'text': text,
              if (voice != null) 'voice': voice,
            }));
        final audio = _decode(data['audio_base64'], data['mime_type']);
        if (audio != null) {
          _retry.recordSuccess();
          await _cache.put(key, audio);
        }
        return audio;
      } finally {
        _ttsInFlight.remove(key);
      }
    }();
  }

  /// Gộp prompt check-in kép thành 1 câu ngắn gọn cho phiên cuối của bước (#188).
  @visibleForTesting
  static String condenseDoubleCheckInPrompt(String text) {
    final lower = text.toLowerCase();
    final isDouble = lower.contains('tách riêng xác nhận') ||
        (lower.contains('xác nhận kết quả phiên') &&
            (lower.contains('toàn bộ bước') ||
                lower.contains('đầu ra của bước')));
    if (isDouble) {
      return 'Phiên cuối xong rồi. Bạn làm xong bước này chưa?';
    }
    return text;
  }

  Future<_PromptEntry?> _fetchPrompt(Map<String, dynamic> body) {
    final key = jsonEncode(body);
    final cached = _promptCache[key];
    if (cached != null &&
        DateTime.now().difference(cached.fetchedAt) < promptCacheTtl) {
      return Future.value(cached.asPrefetched());
    }
    if (_retry.paused) return Future.value(null);
    return _promptInFlight[key] ??= () async {
      try {
        final data = await Future.sync(
          () => _post('/voice/uf5-checkin-prompt', body),
        );
        final prompt = Map<String, dynamic>.from(
          data['prompt'] as Map? ?? const <String, dynamic>{},
        );
        final rawPromptText =
            normalizeText(prompt['prompt_text'] as String? ?? '');
        if (rawPromptText.isEmpty) return null;
        final text = condenseDoubleCheckInPrompt(rawPromptText);
        final voice = body['voice'] as String?;
        final audio = _decode(data['audio_base64'], data['audio_mime_type']);
        if (audio != null) {
          await _cache.put(cacheKey(text, voice: voice), audio);
        }
        final entry = _PromptEntry(
          prompt: prompt,
          text: text,
          deviceOnly: data['fallback_to_device_tts'] == true && audio == null,
          fetchedAt: DateTime.now(),
        );
        // Nhớ câu hỏi khi đã có audio, hoặc khi client dùng Gemini stream
        // (include_audio=false) và không phải câu chỉ đọc bằng giọng máy.
        if (audio != null ||
            (body['include_audio'] == false && !entry.deviceOnly)) {
          _promptCache[key] = entry;
        }
        return entry;
      } finally {
        _promptInFlight.remove(key);
      }
    }();
  }

  static Map<String, dynamic> _checkInBody({
    required String kind,
    required bool isFinalSessionOfStep,
    required String? expectedOutput,
    required String? sessionOutcome,
    required String? voice,
    required bool includeAudio,
  }) =>
      {
        'kind': kind,
        'is_final_session_of_step': isFinalSessionOfStep,
        if (expectedOutput != null) 'expected_output': expectedOutput,
        if (sessionOutcome != null) 'session_outcome': sessionOutcome,
        'include_audio': includeAudio,
        if (voice != null) 'voice': voice,
      };

  static CachedTtsAudio? _decode(Object? base64Audio, Object? mime) {
    if (base64Audio is! String || base64Audio.isEmpty) return null;
    try {
      final bytes = base64Decode(base64Audio);
      if (bytes.isEmpty) return null;
      return CachedTtsAudio(bytes, mime is String ? mime : null);
    } on FormatException {
      return null;
    }
  }

  Future<VoicePlaybackResult> _playAudio(
    int generation,
    String text,
    CachedTtsAudio audio, {
    bool fromCache = false,
  }) async {
    try {
      if (generation != _generation) return _cancelled(text);
      await _sink.playBytes(audio.bytes, mimeType: audio.mimeType);
      if (generation != _generation) return _cancelled(text);
      return VoicePlaybackResult(
        VoicePlaybackSource.backend,
        text: text,
        fromCache: fromCache,
        reason: fromCache ? 'cache' : null,
      );
    } catch (_) {
      if (generation != _generation) return _cancelled(text);
      return await _speakOnDevice(generation, text, reason: 'playback_failed');
    }
  }

  Future<VoicePlaybackResult> _speakOnDevice(
    int generation,
    String text, {
    required String reason,
  }) async {
    try {
      if (generation != _generation) return _cancelled(text);
      final stopped = _deviceStop = Completer<bool>();
      final ok = await Future.any<bool>([
        _device.speak(text),
        stopped.future,
      ]).timeout(
        const Duration(seconds: 90),
        onTimeout: () async {
          if (generation == _generation) {
            await _device.stop().timeout(const Duration(seconds: 2));
          }
          return false;
        },
      );
      if (generation != _generation) return _cancelled(text);
      return VoicePlaybackResult(
        ok ? VoicePlaybackSource.device : VoicePlaybackSource.textOnly,
        text: text,
        reason: ok ? reason : 'no_vi_voice',
      );
    } catch (_) {
      if (generation != _generation) return _cancelled(text);
      return VoicePlaybackResult(
        VoicePlaybackSource.textOnly,
        text: text,
        reason: 'device_tts_failed',
      );
    } finally {
      if (generation == _generation) _deviceStop = null;
    }
  }

  VoicePlaybackResult _cancelled(String text) => VoicePlaybackResult(
        VoicePlaybackSource.cancelled,
        text: text,
        reason: 'cancelled',
      );

  static String _reasonOf(Object error) {
    if (error is TimeoutException) return 'timeout';
    if (error is ApiException) {
      return error.code ?? 'http_${error.statusCode ?? 'network'}';
    }
    return 'network';
  }
}

class _GeminiOutcome {
  const _GeminiOutcome(this.result);
  final VoicePlaybackResult? result;
}

class _EdgeOutcome {
  const _EdgeOutcome(this.audio);
  final CachedTtsAudio audio;
}

class _PromptEntry {
  const _PromptEntry({
    required this.prompt,
    required this.text,
    required this.deviceOnly,
    required this.fetchedAt,
    this.wasPrefetched = false,
  });

  final Map<String, dynamic> prompt;
  final String text;

  /// Backend báo `fallback_to_device_tts` và không có audio → đọc bằng máy.
  final bool deviceOnly;
  final DateTime fetchedAt;
  final bool wasPrefetched;

  _PromptEntry asPrefetched() => _PromptEntry(
        prompt: prompt,
        text: text,
        deviceOnly: deviceOnly,
        fetchedAt: fetchedAt,
        wasPrefetched: true,
      );
}

/// Phát audio bằng audioplayers; [playBytes] chờ tới khi phát xong, bị dừng,
/// hoặc quá [maxPlayback] (chống treo nếu plugin không báo hoàn thành).
class AudioPlayersSink implements VoiceAudioSink {
  AudioPlayersSink({
    AudioPlayer? player,
    this.maxPlayback = const Duration(seconds: 90),
  })  : _ownsPlayer = player == null,
        _player = player;

  // Tải trước câu đọc không cần kết nối với plugin loa.
  final bool _ownsPlayer;
  AudioPlayer? _player;
  bool _audioContextConfigured = false;
  final Duration maxPlayback;
  int _turn = 0;
  Completer<void>? _done;
  final List<StreamSubscription<Object?>> _subs = [];

  Future<void> _ensureAudioContext(AudioPlayer player) async {
    if (_audioContextConfigured) return;
    try {
      await player.setAudioContext(AudioContext(
        android: const AudioContextAndroid(
          contentType: AndroidContentType.speech,
          usageType: AndroidUsageType.media,
          audioFocus: AndroidAudioFocus.none,
        ),
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.playback,
          options: const {AVAudioSessionOptions.duckOthers},
        ),
      ));
      _audioContextConfigured = true;
    } catch (_) {
      // Bỏ qua trên test hoặc nền tảng chưa hỗ trợ AudioContext.
    }
  }

  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {
    final turn = ++_turn;
    await _stopPlayer(turn);
    if (turn != _turn) return;
    final player = _player ??= AudioPlayer();
    await _ensureAudioContext(player);
    if (turn != _turn) return;
    final done = Completer<void>();
    _done = done;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    void finishError(Object error, [StackTrace? stack]) {
      if (!done.isCompleted) done.completeError(error, stack);
    }

    var sawPlaying = false;
    // Listener riêng từng lượt: finally của lượt cũ không được hủy listener lượt mới.
    final subs = <StreamSubscription<Object?>>[
      player.onPlayerComplete.listen((_) => finish(), onError: finishError),
      player.onPlayerStateChanged.listen(
        (state) {
          if (state == PlayerState.playing) {
            sawPlaying = true;
            return;
          }
          if (state == PlayerState.disposed ||
              (sawPlaying &&
                  (state == PlayerState.stopped ||
                      state == PlayerState.paused))) {
            finish();
          }
        },
        onError: finishError,
      ),
    ];
    _subs.addAll(subs);
    try {
      final playFuture = player.play(BytesSource(bytes, mimeType: mimeType));
      // Nếu stop() chạy trong lúc player còn prepare → không giữ caller kẹt 30s.
      unawaited(playFuture.catchError((_) {}));
      await Future.any([playFuture, done.future]).timeout(maxPlayback);
      if (turn == _turn && !done.isCompleted) {
        await done.future.timeout(maxPlayback);
      }
    } on TimeoutException {
      if (turn == _turn) await stop();
      rethrow;
    } finally {
      for (final sub in subs) {
        _subs.remove(sub);
        await sub.cancel();
      }
    }
  }

  Future<void> _cancelSubs() async {
    // Chụp + xóa trước khi await: lượt phát đang thoát có thể gọi _subs.remove
    // giữa chừng → không duyệt trực tiếp danh sách đang bị sửa.
    final snapshot = List.of(_subs);
    _subs.clear();
    for (final sub in snapshot) {
      await sub.cancel();
    }
  }

  @override
  Future<void> stop() => _stopPlayer(++_turn);

  Future<void> dispose() async {
    await stop();
    _audioContextConfigured = false;
    final player = _player;
    _player = null;
    if (_ownsPlayer && player != null) {
      await player.dispose().catchError((_) {});
    }
  }

  Future<void> _stopPlayer(int turn) async {
    final player = _player;
    if (player == null) return;
    final done = _done;
    if (done != null && !done.isCompleted) done.complete();
    _done = null;
    await _cancelSubs();
    if (turn == _turn) {
      await player
          .stop()
          .timeout(const Duration(seconds: 2))
          .catchError((_) {});
    }
  }
}

/// Giọng đọc trên máy bằng flutter_tts, cố định tiếng Việt.
///
/// Dùng chung 1 instance [FlutterTts] cho mặc định để tránh nhiều màn hình
/// ghi đè tĩnh `MethodChannel('flutter_tts')` làm rơi callback hoàn tất.
class FlutterTtsSpeaker implements DeviceSpeaker {
  FlutterTtsSpeaker({FlutterTts? tts})
      : _customTts = tts != null,
        _injectedTts = tts;

  static const String language = 'vi-VN';
  static bool _anySpoke = false;
  static FlutterTts? _sharedTts;
  static bool _sharedConfigured = false;
  static FlutterTtsSpeaker? _activeSharedSpeaker;
  static DateTime? _sharedInterruptedUntil;

  final bool _customTts;
  final FlutterTts? _injectedTts;
  int _turn = 0;
  bool _customConfigured = false;
  DateTime? _localInterruptedUntil;
  Timer? _earlyTerminal;
  Completer<bool>? _speakCompleter;

  DateTime? get _interruptedUntil =>
      _customTts ? _localInterruptedUntil : _sharedInterruptedUntil;

  set _interruptedUntil(DateTime? value) {
    if (_customTts) {
      _localInterruptedUntil = value;
    } else {
      _sharedInterruptedUntil = value;
    }
  }

  FlutterTts get _tts => _injectedTts ?? (_sharedTts ??= FlutterTts());

  bool get _isConfigured => _customTts ? _customConfigured : _sharedConfigured;

  @visibleForTesting
  static void debugResetShared() {
    _sharedTts = null;
    _sharedConfigured = false;
    _activeSharedSpeaker = null;
    _sharedInterruptedUntil = null;
    _anySpoke = false;
  }

  void _completeTurn(Completer<bool> completer, bool spoke) {
    if (identical(_speakCompleter, completer)) {
      _earlyTerminal?.cancel();
      _earlyTerminal = null;
      _speakCompleter = null;
    }
    if (!completer.isCompleted) completer.complete(spoke);
  }

  void _onNativeStart() {
    if (_speakCompleter == null) return;
    _earlyTerminal?.cancel();
    _earlyTerminal = null;
    _interruptedUntil = null;
  }

  void _onNativeTerminal(bool spoke) {
    final active = _speakCompleter;
    if (active == null) return;
    // flutter_tts không kèm mã câu trong callback. Sau khi ngắt một câu,
    // giữ lại tín hiệu đến trước onStart của câu mới. Nếu máy không báo
    // onStart, vẫn kết thúc theo tín hiệu đó sau tối đa 500 ms.
    final remaining = _interruptedUntil?.difference(DateTime.now());
    if (remaining != null && remaining > Duration.zero) {
      _earlyTerminal?.cancel();
      _earlyTerminal = Timer(remaining, () => _completeTurn(active, spoke));
      return;
    }
    _completeTurn(active, spoke);
  }

  void _interrupt() {
    final active = _speakCompleter;
    if (active == null) return;
    _interruptedUntil = DateTime.now().add(const Duration(milliseconds: 500));
    _completeTurn(active, false);
  }

  static bool _isTruthy(Object? value) => value == true || value == 1;

  Future<String?> _findVietnameseLocale(FlutterTts tts) async {
    for (final candidate in const [language, 'vi_VN', 'vi']) {
      if (_isTruthy(await tts.isLanguageAvailable(candidate))) {
        return candidate;
      }
    }
    return null;
  }

  Future<bool> _ensureConfigured() async {
    if (_isConfigured) return true;
    final tts = _tts;
    var resolvedLanguage = await _findVietnameseLocale(tts);
    if (resolvedLanguage == null && !kIsWeb) {
      // Trên nhiều máy Android (Samsung/OPPO/Xiaomi...), engine mặc định của hãng
      // không có gói tiếng Việt dù máy đã cài sẵn Google Speech Services.
      try {
        final engines = await tts.getEngines;
        if (engines is List) {
          final names = engines.whereType<String>().toList(growable: false);
          final preferred = <String>[
            if (names.contains('com.google.android.tts'))
              'com.google.android.tts',
            for (final name in names)
              if (name != 'com.google.android.tts' &&
                  name.toLowerCase().contains('google'))
                name,
          ];
          for (final engine in preferred) {
            await tts.setEngine(engine);
            resolvedLanguage = await _findVietnameseLocale(tts);
            if (resolvedLanguage != null) break;
          }
        }
      } catch (_) {}
    }
    if (resolvedLanguage == null) return false;
    await tts.setLanguage(resolvedLanguage);
    await tts.awaitSpeakCompletion(false);
    // Android/iOS dùng thang 0,5 = tốc độ thường; Web dùng thang 1,0.
    await tts.setSpeechRate(
      kIsWeb ? kMelbelSpeechSpeed : 0.5 * kMelbelSpeechSpeed,
    );
    try {
      await tts.setVolume(1.0);
    } catch (_) {}
    void dispatchStart() {
      if (_customTts) {
        _onNativeStart();
      } else {
        _activeSharedSpeaker?._onNativeStart();
      }
    }

    void dispatchTerminal(bool spoke) {
      if (_customTts) {
        _onNativeTerminal(spoke);
      } else {
        _activeSharedSpeaker?._onNativeTerminal(spoke);
      }
    }

    try {
      tts.setStartHandler(dispatchStart);
    } on UnimplementedError {
      // Bản fake FlutterTts trong test có thể không cài setStartHandler.
    }
    tts.setCompletionHandler(() => dispatchTerminal(true));
    tts.setCancelHandler(() => dispatchTerminal(false));
    tts.setErrorHandler((_) => dispatchTerminal(false));
    if (_customTts) {
      _customConfigured = true;
    } else {
      _sharedConfigured = true;
    }
    return true;
  }

  @override
  Future<bool> speak(String text) async {
    final turn = ++_turn;
    final hadActive = _speakCompleter != null;
    _interrupt();

    if (!_customTts) _activeSharedSpeaker = this;

    // Hỏi lại mỗi lần khi chưa có giọng: người dùng có thể vừa cài gói vi-VN.
    if (!await _ensureConfigured()) return false;
    if (turn != _turn) return false;

    if (kIsWeb && hadActive) {
      await _tts.stop().catchError((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (turn != _turn) return false;
    }
    _anySpoke = true;
    final completer = _speakCompleter = Completer<bool>();
    // Callback lỗi hoặc Dừng có thể về trước phản hồi của method channel.
    // Phản hồi về muộn chỉ được phép kết thúc đúng câu của nó. Gọi stop()
    // tại đây sẽ cắt luôn câu mới đang dùng chung loa native.
    unawaited(Future.sync(() => _tts.speak(text)).then<void>(
      (result) {
        if (result == 0 || result == false) _completeTurn(completer, false);
      },
      onError: (Object _) => _completeTurn(completer, false),
    ));
    return completer.future;
  }

  @override
  Future<void> stop() async {
    ++_turn;
    _interrupt();
    if (_isConfigured || _anySpoke || _customTts) {
      await _tts.stop().catchError((_) {});
    }
  }
}

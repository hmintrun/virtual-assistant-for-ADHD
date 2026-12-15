import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HangingOrFailingSource implements PcmStreamSource {
  _HangingOrFailingSource({
    this.hang = false,
    this.failWith,
    this.fast = false,
  });

  final bool hang;
  final Object? failWith;
  final bool fast;
  int opens = 0;
  CancelToken? lastCancelToken;

  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(
    String text, {
    CancelToken? cancelToken,
  }) async {
    opens++;
    lastCancelToken = cancelToken;
    if (failWith != null) throw failWith!;
    if (fast) {
      return (
        chunks: Stream.fromIterable([
          Uint8List.fromList([1, 2, 3, 4]),
        ]),
        sampleRate: 24000,
      );
    }
    if (hang) {
      await Completer<void>().future;
    }
    return (chunks: const Stream<Uint8List>.empty(), sampleRate: 24000);
  }
}

class _FakePcmSink implements PcmSink {
  @override
  Future<void> setup(int sampleRate) async {}

  @override
  Future<void> feed(Uint8List pcm16le) async {}

  @override
  Future<void> drained() async {}

  @override
  void markEnd() {}

  @override
  Future<void> release() async {}
}

class _FakeAudioSink implements VoiceAudioSink {
  final List<Uint8List> played = [];

  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {
    played.add(bytes);
  }

  @override
  Future<void> stop() async {}
}

class _FakeDeviceSpeaker implements DeviceSpeaker {
  final List<String> spoken = [];

  @override
  Future<bool> speak(String text) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<void> stop() async {}
}

class _StubAudioPlayer extends Fake implements AudioPlayer {
  AudioContext? lastContext;
  final _stateController = StreamController<PlayerState>.broadcast();
  final _completeController = StreamController<void>.broadcast();
  int stopCalls = 0;

  @override
  Stream<PlayerState> get onPlayerStateChanged => _stateController.stream;

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Future<void> setAudioContext(AudioContext context) async {
    lastContext = context;
  }

  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    // Emit a spurious stopped event BEFORE playing starts, then play & complete.
    _stateController.add(PlayerState.stopped);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    _stateController.add(PlayerState.playing);
    await Future<void>.delayed(const Duration(milliseconds: 15));
    _completeController.add(null);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _completeController.close();
  }
}

class _FakeVoiceService extends Fake implements VoicePlaybackService {
  _FakeVoiceService({this.returnSpoke = true});

  final bool returnSpoke;
  final List<String> prefetched = [];
  final List<String> spoken = [];

  @override
  bool get isSpeaking => false;

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<bool> prefetchText(String text, {String? voice}) async {
    prefetched.add(text);
    return true;
  }

  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async {
    spoken.add(text);
    return VoicePlaybackResult(
      returnSpoke ? VoicePlaybackSource.backend : VoicePlaybackSource.textOnly,
      text: text,
      reason: returnSpoke ? null : 'no_vi_voice',
    );
  }
}

class _IdleSpeech extends OnDeviceSpeechService {}

ApiClient _mockScheduleApi() {
  final dio = Dio()
    ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) async {
      handler.resolve(Response(requestOptions: request, data: {
        'data': {'items': []}
      }));
    }));
  return ApiClient(dio: dio, bindSession: false);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('v13 TTS cache-first & hedged Edge-TTS', () {
    test('pre-Gemini cache hit plays immediately without Gemini or Edge network calls',
        () async {
      final cache = MemoryTtsAudioCache();
      await cache.put(
        VoicePlaybackService.cacheKey('Ngày mai bạn không có phiên nào.'),
        CachedTtsAudio(Uint8List.fromList([7, 8, 9]), 'audio/mpeg'),
      );
      final source = _HangingOrFailingSource(hang: true);
      final sink = _FakeAudioSink();
      var edgePosts = 0;

      final service = VoicePlaybackService(
        cache: cache,
        audioSink: sink,
        deviceSpeaker: _FakeDeviceSpeaker(),
        streaming: StreamingTtsPlayer(
          source: source,
          sinkFactory: _FakePcmSink.new,
        ),
        post: (path, body) async {
          edgePosts++;
          return {};
        },
      );
      addTearDown(service.dispose);

      final res = await service.speakText('Ngày mai bạn không có phiên nào.');
      expect(res.source, VoicePlaybackSource.backend);
      expect(res.fromCache, isTrue);
      expect(source.opens, 0);
      expect(edgePosts, 0);
      expect(sink.played, hasLength(1));
    });

    test('hedged Edge-TTS beats stalled Gemini well before backendTimeout',
        () async {
      final source = _HangingOrFailingSource(hang: true);
      final sink = _FakeAudioSink();
      final speaker = _FakeDeviceSpeaker();
      var edgePosts = 0;

      final service = VoicePlaybackService(
        cache: MemoryTtsAudioCache(),
        audioSink: sink,
        deviceSpeaker: speaker,
        backendTimeout: const Duration(seconds: 5),
        geminiHedgeDelay: const Duration(milliseconds: 25),
        streaming: StreamingTtsPlayer(
          source: source,
          sinkFactory: _FakePcmSink.new,
          firstChunkTimeout: const Duration(seconds: 5),
        ),
        post: (path, body) async {
          edgePosts++;
          return {
            'audio_base64': base64Encode([10, 20, 30]),
            'mime_type': 'audio/mpeg',
          };
        },
      );
      addTearDown(service.dispose);

      final sw = Stopwatch()..start();
      final res = await service.speakText('Hôm nay bạn còn 2 phiên.');
      sw.stop();

      expect(res.source, VoicePlaybackSource.backend);
      expect(edgePosts, 1);
      expect(sink.played, hasLength(1));
      expect(speaker.spoken, isEmpty);
      expect(source.lastCancelToken?.isCancelled, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(1500));
    });

    test('fast Gemini skips Edge-TTS hedge completely', () async {
      final source = _HangingOrFailingSource(fast: true);
      final sink = _FakeAudioSink();
      var edgePosts = 0;

      final service = VoicePlaybackService(
        cache: MemoryTtsAudioCache(),
        audioSink: sink,
        deviceSpeaker: _FakeDeviceSpeaker(),
        backendTimeout: const Duration(seconds: 2),
        geminiHedgeDelay: const Duration(milliseconds: 120),
        streaming: StreamingTtsPlayer(
          source: source,
          sinkFactory: _FakePcmSink.new,
          prebuffer: Duration.zero,
          minFeedBlock: Duration.zero,
        ),
        post: (path, body) async {
          edgePosts++;
          return {};
        },
      );
      addTearDown(service.dispose);

      final res = await service.speakText('Đọc nhanh qua Gemini');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(res.source, VoicePlaybackSource.backend);
      expect(res.reason, 'gemini');
      expect(edgePosts, 0);
      expect(sink.played, isEmpty);
    });

    test('prefetchText falls back to Edge-TTS when Gemini player is paused',
        () async {
      final source = _HangingOrFailingSource(
        failWith: const ApiException('unavailable', statusCode: 503),
      );
      final player = StreamingTtsPlayer(
        source: source,
        sinkFactory: _FakePcmSink.new,
        outageCooldown: const Duration(seconds: 30),
      );
      expect(await player.play('Kích hoạt tạm nghỉ'), isFalse);
      expect(player.isPaused, isTrue);

      final cache = MemoryTtsAudioCache();
      var edgePosts = 0;
      final service = VoicePlaybackService(
        cache: cache,
        audioSink: _FakeAudioSink(),
        deviceSpeaker: _FakeDeviceSpeaker(),
        streaming: player,
        post: (path, body) async {
          edgePosts++;
          return {
            'audio_base64': base64Encode([1, 2, 3, 4]),
            'mime_type': 'audio/mpeg',
          };
        },
      );
      addTearDown(service.dispose);

      final ok = await service.prefetchText('Ngày mai bạn có 1 phiên.');
      expect(ok, isTrue);
      expect(edgePosts, 1);
      expect(
        await cache.get(
          VoicePlaybackService.cacheKey('Ngày mai bạn có 1 phiên.'),
        ),
        isNotNull,
      );
    });

    test('AudioPlayersSink uses AndroidAudioFocus.none and ignores pre-play stopped event',
        () async {
      final player = _StubAudioPlayer();
      final sink = AudioPlayersSink(player: player);
      addTearDown(sink.dispose);

      await sink.playBytes(Uint8List.fromList([1, 2, 3]), mimeType: 'audio/mpeg');
      expect(
        player.lastContext?.android.audioFocus,
        AndroidAudioFocus.none,
      );
    });
  });

  group('v13 CalendarVoiceQuestionScreen optimizations', () {
    Widget buildScreen(_FakeVoiceService voice) {
      return ChangeNotifierProvider<ThemeProvider>(
        create: (_) => ThemeProvider(),
        child: MaterialApp(
          theme: MelbelTheme.currentTheme,
          home: CalendarVoiceQuestionScreen(
            client: _mockScheduleApi(),
            now: () => DateTime(2026, 12, 15, 10, 0),
            speech: _IdleSpeech(),
            voice: voice,
          ),
        ),
      );
    }

    testWidgets('chip tap prefetches answer without auto-speaking and parses mai/hom qua',
        (tester) async {
      final voice = _FakeVoiceService();
      await tester.pumpWidget(buildScreen(voice));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Ngày mai'));
      await tester.pumpAndSettle();

      expect(voice.spoken, isEmpty);
      expect(voice.prefetched, ['Ngày mai bạn không có phiên nào.']);

      await tester.enterText(find.byType(TextField), 'mai có lịch gì');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('Ngày 16/12/2026'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'hôm qua có gì không');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('Ngày 14/12/2026'), findsOneWidget);
    });

    testWidgets('shows helpful hint when speakText fails silently (textOnly)',
        (tester) async {
      final voice = _FakeVoiceService(returnSpoke: false);
      await tester.pumpWidget(buildScreen(voice));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Ngày mai'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Nghe Melbel đọc lịch'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'Chưa phát được giọng đọc lúc này. Bạn thử bấm lại hoặc kiểm tra âm lượng nhé.',
        ),
        findsOneWidget,
      );
    });
  });
}

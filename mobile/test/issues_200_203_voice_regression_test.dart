import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/repositories/local_outbox_repository.dart';
import 'package:proplan_va/repositories/local_thought_repository.dart';
import 'package:proplan_va/services/timer_service.dart';
import 'package:proplan_va/services/session_end_chime.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/streaming_tts_service.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/plan_voice_intent.dart';

class _Stalled implements PcmStreamSource {
  final gate = Completer<void>();
  @override
  Future<({Stream<Uint8List> chunks, int sampleRate})> open(String text,
      {CancelToken? cancelToken}) async {
    await gate.future;
    return (chunks: const Stream<Uint8List>.empty(), sampleRate: 24000);
  }
}

class _Output implements VoiceAudioSink, DeviceSpeaker {
  final t = Stopwatch();
  int? fallbackMs;
  int playedBytes = 0;
  final heard = <String>[];
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {
    playedBytes++;
  }

  @override
  Future<bool> speak(String text) async {
    heard.add(text);
    fallbackMs = t.elapsedMilliseconds;
    return true;
  }

  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final age in [2, 15, 16, 90, 299]) {
    test('#203 restore after ${age}s', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({'focus_device_id': 'dev'});
      final now = DateTime.now().toUtc();
      final end = now.subtract(Duration(seconds: age));
      final run = {
        'run_id': 'r',
        'device_id': 'dev',
        'run_revision': 1,
        'planned_ends_at': end.toIso8601String()
      };
      final ci = {
        'checkin_id': 'ci',
        'response_revision': 0,
        'response_state': 'open',
        'kind': 'final'
      };
      DateTime? notifiedAt;
      DateTime? notifiedBeforeRequest;
      final dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (req, h) {
          if (req.path.endsWith('/end')) notifiedBeforeRequest = notifiedAt;
          final data = req.path.endsWith('/end')
              ? {...run, 'check_in': ci}
              : {
                  'items': [ci]
                };
          h.resolve(Response(
              requestOptions: req, statusCode: 200, data: {'data': data}));
        }));
      final repo = InMemoryRunRepository();
      const segments = [
        {'kind': 'work', 'duration_seconds': 120}
      ];
      await repo.saveActiveRun({
        'session': {
          'session_id': 's',
          'task_title': 'Test',
          'step_title': 'Test step',
          'scheduled_start':
              end.subtract(const Duration(minutes: 2)).toIso8601String(),
          'scheduled_end': end.toIso8601String(),
          'work_seconds': 120,
          'rest_seconds': 0,
          'segments': segments
        },
        'stage': 'active',
        'segments': segments,
        'server_run': run,
        'run_ends_at': end.toIso8601String(),
        'timer_deadline': end.toIso8601String(),
        'timer_duration': 120
      });
      final focus = FocusProvider(
          clock: FakeClock(now),
          repository: repo,
          api: ApiClient(dio: dio),
          thoughtRepository: InMemoryThoughtRepository(),
          outboxRepository: InMemoryOutboxRepository());
      addTearDown(focus.dispose);
      focus.addListener(() {
        if (focus.stage == FocusStage.ended) notifiedAt = focus.naturalEndAt;
      });
      await focus.restore();
      final ring = SessionEndChime.shouldRing(
          naturalEndAt: focus.naturalEndAt, now: now);

      expect(focus.stage, FocusStage.ended);
      expect(focus.hasOpenCheckIn, isTrue);
      expect(focus.naturalEndAt, end);
      expect(notifiedBeforeRequest, end);
      expect(ring, age <= 15);
    });
  }
  test(
      '#203 a microphone interruption releases a pending alarm without waiting for native callback',
      () async {
    const channel = MethodChannel('test/interrupt_session_end');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final started = Completer<void>();
    final native = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'ring') {
        started.complete();
        return native.future;
      }
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      if (!native.isCompleted) native.complete(true);
    });
    final chime = SessionEndChime.withChannel(channel);
    final result = chime.ring(runId: 'first');
    await started.future;
    await chime.stop();
    expect(await result.timeout(const Duration(milliseconds: 500)), isFalse);
    native.complete(true);
    expect(await chime.ring(runId: 'first'), isFalse);
  });

  for (final prompt in [false, true]) {
    test('#200 a stalled server switches to device once, prompt=$prompt',
        () async {
      final output = _Output();
      final gate = Completer<Map<String, dynamic>>();
      final service = VoicePlaybackService(
          backendTimeout: const Duration(milliseconds: 700),
          audioSink: output,
          deviceSpeaker: output,
          cache: MemoryTtsAudioCache(),
          post: (_, __) => gate.future);
      addTearDown(service.dispose);
      const phrase = 'Hôm nay bạn có một phiên.';
      output.t.start();
      if (prompt) {
        await service.speakCheckInPrompt(fallbackText: phrase);
      } else {
        await service.speakText(phrase);
      }
      expect(output.fallbackMs, lessThan(1000));
      gate.complete({
        'prompt': {'prompt_text': 'Đến trễ'},
        'audio_base64': 'AQID'
      });
      await Future<void>.delayed(Duration.zero);
      expect(output.heard, [phrase]);
      expect(output.playedBytes, 0);
    });
  }
  for (final status in [429, 503, 504]) {
    test('#200 HTTP $status skips the next request, reads both phrases',
        () async {
      final out = _Output();
      var calls = 0;
      final service = VoicePlaybackService(
          audioSink: out,
          deviceSpeaker: out,
          cache: MemoryTtsAudioCache(),
          post: (path, _) async {
            calls++;
            final req = RequestOptions(path: path);
            throw DioException(
                requestOptions: req,
                response:
                    Response<dynamic>(requestOptions: req, statusCode: status));
          });
      addTearDown(service.dispose);
      await service.speakText('Trùng lịch.');
      await service.speakCheckInPrompt(fallbackText: 'Bạn làm đến đâu rồi?');
      expect(out.heard, ['Trùng lịch.', 'Bạn làm đến đâu rồi?']);
      expect(calls, 1);
    });
  }
  test('#200 fallback for stalled streaming server in under a second',
      () async {
    final output = _Output();
    final source = _Stalled();
    final service = VoicePlaybackService(
        backendTimeout: const Duration(milliseconds: 700),
        streaming: StreamingTtsPlayer(
          source: source,
          firstChunkTimeout: const Duration(milliseconds: 700),
        ),
        audioSink: output,
        deviceSpeaker: output,
        cache: MemoryTtsAudioCache(),
        post: (_, __) async => {});
    addTearDown(() async {
      source.gate.complete();
      await service.dispose();
    });
    output.t.start();
    await service.speakText('Mình chưa rõ. Bạn nói lại nhé.');

    expect(output.fallbackMs, lessThan(1000));
  });
  for (final text in [
    'Gấp',
    'Gấp đi',
    'Gấp, chưa xong',
    'Có gấp',
    'Gấp!',
    'Mình gấp',
    'Gấp, hoàn thành',
    'Không có việc gấp',
    'Mình có việc đột xuất phải đi, chưa làm xong',
    'Mình làm được một nửa'
  ]) {
    test('#201 $text', () {
      final v = parseCheckInVoiceOutcome(text);

      expect(
          v,
          text.contains('đột xuất')
              ? 'busy'
              : text.contains('nửa')
                  ? 'incomplete'
                  : null);
    });
  }
  for (final p in {
    'Phạm vi thành phố Hồ Chí Minh': 'thành phố Hồ Chí Minh',
    'Phạm vi thanh toán điện tử': 'thanh toán điện tử',
    'Phạm vi con trỏ trong C': 'con trỏ trong C',
    'Đổi phạm vi thành hai chương': 'hai chương',
    'Đổi phạm vi thành: 2 chương': '2 chương',
    'Phạm vi thành phần hóa học': 'thành phần hóa học',
    'Phạm vi: thành phố Huế': 'thành phố Huế',
    'Đổi phạm vi thành thành phố Huế': 'thành phố Huế',
    'Sửa phạm vi thành phố Huế': 'thành phố Huế',
    'Đổi phạm vi thanh toán hóa đơn': 'thanh toán hóa đơn',
    'Đổi phạm vi thành: con trỏ trong C, hạn chót mai': 'con trỏ trong C',
    'Phạm vi thành 2 chương': '2 chương',
    'Phạm vi:': '',
    'Đổi phạm vi thành:': ''
  }.entries) {
    test('#202 ${p.key}', () {
      final v = PlanVoiceIntentParser.scopeFrom(p.key);

      expect(v, p.value.isEmpty ? null : p.value);
    });
  }
}

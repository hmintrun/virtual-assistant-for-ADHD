import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/plan_command_listener.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:record/record.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

class _ClipRecorder extends Fake implements Uf1VoiceRecorderService {
  _ClipRecorder(this.file);

  final File file;
  int opens = 0;
  bool failStart = false;
  @override
  bool isRecording = false;
  @override
  bool get isFinalizing => false;
  @override
  void Function(ThoughtRecording)? onAutoStopped;
  @override
  void Function(RecorderException)? onAutoStopFailed;

  @override
  Future<void> start(
      {Duration maxDuration = const Duration(seconds: 45)}) async {
    opens++;
    if (failStart) throw const RecorderException('mic');
    isRecording = true;
  }

  ThoughtRecording get clip => ThoughtRecording(
      path: file.path, duration: const Duration(seconds: 3), sizeBytes: 2);
  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    isRecording = false;
    return clip;
  }

  @override
  Future<void> cancel() async => isRecording = false;
  @override
  Future<void> dispose() => cancel();
}

class _Speech extends Fake implements OnDeviceSpeechService {
  bool available = true;
  void Function(String, bool)? deliver;
  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required void Function() onDone,
    void Function(double)? onSoundLevel,
  }) async {
    deliver = onWords;
    return available;
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}

class _Native extends Fake implements AudioRecorder {
  final opened = Completer<void>();
  final ready = Completer<void>();
  final closing = Completer<void>();
  final closed = Completer<String?>();
  final cancelling = Completer<void>();
  final cancelled = Completer<void>();
  int opens = 0;
  int permissionChecks = 0;
  bool active = false;
  @override
  Future<bool> hasPermission({bool request = true}) async {
    permissionChecks++;
    return true;
  }

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    opens++;
    if (!opened.isCompleted) opened.complete();
    await ready.future;
    active = true;
  }

  @override
  Future<bool> isRecording() async => active;
  @override
  Stream<RecordState> onStateChanged() => const Stream.empty();
  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      const Stream.empty();
  @override
  Future<String?> stop() async {
    closing.complete();
    return closed.future;
  }

  @override
  Future<void> cancel() async {
    if (!cancelling.isCompleted) cancelling.complete();
    await cancelled.future;
    active = false;
  }

  @override
  Future<void> dispose() async {}
}

class _Recognizer extends Fake implements SpeechToText {
  SpeechStatusListener? status;
  bool fail = false;
  bool notifyEarly = false;
  int stops = 0;
  Completer<void>? stopGate;
  SpeechResultListener? send;
  void result(String words, ResultType type) {
    send?.call(SpeechRecognitionResult.init([
      SpeechRecognitionWords(words, null, 0.9),
    ], type));
  }

  @override
  Future<bool> get hasPermission async => true;
  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async {
    status = onStatus;
    return true;
  }

  @override
  Future<List<LocaleName>> locales() async => [];
  @override
  Future<void> listen({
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
    send = onResult;
    if (fail) throw StateError('listen failed');
    if (notifyEarly) status?.call(SpeechToText.notListeningStatus);
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> stop() async {
    stops++;
    await stopGate?.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final base = DateTime.utc(2026, 12, 14);
  DateTime ms(int n) => base.add(Duration(milliseconds: n));
  group('TN-02', () {
    for (final db in [-120.0, -160.0, double.negativeInfinity]) {
      test('silent floor $db honors 7s timeout even without speech', () {
        final tracker =
            SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
        for (var i = 0; i < 70; i++) {
          expect(tracker.onSample(db, ms(i * 100)), isFalse);
        }
        expect(tracker.onSample(db, ms(7000)), isTrue);
        expect(tracker.hasDetectedSpeech, isFalse);
      });
    }
    for (final db in [-32.0, -31.0, -30.0, -29.0, -27.0]) {
      test('steady fan at $db dB with slight jitter allows a 4s pause', () {
        final tracker = SilenceEndpointTracker();
        tracker.onSample(db, ms(0));
        tracker.onSample(-12, ms(100));
        tracker.onSample(-13, ms(200));
        for (var i = 0; i < 40; i++) {
          expect(tracker.onSample(db + (i.isOdd ? 1.5 : 0), ms(300 + 100 * i)),
              isFalse);
        }
        expect(tracker.onSample(db, ms(4300)), isTrue);
      });
    }
    test('zero placeholders after calibration never manufacture speech', () {
      final tracker =
          SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
      tracker.onSample(-50, ms(0));
      tracker.onSample(0, ms(100));
      tracker.onSample(0, ms(200));
      expect(tracker.hasDetectedSpeech, isFalse);
      expect(tracker.onSample(-50, ms(7000)), isTrue);
    });
  });

  group('TN-05', () {
    late Directory dir;
    late _ClipRecorder rec;
    late _Speech speech;
    late TwoTierPlanCommandListener listener;
    late List<String> words;
    late List<String> errors;
    var uploads = 0;
    late Future<TwoTierTranscript> Function() response;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('cmd_voice_test');
      rec = _ClipRecorder(
          await File('${dir.path}/voice.m4a').writeAsBytes([1, 2]));
      speech = _Speech();
      words = [];
      errors = [];
      uploads = 0;
      response = () async => const TwoTierTranscript(text: 'đổi bước 1');
      listener = TwoTierPlanCommandListener(
        recorder: rec,
        fallbackSpeech: speech,
        stt: TwoTierSttService(backend: (_, {required recordingId, thoughtId}) {
          uploads++;
          return response();
        }),
      );
    });
    tearDown(() async {
      await listener.dispose();
      await dir.delete(recursive: true);
    });
    Future<bool> start() => listener.start(
        onWords: (s, finalResult) => words.add(s),
        onError: errors.add,
        onDone: () {});
    for (final text in [
      'chốt lịch',
      'để sau',
      'sửa bước 1',
      'bỏ qua',
      'dời sang ngày mai'
    ]) {
      test('uncertain "$text" must not execute or be sent as a partial',
          () async {
        response =
            () async => TwoTierTranscript(text: text, lowConfidence: true);
        expect(await start(), isTrue);
        await listener.stop();
        expect(words, isEmpty);
        expect(errors, hasLength(1));
        expect(await rec.file.exists(), isFalse);
        expect(listener.isProcessing, isFalse);
      });
    }
    test('delayed automatic stop after processing cannot upload twice',
        () async {
      expect(await start(), isTrue);
      await listener.stop();
      rec.onAutoStopped!(rec.clip);
      await pumpEventQueue();
      expect(uploads, 1);
      expect(words, ['đổi bước 1']);
    });
    test('retry server on next tap if device fallback could not open',
        () async {
      response = () async => throw const ApiException('down', statusCode: 503);
      expect(await start(), isTrue);
      await listener.stop();
      speech.available = false;
      expect(await start(), isFalse);
      response = () async => const TwoTierTranscript(text: 'sửa bước 1');
      expect(await start(), isTrue);
      await listener.stop();
      expect(words, ['sửa bước 1']);
    });
    test('ignore a late final command after stopping fallback', () async {
      rec.failStart = true;
      expect(await start(), isTrue);
      await listener.stop();
      speech.deliver!('chốt lịch', true);
      expect(words, isEmpty);
    });
    for (final dispose in [false, true]) {
      test('cleanup is complete on return from ${dispose ? "dispose" : "cancel"}',
          () async {
        final sent = Completer<void>();
        final lateResponse = Completer<TwoTierTranscript>();
        response = () {
          sent.complete();
          return lateResponse.future;
        };
        expect(await start(), isTrue);
        rec.isRecording = false;
        rec.onAutoStopped!(rec.clip);
        await sent.future;
        expect(rec.file.existsSync(), isTrue);
        await (dispose ? listener.dispose() : listener.cancel())
            .timeout(const Duration(seconds: 2));
        // Không chờ thêm một frame để che trường hợp hủy xong vẫn còn tệp.
        expect(rec.file.existsSync(), isFalse);
        lateResponse.complete(const TwoTierTranscript(text: 'chốt lịch'));
        await pumpEventQueue();
        expect(words, isEmpty);
        expect(errors, isEmpty);
        expect(listener.isProcessing, isFalse);
      });
    }
    test('rapid restart cannot reassign pending clip to newer command',
        () async {
      expect(await start(), isTrue);
      final old = rec.onAutoStopped!;
      expect(await start(), isFalse);
      old(rec.clip);
      await pumpEventQueue();
      expect(uploads, 1);
      expect(rec.opens, 1);
    });
  });

  test(
      'do not release audio focus while a native recording is opening or stopping',
      () async {
    final dir = await Directory.systemTemp.createTemp('native_stt');
    final native = _Native()..cancelled.complete();
    final rec = Uf1VoiceRecorderService(
        recorder: native, tempDirectoryProvider: () async => dir);
    addTearDown(() async {
      await rec.dispose();
      await dir.delete(recursive: true);
    });
    final pending = rec.start();
    await native.opened.future;
    final opening = VoicePlaybackService.isAnyRecording;
    native.ready.complete();
    await pending;
    final finalizing =
        expectLater(rec.stopAndFinalize(), throwsA(isA<RecorderException>()));
    await native.closing.future;
    final stopping = VoicePlaybackService.isAnyRecording;
    native.closed.complete(null);
    await finalizing;
    expect([opening, stopping, VoicePlaybackService.isAnyRecording],
        [true, true, false]);
  });
  for (final rawThought in [true, false]) {
    test('old native cancel cannot shut down a new recording (raw=$rawThought)',
        () async {
      final dir = await Directory.systemTemp.createTemp('native_retry');
      final native = _Native()..ready.complete();
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => dir.path);
      final entry = rawThought
          ? null
          : Uf1VoiceRecorderService(
              recorder: native, tempDirectoryProvider: () async => dir);
      final raw = rawThought ? AudioRecorderService.withRecorder(native) : null;
      Future<void> start() => raw?.start() ?? entry!.start();
      Future<void> cancel() => raw?.cancel() ?? entry!.cancel();
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await raw?.dispose();
        await entry?.dispose();
        await dir.delete(recursive: true);
      });
      await start();
      final cancelling = cancel();
      await native.cancelling.future;
      final retry = start();
      final checks = native.permissionChecks;
      native.cancelled.complete();
      await cancelling;
      await retry;
      expect(checks, 1);
      expect(native.opens, 2);
      expect(native.active, isTrue);
      expect(VoicePlaybackService.isAnyRecording, isTrue);
    });
  }
  group('UF5 native finalization', () {
    late _Recognizer native;
    late OnDeviceSpeechService mic;
    late List<String> events;
    setUp(() {
      native = _Recognizer();
      mic = OnDeviceSpeechService(speech: native);
      events = [];
    });
    tearDown(() async {
      await mic.dispose();
      expect(VoicePlaybackService.isAnyRecording, isFalse);
    });
    Future<bool> begin() => mic.start(
          onWords: (text, finalResult) => events.add('$text:$finalResult'),
          onDone: () => events.add('done'),
          onError: (_) => events.add('error'),
        );
    for (final delay in [0, 50, 499]) {
      testWidgets('manual and auto stop share delayed final at ${delay}ms',
          (tester) async {
        expect(await begin(), isTrue);
        native.result('xong', ResultType.partial);
        await tester.pump(const Duration(seconds: 4));
        final stopping = mic.finishListening();
        final repeat = mic.finishListening();
        await tester.pump(Duration(milliseconds: delay));
        native.result('xong một phần', ResultType.finalResult);
        native.result('xong', ResultType.finalResult);
        await Future.wait([stopping, repeat]);
        expect(native.stops, 1);
        expect(events, ['xong:false', 'xong một phần:true']);
      });
    }
    testWidgets('partial only ends without manufacturing a final',
        (tester) async {
      await begin();
      native.result('hoàn thành', ResultType.partial);
      final stopping = mic.finishListening();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 501));
      await stopping;
      native.result('hoàn thành', ResultType.finalResult);
      expect(events, ['hoàn thành:false', 'done']);
    });
    testWidgets('abandoning final grace discards delayed confirmation',
        (tester) async {
      await begin();
      final pending = mic.finishListening();
      await tester.pump();
      await mic.cancel();
      native.result('xong', ResultType.finalResult);
      await pending;
      expect(events, isEmpty);
    });
    testWidgets('native stop hang recovers and releases audio focus',
        (tester) async {
      native.stopGate = Completer<void>();
      await begin();
      final pending = mic.finishListening();
      await tester.pump(const Duration(milliseconds: 950));
      expect(VoicePlaybackService.isAnyRecording, isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      await pending;
      expect(VoicePlaybackService.isAnyRecording, isFalse);
      native.stopGate!.complete();
      expect(events, ['done']);
    });
    test('failed native listen cannot deliver late result or leak mic activity',
        () async {
      native.fail = true;
      expect(await begin(), isFalse);
      native.result('chốt', ResultType.finalResult);
      expect(VoicePlaybackService.isAnyRecording, isFalse);
      expect(events, ['error']);
      native.fail = false;
      expect(await begin(), isTrue);
      native.result('chưa xong', ResultType.finalResult);
      expect(events, ['error', 'chưa xong:true']);
    });
  });
  testWidgets(
      'native notListening before listen resolves still starts final grace',
      (tester) async {
    final native = _Recognizer()..notifyEarly = true;
    final mic = OnDeviceSpeechService(speech: native);
    var done = 0;
    await mic.start(onWords: (_, __) {}, onDone: () => done++, onError: fail);
    await tester.pump(const Duration(milliseconds: 550));
    await mic.dispose();
    expect(done, 1);
  });
  test('a cancelled Dio request is never reported as a network failure',
      () async {
    final stt = TwoTierSttService(
        backend: (_, {required recordingId, thoughtId}) async =>
            throw DioException(
                requestOptions: RequestOptions(path: '/voice/transcriptions'),
                type: DioExceptionType.cancel));
    await expectLater(stt.transcribeTwoTier('a', recordingId: 'id'),
        throwsA(isA<SttCancelled>()));
  });
}

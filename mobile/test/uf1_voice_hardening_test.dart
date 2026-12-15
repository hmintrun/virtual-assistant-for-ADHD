import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_to_text.dart';

class _HardeningRecorder extends Fake implements Uf1VoiceRecorderService {
  @override
  void Function(ThoughtRecording recording)? onAutoStopped;
  @override
  void Function(RecorderException error)? onAutoStopFailed;
  @override
  void Function(double db, bool hasSpeech)? onAmplitudeLevel;

  bool _recording = false;
  @override
  bool get isRecording => _recording;
  @override
  bool get isFinalizing => false;
  @override
  bool get hasDetectedSpeech => false;

  int startCalls = 0;
  int cancelCalls = 0;
  int stopCalls = 0;
  Object? startError;
  Object? stopError;
  ThoughtRecording? nextRecording;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> start({
    Duration maxDuration = Uf1VoiceRecorderService.defaultMaxDuration,
  }) async {
    startCalls += 1;
    if (startError != null) throw startError!;
    _recording = true;
  }

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    stopCalls += 1;
    _recording = false;
    if (stopError != null) throw stopError!;
    return nextRecording ??
        const ThoughtRecording(
          path: '/tmp/uf1_hardening.m4a',
          duration: Duration(seconds: 2),
          sizeBytes: 2048,
        );
  }

  @override
  Future<void> cancel() async {
    cancelCalls += 1;
    _recording = false;
  }

  @override
  Future<void> deleteRecording(String path) async {}

  @override
  Future<void> dispose() async {
    _recording = false;
  }
}

class _FakeOnDeviceSpeech extends Fake implements OnDeviceSpeechService {
  int startCalls = 0;
  bool shouldSucceed = true;
  String? errorToEmit;
  void Function()? _onDone;

  @override
  bool get isListening => false;

  @override
  Future<void> requestAndroidPermission() async {}

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
    void Function(double level)? onSoundLevel,
  }) async {
    startCalls += 1;
    _onDone = onDone;
    if (errorToEmit != null) {
      onError(errorToEmit!);
      return false;
    }
    return shouldSucceed;
  }

  @override
  Future<void> stop() async => _onDone?.call();

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {}
}

class _SlowOrFailingTranscription extends Fake
    implements VoiceTranscriptionService {
  Completer<VoiceTranscriptionResult>? pendingCompleter;
  Object? errorToThrow;
  int calls = 0;

  @override
  Future<VoiceTranscriptionResult> transcribeM4aWithMetadata(
    String path, {
    required String recordingId,
    String? thoughtId,
    CancelToken? cancelToken,
  }) {
    calls += 1;
    if (errorToThrow != null) return Future<VoiceTranscriptionResult>.error(errorToThrow!);
    return pendingCompleter!.future;
  }
}

class _AmplitudeFakeAudioRecorder extends Fake implements AudioRecorder {
  final StreamController<Amplitude> amplitudeController =
      StreamController<Amplitude>.broadcast();
  bool started = false;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    started = true;
  }

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      amplitudeController.stream;

  @override
  Future<String?> stop() async {
    started = false;
    return null;
  }

  @override
  Future<void> cancel() async {
    started = false;
  }

  @override
  Future<void> dispose() async {
    await amplitudeController.close();
  }
}

class _FakeSpeechToTextPlatform extends Fake implements SpeechToText {
  List<LocaleName> localesResult = const [];
  bool listenThrows = false;
  String? capturedLocaleId;

  @override
  bool get isListening => false;

  @override
  Future<bool> initialize({
    void Function(SpeechRecognitionError errorNotification)? onError,
    void Function(String status)? onStatus,
    dynamic debugLogging = false,
    Duration finalTimeout = const Duration(milliseconds: 2000),
    List<SpeechConfigOption>? options,
  }) async =>
      true;

  @override
  Future<List<LocaleName>> locales() async => localesResult;

  @override
  Future<dynamic> listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    dynamic cancelOnError = false,
    dynamic partialResults = true,
    dynamic onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    dynamic sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    if (listenThrows) {
      throw StateError('speech engine unavailable');
    }
    capturedLocaleId = listenOptions?.localeId ?? localeId;
    return true;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}
}

class _CaptureMultipartAdapter implements HttpClientAdapter {
  RequestOptions? capturedOptions;
  String? capturedMultipartBody;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    capturedOptions = options;
    if (requestStream != null) {
      final bytes = <int>[];
      await for (final chunk in requestStream) {
        bytes.addAll(chunk);
      }
      capturedMultipartBody = utf8.decode(bytes, allowMalformed: true);
    }
    return ResponseBody.fromString(
      jsonEncode({
        'data': {
          'text': 'ôn bài toán cao cấp',
          'input_source': 'voice',
          'low_confidence': false,
        }
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

Widget _wrapTaskEntry({
  required _HardeningRecorder recorder,
  required VoiceTranscriptionService transcriptionService,
  OnDeviceSpeechService? speechService,
}) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider<TaskProvider>(create: (_) => TaskProvider()),
    ],
    child: MaterialApp(
      theme: ThemeData.light().copyWith(
        extensions: const <ThemeExtension<dynamic>>[MelbelPalette.light],
      ),
      home: TaskEntryScreen(
        recorder: recorder,
        transcriptionService: transcriptionService,
        speechService: speechService ?? _FakeOnDeviceSpeech(),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('UF1 Voice Hardening Regression Tests', () {
    testWidgets(
      'AppLifecycleState.paused cancels active server recording cleanly without leaving zombie mic',
      (tester) async {
        final recorder = _HardeningRecorder();
        final transcription = _SlowOrFailingTranscription();
        await tester.pumpWidget(
          _wrapTaskEntry(recorder: recorder, transcriptionService: transcription),
        );
        await tester.pump();

        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        expect(recorder.startCalls, 1);
        expect(recorder.isRecording, isTrue);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();

        expect(recorder.cancelCalls, 1);
        expect(recorder.isRecording, isFalse);
        expect(find.textContaining('Đã tạm dừng thu âm khi rời màn hình'), findsOneWidget);
      },
    );

    testWidgets(
      'MIC_TOO_SHORT (countsAsFailure: false) and MIC_PERMISSION_DENIED keep server voice mode intact',
      (tester) async {
        final recorder = _HardeningRecorder()
          ..stopError = const RecorderException(
            'Giữ nút lâu hơn một chút để nói nhé.',
            countsAsFailure: false,
            errorCode: 'MIC_TOO_SHORT',
          );
        final speech = _FakeOnDeviceSpeech();
        await tester.pumpWidget(
          _wrapTaskEntry(
            recorder: recorder,
            transcriptionService: _SlowOrFailingTranscription(),
            speechService: speech,
          ),
        );
        await tester.pump();

        // Tap start then stop immediately with MIC_TOO_SHORT -> stays on server recorder
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        await tester.tap(find.byTooltip('Dừng nghe'));
        await tester.pump();

        expect(find.text('Giữ nút lâu hơn một chút để nói nhé.'), findsOneWidget);
        expect(find.text('Dùng lại giọng nói máy chủ'), findsNothing);
        expect(speech.startCalls, 0);

        // Next, MIC_PERMISSION_DENIED on start -> shows guidance + opens editor, does not lock on-device
        recorder.startError = const RecorderException(
          'Chưa có quyền dùng micro.',
          countsAsFailure: false,
          errorCode: 'MIC_PERMISSION_DENIED',
        );
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();

        expect(find.textContaining('Chưa có quyền dùng micro'), findsOneWidget);
        expect(find.byType(TextField), findsOneWidget);
        expect(find.text('Dùng lại giọng nói máy chủ'), findsNothing);
        expect(speech.startCalls, 0);
      },
    );

    testWidgets(
      'Reset button "Dùng lại giọng nói máy chủ" exits on-device fallback back to server recorder',
      (tester) async {
        final recorder = _HardeningRecorder()
          ..startError = const RecorderException(
            'Mic hardware error',
            countsAsFailure: true,
            errorCode: 'MIC_START_FAILED',
          );
        final speech = _FakeOnDeviceSpeech();
        await tester.pumpWidget(
          _wrapTaskEntry(
            recorder: recorder,
            transcriptionService: _SlowOrFailingTranscription(),
            speechService: speech,
          ),
        );
        await tester.pump();

        // Fail start -> triggers on-device fallback
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        expect(find.text('Dùng lại giọng nói máy chủ'), findsOneWidget);

        // Tap reset -> returns to server recorder mode
        recorder.startError = null;
        final resetBtn = find.text('Dùng lại giọng nói máy chủ');
        await tester.ensureVisible(resetBtn);
        await tester.pump();
        await tester.tap(resetBtn);
        await tester.pump();
        expect(find.text('Dùng lại giọng nói máy chủ'), findsNothing);

        final startBtn = find.byTooltip('Bắt đầu nói');
        await tester.ensureVisible(startBtn);
        await tester.pump();
        await tester.tap(startBtn);
        await tester.pump();
        expect(recorder.startCalls, 2);
        expect(speech.startCalls, 0);
      },
    );

    testWidgets(
      'Shows "Hủy chờ" while server STT is in flight and cancels cleanly to open editor',
      (tester) async {
        final recorder = _HardeningRecorder();
        final transcription = _SlowOrFailingTranscription()
          ..pendingCompleter = Completer<VoiceTranscriptionResult>();
        await tester.pumpWidget(
          _wrapTaskEntry(recorder: recorder, transcriptionService: transcription),
        );
        await tester.pump();

        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        await tester.tap(find.byTooltip('Dừng nghe'));
        await tester.pump();

        expect(transcription.calls, 1);
        final cancelBtn = find.text('Hủy chờ');
        expect(cancelBtn, findsOneWidget);

        await tester.ensureVisible(cancelBtn);
        await tester.pump();
        await tester.tap(cancelBtn);
        await tester.pump();

        expect(find.text('Hủy chờ'), findsNothing);
        expect(find.byType(TextField), findsOneWidget);
        expect(find.textContaining('Đã hủy chờ nhận diện'), findsOneWidget);
      },
    );

    test(
      'OnDeviceSpeechService falls back cleanly to vi-VN when locales() is empty and handles listen errors',
      () async {
        final fakeStt = _FakeSpeechToTextPlatform();
        final service = OnDeviceSpeechService(speech: fakeStt);
        String? reportedError;

        final ok = await service.start(
          onWords: (_, __) {},
          onError: (msg) => reportedError = msg,
          onDone: () {},
        );
        expect(ok, isTrue);
        expect(fakeStt.capturedLocaleId, 'vi-VN');
        expect(reportedError, isNull);

        await service.cancel();

        fakeStt.listenThrows = true;
        final failed = await service.start(
          onWords: (_, __) {},
          onError: (msg) => reportedError = msg,
          onDone: () {},
        );
        expect(failed, isFalse);
        expect(reportedError, 'Chưa bật được nhận diện giọng nói trên máy.');
      },
    );

    test(
      'VoiceTranscriptionService sets explicit audio/mp4 contentType on MultipartFile upload',
      () async {
        SharedPreferences.setMockInitialValues({'focus_device_id': 'dev-1'});
        final tmpDir = await Directory.systemTemp.createTemp('uf1_mp4_upload_');
        addTearDown(() async {
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        });
        final m4aFile = File('${tmpDir.path}/sample.m4a');
        await m4aFile.writeAsBytes(const [0, 0, 0, 28, 102, 116, 121, 112]);

        final dio = Dio(BaseOptions(baseUrl: 'https://example.test/api/v1'));
        final adapter = _CaptureMultipartAdapter();
        dio.httpClientAdapter = adapter;
        final service = VoiceTranscriptionService(
          api: ApiClient(dio: dio, bindSession: false),
        );

        final result = await service.transcribeM4aWithMetadata(
          m4aFile.path,
          recordingId: 'rec-1',
        );
        expect(result.text, 'ôn bài toán cao cấp');
        expect(
          adapter.capturedMultipartBody?.toLowerCase(),
          contains('content-type: audio/mp4'),
        );
      },
    );

    test(
      'Uf1VoiceRecorderService emits onAmplitudeLevel(db, hasSpeech) and tracks hasDetectedSpeech',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_amp_test_');
        addTearDown(() async {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
        final audioRec = _AmplitudeFakeAudioRecorder();
        final service = Uf1VoiceRecorderService(
          recorder: audioRec,
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);

        final events = <(double, bool)>[];
        service.onAmplitudeLevel = (db, hasSpeech) => events.add((db, hasSpeech));

        await service.start();
        expect(service.hasDetectedSpeech, isFalse);

        audioRec.amplitudeController.add(Amplitude(current: -52.0, max: -52.0));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(events.last.$2, isFalse);

        // #142: cần 2 mẫu giọng nói trong 1 giây (1 tiếng động lẻ không tính).
        audioRec.amplitudeController.add(Amplitude(current: -18.0, max: -12.0));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(events.last.$2, isFalse);
        audioRec.amplitudeController.add(Amplitude(current: -17.0, max: -12.0));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(events.last.$2, isTrue);
        expect(service.hasDetectedSpeech, isTrue);

        await service.cancel();
      },
    );

    test(
      'Uf1VoiceRecorderService reuses single-subscription onAmplitudeChanged stream across 3 cycles without Bad state',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_multi_cycle_');
        addTearDown(() async {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
        final audioRec = _SingleSubscriptionAudioRecorder();
        final service = Uf1VoiceRecorderService(
          recorder: audioRec,
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);

        final speechSamples = <bool>[];
        service.onAmplitudeLevel = (_, hasSpeech) => speechSamples.add(hasSpeech);

        // Cycle 1: start -> speech amplitude -> stopAndFinalize
        await service.start();
        audioRec.controller.add(Amplitude(current: -55.0, max: -50.0));
        audioRec.controller.add(Amplitude(current: -14.0, max: -10.0));
        audioRec.controller.add(Amplitude(current: -13.0, max: -10.0));
        await Future<void>.delayed(const Duration(milliseconds: 650));
        final rec1 = await service.stopAndFinalize();
        expect(rec1.sizeBytes, greaterThan(0));
        expect(speechSamples.last, isTrue);

        // Cycle 2: start -> cancel (reproduces lifecycle HOME interrupt)
        await service.start();
        audioRec.controller.add(Amplitude(current: -55.0, max: -50.0));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(service.hasDetectedSpeech, isFalse);
        await service.cancel();
        expect(audioRec.cancelCalls, 1);

        // Cycle 3: start -> speech amplitude -> stopAndFinalize
        await service.start();
        audioRec.controller.add(Amplitude(current: -55.0, max: -50.0));
        audioRec.controller.add(Amplitude(current: -16.0, max: -12.0));
        audioRec.controller.add(Amplitude(current: -15.0, max: -12.0));
        await Future<void>.delayed(const Duration(milliseconds: 650));
        final rec3 = await service.stopAndFinalize();
        expect(rec3.sizeBytes, greaterThan(0));
        expect(audioRec.onAmplitudeCalls, 3);
      },
    );

    test(
      'Uf1VoiceRecorderService cancels native recorder if onAmplitudeChanged throws after start',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_start_err_');
        addTearDown(() async {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        });
        final audioRec = _SingleSubscriptionAudioRecorder()
          ..throwOnAmplitudeChanged = true;
        final service = Uf1VoiceRecorderService(
          recorder: audioRec,
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);

        await expectLater(
          service.start(),
          throwsA(
            isA<RecorderException>()
                .having((e) => e.errorCode, 'errorCode', 'MIC_START_FAILED'),
          ),
        );
        expect(audioRec.cancelCalls, 1);
        expect(service.isRecording, isFalse);
        final leftFiles = tempDir.existsSync()
            ? tempDir.listSync(recursive: true).whereType<File>().length
            : 0;
        expect(leftFiles, 0);
      },
    );
  });
}

class _SingleSubscriptionAudioRecorder extends Fake implements AudioRecorder {
  final StreamController<Amplitude> controller = StreamController<Amplitude>();
  String? _activePath;
  int cancelCalls = 0;
  int onAmplitudeCalls = 0;
  bool throwOnAmplitudeChanged = false;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    _activePath = path;
    await File(path).writeAsBytes(const [0, 0, 0, 28, 102, 116, 121, 112]);
  }

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) {
    onAmplitudeCalls += 1;
    if (throwOnAmplitudeChanged) {
      throw StateError('amplitude stream unavailable');
    }
    return controller.stream;
  }

  @override
  Future<String?> stop() async {
    final p = _activePath;
    _activePath = null;
    return p;
  }

  @override
  Future<void> cancel() async {
    cancelCalls += 1;
    _activePath = null;
  }

  @override
  Future<void> dispose() async {
    if (controller.hasListener) {
      await controller.close();
    } else {
      unawaited(controller.close());
    }
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/task_entry_screen.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/planning_api.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:provider/provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAudioRecorder extends Fake implements AudioRecorder {
  _FakeAudioRecorder({
    this.stopCompleter,
    this.stopCalledCompleter,
    this.startCompleter,
  });

  /// Có giá trị: `start()` treo tới khi completer hoàn tất (giả lập mic treo).
  final Completer<void>? startCompleter;

  final Completer<String?>? stopCompleter;
  final Completer<void>? stopCalledCompleter;
  final StreamController<Amplitude> _amplitudeController =
      StreamController<Amplitude>.broadcast();

  RecordConfig? lastConfig;
  String? lastPath;
  int startCount = 0;
  int stopCount = 0;
  int cancelCount = 0;
  int disposeCount = 0;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    startCount++;
    lastConfig = config;
    lastPath = path;
    if (startCompleter != null) await startCompleter!.future;
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(const [1, 2, 3, 4]);
  }

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      _amplitudeController.stream;

  void emitAmplitude(double currentDb, {double? maxDb}) {
    if (!_amplitudeController.isClosed) {
      _amplitudeController.add(
        Amplitude(current: currentDb, max: maxDb ?? currentDb),
      );
    }
  }

  @override
  Future<String?> stop() async {
    stopCount++;
    if (stopCalledCompleter != null && !stopCalledCompleter!.isCompleted) {
      stopCalledCompleter!.complete();
    }
    if (stopCompleter != null) {
      return stopCompleter!.future;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
    return lastPath;
  }

  @override
  Future<void> cancel() async {
    cancelCount++;
  }

  @override
  Future<void> dispose() async {
    disposeCount++;
    if (!_amplitudeController.isClosed) {
      await _amplitudeController.close();
    }
  }
}

class _FakeUf1VoiceRecorderService extends Fake
    implements Uf1VoiceRecorderService {
  @override
  void Function(ThoughtRecording recording)? onAutoStopped;

  @override
  void Function(RecorderException error)? onAutoStopFailed;

  bool _recording = false;
  bool _finalizing = false;
  int startCount = 0;
  int stopCount = 0;
  int deleteCount = 0;
  int disposeCount = 0;
  String nextPath = '/tmp/uf1_fake_recording.m4a';
  int cancellations = 0;

  @override
  Future<void> cancel() async {
    cancellations++;
    _recording = false;
    _finalizing = false;
  }

  @override
  bool get isRecording => _recording;

  @override
  bool get isFinalizing => _finalizing;

  void beginAutoStopFinalizing() {
    _finalizing = true;
  }

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<void> start({
    Duration maxDuration = Uf1VoiceRecorderService.defaultMaxDuration,
  }) async {
    startCount++;
    _recording = true;
    _finalizing = false;
  }

  @override
  Future<ThoughtRecording> stopAndFinalize() async {
    stopCount++;
    _recording = false;
    _finalizing = false;
    return ThoughtRecording(
      path: nextPath,
      duration: const Duration(seconds: 2),
      sizeBytes: 1024,
    );
  }

  @override
  Future<void> deleteRecording(String path) async {
    deleteCount++;
  }

  @override
  Future<void> dispose() async {
    disposeCount++;
    _recording = false;
    _finalizing = false;
  }

  void triggerAutoStop(ThoughtRecording recording) {
    _recording = false;
    _finalizing = false;
    onAutoStopped?.call(recording);
  }
}

class _FakeVoiceTranscriptionService extends Fake
    implements VoiceTranscriptionService {
  _FakeVoiceTranscriptionService({
    this.nextResult = const VoiceTranscriptionResult(
      text: 'Làm bài tập toán tối nay',
      inputSource: 'voice',
      lowConfidence: true,
    ),
    this.errorToThrow,
  });

  VoiceTranscriptionResult nextResult;
  Object? errorToThrow;
  int callCount = 0;

  @override
  Future<VoiceTranscriptionResult> transcribeM4aWithMetadata(
    String path, {
    required String recordingId,
    String? thoughtId,
    CancelToken? cancelToken,
  }) async {
    callCount++;
    final error = errorToThrow;
    if (error != null) throw error;
    return nextResult;
  }
}

class _FakeOnDeviceSpeechService extends Fake
    implements OnDeviceSpeechService {
  int startCallCount = 0;
  int stopCallCount = 0;
  int cancelCallCount = 0;
  int disposeCallCount = 0;

  void Function(String words, bool isFinal)? _onWords;
  void Function()? _onDone;

  @override
  Future<void> requestAndroidPermission() async {}

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
    void Function(double level)? onSoundLevel,
  }) async {
    startCallCount++;
    _onWords = onWords;
    _onDone = onDone;
    return true;
  }

  void emitWords(String words, {bool isFinal = true}) {
    _onWords?.call(words, isFinal);
    if (isFinal) _onDone?.call();
  }

  @override
  Future<void> stop() async {
    stopCallCount++;
  }

  @override
  Future<void> cancel() async {
    cancelCallCount++;
  }

  @override
  Future<void> dispose() async {
    disposeCallCount++;
  }
}

Future<void> _pumpTaskEntryScreen(
  WidgetTester tester, {
  required TaskProvider taskProvider,
  required Uf1VoiceRecorderService recorder,
  required _FakeVoiceTranscriptionService transcriptionService,
  required _FakeOnDeviceSpeechService speechService,
}) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(taskProvider.dispose);

  await tester.pumpWidget(
    ChangeNotifierProvider<TaskProvider>.value(
      value: taskProvider,
      child: MaterialApp(
        home: TaskEntryScreen(
          recorder: recorder,
          transcriptionService: transcriptionService,
          speechService: speechService,
        ),
      ),
    ),
  );
  // Trigger addPostFrameCallback in TaskEntryScreen.initState.
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VoiceTranscriptionService (T1.1, T1.3)', () {
    test(
      'transcribeM4aWithMetadata sends multipart uf1_input with Idempotency-Key and parses metadata',
      () async {
        SharedPreferences.setMockInitialValues({'focus_device_id': 'dev-uf1'});
        final tempDir = await Directory.systemTemp.createTemp('uf1_stt_');
        addTearDown(() => tempDir.delete(recursive: true));
        final audioFile =
            await File('${tempDir.path}/sample.m4a').writeAsBytes([10, 20, 30]);

        final requests = <RequestOptions>[];
        final responses = <Map<String, dynamic>>[
          {
            'text': '  Học bài lúc 8 giờ  ',
            'input_source': 'voice',
            'low_confidence': true,
            'thought_id': 'thought-abc',
          },
          {
            'text': '  Ôn tập chương 2  ',
            'input_source': 'voice',
            'low_confidence': false,
            'thought_id': null,
          },
          {
            'text': '  Nộp báo cáo trước thứ Sáu  ',
            'input_source': 'voice',
            'low_confidence': false,
          },
        ];
        var callIndex = 0;

        final dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (request, handler) {
                requests.add(request);
                final payload = responses[callIndex++];
                handler.resolve(
                  Response(
                    requestOptions: request,
                    statusCode: 200,
                    data: {'data': payload},
                  ),
                );
              },
            ),
          );

        final service = VoiceTranscriptionService(api: ApiClient(dio: dio));

        final lowConfidenceResult = await service.transcribeM4aWithMetadata(
          audioFile.path,
          recordingId: 'rec-1',
        );
        final clearResult = await service.transcribeM4aWithMetadata(
          audioFile.path,
          recordingId: 'rec-1',
        );
        final plainText = await service.transcribeM4a(
          audioFile.path,
          recordingId: 'rec-2',
        );

        expect(requests, hasLength(3));
        for (final req in requests) {
          expect(req.method, 'POST');
          expect(req.path, '/voice/transcriptions');
          expect(req.receiveTimeout, const Duration(seconds: 48));
          expect(req.data, isA<FormData>());
          final formData = req.data as FormData;
          final fields = Map.fromEntries(formData.fields);
          expect(fields['purpose'], 'uf1_input');
          expect(fields['device_id'], 'dev-uf1');
          expect(fields.containsKey('thought_id'), isFalse);
          expect(formData.files.single.key, 'file');
          expect(req.headers['Idempotency-Key'], isA<String>());
          expect((req.headers['Idempotency-Key'] as String).isNotEmpty, isTrue);
        }

        // Same recordingId keeps deterministic Idempotency-Key; different ID changes it.
        expect(
          requests[0].headers['Idempotency-Key'],
          requests[1].headers['Idempotency-Key'],
        );
        expect(
          requests[2].headers['Idempotency-Key'],
          isNot(requests[0].headers['Idempotency-Key']),
        );

        expect(lowConfidenceResult.text, 'Học bài lúc 8 giờ');
        expect(lowConfidenceResult.lowConfidence, isTrue);
        expect(lowConfidenceResult.inputSource, 'voice');
        expect(lowConfidenceResult.thoughtId, 'thought-abc');

        expect(clearResult.text, 'Ôn tập chương 2');
        expect(clearResult.lowConfidence, isFalse);
        expect(clearResult.inputSource, 'voice');
        expect(clearResult.thoughtId, isNull);

        expect(plainText, 'Nộp báo cáo trước thứ Sáu');
      },
    );
  });

  group('SilenceEndpointTracker (#142: 4s im lặng dùng chung)', () {
    final baseTime = DateTime(2026, 11, 20, 10, 0, 0);
    DateTime at(int ms) => baseTime.add(Duration(milliseconds: ms));

    /// Mẫu đầu là tiếng nền, rồi 2 mẫu giọng nói trong 1 giây.
    void speak(SilenceEndpointTracker tracker, {double noise = -55}) {
      expect(tracker.onSample(noise, at(0)), isFalse);
      expect(tracker.onSample(-20, at(200)), isFalse);
      expect(tracker.onSample(-22, at(400)), isFalse);
      expect(tracker.hasDetectedSpeech, isTrue);
    }

    test('mặc định dùng mức 4 giây chung', () {
      expect(SilenceEndpointTracker().silenceTimeout,
          const Duration(seconds: 4));
      expect(kVoiceSilenceTimeout, const Duration(seconds: 4));
    });

    test('không có noSpeechTimeout thì không bao giờ cắt khi chưa nói', () {
      final tracker = SilenceEndpointTracker();
      for (var sec = 0; sec <= 12; sec++) {
        expect(tracker.onSample(-55.0, baseTime.add(Duration(seconds: sec))),
            isFalse);
      }
      expect(tracker.hasDetectedSpeech, isFalse);
    });

    test('một tiếng động lẻ không tính là đã nói, hai mẫu trong 1 giây thì có',
        () {
      final tracker = SilenceEndpointTracker();
      tracker.onSample(-55, at(0));
      tracker.onSample(-15, at(200)); // cộc bàn
      tracker.onSample(-55, at(400));
      tracker.onSample(-55, at(1400));
      expect(tracker.hasDetectedSpeech, isFalse);
      tracker.onSample(-20, at(1600));
      tracker.onSample(-21, at(1800));
      expect(tracker.hasDetectedSpeech, isTrue);
    });

    test('giữ khoảng ngừng 2–3 giây, chỉ dừng khi im đủ 4 giây', () {
      final tracker = SilenceEndpointTracker();
      speak(tracker);
      // Ngừng 3 giây rồi nói tiếp: không dừng.
      expect(tracker.onSample(-60, at(600)), isFalse);
      expect(tracker.onSample(-60, at(3600)), isFalse);
      expect(tracker.onSample(-20, at(3800)), isFalse);
      // Im lại từ 4000ms: 3999ms chưa dừng, đủ 4000ms thì dừng.
      expect(tracker.onSample(-60, at(4000)), isFalse);
      expect(tracker.onSample(-60, at(7999)), isFalse);
      expect(tracker.onSample(-60, at(8000)), isTrue);
    });

    test('phòng ồn nền -38 dB vẫn nhận ra im lặng (ngưỡng thích nghi)', () {
      final tracker = SilenceEndpointTracker();
      speak(tracker, noise: -38);
      expect(tracker.onSample(-38, at(600)), isFalse);
      expect(tracker.onSample(-37, at(4599)), isFalse);
      expect(tracker.onSample(-38, at(4600)), isTrue);
    });

    test('bấm mic mà không nói gì thì dừng sau noSpeechTimeout', () {
      final tracker =
          SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
      expect(tracker.hasSamples, isFalse);
      expect(tracker.onSample(-55, at(0)), isFalse);
      expect(tracker.hasSamples, isTrue);
      expect(tracker.onSample(-55, at(6999)), isFalse);
      expect(tracker.onSample(-55, at(7000)), isTrue);
      expect(tracker.hasDetectedSpeech, isFalse);
    });

    test('đã nói thì noSpeechTimeout không cắt ngang', () {
      final tracker = SilenceEndpointTracker(
          noSpeechTimeout: const Duration(seconds: 1));
      speak(tracker);
      expect(tracker.onSample(-20, at(3000)), isFalse);
      expect(tracker.onSample(-60, at(3200)), isFalse);
    });

    test('bỏ qua NaN / +Infinity, -Infinity tính là im lặng', () {
      final tracker = SilenceEndpointTracker();
      expect(tracker.onSample(double.nan, at(0)), isFalse);
      expect(tracker.onSample(double.infinity, at(0)), isFalse);
      expect(tracker.hasSamples, isFalse);
      speak(tracker);
      expect(tracker.onSample(double.negativeInfinity, at(600)), isFalse);
      expect(tracker.onSample(double.nan, at(2000)), isFalse);
      expect(tracker.onSample(double.negativeInfinity, at(4600)), isTrue);
    });

    test('reset() đưa về trạng thái chưa nói', () {
      final tracker = SilenceEndpointTracker();
      speak(tracker);
      tracker.reset();
      expect(tracker.hasDetectedSpeech, isFalse);
      expect(tracker.hasSamples, isFalse);
    });
  });

  group('Uf1VoiceRecorderService & RISK-04 separation (T1.1, T1.2, RISK-04)',
      () {
    test(
      'start() passes speech-processing RecordConfig with pauseResume and auto-stops cleanly after 4s+ silence without duplicate stop race',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_rec_');
        addTearDown(() => tempDir.delete(recursive: true));

        final fakeRecorder = _FakeAudioRecorder();
        final service = Uf1VoiceRecorderService(
          recorder: fakeRecorder,
          autoStopOnSilence: true,
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);

        final autoStopped = <ThoughtRecording>[];
        final autoStopFailed = <RecorderException>[];
        final completed = Completer<void>();
        service.onAutoStopped = (recording) {
          autoStopped.add(recording);
          if (!completed.isCompleted) completed.complete();
        };
        service.onAutoStopFailed = autoStopFailed.add;

        await service.start();

        expect(service.isRecording, isTrue);
        expect(fakeRecorder.startCount, 1);
        final config = fakeRecorder.lastConfig;
        expect(config, isNotNull);
        expect(config!.echoCancel, isTrue);
        expect(config.noiseSuppress, isTrue);
        expect(config.autoGain, isTrue);
        expect(config.audioInterruption, AudioInterruptionMode.pauseResume);
        expect(config.audioInterruption, isNot(AudioInterruptionMode.none));

        // Tiếng nền, 2 mẫu giọng nói, rồi im quá mức 4 giây mặc định.
        fakeRecorder.emitAmplitude(-55.0);
        fakeRecorder.emitAmplitude(-20.0);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        fakeRecorder.emitAmplitude(-21.0);
        fakeRecorder.emitAmplitude(-50.0);
        await Future<void>.delayed(const Duration(milliseconds: 4100));

        // Burst multiple silence samples simultaneously to ensure no duplicate stop race.
        fakeRecorder.emitAmplitude(-52.0);
        fakeRecorder.emitAmplitude(-55.0);
        fakeRecorder.emitAmplitude(-60.0);

        await completed.future.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(autoStopFailed, isEmpty);
        expect(autoStopped, hasLength(1));
        expect(fakeRecorder.stopCount, 1);
        expect(service.isRecording, isFalse);
        expect(autoStopped.single.sizeBytes, 4);
        expect(
          autoStopped.single.duration,
          greaterThanOrEqualTo(Uf1VoiceRecorderService.minDuration),
        );
      },
    );

    test(
      'isFinalizing stays true while stop() is in flight during _autoStop() and resets to false once onAutoStopped fires',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_fin_');
        addTearDown(() => tempDir.delete(recursive: true));

        final stopCalledCompleter = Completer<void>();
        final stopCompleter = Completer<String?>();
        addTearDown(() {
          if (!stopCompleter.isCompleted) stopCompleter.complete(null);
        });

        final fakeRecorder = _FakeAudioRecorder(
          stopCalledCompleter: stopCalledCompleter,
          stopCompleter: stopCompleter,
        );
        final service = Uf1VoiceRecorderService(
          recorder: fakeRecorder,
          silenceTimeout: const Duration(milliseconds: 200),
          autoStopOnSilence: true,
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);

        final autoStopped = <ThoughtRecording>[];
        final completed = Completer<void>();
        service.onAutoStopped = (recording) {
          autoStopped.add(recording);
          if (!completed.isCompleted) completed.complete();
        };

        await service.start();
        expect(service.isFinalizing, isFalse);

        // Wait past minDuration (600ms) and trigger silence auto-stop.
        fakeRecorder.emitAmplitude(-55.0);
        fakeRecorder.emitAmplitude(-20.0);
        fakeRecorder.emitAmplitude(-21.0);
        await Future<void>.delayed(const Duration(milliseconds: 650));
        fakeRecorder.emitAmplitude(-50.0);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        fakeRecorder.emitAmplitude(-52.0);

        await stopCalledCompleter.future.timeout(const Duration(seconds: 2));
        expect(service.isFinalizing, isTrue);
        expect(fakeRecorder.stopCount, 1);

        stopCompleter.complete(fakeRecorder.lastPath);
        await completed.future.timeout(const Duration(seconds: 2));

        expect(service.isFinalizing, isFalse);
        expect(autoStopped, hasLength(1));
        expect(fakeRecorder.stopCount, 1);
      },
    );

    test(
      '#142: bấm mic mà không nói gì thì bỏ bản thu và báo MIC_NO_SPEECH',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_nosp_');
        addTearDown(() => tempDir.delete(recursive: true));
        final fakeRecorder = _FakeAudioRecorder();
        final service = Uf1VoiceRecorderService(
          recorder: fakeRecorder,
          noSpeechTimeout: const Duration(milliseconds: 200),
          autoStopOnSilence: true,
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);
        final stopped = <ThoughtRecording>[];
        final failed = Completer<RecorderException>();
        service.onAutoStopped = stopped.add;
        service.onAutoStopFailed = failed.complete;

        await service.start();
        fakeRecorder.emitAmplitude(-55.0);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        fakeRecorder.emitAmplitude(-56.0);

        final error = await failed.future.timeout(const Duration(seconds: 2));
        expect(error.errorCode, 'MIC_NO_SPEECH');
        expect(error.countsAsFailure, isFalse);
        expect(Uf1VoiceRecorderService.shouldKeepServerVoice(error), isTrue);
        expect(stopped, isEmpty);
        expect(fakeRecorder.stopCount, 0);
        expect(fakeRecorder.cancelCount, 1);
        expect(service.isRecording, isFalse);
        expect(File(fakeRecorder.lastPath!).existsSync(), isFalse);
      },
    );

    test(
      '#142: bộ thu native treo khi bật thì báo MIC_START_FAILED và hủy micro',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('uf1_hang_');
        addTearDown(() => tempDir.delete(recursive: true));
        final hang = Completer<void>();
        addTearDown(() {
          if (!hang.isCompleted) hang.complete();
        });
        final fakeRecorder = _FakeAudioRecorder(startCompleter: hang);
        final service = Uf1VoiceRecorderService(
          recorder: fakeRecorder,
          startTimeout: const Duration(milliseconds: 100),
          tempDirectoryProvider: () async => tempDir,
        );
        addTearDown(service.dispose);

        await expectLater(
          service.start(),
          throwsA(isA<RecorderException>()
              .having((e) => e.errorCode, 'errorCode', 'MIC_START_FAILED')),
        );
        expect(service.isRecording, isFalse);
        expect(fakeRecorder.cancelCount, 1);
      },
    );

    test(
      'RISK-04: UF4 AudioRecorderService remains completely intact with AudioInterruptionMode.none',
      () {
        expect(AudioRecorderService.maxFailures, 3);
        expect(
          AudioRecorderService.minDuration,
          const Duration(milliseconds: 600),
        );
        expect(
          AudioRecorderService.defaultMaxDuration,
          const Duration(minutes: 2),
        );

        final uf4Recorder = AudioRecorderService.taskEntry();
        expect(uf4Recorder.isRecording, isFalse);
        expect(uf4Recorder.failedAttempts, 0);
        expect(uf4Recorder.shouldFallbackToText, isFalse);

        final uf4SourceFile = File('lib/services/audio_recorder_service.dart');
        expect(uf4SourceFile.existsSync(), isTrue);
        final source = uf4SourceFile.readAsStringSync();
        expect(source, contains('audioInterruption: AudioInterruptionMode.none'));
        expect(source, isNot(contains('AudioInterruptionMode.pauseResume')));
        expect(source, isNot(contains('SilenceEndpointTracker')));
      },
    );
  });

  group('TaskProvider (T1.3)', () {
    test(
      'tracks isVoiceLowConfidence, preserves entry_source voice, handles identical trimmed re-apply, and resets on clearDraft',
      () async {
        FlutterSecureStorage.setMockInitialValues({});

        final requests = <RequestOptions>[];
        final dio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (request, handler) {
                requests.add(request);
                handler.resolve(
                  Response(
                    requestOptions: request,
                    statusCode: 201,
                    data: {
                      'data': {
                        'draft_id': 'draft-voice-1',
                        'client_draft_id': 'client-1',
                        'stage': 'captured',
                        'summary_revision': 1,
                        'planning_input_revision': 1,
                        'input_source': 'voice',
                        'raw_input': 'Học bài lúc 8 giờ',
                        'summary': {
                          'title': 'Học bài lúc 8 giờ',
                          'can_plan': false,
                          'clarification_issues': <Object>[],
                        },
                      },
                    },
                  ),
                );
              },
            ),
          );

        final provider = TaskProvider(
          planningApi: PlanningApi(client: ApiClient(dio: dio)),
        );
        addTearDown(provider.dispose);

        provider.setTitle(
          'Học bài lúc 8 giờ',
          fromVoice: true,
          lowConfidence: true,
        );
        expect(provider.isVoiceLowConfidence, isTrue);

        // Allow async _persist() to flush to FlutterSecureStorage.
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final persistedJson = await const FlutterSecureStorage().read(
          key: 'proplan.uf1.current_draft.v1',
        );
        expect(persistedJson, isNotNull);
        final persistedMap = jsonDecode(persistedJson!) as Map<String, dynamic>;
        expect(persistedMap['entry_source'], 'voice');

        // Also confirm draft payload sent to backend keeps input_source == 'voice'.
        await provider.saveDraftToBackend();
        expect(requests, isNotEmpty);
        expect(requests.first.path, '/drafts');
        expect((requests.first.data as Map)['input_source'], 'voice');

        // Editing text manually clears low-confidence banner flag.
        provider.setTitle('Học bài lúc 9 giờ');
        expect(provider.isVoiceLowConfidence, isFalse);

        // Re-applying voice result with identical trimmed text still sets low confidence.
        provider.setTitle(
          'Học bài lúc 9 giờ',
          fromVoice: true,
          lowConfidence: true,
        );
        expect(provider.isVoiceLowConfidence, isTrue);

        // clearDraft resets low confidence and entry source.
        provider.clearDraft();
        expect(provider.isVoiceLowConfidence, isFalse);
        expect(provider.title, isEmpty);

        // Starting from manual text and then applying identical trimmed text
        // from voice must persist entry_source == 'voice' in FlutterSecureStorage.
        provider.setTitle('Đọc tài liệu mới');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final textOnlyJson = await const FlutterSecureStorage().read(
          key: 'proplan.uf1.current_draft.v1',
        );
        expect(textOnlyJson, isNotNull);
        expect(
          (jsonDecode(textOnlyJson!) as Map<String, dynamic>)['entry_source'],
          'text',
        );

        provider.setTitle(
          'Đọc tài liệu mới',
          fromVoice: true,
          lowConfidence: true,
        );
        expect(provider.isVoiceLowConfidence, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final voiceReappliedJson = await const FlutterSecureStorage().read(
          key: 'proplan.uf1.current_draft.v1',
        );
        expect(voiceReappliedJson, isNotNull);
        expect(
          (jsonDecode(voiceReappliedJson!)
              as Map<String, dynamic>)['entry_source'],
          'voice',
        );
      },
    );
  });

  group('TaskEntryScreen Widget Tests (T1.1, T1.2, T1.3, W3C COGA)', () {
    testWidgets('TN-02 chuyển sang bàn phím dừng mic và bỏ callback cũ',
        (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final task = TaskProvider();
      final recorder = _FakeUf1VoiceRecorderService();
      final stt = _FakeVoiceTranscriptionService();
      await _pumpTaskEntryScreen(
        tester,
        taskProvider: task,
        recorder: recorder,
        transcriptionService: stt,
        speechService: _FakeOnDeviceSpeechService(),
      );
      await tester.tap(find.byTooltip('Bắt đầu nói'));
      await tester.pump();
      expect(recorder.isRecording, isTrue);
      final lateCallback = recorder.onAutoStopped!;
      await tester.tap(find.byTooltip('Nhập bằng bàn phím'));
      await tester.pump();
      expect(recorder.isRecording, isFalse);
      expect(recorder.cancellations, 1);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
      await tester.enterText(find.byType(TextField), 'Nội dung gõ tay');
      lateCallback(const ThoughtRecording(
        path: 'late.aac',
        duration: Duration(seconds: 3),
        sizeBytes: 128,
      ));
      await tester.pump();
      expect(task.inputText, 'Nội dung gõ tay');
      expect(stt.callCount, 0);
      expect(recorder.deleteCount, 1);
    });
    testWidgets(
      'low_confidence transcript populates TextField, shows banner without auto-navigating, focuses on tap, and dismisses banner on edit',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({});
        final taskProvider = TaskProvider();
        final fakeRecorder = _FakeUf1VoiceRecorderService();
        final fakeTranscription = _FakeVoiceTranscriptionService(
          nextResult: const VoiceTranscriptionResult(
            text: 'Làm bài tập toán tối nay',
            inputSource: 'voice',
            lowConfidence: true,
          ),
        );
        final fakeSpeech = _FakeOnDeviceSpeechService();

        await _pumpTaskEntryScreen(
          tester,
          taskProvider: taskProvider,
          recorder: fakeRecorder,
          transcriptionService: fakeTranscription,
          speechService: fakeSpeech,
        );

        expect(
          find.byKey(const Key('uf1_low_confidence_banner')),
          findsNothing,
        );

        // Start recording via mic button.
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        expect(fakeRecorder.startCount, 1);

        // Stop recording (or auto-stop) -> backend returns low_confidence: true.
        await tester.tap(find.byTooltip('Dừng nghe'));
        await tester.pump();
        await tester.pump();

        expect(fakeTranscription.callCount, 1);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller?.text,
          'Làm bài tập toán tối nay',
        );
        expect(
          find.byKey(const Key('uf1_low_confidence_banner')),
          findsOneWidget,
        );
        expect(find.byType(AiLoadingScreen), findsNothing);

        // Tapping banner focuses the TextField.
        final textFieldFocus =
            tester.widget<TextField>(find.byType(TextField)).focusNode!;
        expect(textFieldFocus.hasFocus, isFalse);

        await tester.tap(find.byKey(const Key('uf1_low_confidence_banner')));
        await tester.pump();
        expect(textFieldFocus.hasFocus, isTrue);

        // Editing text inside TextField dismisses the low-confidence banner.
        await tester.enterText(
          find.byType(TextField),
          'Làm bài tập toán lúc 20 giờ',
        );
        await tester.pump();

        expect(
          find.byKey(const Key('uf1_low_confidence_banner')),
          findsNothing,
        );
        expect(taskProvider.isVoiceLowConfidence, isFalse);
      },
    );

    testWidgets(
      'auto-stop silence endpointing transcribes without auto-navigating when low_confidence is true',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({});
        final taskProvider = TaskProvider();
        final fakeRecorder = _FakeUf1VoiceRecorderService();
        final fakeTranscription = _FakeVoiceTranscriptionService(
          nextResult: const VoiceTranscriptionResult(
            text: 'Đọc xong chương 3',
            inputSource: 'voice',
            lowConfidence: true,
          ),
        );
        final fakeSpeech = _FakeOnDeviceSpeechService();

        await _pumpTaskEntryScreen(
          tester,
          taskProvider: taskProvider,
          recorder: fakeRecorder,
          transcriptionService: fakeTranscription,
          speechService: fakeSpeech,
        );

        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();

        fakeRecorder.triggerAutoStop(
          const ThoughtRecording(
            path: '/tmp/uf1_autostop.m4a',
            duration: Duration(seconds: 4),
            sizeBytes: 2048,
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(fakeTranscription.callCount, 1);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller?.text,
          'Đọc xong chương 3',
        );
        expect(
          find.byKey(const Key('uf1_low_confidence_banner')),
          findsOneWidget,
        );
        expect(find.byType(AiLoadingScreen), findsNothing);
      },
    );

    testWidgets(
      'falls back gracefully to OnDeviceSpeechService when transcription throws',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({});
        final taskProvider = TaskProvider();
        final fakeRecorder = _FakeUf1VoiceRecorderService();
        final fakeTranscription = _FakeVoiceTranscriptionService(
          errorToThrow: const ApiException('Mất kết nối máy chủ STT'),
        );
        final fakeSpeech = _FakeOnDeviceSpeechService();

        await _pumpTaskEntryScreen(
          tester,
          taskProvider: taskProvider,
          recorder: fakeRecorder,
          transcriptionService: fakeTranscription,
          speechService: fakeSpeech,
        );

        // Start & stop recording -> backend STT throws.
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        await tester.tap(find.byTooltip('Dừng nghe'));
        await tester.pump();
        await tester.pump();

        expect(fakeTranscription.callCount, 1);
        expect(
          find.textContaining('Chạm mic để thử nhận diện trên máy'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // Tapping mic again switches cleanly to OnDeviceSpeechService.
        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        expect(fakeSpeech.startCallCount, 1);

        fakeSpeech.emitWords('Ôn bài tiếng Anh');
        await tester.pump();

        expect(
          tester.widget<TextField>(find.byType(TextField)).controller?.text,
          'Ôn bài tiếng Anh',
        );
        expect(
          find.byKey(const Key('uf1_low_confidence_banner')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'manual stop tap during in-flight silence auto-stop does not throw or trigger on-device fallback',
      (tester) async {
        FlutterSecureStorage.setMockInitialValues({});
        final taskProvider = TaskProvider();
        final fakeRecorder = _FakeUf1VoiceRecorderService();
        final fakeTranscription = _FakeVoiceTranscriptionService(
          nextResult: const VoiceTranscriptionResult(
            text: 'Hoàn tất bài tập nhóm',
            inputSource: 'voice',
            lowConfidence: false,
          ),
        );
        final fakeSpeech = _FakeOnDeviceSpeechService();

        await _pumpTaskEntryScreen(
          tester,
          taskProvider: taskProvider,
          recorder: fakeRecorder,
          transcriptionService: fakeTranscription,
          speechService: fakeSpeech,
        );

        await tester.tap(find.byTooltip('Bắt đầu nói'));
        await tester.pump();
        expect(fakeRecorder.isRecording, isTrue);

        // Simulate _autoStop() currently finalizing native stop().
        fakeRecorder.beginAutoStopFinalizing();
        expect(fakeRecorder.isFinalizing, isTrue);

        // User taps the stop button while isFinalizing == true.
        await tester.tap(find.byTooltip('Dừng nghe'));
        await tester.pump();

        // Now _autoStop() finishes and delivers the recorded audio.
        fakeRecorder.triggerAutoStop(
          const ThoughtRecording(
            path: '/tmp/uf1_race.m4a',
            duration: Duration(seconds: 4),
            sizeBytes: 2048,
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.textContaining('Chưa chuyển được giọng nói'),
          findsNothing,
        );
        expect(fakeRecorder.stopCount, 0);
        expect(fakeTranscription.callCount, 1);
        expect(fakeSpeech.startCallCount, 0);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller?.text,
          'Hoàn tất bài tập nhóm',
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/audio_recorder_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:record/record.dart';

class _Recorder extends Fake implements AudioRecorder {
  _Recorder({required this.stall, required this.failAmplitude});
  final bool stall;
  final bool failAmplitude;
  int cancels = 0;
  int stops = 0;
  bool active = false;
  late String path;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> isRecording() async => active;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    this.path = path;
    await File(path).writeAsBytes([1, 2, 3]);
    active = true;
  }

  @override
  Stream<RecordState> onStateChanged() => StreamController<RecordState>(
        onCancel: () => stall
            ? Completer<void>().future
            : Future<void>.error(StateError('native stream detached')),
      ).stream;

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) {
    if (failAmplitude) throw StateError('amplitude unavailable');
    return const Stream.empty();
  }

  @override
  Future<String?> stop() async {
    stops++;
    active = false;
    return path;
  }

  @override
  Future<void> cancel() async {
    cancels++;
    active = false;
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const guard = Duration(seconds: 2);
  for (final raw in [false, true]) {
    for (final stall in [false, true]) {
      group('${raw ? "UF4" : "UF1"} state stream ${stall ? "hangs" : "throws"}',
          () {
        late Directory dir;
        setUp(() async {
          dir = await Directory.systemTemp.createTemp('mic_cleanup_');
          messenger.setMockMethodCallHandler(channel, (_) async => dir.path);
        });
        tearDown(() async {
          messenger.setMockMethodCallHandler(channel, null);
          await dir.delete(recursive: true);
        });

        for (final finalize in [false, true]) {
          test(
              finalize
                  ? 'save still preserves audio'
                  : 'discard releases mic and permits retry', () async {
            final native = _Recorder(stall: stall, failAmplitude: false);
            final thought =
                raw ? AudioRecorderService.withRecorder(native) : null;
            final entry = raw
                ? null
                : Uf1VoiceRecorderService(
                    recorder: native, tempDirectoryProvider: () async => dir);
            Future<void> start() => thought?.start() ?? entry!.start();
            Future<void> cancel() => thought?.cancel() ?? entry!.cancel();
            addTearDown(() async {
              await thought?.dispose().timeout(guard);
              await entry?.dispose().timeout(guard);
            });
            await start();
            expect(VoicePlaybackService.isAnyRecording, isTrue);
            if (finalize) {
              await Future<void>.delayed(const Duration(milliseconds: 650));
              final clip =
                  await (thought?.stopAndFinalize() ?? entry!.stopAndFinalize())
                      .timeout(guard);
              expect(native.stops, 1);
              expect(native.cancels, 0);
              expect(await File(clip.path).readAsBytes(), [1, 2, 3]);
            } else {
              await Future.wait([cancel(), cancel()]).timeout(guard);
              expect(await File(native.path).exists(), isFalse);
              expect(native.cancels, 1);
              expect(VoicePlaybackService.isAnyRecording, isFalse);
              await start().timeout(guard);
              expect(native.active, isTrue);
              await cancel().timeout(guard);
              expect(native.cancels, 2);
            }
            expect(native.active, isFalse);
            expect(VoicePlaybackService.isAnyRecording, isFalse);
          });
        }

        if (!raw) {
          test('a second plugin failure during startup never strands the mic',
              () async {
            final native = _Recorder(stall: stall, failAmplitude: true);
            final entry = Uf1VoiceRecorderService(
                recorder: native, tempDirectoryProvider: () async => dir);
            addTearDown(entry.dispose);
            await expectLater(entry.start().timeout(guard),
                throwsA(isA<RecorderException>()));
            expect(native.cancels, 1);
            expect(native.active, isFalse);
            expect(VoicePlaybackService.isAnyRecording, isFalse);
            expect(await File(native.path).exists(), isFalse);
          });
        }
      });
    }
  }
}

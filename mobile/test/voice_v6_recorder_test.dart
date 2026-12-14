import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:record/record.dart';

class _Slow extends Fake implements AudioRecorder {
  late String output;
  final stopGate = Completer<String?>();
  final stopping = Completer<void>();
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    output = path;
    await File(path).writeAsBytes([1, 2, 3]);
  }

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      const Stream.empty();
  @override
  Future<String?> stop() {
    stopping.complete();
    return stopGate.future;
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Giờ rảnh qua đêm đọc rõ cả hai ngày', () {
    final text = PlanVoiceSummary.draftRecap(
      title: 'Ôn bài',
      scope: 'Chương 3',
      now: DateTime(2026, 12, 14),
      slots: [
        (start: DateTime(2026, 12, 14, 23), end: DateTime(2026, 12, 15, 1))
      ],
    );
    expect(text, contains('23 giờ hôm nay đến 1 giờ ngày mai'));
  });

  test('UF5 chạm dừng trong lúc tự ngắt dùng chung bản ghi', () async {
    final native = _Slow();
    final dir = await Directory.systemTemp.createTemp('proplan_mic_');
    final recorder = Uf1VoiceRecorderService(
        recorder: native, tempDirectoryProvider: () async => dir);
    addTearDown(() async {
      await recorder.dispose();
      await dir.delete(recursive: true);
    });
    final autoResult = Completer<String>();
    recorder.onAutoStopped = (r) => autoResult.complete(r.path);
    recorder.onAutoStopFailed = (error) => autoResult.completeError(error);
    await recorder.start(maxDuration: const Duration(milliseconds: 700));
    await native.stopping.future.timeout(const Duration(seconds: 3));
    final manual = recorder.stopAndFinalize();
    expect(recorder.isFinalizing, isTrue);
    native.stopGate.complete(native.output);
    expect((await manual).path,
        await autoResult.future.timeout(const Duration(seconds: 2)));
    expect(recorder.isFinalizing, isFalse);
  });
}

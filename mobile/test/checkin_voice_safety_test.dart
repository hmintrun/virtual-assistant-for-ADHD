import 'dart:io';
import 'dart:async';
import 'package:dio/dio.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/screens/focus_screen.dart'
    show parseCheckInVoiceOutcome;
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_two_tier_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:record/record.dart';
import 'package:flutter_test/flutter_test.dart';

class StallRecorder extends Fake implements AudioRecorder {
  final stopGate = Completer<String?>();
  int cancels = 0;
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<void> start(RecordConfig c, {required String path}) async {}
  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      const Stream.empty();
  @override
  Future<String?> stop() => stopGate.future;
  @override
  Future<void> cancel() async {
    cancels++;
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
      'Check-in transcription sends its own purpose and preserves low confidence',
      () async {
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-only'});
    final dir = await Directory.systemTemp.createTemp('uf5_voice_');
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/voice.m4a');
    await f.writeAsBytes([1]);

    String? sentPurpose;
    final dio = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (req, h) {
        final form = req.data as FormData;
        sentPurpose = Map<String, String>.fromEntries(form.fields)['purpose'];

        h.resolve(Response(requestOptions: req, statusCode: 200, data: {
          'data': {'text': 'hoàn thành', 'low_confidence': true}
        }));
      }));
    final service = TwoTierSttService.fromVoiceService(
        VoiceTranscriptionService.forCheckIn(api: ApiClient(dio: dio)));
    final result = await service.transcribeTwoTier(f.path, recordingId: f.path);

    expect(sentPurpose, 'uf5_checkin');
    expect(result.lowConfidence, isTrue);
    expect(result.text, 'hoàn thành');
  });
  test('Check-in rejects ambiguous, negated and incomplete commands', () {
    for (final phrase in [
      'Tôi không hoàn thành',
      'Tôi gần hoàn thành',
      'Đừng bỏ qua',
      'Tôi không bận việc khác',
      'Đã hoàn thành chưa?',
      'Không muốn hoãn',
      'Không có việc đột xuất',
      'Bỏ qua hay đã xong',
      'Đã xong nhưng còn thiếu',
      'Chưa xong, bỏ qua',
      'Hoàn thành một phần',
      'Bao giờ hoàn thành',
      'Khi nào hoàn thành',
      'Còn lâu mới hoàn thành',
      'Mới hoàn thành 50%',
      'Đã hoàn thành năm mươi phần trăm',
      'Có việc đột xuất thì làm gì',
      'Tôi hoàn thành 2 trên 5 mục',
      'Hoàn thành được 2 trong 5 câu',
      'Mình đã xong hai trong số năm câu',
      'Tôi đã hoàn thành hai mục trên tổng số năm',
      'Tôi hoàn thành được hai phần ba',
      'Hoàn thành được 2/5 mục',
      'Hoàn thành là nhấn nút nào',
      'Bỏ qua bằng cách nào',
      'Hoàn thành？',
    ]) {
      expect(parseCheckInVoiceOutcome(phrase), isNull, reason: phrase);
    }
    for (final phrase in [
      'Tôi chưa thể hoàn thành',
      'Chưa làm xong',
      'Tôi chưa làm xong rồi',
      'Chưa hoàn thành phần 2',
    ]) {
      expect(parseCheckInVoiceOutcome(phrase), 'incomplete', reason: phrase);
    }
  });
  test('Check-in accepts clear outcomes even with a numbered step', () {
    expect(parseCheckInVoiceOutcome('Tôi đã hoàn thành bước 2'), 'completed');
    expect(parseCheckInVoiceOutcome('Mình đã xong hết rồi'), 'completed');
    expect(parseCheckInVoiceOutcome('Có việc đột xuất'), 'busy');
    expect(parseCheckInVoiceOutcome('Bỏ qua phiên này'), 'skipped');
  });
  test('A blocked stop releases the microphone and permits a retry', () async {
    final dir = await Directory.systemTemp.createTemp('voice_stop_');
    addTearDown(() => dir.delete(recursive: true));
    final native = StallRecorder();
    final service = Uf1VoiceRecorderService(
        recorder: native,
        tempDirectoryProvider: () async => dir,
        startTimeout: const Duration(milliseconds: 50));
    addTearDown(service.dispose);
    final failed = Completer<String>();
    service.onAutoStopFailed = (error) => failed.complete(error.errorCode);
    await service.start(maxDuration: const Duration(milliseconds: 20));
    expect(await failed.future.timeout(const Duration(seconds: 2)),
        'MIC_WRITE_FAILED');
    expect(service.isFinalizing, isFalse);
    expect(native.cancels, 1);
    await service.start();
    native.stopGate.complete(null);
    expect(service.isRecording, isTrue);
  });
}

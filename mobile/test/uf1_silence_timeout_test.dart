import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/voice_service.dart';

void main() {
  test('mọi mic giọng nói dừng sau cùng một mức im lặng 3,8 giây', () {
    expect(Uf1VoiceRecorderService.defaultSilenceTimeout,
        const Duration(milliseconds: 3800));
    expect(OnDeviceSpeechService().silenceTimeout,
        Uf1VoiceRecorderService.defaultSilenceTimeout);
  });
}

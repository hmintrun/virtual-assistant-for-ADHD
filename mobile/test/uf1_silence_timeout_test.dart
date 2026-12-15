import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/services/voice_service.dart';

void main() {
  test('#142: mọi mic giọng nói dừng sau cùng một mức im lặng 4 giây', () {
    const fourSeconds = Duration(seconds: 4);
    expect(kVoiceSilenceTimeout, fourSeconds);
    expect(Uf1VoiceRecorderService.defaultSilenceTimeout, fourSeconds);
    expect(OnDeviceSpeechService().silenceTimeout, fourSeconds);
    expect(FocusProvider.inboxSilenceTimeout, fourSeconds);
    expect(SilenceEndpointTracker().silenceTimeout, fourSeconds);
  });

  test('#142: bấm mic mà chưa nói gì thì chờ 7 giây rồi mới dừng', () {
    expect(kVoiceNoSpeechTimeout, const Duration(seconds: 7));
    expect(OnDeviceSpeechService().noSpeechTimeout, kVoiceNoSpeechTimeout);
  });
}

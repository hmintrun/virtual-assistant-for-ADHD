import 'dart:async';

import 'package:proplan_va/services/melbel_voice.dart';

/// Chạy trước mọi file test: tắt giọng Gemini stream (cần Backend thật + loa
/// native) để test không gọi mạng. Test riêng của stream tự tiêm bộ phát giả.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  MelbelVoice.debugDisableStreaming = true;
  await testMain();
}

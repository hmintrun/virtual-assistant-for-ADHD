import 'dart:async';

import 'package:flutter/foundation.dart';

import 'streaming_tts_service.dart';
import 'voice_playback_service.dart';

/// Nhịp đọc chung của Melbel cho cả 3 giọng (Gemini, Edge, giọng máy).
///
/// 1.0 = tốc độ gốc. 0.9 = chậm hơn ~10%, vừa đủ nghe rõ tên bước và giờ mà
/// không lê thê. Gemini chỉnh ở loa native (giữ nguyên cao độ), Edge chỉnh
/// `VOICE_TTS_RATE` ở Backend (−10%), flutter_tts chỉnh `setSpeechRate`.
const double kMelbelSpeechSpeed = 0.9;

/// Điểm cấu hình giọng Melbel dùng chung cho cả app.
abstract final class MelbelVoice {
  static StreamingTtsPlayer? _shared;

  /// Test đặt true (xem `test/flutter_test_config.dart`) để không gọi mạng.
  @visibleForTesting
  static bool debugDisableStreaming = false;

  /// Bộ phát Gemini dùng chung (1 loa cho cả app → không bao giờ 2 câu đè nhau).
  /// null trên web/iOS: chưa có loa PCM native → dùng Edge-TTS.
  static StreamingTtsPlayer? get sharedStreaming {
    if (debugDisableStreaming ||
        kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    return _shared ??= StreamingTtsPlayer();
  }

  /// Đặt lại stream & cache TTS khi người dùng đăng xuất hoặc đổi tài khoản.
  static Future<void> resetForSession() async {
    // Hủy cả Edge và giọng máy đang chờ, kể cả trên nền tảng không có PCM.
    await VoicePlaybackService.stopAny();
    final streaming = _shared;
    if (streaming == null) return;
    await streaming.resetSession();
  }
}

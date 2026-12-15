import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'voice_playback_service.dart';

/// Lightweight, ADHD-I-friendly sound controller for Melbel's meow cue.
///
/// Uses a single shared [AudioPlayer] with a cooldown throttle so rapid
/// petting strokes never overlap or cause frame drops, does not steal audio
/// focus from speech/recording, and swallows platform or browser autoplay
/// exceptions cleanly (including in `flutter test`).
class MelbelSoundService {
  MelbelSoundService._([this._player]) {
    VoicePlaybackService.onStopExternalSounds = stop;
    VoicePlaybackService.isExternalSoundPlaying = () =>
        _pendingPlay != null || _player?.state == PlayerState.playing;
  }

  @visibleForTesting
  MelbelSoundService.withPlayer(AudioPlayer player) : this._(player);

  static final MelbelSoundService instance = MelbelSoundService._();

  static const String _meowAsset = 'audio/melbel_meow.ogg';
  static const Duration _minInterval = Duration(milliseconds: 550);

  AudioPlayer? _player;
  bool _audioContextSet = false;
  DateTime? _lastPlayedAt;
  int _turn = 0;
  int? _pendingPlay;

  /// Dừng tiếng mèo kêu đang phát (dùng trước khi TTS hoặc mở micro).
  Future<void> stop() async {
    _turn++;
    final player = _player;
    // Việc tăng _turn đã hủy phần chuẩn bị. Không chờ lệnh native cho
    // một player chưa từng phát hoặc đã dừng ở lượt trước.
    if (player == null ||
        (_pendingPlay == null && player.state != PlayerState.playing)) {
      return;
    }
    try {
      await player.stop();
    } catch (_) {}
  }

  /// Plays Melbel's gentle meow sound effect at a calm volume.
  ///
  /// Set [bypassThrottle] to `true` for one-shot events like app launch.
  Future<void> playMeow({
    double volume = 0.58,
    bool bypassThrottle = false,
  }) async {
    if (VoicePlaybackService.isAnySpeaking ||
        VoicePlaybackService.isAnyRecording) {
      return;
    }
    final now = DateTime.now();
    if (!bypassThrottle &&
        _lastPlayedAt != null &&
        now.difference(_lastPlayedAt!) < _minInterval) {
      return;
    }
    _lastPlayedAt = now;
    final turn = ++_turn;
    bool interrupted() =>
        turn != _turn ||
        VoicePlaybackService.isAnySpeaking ||
        VoicePlaybackService.isAnyRecording;

    try {
      final player = _player ??= AudioPlayer();
      if (!_audioContextSet) {
        try {
          await player.setAudioContext(AudioContext(
            android: const AudioContextAndroid(
              contentType: AndroidContentType.music,
              usageType: AndroidUsageType.media,
              audioFocus: AndroidAudioFocus.none,
            ),
            // ambient đã trộn âm thanh. Đặt thêm mixWithOthers làm plugin
            // từ chối khởi tạo AudioContext, kể cả trong bản debug Android.
            iOS: AudioContextIOS(category: AVAudioSessionCategory.ambient),
          ));
        } catch (error) {
          debugPrint('MelbelSoundService.setAudioContext failed: $error');
        }
        _audioContextSet = true;
      }
      if (interrupted()) return;
      await player.stop();
      if (interrupted()) return;
      await player.setVolume(volume.clamp(0.0, 1.0));
      if (interrupted()) return;
      _pendingPlay = turn;
      await player.play(AssetSource(_meowAsset));
      // Một số máy mở file chậm, play() tới đích sau lệnh dừng để mở mic.
      if (VoicePlaybackService.isAnyRecording ||
          VoicePlaybackService.isAnySpeaking) {
        await player.stop();
      }
    } catch (error) {
      debugPrint('MelbelSoundService.playMeow failed: $error');
      // Ignore MissingPluginException in widget tests or browser autoplay blocks.
    } finally {
      if (_pendingPlay == turn) _pendingPlay = null;
    }
  }
}

import 'package:audioplayers/audioplayers.dart';

import 'voice_playback_service.dart';

/// Lightweight, ADHD-I-friendly sound controller for Melbel's meow cue.
///
/// Uses a single shared [AudioPlayer] with a cooldown throttle so rapid
/// petting strokes never overlap or cause frame drops, does not steal audio
/// focus from speech/recording, and swallows platform or browser autoplay
/// exceptions cleanly (including in `flutter test`).
class MelbelSoundService {
  MelbelSoundService._();

  static final MelbelSoundService instance = MelbelSoundService._();

  static const String _meowAsset = 'audio/melbel_meow.ogg';
  static const Duration _minInterval = Duration(milliseconds: 550);

  AudioPlayer? _player;
  bool _audioContextSet = false;
  DateTime? _lastPlayedAt;

  /// Plays Melbel's gentle meow sound effect at a calm volume.
  ///
  /// Set [bypassThrottle] to `true` for one-shot events like app launch.
  Future<void> playMeow({
    double volume = 0.58,
    bool bypassThrottle = false,
  }) async {
    if (VoicePlaybackService.isAnySpeaking) return;
    final now = DateTime.now();
    if (!bypassThrottle &&
        _lastPlayedAt != null &&
        now.difference(_lastPlayedAt!) < _minInterval) {
      return;
    }
    _lastPlayedAt = now;

    try {
      final player = _player ??= AudioPlayer();
      if (!_audioContextSet) {
        _audioContextSet = true;
        await player.setAudioContext(AudioContext(
          android: const AudioContextAndroid(
            contentType: AndroidContentType.sonification,
            usageType: AndroidUsageType.assistanceSonification,
            audioFocus: AndroidAudioFocus.none,
          ),
          iOS: AudioContextIOS(
            category: AVAudioSessionCategory.ambient,
            options: const {AVAudioSessionOptions.mixWithOthers},
          ),
        ));
      }
      await player.stop();
      await player.setVolume(volume.clamp(0.0, 1.0));
      await player.play(AssetSource(_meowAsset));
    } catch (_) {
      // Ignore MissingPluginException in widget tests or browser autoplay blocks.
    }
  }
}

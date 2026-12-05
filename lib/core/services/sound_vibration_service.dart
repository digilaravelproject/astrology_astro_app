import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:vibration/vibration.dart';
import 'package:flutter/foundation.dart';
import 'dart:async';
import 'diagnostics/audio_debug_logger.dart';
import 'webrtc/native_audio_router.dart';

class SoundVibrationService {
  static final SoundVibrationService _instance =
      SoundVibrationService._internal();
  factory SoundVibrationService() => _instance;
  SoundVibrationService._internal();

  AudioPlayer? _audioPlayer;
  Timer? _loopTimer;
  Future<void> _soundChain = Future<void>.value();

  int _playId = 0;
  int _vibrationId = 0;

  Future<void> _enqueueSoundOp(Future<void> Function() op) {
    final next = _soundChain.then((_) => op()).catchError((Object e) {
      debugPrint('SoundVibrationService queue error: $e');
    });
    _soundChain = next;
    return next;
  }

  Future<void> _disposeCurrentPlayer() async {
    _loopTimer?.cancel();
    _loopTimer = null;
    final player = _audioPlayer;
    _audioPlayer = null;
    if (player == null) return;
    try {
      await player.stop();
    } catch (_) {}
    try {
      await player.dispose();
    } catch (_) {}
  }

  /// Play a sound from assets.
  /// Example: [soundName] = 'incoming_ring' (resolves to 'audio/incoming_ring.mp3')
  Future<void> playSound(String soundName, {bool loop = false}) {
    final int currentPlayId = ++_playId;
    return _enqueueSoundOp(() async {
      if (_playId != currentPlayId) return;
      await _disposeCurrentPlayer();
      if (_playId != currentPlayId) return;

      final player = AudioPlayer();
      _audioPlayer = player;

      String assetPath = soundName;
      if (!soundName.contains('/') && !soundName.contains('.')) {
        assetPath = 'audio/$soundName.mp3';
      }

      final audioContext = await _buildRingtoneAudioContext();
      if (_playId != currentPlayId || !identical(_audioPlayer, player)) {
        if (identical(_audioPlayer, player)) _audioPlayer = null;
        try {
          await player.dispose();
        } catch (_) {}
        return;
      }

      await player.play(AssetSource(assetPath), ctx: audioContext);

      if (_playId != currentPlayId || !identical(_audioPlayer, player)) {
        if (identical(_audioPlayer, player)) _audioPlayer = null;
        try {
          await player.stop();
        } catch (_) {}
        try {
          await player.dispose();
        } catch (_) {}
        return;
      }

      if (loop) {
        await player.setReleaseMode(ReleaseMode.loop);

        // Manual fallback loop timer for devices where ReleaseMode.loop fails or is suspended
        _loopTimer = Timer.periodic(const Duration(seconds: 4), (timer) async {
          if (_playId != currentPlayId ||
              !_isRinging ||
              !identical(_audioPlayer, player)) {
            timer.cancel();
            return;
          }
          if (player.state != PlayerState.playing) {
            try {
              await player.resume();
            } catch (_) {}
          }
        });
      } else {
        await player.setReleaseMode(ReleaseMode.release);
      }

      debugPrint(
        'SoundVibrationService: Playing sound $assetPath (loop: $loop)',
      );
      AudioDebugLogger.instance.logAsync(
        'SoundVibration',
        'playSound',
        extra: {'asset': assetPath, 'loop': loop},
      );
    });
  }

  /// Stop the playing sound. Serialized so callers awaiting stopSound() wait
  /// until the native AudioPlayer is completely stopped and released.
  Future<void> stopSound() {
    _playId++;
    _loopTimer?.cancel();
    _loopTimer = null;
    return _enqueueSoundOp(() async {
      final hadPlayer = _audioPlayer != null;
      await _disposeCurrentPlayer();
      if (hadPlayer) {
        debugPrint('SoundVibrationService: Sound stopped');
        AudioDebugLogger.instance.logAsync('SoundVibration', 'stopSound');
      }
    });
  }

  Timer? _vibrationTimer;

  /// Start device vibration.
  Future<void> startVibration({
    List<int> pattern = const [500, 1000, 500, 1000],
    int repeat = 0,
  }) async {
    final int currentVibrationId = ++_vibrationId;
    try {
      if (await Vibration.hasVibrator() ?? false) {
        if (_vibrationId != currentVibrationId) return;
        _vibrationTimer?.cancel();
        _vibrationTimer = null;
        await Vibration.cancel();
        if (_vibrationId != currentVibrationId) return;

        // Initial vibration
        await Vibration.vibrate(pattern: pattern, repeat: repeat);
        debugPrint('SoundVibrationService: Vibration started');

        // Explicitly loop vibration just in case `repeat: 0` is not fully supported on some devices
        if (repeat == 0 && _vibrationId == currentVibrationId) {
          _vibrationTimer = Timer.periodic(const Duration(seconds: 4), (timer) async {
            if (_vibrationId != currentVibrationId || !_isRinging) {
              timer.cancel();
              return;
            }
            await Vibration.vibrate(pattern: pattern, repeat: repeat);
          });
        }
      }
    } catch (e) {
      debugPrint('SoundVibrationService error starting vibration: $e');
    }
  }

  /// Stop device vibration.
  Future<void> stopVibration() async {
    _vibrationId++;
    try {
      _vibrationTimer?.cancel();
      _vibrationTimer = null;
      await Vibration.cancel();
      debugPrint('SoundVibrationService: Vibration stopped');
    } catch (e) {
      debugPrint('SoundVibrationService error stopping vibration: $e');
    }
  }

  bool _isRinging = false;

  Future<AudioContext?> _buildRingtoneAudioContext() async {
    if (kIsWeb) return null;
    if (Platform.isAndroid) {
      bool callAudioActive = false;
      bool currentSpeakerOn = false;
      try {
        final snap = await NativeAudioRouter.getAudioStateSnapshot();
        callAudioActive = snap['isCallAudioActive'] == true;
        currentSpeakerOn = snap['isSpeakerphoneOn'] == true;
      } catch (_) {}

      return AudioContext(
        android: AudioContextAndroid(
          isSpeakerphoneOn: callAudioActive ? currentSpeakerOn : false,
          stayAwake: false,
          contentType: AndroidContentType.sonification,
          usageType: callAudioActive
              ? AndroidUsageType.voiceCommunicationSignalling
              : AndroidUsageType.notificationRingtone,
          audioFocus: callAudioActive
              ? AndroidAudioFocus.none
              : AndroidAudioFocus.gainTransientMayDuck,
          audioMode: callAudioActive
              ? AndroidAudioMode.inCommunication
              : AndroidAudioMode.normal,
        ),
        iOS: AudioContextIOS(
          category: callAudioActive
              ? AVAudioSessionCategory.playAndRecord
              : AVAudioSessionCategory.playback,
          options: {AVAudioSessionOptions.mixWithOthers},
        ),
      );
    }
    return AudioContext(
      iOS: AudioContextIOS(
        category: AVAudioSessionCategory.playback,
        options: {AVAudioSessionOptions.mixWithOthers},
      ),
    );
  }

  /// Helper to start both sound and vibration (e.g. for incoming/outgoing ringtones)
  Future<void> startRingtone(
    String soundName, {
    bool loop = true,
    bool vibrate = true,
  }) async {
    _isRinging = true;
    await playSound(soundName, loop: loop);
    if (vibrate && _isRinging) {
      await startVibration(pattern: const [500, 1000, 500, 1000], repeat: 0);
    }
  }

  /// Helper to stop both sound and vibration
  Future<void> stopRingtone() async {
    _isRinging = false;
    await Future.wait([
      stopSound(),
      stopVibration(),
    ]);
  }
}

import 'dart:async';
import 'package:livekit_client/livekit_client.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:astro_astrologer/core/services/webrtc/call_transport.dart';
import 'package:astro_astrologer/core/services/webrtc/native_audio_router.dart';

/// Phase 5B: Feature-flagged 1-to-1 LiveKit SFU audio call transport.
///
/// Activated only when server returns `transport: "livekit"` with valid room token
/// AND [AppConstants.supportsLiveKitCalls] is `true`. Uses the same speech-tuned
/// audio profile and single-path [NativeAudioRouter] as P2P WebRTC calls.
class LiveKitCallTransport implements CallTransport {
  Room? _room;
  LocalAudioTrack? _localAudioTrack;
  EventsListener<RoomEvent>? _listener;
  bool _isDisposing = false;
  int? _sessionId;
  bool _lastSpeakerOn = false;

  @override
  CallTransportKind get kind => CallTransportKind.livekit;

  @override
  bool get hasActiveResources => _room != null || _localAudioTrack != null;

  Future<void> connect({
    required int sessionId,
    required String wsUrl,
    required String token,
    bool initialSpeakerOn = false,
    void Function()? onDisconnected,
  }) async {
    await dispose(fallbackSessionId: _sessionId);
    _sessionId = sessionId;
    _lastSpeakerOn = initialSpeakerOn;
    _isDisposing = false;

    final room = Room(
      roomOptions: const RoomOptions(
        adaptiveStream: true,
        dynacast: true,
      ),
    );
    _room = room;

    final listener = room.createListener();
    _listener = listener;
    listener.on<RoomReconnectingEvent>((_) {
      AudioDebugLogger.instance.logAsync(
        'LiveKitCall',
        'reconnecting',
        extra: {'sessionId': sessionId},
      );
    });
    listener.on<RoomReconnectedEvent>((_) {
      AudioDebugLogger.instance.logAsync(
        'LiveKitCall',
        'reconnected',
        extra: {'sessionId': sessionId},
      );
      unawaited(toggleSpeaker(_lastSpeakerOn, force: false));
    });
    listener.on<RoomDisconnectedEvent>((event) {
      AudioDebugLogger.instance.logAsync(
        'LiveKitCall',
        'disconnected',
        extra: {'sessionId': sessionId, 'reason': event.reason?.name},
      );
      if (!_isDisposing) {
        onDisconnected?.call();
      }
    });

    await room.connect(
      wsUrl,
      token,
      connectOptions: const ConnectOptions(autoSubscribe: true),
    );

    final track = await LocalAudioTrack.create(
      const AudioCaptureOptions(
        echoCancellation: true,
        noiseSuppression: true,
        autoGainControl: false,
      ),
    );
    await room.localParticipant?.publishAudioTrack(
      track,
      publishOptions: const AudioPublishOptions(
        encoding: AudioEncoding.presetSpeech,
        dtx: false,
      ),
    );
    _localAudioTrack = track;
    await toggleSpeaker(initialSpeakerOn, force: true);

    AudioDebugLogger.instance.logAsync(
      'LiveKitCall',
      'connected',
      extra: {'sessionId': sessionId},
    );
  }

  @override
  Future<void> toggleMute(bool muted) async {
    final track = _localAudioTrack;
    if (track == null) return;
    if (muted) {
      await track.mute();
    } else {
      await track.unmute();
    }
  }

  @override
  Future<void> toggleSpeaker(bool speakerOn, {bool force = false}) async {
    _lastSpeakerOn = speakerOn;
    await NativeAudioRouter.setSpeakerphoneOn(speakerOn, force: force);
  }

  @override
  Future<void> reconcileAudioAfterResume() async {
    if (_room == null) return;
    await toggleSpeaker(_lastSpeakerOn, force: false);
  }

  @override
  Future<void> dispose({int? fallbackSessionId}) async {
    if (_isDisposing) return;
    _isDisposing = true;
    final sid = _sessionId ?? fallbackSessionId;
    try {
      await _listener?.dispose();
    } catch (_) {}
    _listener = null;
    try {
      await _localAudioTrack?.stop();
      await _localAudioTrack?.dispose();
    } catch (_) {}
    _localAudioTrack = null;
    try {
      await _room?.disconnect();
      await _room?.dispose();
    } catch (_) {}
    _room = null;
    try {
      await NativeAudioRouter.resetAudioRoute();
    } catch (_) {}
    if (sid != null) {
      AudioDebugLogger.instance.logAsync(
        'LiveKitCall',
        'disposed',
        extra: {'sessionId': sid},
      );
    }
    _sessionId = null;
    _isDisposing = false;
  }
}

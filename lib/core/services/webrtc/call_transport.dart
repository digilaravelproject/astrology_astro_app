import 'package:astro_astrologer/core/services/webrtc/webrtc_service.dart';

enum CallTransportKind { p2p, livekit }

/// Pure helper deciding which transport to activate for a call session.
/// Unit-testable without platform or network dependencies.
CallTransportKind selectCallTransport({
  required String? serverTransport,
  required bool clientSupportsLiveKit,
  required String? liveKitUrl,
  required String? liveKitToken,
}) {
  final normalized = (serverTransport ?? 'p2p').trim().toLowerCase();
  if (normalized == 'livekit' &&
      clientSupportsLiveKit &&
      (liveKitUrl?.isNotEmpty ?? false) &&
      (liveKitToken?.isNotEmpty ?? false)) {
    return CallTransportKind.livekit;
  }
  return CallTransportKind.p2p;
}

/// Abstract 1-to-1 call media transport interface so P2P WebRTC and LiveKit SFU
/// share a uniform lifecycle contract behind feature flags.
abstract class CallTransport {
  CallTransportKind get kind;
  bool get hasActiveResources;
  Future<void> toggleMute(bool muted);
  Future<void> toggleSpeaker(bool speakerOn, {bool force = false});
  Future<void> reconcileAudioAfterResume();
  Future<void> dispose({int? fallbackSessionId});
}

/// Default P2P transport delegating directly to the existing [WebRTCService].
class P2PCallTransport implements CallTransport {
  final WebRTCService webrtcService;

  P2PCallTransport(this.webrtcService);

  @override
  CallTransportKind get kind => CallTransportKind.p2p;

  @override
  bool get hasActiveResources => webrtcService.hasActiveResources;

  @override
  Future<void> toggleMute(bool muted) async {
    webrtcService.toggleMute(muted);
  }

  @override
  Future<void> toggleSpeaker(bool speakerOn, {bool force = false}) async {
    webrtcService.toggleSpeaker(speakerOn, force: force);
  }

  @override
  Future<void> reconcileAudioAfterResume() =>
      webrtcService.reconcileAudioAfterResume();

  @override
  Future<void> dispose({int? fallbackSessionId}) =>
      webrtcService.dispose(fallbackSessionId: fallbackSessionId);
}

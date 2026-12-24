import 'package:flutter_test/flutter_test.dart';
import 'package:astro_astrologer/core/services/webrtc/call_transport.dart';

void main() {
  group('selectCallTransport', () {
    test('defaults to p2p when serverTransport is null or p2p', () {
      expect(
        selectCallTransport(
          serverTransport: null,
          clientSupportsLiveKit: true,
          liveKitUrl: 'wss://lk.example.com',
          liveKitToken: 'tok',
        ),
        CallTransportKind.p2p,
      );
      expect(
        selectCallTransport(
          serverTransport: 'p2p',
          clientSupportsLiveKit: true,
          liveKitUrl: 'wss://lk.example.com',
          liveKitToken: 'tok',
        ),
        CallTransportKind.p2p,
      );
    });

    test('falls back to p2p when client flag is false', () {
      expect(
        selectCallTransport(
          serverTransport: 'livekit',
          clientSupportsLiveKit: false,
          liveKitUrl: 'wss://lk.example.com',
          liveKitToken: 'tok',
        ),
        CallTransportKind.p2p,
      );
    });

    test('falls back to p2p when LiveKit URL or token is missing', () {
      expect(
        selectCallTransport(
          serverTransport: 'livekit',
          clientSupportsLiveKit: true,
          liveKitUrl: '',
          liveKitToken: 'tok',
        ),
        CallTransportKind.p2p,
      );
      expect(
        selectCallTransport(
          serverTransport: 'livekit',
          clientSupportsLiveKit: true,
          liveKitUrl: 'wss://lk.example.com',
          liveKitToken: null,
        ),
        CallTransportKind.p2p,
      );
    });

    test('selects livekit when server, client, URL, and token are ready', () {
      expect(
        selectCallTransport(
          serverTransport: 'livekit',
          clientSupportsLiveKit: true,
          liveKitUrl: 'wss://lk.example.com',
          liveKitToken: 'valid-token',
        ),
        CallTransportKind.livekit,
      );
    });
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:astro_astrologer/core/services/webrtc/telecom_call_bridge.dart';

void main() {
  group('shouldUseCoreTelecom', () {
    test('returns false when feature flag is disabled', () {
      expect(
        shouldUseCoreTelecom(
          featureEnabled: false,
          isAndroid: true,
          nativeFallbackTriggered: false,
        ),
        isFalse,
      );
    });

    test('returns false on non-Android platforms', () {
      expect(
        shouldUseCoreTelecom(
          featureEnabled: true,
          isAndroid: false,
          nativeFallbackTriggered: false,
        ),
        isFalse,
      );
    });

    test('returns false after native fallback is triggered', () {
      expect(
        shouldUseCoreTelecom(
          featureEnabled: true,
          isAndroid: true,
          nativeFallbackTriggered: true,
        ),
        isFalse,
      );
    });

    test('returns true only when enabled on Android without fallback', () {
      expect(
        shouldUseCoreTelecom(
          featureEnabled: true,
          isAndroid: true,
          nativeFallbackTriggered: false,
        ),
        isTrue,
      );
    });
  });

  test('TelecomCallBridge is a no-op when flag defaults to false', () async {
    TelecomCallBridge.resetForTesting();
    expect(TelecomCallBridge.isAvailable, isFalse);
    expect(
      await TelecomCallBridge.startCall(
        sessionId: '101',
        displayName: 'User',
        isIncoming: true,
      ),
      isFalse,
    );
    expect(await TelecomCallBridge.setActive(sessionId: '101'), isFalse);
    expect(await TelecomCallBridge.setSpeaker(true), isFalse);
    expect(await TelecomCallBridge.endCall(sessionId: '101'), isFalse);
  });
}

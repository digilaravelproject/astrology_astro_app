import 'package:astro_astrologer/core/services/webrtc/call_recovery_guards.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CallRecoveryGuards (astro_astrologer)', () {
    test('allows recovery when focus is lost and no external MODE_IN_CALL active', () {
      expect(
        CallRecoveryGuards.shouldAttemptAudioAnomalyRecovery(
          silencedBySystem: false,
          attemptedAlready: false,
          localMuted: false,
          mode: 3,
          communicationDevice: 'SPEAKER(2)',
          focusHeld: false,
        ),
        isTrue,
      );
    });

    test('blocks recovery when external GSM call holds MODE_IN_CALL(2)', () {
      expect(
        CallRecoveryGuards.shouldAttemptAudioAnomalyRecovery(
          silencedBySystem: false,
          attemptedAlready: false,
          localMuted: false,
          mode: 2,
          communicationDevice: null,
          focusHeld: false,
        ),
        isFalse,
      );
    });

    test('blocks callee checkCurrentSession offer before first connection (prevents SDP glare)', () {
      expect(
        CallRecoveryGuards.shouldAllowCalleeSessionOfferRecovery(
          hasEverConnected: false,
          isAccepting: false,
          isHandlingAcceptedCall: false,
          hasPendingOffer: false,
        ),
        isFalse,
      );
    });

    test('blocks callee offer recovery while accept or incoming offer is in flight', () {
      expect(
        CallRecoveryGuards.shouldAllowCalleeSessionOfferRecovery(
          hasEverConnected: true,
          isAccepting: true,
          isHandlingAcceptedCall: false,
          hasPendingOffer: false,
        ),
        isFalse,
      );
      expect(
        CallRecoveryGuards.shouldAllowCalleeSessionOfferRecovery(
          hasEverConnected: true,
          isAccepting: false,
          isHandlingAcceptedCall: true,
          hasPendingOffer: false,
        ),
        isFalse,
      );
      expect(
        CallRecoveryGuards.shouldAllowCalleeSessionOfferRecovery(
          hasEverConnected: true,
          isAccepting: false,
          isHandlingAcceptedCall: false,
          hasPendingOffer: true,
        ),
        isFalse,
      );
    });

    test('allows callee offer recovery only after established connection settles', () {
      expect(
        CallRecoveryGuards.shouldAllowCalleeSessionOfferRecovery(
          hasEverConnected: true,
          isAccepting: false,
          isHandlingAcceptedCall: false,
          hasPendingOffer: false,
        ),
        isTrue,
      );
    });
  });
}

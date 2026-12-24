/// Pure guard predicates for WebRTC audio recovery and signaling glare checks.
class CallRecoveryGuards {
  /// Returns `true` when an ongoing WebRTC call shows zero mic energy and
  /// has a recoverable local audio state (muted track, dropped mode, missing
  /// communication device, or lost audio focus without an external GSM call).
  static bool shouldAttemptAudioAnomalyRecovery({
    required bool silencedBySystem,
    required bool attemptedAlready,
    required bool? localMuted,
    required int? mode,
    required dynamic communicationDevice,
    required bool? focusHeld,
  }) {
    if (silencedBySystem || attemptedAlready) return false;
    // Never fight an external cellular/SIM call holding MODE_IN_CALL(2).
    if (mode == 2) return false;

    return localMuted == true ||
        mode != 3 ||
        communicationDevice == null ||
        focusHeld == false;
  }

  /// Returns `true` only when the callee can safely send a recovery offer from
  /// `checkCurrentActiveCallSession` (never during initial pre-connection glare).
  static bool shouldAllowCalleeSessionOfferRecovery({
    required bool hasEverConnected,
    required bool isAccepting,
    required bool isHandlingAcceptedCall,
    required bool hasPendingOffer,
  }) {
    if (!hasEverConnected) return false;
    if (isAccepting || isHandlingAcceptedCall || hasPendingOffer) return false;
    return true;
  }
}

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';

/// Pure decision helper so Core-Telecom gating is unit-testable without platform channels.
bool shouldUseCoreTelecom({
  required bool featureEnabled,
  required bool isAndroid,
  required bool nativeFallbackTriggered,
}) {
  return featureEnabled && isAndroid && !nativeFallbackTriggered;
}

/// Feature-flagged Flutter bridge to Android `androidx.core:core-telecom` (`CoreTelecomCallManager`).
///
/// When [AppConstants.enableCoreTelecom] is `false` (default), every call is a fast no-op
/// returning `false` so existing AudioManager/CallKit behavior stays untouched.
class TelecomCallBridge {
  TelecomCallBridge._();

  static const MethodChannel _channel = MethodChannel('com.suryapath.app/telecom');
  static bool _nativeFallbackTriggered = false;
  static bool _hasActiveTelecomCall = false;
  static bool _listenerInitialized = false;

  static final StreamController<Map<String, dynamic>> events =
      StreamController<Map<String, dynamic>>.broadcast();

  static bool get isAvailable => shouldUseCoreTelecom(
        featureEnabled: AppConstants.enableCoreTelecom,
        isAndroid: !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
        nativeFallbackTriggered: _nativeFallbackTriggered,
      );

  static bool get hasActiveTelecomCall => _hasActiveTelecomCall && isAvailable;

  static void ensureInitialized() {
    if (_listenerInitialized || !isAvailable) return;
    _listenerInitialized = true;
    _channel.setMethodCallHandler((call) async {
      final args = call.arguments is Map
          ? Map<String, dynamic>.from(call.arguments as Map)
          : <String, dynamic>{};
      args['event'] = call.method;
      if (call.method == 'onDisconnect' || call.method == 'onError') {
        _hasActiveTelecomCall = false;
      } else if (call.method == 'onCallAdded') {
        _hasActiveTelecomCall = true;
      }
      events.add(args);
    });
  }

  static Future<bool> startCall({
    required String sessionId,
    required String displayName,
    required bool isIncoming,
  }) async {
    if (!isAvailable) return false;
    ensureInitialized();
    try {
      final ok = await _channel.invokeMethod<bool>('startCall', {
        'sessionId': sessionId,
        'displayName': displayName,
        'isIncoming': isIncoming,
      });
      _hasActiveTelecomCall = ok == true;
      AudioDebugLogger.instance.logAsync(
        'CoreTelecom',
        'startCall',
        extra: {'sessionId': sessionId, 'incoming': isIncoming, 'ok': ok},
      );
      return ok == true;
    } catch (e) {
      _nativeFallbackTriggered = true;
      _hasActiveTelecomCall = false;
      AudioDebugLogger.instance.logAsync(
        'CoreTelecom',
        'startCall_fallback',
        extra: {'error': e.toString()},
      );
      return false;
    }
  }

  static Future<bool> setActive({String? sessionId}) async {
    if (!hasActiveTelecomCall) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('setActive', {
        'sessionId': sessionId,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> setSpeaker(bool enable) async {
    if (!hasActiveTelecomCall) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('setSpeaker', {
        'enable': enable,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> endCall({String? sessionId, String reason = 'local'}) async {
    if (!isAvailable) return false;
    _hasActiveTelecomCall = false;
    try {
      final ok = await _channel.invokeMethod<bool>('endCall', {
        'sessionId': sessionId,
        'reason': reason,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _nativeFallbackTriggered = false;
    _hasActiveTelecomCall = false;
    _listenerInitialized = false;
  }
}

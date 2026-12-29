import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../diagnostics/audio_debug_logger.dart';

class NativeAudioRouter {
  static const MethodChannel _channel = MethodChannel('com.suryapath.app/audio_router');

  /// Routes audio output to loudspeaker when [enable] is true,
  /// or back to earpiece / headset when false.
  static Future<bool> setSpeakerphoneOn(bool enable, {bool force = false}) async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>(
        'setSpeakerphoneOn',
        {'enable': enable, 'force': force},
      );
      debugPrint('[NativeAudioRouter] setSpeakerphoneOn($enable, force=$force) -> $res');
      AudioDebugLogger.instance.logAsync(
        'NativeAudioRouter',
        'setSpeakerphoneOn',
        extra: {'enable': enable, 'force': force, 'result': res},
      );
      return res ?? false;
    } catch (e) {
      debugPrint('[NativeAudioRouter] Error calling setSpeakerphoneOn: $e');
      return false;
    }
  }

  /// Clears active communication device and restores normal audio mode on call finish.
  static Future<void> resetAudioRoute() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('resetAudioRoute');
      debugPrint('[NativeAudioRouter] resetAudioRoute completed');
      AudioDebugLogger.instance.logAsync('NativeAudioRouter', 'resetAudioRoute');
    } catch (e) {
      debugPrint('[NativeAudioRouter] Error calling resetAudioRoute: $e');
    }
  }

  /// Marks whether a LiveKit live session is active so post-call reset does not drop speakerphone back to earpiece.
  static Future<void> setLiveSessionActive(bool active) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setLiveSessionActive', {'active': active});
      debugPrint('[NativeAudioRouter] setLiveSessionActive($active)');
    } catch (e) {
      debugPrint('[NativeAudioRouter] Error calling setLiveSessionActive: $e');
    }
  }

  /// Checks whether speakerphone is currently active.
  static Future<bool> isSpeakerphoneOn() async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('isSpeakerphoneOn');
      return res ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Sets the voice call stream volume ratio (0.0 to 1.0).
  static Future<bool> setCallVolume(double ratio) async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _channel.invokeMethod<bool>('setCallVolume', {'ratio': ratio.clamp(0.1, 1.0)});
      AudioDebugLogger.instance.logAsync(
        'NativeAudioRouter',
        'setCallVolume',
        extra: {'ratio': ratio, 'result': res},
      );
      return res ?? false;
    } catch (e) {
      debugPrint('[NativeAudioRouter] Error calling setCallVolume: $e');
      return false;
    }
  }

  /// Read-only snapshot of Android AudioManager mode, stream volumes, and active devices.
  static Future<Map<String, dynamic>> getAudioStateSnapshot() async {
    if (!Platform.isAndroid) return const {};
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getAudioStateSnapshot');
      return raw ?? const {};
    } on MissingPluginException {
      return const {'headless': true};
    } catch (e) {
      return {'snapshotError': e.toString()};
    }
  }

  static final StreamController<int> audioFocusStream =
      StreamController<int>.broadcast();

  static void emitAudioFocus(int focusCode) {
    if (!audioFocusStream.isClosed) {
      audioFocusStream.add(focusCode);
    }
  }

  /// Enables/disables the Android proximity screen-off wake lock (for earpiece calls).
  static Future<void> setProximityEnabled(bool enable) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setProximityEnabled', {'enable': enable});
    } catch (e) {
      debugPrint('[NativeAudioRouter] Error calling setProximityEnabled: $e');
    }
  }

  /// Registers a handler for read-only native audio callbacks (e.g. audio focus changes).
  static void setAudioEventHandler(
    Future<dynamic> Function(MethodCall call)? handler,
  ) {
    _channel.setMethodCallHandler(handler);
  }
}


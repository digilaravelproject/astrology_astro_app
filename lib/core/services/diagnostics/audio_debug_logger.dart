import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../webrtc/native_audio_router.dart';

typedef AudioSnapshotProvider = Future<Map<String, dynamic>> Function();
typedef LogDirectoryProvider = Future<Directory> Function();
typedef CrashlyticsLogSink = void Function(String message);
typedef CrashlyticsErrorSink = Future<void> Function(
  Object error,
  StackTrace stack, {
  String? reason,
  Map<String, Object>? keys,
});

/// Read-only diagnostic logger that records Android audio state, focus changes,
/// and call/LiveKit lifecycle events to a rolling local .txt file and Crashlytics.
class AudioDebugLogger {
  AudioDebugLogger._({
    required this.appTag,
    AudioSnapshotProvider? snapshotProvider,
    LogDirectoryProvider? logDirectoryProvider,
    CrashlyticsLogSink? crashlyticsLogSink,
    CrashlyticsErrorSink? crashlyticsErrorSink,
    this.stuckCheckDelay = const Duration(seconds: 4),
    this.maxFileBytes = 256 * 1024,
    this.retainBytes = 160 * 1024,
  })  : _snapshotProvider = snapshotProvider ?? NativeAudioRouter.getAudioStateSnapshot,
        _logDirectoryProvider = logDirectoryProvider ?? getApplicationDocumentsDirectory,
        _crashlyticsLogSink = crashlyticsLogSink ?? _defaultCrashlyticsLog,
        _crashlyticsErrorSink = crashlyticsErrorSink ?? _defaultCrashlyticsRecordError;

  @visibleForTesting
  factory AudioDebugLogger.createForTest({
    String appTag = 'astro_test',
    AudioSnapshotProvider? snapshotProvider,
    LogDirectoryProvider? logDirectoryProvider,
    CrashlyticsLogSink? crashlyticsLogSink,
    CrashlyticsErrorSink? crashlyticsErrorSink,
    Duration stuckCheckDelay = const Duration(milliseconds: 50),
    int maxFileBytes = 256 * 1024,
    int retainBytes = 160 * 1024,
  }) {
    return AudioDebugLogger._(
      appTag: appTag,
      snapshotProvider: snapshotProvider,
      logDirectoryProvider: logDirectoryProvider,
      crashlyticsLogSink: crashlyticsLogSink,
      crashlyticsErrorSink: crashlyticsErrorSink,
      stuckCheckDelay: stuckCheckDelay,
      maxFileBytes: maxFileBytes,
      retainBytes: retainBytes,
    );
  }

  static final AudioDebugLogger instance = AudioDebugLogger._(appTag: 'astro_astrologer');

  static const int _androidModeInCommunication = 3;
  static const int _maxRecentLines = 60;

  final String appTag;
  final AudioSnapshotProvider _snapshotProvider;
  final LogDirectoryProvider _logDirectoryProvider;
  final CrashlyticsLogSink _crashlyticsLogSink;
  final CrashlyticsErrorSink _crashlyticsErrorSink;
  final Duration stuckCheckDelay;
  final int maxFileBytes;
  final int retainBytes;

  final Queue<String> _recentLines = Queue<String>();
  Future<void> _writeChain = Future<void>.value();
  Timer? _postSessionTimer;
  File? _logFile;
  String _deviceHeader = 'Header: uninitialized';
  bool _initialized = false;
  bool _listenerRegistered = false;
  bool _initialModeWasInCommunication = false;
  final Set<String> _initialRecSessionIds = <String>{};
  final Set<String> _preDisposeRecSessionIds = <String>{};

  @visibleForTesting
  void setInitialStateForTest({
    bool modeWasInCommunication = false,
    Iterable<String> recSessionIds = const <String>[],
  }) {
    _initialModeWasInCommunication = modeWasInCommunication;
    _initialRecSessionIds
      ..clear()
      ..addAll(recSessionIds);
  }

  @visibleForTesting
  void setPreDisposeRecsForTest(Iterable<String> recSessionIds) {
    _preDisposeRecSessionIds
      ..clear()
      ..addAll(recSessionIds);
  }

  static final RegExp _recSessionIdRegex = RegExp(r'sid=(\d+)');

  static Set<String> _extractRecSessionIds(Map<String, dynamic> snapshot) {
    final recs = snapshot['activeRecordings'];
    if (recs is! List) return const <String>{};
    final ids = <String>{};
    for (final entry in recs) {
      final m = _recSessionIdRegex.firstMatch(entry.toString());
      if (m != null) ids.add(m.group(1)!);
    }
    return ids;
  }

  static void _defaultCrashlyticsLog(String message) {
    try {
      FirebaseCrashlytics.instance.log(message);
    } catch (_) {}
  }

  static Future<void> _defaultCrashlyticsRecordError(
    Object error,
    StackTrace stack, {
    String? reason,
    Map<String, Object>? keys,
  }) async {
    try {
      final crashlytics = FirebaseCrashlytics.instance;
      if (keys != null) {
        for (final entry in keys.entries) {
          await crashlytics.setCustomKey(entry.key, entry.value);
        }
      }
      await crashlytics.recordError(
        error,
        stack,
        reason: reason,
        fatal: false,
      );
    } catch (_) {}
  }

  Future<void> init({bool registerNativeListener = true}) async {
    if (_initialized) return;
    _initialized = true;

    try {
      final file = await _ensureLogFile();
      _deviceHeader = await _buildDeviceHeader();
      if (await file.exists() == false || await file.length() == 0) {
        await _enqueueWrite('$_deviceHeader\n');
      }
    } catch (e) {
      debugPrint('[AudioDebugLogger] Header/file init error: $e');
    }

    if (registerNativeListener && !_listenerRegistered && Platform.isAndroid) {
      _listenerRegistered = true;
      NativeAudioRouter.setAudioEventHandler(_handleNativeEvent);
    }

    final initSnapshot = Platform.isAndroid ? await _snapshotProvider() : null;
    if (initSnapshot != null) {
      final initMode = initSnapshot['mode'];
      final initModeName = initSnapshot['modeName']?.toString() ?? '';
      _initialModeWasInCommunication =
          initMode == _androidModeInCommunication ||
              initModeName == 'MODE_IN_COMMUNICATION';
      _initialRecSessionIds
        ..clear()
        ..addAll(_extractRecSessionIds(initSnapshot));
    }
    await logEvent(
      'AppInit',
      'logger_initialized',
      captureSnapshot: false,
      preCapturedSnapshot: initSnapshot,
    );
  }

  Future<dynamic> _handleNativeEvent(MethodCall call) async {
    if (call.method == 'onAudioFocusChanged') {
      final args = call.arguments;
      String focusName = 'UNKNOWN';
      int? focusCode;
      Map<String, dynamic>? snapshot;
      if (args is Map) {
        focusName = args['focusName']?.toString() ?? 'UNKNOWN';
        focusCode = args['focusChange'] as int?;
        final rawSnap = args['snapshot'];
        if (rawSnap is Map) {
          snapshot = rawSnap.map((k, v) => MapEntry(k.toString(), v));
        }
      }
      if (focusCode != null) {
        NativeAudioRouter.emitAudioFocus(focusCode);
      }
      await logEvent(
        'AudioFocus',
        '$focusName($focusCode)',
        captureSnapshot: snapshot == null,
        preCapturedSnapshot: snapshot,
      );
    } else if (call.method == 'onCommunicationDeviceChanged') {
      final args = call.arguments;
      String commDevice = 'unknown';
      Map<String, dynamic>? snapshot;
      if (args is Map) {
        commDevice = args['commDevice']?.toString() ?? 'unknown';
        final rawSnap = args['snapshot'];
        if (rawSnap is Map) {
          snapshot = rawSnap.map((k, v) => MapEntry(k.toString(), v));
        }
      }
      await logEvent(
        'CommDevice',
        commDevice,
        captureSnapshot: snapshot == null,
        preCapturedSnapshot: snapshot,
      );
    }
    return null;
  }

  Future<File> _ensureLogFile() async {
    if (_logFile != null) return _logFile!;
    final dir = await _logDirectoryProvider();
    _logFile = File('${dir.path}/audio_debug_logs.txt');
    return _logFile!;
  }

  Future<String> _buildDeviceHeader() async {
    final buffer = StringBuffer();
    buffer.writeln('=== SuryaPath Audio Debug Log ($appTag) ===');
    buffer.writeln('InitializedAt: ${DateTime.now().toIso8601String()}');

    try {
      final pkg = await PackageInfo.fromPlatform();
      buffer.writeln('App: ${pkg.packageName} v${pkg.version}+${pkg.buildNumber}');
    } catch (_) {
      buffer.writeln('App: $appTag (PackageInfo unavailable)');
    }

    try {
      final deviceInfo = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final android = await deviceInfo.androidInfo;
        buffer.writeln(
          'Device: ${android.manufacturer} ${android.model} (brand=${android.brand}, device=${android.device}, hardware=${android.hardware})',
        );
        buffer.writeln(
          'Android: release=${android.version.release} sdk=${android.version.sdkInt} incremental=${android.version.incremental} display=${android.display} fingerprint=${android.fingerprint}',
        );
      } else if (Platform.isIOS) {
        final ios = await deviceInfo.iosInfo;
        buffer.writeln('Device: ${ios.name} ${ios.model} (${ios.utsname.machine}) iOS=${ios.systemVersion}');
      } else {
        buffer.writeln('Platform: ${Platform.operatingSystem}');
      }
    } catch (e) {
      buffer.writeln('DeviceInfo error: $e');
    }

    buffer.writeln('================================================');
    return buffer.toString().trimRight();
  }

  /// Logs a breadcrumb line to both the rolling local file and Crashlytics.
  Future<void> logEvent(
    String source,
    String event, {
    bool captureSnapshot = true,
    Map<String, dynamic>? extra,
    Map<String, dynamic>? preCapturedSnapshot,
  }) async {
    try {
      Map<String, dynamic>? snapshot = preCapturedSnapshot;
      if (snapshot == null && captureSnapshot) {
        snapshot = await _snapshotProvider();
      }

      if (source == 'WebRTCService' && event == 'initLocalStream_start') {
        _preDisposeRecSessionIds.clear();
      } else if (source == 'WebRTCService' &&
          event == 'dispose_start' &&
          snapshot != null &&
          snapshot['headless'] != true &&
          !snapshot.containsKey('snapshotError') &&
          snapshot.containsKey('activeRecordings')) {
        _preDisposeRecSessionIds
          ..clear()
          ..addAll(_extractRecSessionIds(snapshot));
      }

      final line = formatLogLine(
        timestamp: DateTime.now(),
        source: source,
        event: event,
        snapshot: snapshot,
        extra: extra,
      );

      _rememberLine(line);
      _crashlyticsLogSink(line);
      debugPrint(line);

      await _enqueueWrite('$line\n');
    } catch (e) {
      debugPrint('[AudioDebugLogger] logEvent error: $e');
    }
  }

  /// Fire-and-forget convenience helper so callers never delay call/audio logic.
  void logAsync(
    String source,
    String event, {
    bool captureSnapshot = true,
    Map<String, dynamic>? extra,
  }) {
    unawaited(
      logEvent(
        source,
        event,
        captureSnapshot: captureSnapshot,
        extra: extra,
      ),
    );
  }

  void _rememberLine(String line) {
    _recentLines.addLast(line);
    while (_recentLines.length > _maxRecentLines) {
      _recentLines.removeFirst();
    }
  }

  Future<void> _enqueueWrite(String text) {
    _writeChain = _writeChain.then((_) async {
      try {
        final file = await _ensureLogFile();
        await file.writeAsString(text, mode: FileMode.append, flush: false);
        await _trimIfNeeded(file);
      } catch (e) {
        debugPrint('[AudioDebugLogger] file write error: $e');
      }
    });
    return _writeChain;
  }

  Future<void> _trimIfNeeded(File file) async {
    try {
      final len = await file.length();
      if (len <= maxFileBytes) return;

      final bytes = await file.readAsBytes();
      final startOffset = (bytes.length - retainBytes).clamp(0, bytes.length);
      var sliceStart = startOffset;
      while (sliceStart < bytes.length && bytes[sliceStart] != 10) {
        sliceStart++;
      }
      if (sliceStart < bytes.length && bytes[sliceStart] == 10) {
        sliceStart++;
      }
      final tail = String.fromCharCodes(bytes.sublist(sliceStart));
      final rebuilt = '$_deviceHeader\n[... older logs trimmed at ${DateTime.now().toIso8601String()} ...]\n$tail';
      await file.writeAsString(rebuilt, mode: FileMode.write, flush: false);
    } catch (e) {
      debugPrint('[AudioDebugLogger] trim error: $e');
    }
  }

  /// Cancels any pending post-session stuck-mode check (e.g. when a new session starts).
  void cancelPendingSessionCheck() {
    _postSessionTimer?.cancel();
    _postSessionTimer = null;
  }

  /// Schedules a delayed check after a call or LiveKit session ends.
  /// If AudioManager.mode remains stuck in MODE_IN_COMMUNICATION, sends a non-fatal Crashlytics report.
  void schedulePostSessionCheck({
    required String sessionType,
    String? sessionId,
  }) {
    cancelPendingSessionCheck();
    _postSessionTimer = Timer(stuckCheckDelay, () {
      unawaited(verifyPostSessionAudioState(sessionType: sessionType, sessionId: sessionId));
    });
  }

  @visibleForTesting
  Future<bool> verifyPostSessionAudioState({
    required String sessionType,
    String? sessionId,
  }) async {
    final snapshot = await _snapshotProvider();
    await logEvent(
      'Watchdog',
      'post_end_check',
      captureSnapshot: false,
      preCapturedSnapshot: snapshot,
      extra: {
        'sessionType': sessionType,
        if (sessionId != null) 'sessionId': sessionId,
      },
    );

    final mode = snapshot['mode'];
    final modeName = snapshot['modeName']?.toString() ?? '';
    final isStuckInComm =
        mode == _androidModeInCommunication || modeName == 'MODE_IN_COMMUNICATION';

    if (isStuckInComm) {
      final currentRecIds = _extractRecSessionIds(snapshot);
      final bool onlyPreExistingRecs = currentRecIds.isNotEmpty &&
          _initialRecSessionIds.isNotEmpty &&
          currentRecIds.every(_initialRecSessionIds.contains);
      if (onlyPreExistingRecs) {
        await logEvent(
          'Watchdog',
          'external_or_orphan_recorder',
          captureSnapshot: false,
          preCapturedSnapshot: snapshot,
          extra: {
            'sessionType': sessionType,
            if (sessionId != null) 'sessionId': sessionId,
            'preExistingSids': currentRecIds.join(','),
          },
        );
        _preDisposeRecSessionIds.clear();
        return false;
      }

      // If another app (e.g. Google Meet) already held MODE_IN_COMMUNICATION at AppInit
      // and our own session fully released playback, recording, focus, and call audio,
      // Android will not allow us to clear the other app's mode.
      final activeCommPlay = (snapshot['activeCommPlaybackCount'] as int?) ?? 0;
      final recs = snapshot['activeRecordings'];
      final hasRecs = recs is List && recs.isNotEmpty;
      final callActive = snapshot['isCallAudioActive'] == true;
      final focusHeld = snapshot['hasAudioFocusRequest'] == true;

      // If our own recorder(s) present at dispose_start are now gone and playback/call/focus
      // are all released, any remaining recording session belongs to an external app (e.g. Meet).
      final releasedRecIds = _preDisposeRecSessionIds.difference(currentRecIds);
      if (currentRecIds.isNotEmpty &&
          releasedRecIds.isNotEmpty &&
          activeCommPlay == 0 &&
          !callActive &&
          !focusHeld) {
        await logEvent(
          'Watchdog',
          'external_or_orphan_recorder',
          captureSnapshot: false,
          preCapturedSnapshot: snapshot,
          extra: {
            'sessionType': sessionType,
            if (sessionId != null) 'sessionId': sessionId,
            'releasedSids': releasedRecIds.join(','),
            'remainingSids': currentRecIds.join(','),
          },
        );
        _preDisposeRecSessionIds.clear();
        return false;
      }

      if (_initialModeWasInCommunication &&
          activeCommPlay == 0 &&
          !hasRecs &&
          !callActive &&
          !focusHeld) {
        await logEvent(
          'Watchdog',
          'external_comm_mode_held',
          captureSnapshot: false,
          preCapturedSnapshot: snapshot,
          extra: {
            'sessionType': sessionType,
            if (sessionId != null) 'sessionId': sessionId,
            'preExistingMode': true,
          },
        );
        _preDisposeRecSessionIds.clear();
        return false;
      }

      _preDisposeRecSessionIds.clear();

      final recentTail = _recentLines.toList().reversed.take(25).toList().reversed.join('\n');
      final reason =
          'AudioManager.mode stuck in MODE_IN_COMMUNICATION after $sessionType end';
      _crashlyticsLogSink('WATCHDOG_TAIL_START\n$recentTail\nWATCHDOG_TAIL_END');
      await _crashlyticsErrorSink(
        StateError('$reason | ${formatSnapshot(snapshot)}'),
        StackTrace.current,
        reason: reason,
        keys: {
          'audio_stuck_session_type': sessionType,
          if (sessionId != null) 'audio_stuck_session_id': sessionId,
          'audio_stuck_mode': modeName.isEmpty ? '$mode' : modeName,
          'audio_stuck_comm_device': snapshot['communicationDevice']?.toString() ?? 'null',
          'audio_stuck_voice_vol': '${snapshot['voiceCallVol']}/${snapshot['voiceCallMax']}',
          'audio_stuck_music_vol': '${snapshot['musicVol']}/${snapshot['musicMax']}',
          'audio_stuck_speaker': '${snapshot['isSpeakerphoneOn']}',
        },
      );
      return true;
    }
    _preDisposeRecSessionIds.clear();
    return false;
  }

  Future<void> flush() => _writeChain;

  /// Records a non-fatal exception with recent audio breadcrumbs so exact
  /// runtime failures (e.g. WebRTC/mic-busy/API errors) appear in Crashlytics.
  Future<void> recordNonFatalError({
    required String source,
    required String event,
    required Object error,
    StackTrace? stackTrace,
    Map<String, Object>? keys,
  }) async {
    try {
      await logEvent(
        source,
        event,
        extra: {
          'err': error.toString(),
          if (keys != null) ...keys,
        },
      );
      final recentTail =
          _recentLines.toList().reversed.take(25).toList().reversed.join('\n');
      _crashlyticsLogSink('ERROR_TAIL_START\n$recentTail\nERROR_TAIL_END');
      await _crashlyticsErrorSink(
        error,
        stackTrace ?? StackTrace.current,
        reason: '$source: $event',
        keys: keys,
      );
    } catch (e) {
      debugPrint('[AudioDebugLogger] recordNonFatalError error: $e');
    }
  }

  @visibleForTesting
  Future<File?> getLogFileForTest() async {
    await flush();
    return _logFile;
  }

  /// Flushes pending logs, appends a live snapshot, and opens the native Share sheet
  /// so the client can share the .txt log file on WhatsApp.
  Future<File?> exportLogs() async {
    if (!_initialized) {
      await init();
    }
    await logEvent('Export', 'user_exported_logs', captureSnapshot: true);
    await flush();

    final sourceFile = await _ensureLogFile();
    final content = await sourceFile.exists()
        ? await sourceFile.readAsString()
        : '$_deviceHeader\nNo audio events recorded yet.\n';

    final tempDir = await getTemporaryDirectory();
    final now = DateTime.now();
    final stamp =
        '${now.year}${_two(now.month)}${_two(now.day)}_${_two(now.hour)}${_two(now.minute)}${_two(now.second)}';
    final exportFile = File('${tempDir.path}/suryapath_${appTag}_audio_logs_$stamp.txt');

    final snapshot = await _snapshotProvider();
    final exportContent = StringBuffer()
      ..writeln(_deviceHeader)
      ..writeln('ExportedAt: ${now.toIso8601String()}')
      ..writeln('LiveSnapshot: ${formatSnapshot(snapshot)}')
      ..writeln('--- Log History ---')
      ..write(content);

    await exportFile.writeAsString(exportContent.toString(), flush: true);

    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(exportFile.path, mimeType: 'text/plain')],
        subject: 'SuryaPath Audio Debug Logs ($appTag)',
        text: 'SuryaPath Audio Debug Logs ($appTag) - $stamp',
      ),
    );
    return exportFile;
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String formatLogLine({
    required DateTime timestamp,
    required String source,
    required String event,
    Map<String, dynamic>? snapshot,
    Map<String, dynamic>? extra,
  }) {
    final buf = StringBuffer()
      ..write('[${timestamp.toIso8601String()}] ')
      ..write('[$source] ')
      ..write(event);

    if (extra != null && extra.isNotEmpty) {
      final extraStr = extra.entries.map((e) => '${e.key}=${e.value}').join(' ');
      buf.write(' {$extraStr}');
    }
    if (snapshot != null && snapshot.isNotEmpty) {
      buf.write(' | ${formatSnapshot(snapshot)}');
    }
    return buf.toString();
  }

  static String formatSnapshot(Map<String, dynamic> s) {
    if (s.isEmpty) return 'snap=empty';
    if (s['headless'] == true) return 'snap=headless';
    if (s.containsKey('snapshotError')) return 'snapErr=${s['snapshotError']}';

    final modeName = s['modeName'] ?? s['mode'];
    final voice = '${s['voiceCallVol']}/${s['voiceCallMax']}';
    final music = '${s['musicVol']}/${s['musicMax']}';
    final ring = '${s['ringVol']}/${s['ringMax']}';
    final outputs = s['outputDevices'];
    final extras = <String>[];
    if (s.containsKey('activeCommPlaybackCount') || s.containsKey('activePlaybackCount')) {
      extras.add('play=${s['activeCommPlaybackCount'] ?? 0}/${s['activePlaybackCount'] ?? 0}');
    }
    if (s['activeRecordings'] is List && (s['activeRecordings'] as List).isNotEmpty) {
      extras.add('recs=${s['activeRecordings']}');
    } else if (s.containsKey('activeRecordings')) {
      extras.add('recs=0');
    }
    if (s['startupReset'] != null) {
      extras.add('reset=${s['startupReset']}');
    }
    if (s['pid'] != null) {
      extras.add('pid=${s['pid']}');
    }
    if (s['btPerm'] != null) {
      extras.add('btPerm=${s['btPerm']}');
    }
    if (s['hasCaptured'] != null) {
      extras.add('cap=${s['hasCaptured']}');
    }
    final extraSuffix = extras.isEmpty ? '' : ' ${extras.join(' ')}';
    return 'mode=$modeName(${s['mode']}) '
        'voice=$voice music=$music ring=$ring '
        'spk=${s['isSpeakerphoneOn']} sco=${s['isBluetoothScoOn']} '
        'wired=${s['isWiredHeadsetOn']} micMute=${s['isMicrophoneMute']} '
        'callActive=${s['isCallAudioActive']} focusHeld=${s['hasAudioFocusRequest']} '
        'volStream=${s['volumeControlStream']} commDev=${s['communicationDevice']} '
        'outs=$outputs$extraSuffix';
  }
}

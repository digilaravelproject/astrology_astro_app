import 'dart:io';

import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('audio_debug_logger_astro_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('records timestamped breadcrumbs with audio snapshot to file and crashlytics log', () async {
    final crashLogs = <String>[];
    final logger = AudioDebugLogger.createForTest(
      appTag: 'astro_astrologer_test',
      logDirectoryProvider: () async => tempDir,
      snapshotProvider: () async => {
        'mode': 3,
        'modeName': 'MODE_IN_COMMUNICATION',
        'voiceCallVol': 6,
        'voiceCallMax': 7,
        'musicVol': 8,
        'musicMax': 15,
        'ringVol': 5,
        'ringMax': 7,
        'isSpeakerphoneOn': true,
        'isBluetoothScoOn': false,
        'isWiredHeadsetOn': false,
        'isMicrophoneMute': false,
        'isCallAudioActive': true,
        'hasAudioFocusRequest': true,
        'volumeControlStream': 0,
        'communicationDevice': 'SPEAKER(2):Built-in Speaker',
        'outputDevices': ['EARPIECE', 'SPEAKER'],
      },
      crashlyticsLogSink: crashLogs.add,
    );

    await logger.logEvent(
      'WebRTCService',
      'initAudioSession_done',
      extra: {'speaker': true},
    );
    await logger.flush();

    expect(crashLogs.length, 1);
    expect(crashLogs.first, contains('[WebRTCService] initAudioSession_done'));
    expect(crashLogs.first, contains('mode=MODE_IN_COMMUNICATION(3)'));
    expect(crashLogs.first, contains('voice=6/7 music=8/15'));
    expect(crashLogs.first, contains('commDev=SPEAKER(2):Built-in Speaker'));

    final file = await logger.getLogFileForTest();
    expect(file, isNotNull);
    final contents = await file!.readAsString();
    expect(contents, contains('initAudioSession_done'));
  });

  test('watchdog sends non-fatal report when MODE_IN_COMMUNICATION persists after end', () async {
    final crashLogs = <String>[];
    final recordedErrors = <Map<String, dynamic>>[];

    final logger = AudioDebugLogger.createForTest(
      appTag: 'astro_astrologer_test',
      logDirectoryProvider: () async => tempDir,
      snapshotProvider: () async => {
        'mode': 3,
        'modeName': 'MODE_IN_COMMUNICATION',
        'voiceCallVol': 7,
        'voiceCallMax': 7,
        'musicVol': 10,
        'musicMax': 15,
        'ringVol': 5,
        'ringMax': 7,
        'isSpeakerphoneOn': false,
        'isBluetoothScoOn': false,
        'isWiredHeadsetOn': false,
        'isMicrophoneMute': false,
        'isCallAudioActive': false,
        'hasAudioFocusRequest': false,
        'volumeControlStream': -2147483648,
        'communicationDevice': 'EARPIECE(1):Phone',
        'outputDevices': ['EARPIECE', 'SPEAKER'],
      },
      crashlyticsLogSink: crashLogs.add,
      crashlyticsErrorSink: (error, stack, {reason, keys}) async {
        recordedErrors.add({
          'error': error.toString(),
          'reason': reason,
          'keys': keys,
        });
      },
    );

    await logger.logEvent('WebRTCService', 'dispose_complete');
    final triggered = await logger.verifyPostSessionAudioState(
      sessionType: 'call',
      sessionId: '42',
    );

    expect(triggered, isTrue);
    expect(recordedErrors.length, 1);
    expect(recordedErrors.first['reason'], contains('MODE_IN_COMMUNICATION'));
    expect(recordedErrors.first['keys']['audio_stuck_session_id'], '42');
  });

  test('watchdog does not report error when mode returns to MODE_NORMAL', () async {
    final recordedErrors = <String>[];

    final logger = AudioDebugLogger.createForTest(
      appTag: 'astro_astrologer_test',
      logDirectoryProvider: () async => tempDir,
      snapshotProvider: () async => {
        'mode': 0,
        'modeName': 'MODE_NORMAL',
        'voiceCallVol': 5,
        'voiceCallMax': 7,
        'musicVol': 10,
        'musicMax': 15,
        'ringVol': 5,
        'ringMax': 7,
        'isSpeakerphoneOn': false,
        'isBluetoothScoOn': false,
        'isWiredHeadsetOn': false,
        'isMicrophoneMute': false,
        'isCallAudioActive': false,
        'hasAudioFocusRequest': false,
        'volumeControlStream': -2147483648,
        'communicationDevice': null,
        'outputDevices': ['SPEAKER'],
      },
      crashlyticsLogSink: (_) {},
      crashlyticsErrorSink: (error, stack, {reason, keys}) async {
        recordedErrors.add(reason ?? error.toString());
      },
    );

    final triggered = await logger.verifyPostSessionAudioState(
      sessionType: 'livekit',
      sessionId: '99',
    );

    expect(triggered, isFalse);
    expect(recordedErrors, isEmpty);
  });

  test('trims rolling log file when exceeding maxFileBytes', () async {
    final logger = AudioDebugLogger.createForTest(
      appTag: 'astro_astrologer_test',
      logDirectoryProvider: () async => tempDir,
      snapshotProvider: () async => {'mode': 0, 'modeName': 'MODE_NORMAL'},
      crashlyticsLogSink: (_) {},
      maxFileBytes: 400,
      retainBytes: 200,
    );

    for (var i = 0; i < 15; i++) {
      await logger.logEvent('Test', 'breadcrumb_$i');
    }
    await logger.flush();

    final file = await logger.getLogFileForTest();
    final content = await file!.readAsString();
    expect(content, contains('older logs trimmed'));
    expect(content, contains('breadcrumb_14'));
    expect(content, isNot(contains('breadcrumb_0 ')));
  });

  test('formatSnapshot renders activePlayback, activeRecordings, and startupReset when present', () {
    final formatted = AudioDebugLogger.formatSnapshot({
      'mode': 3,
      'modeName': 'MODE_IN_COMMUNICATION',
      'voiceCallVol': 6,
      'voiceCallMax': 6,
      'musicVol': 15,
      'musicMax': 15,
      'ringVol': 7,
      'ringMax': 7,
      'isSpeakerphoneOn': true,
      'isBluetoothScoOn': false,
      'isWiredHeadsetOn': false,
      'isMicrophoneMute': false,
      'isCallAudioActive': false,
      'hasAudioFocusRequest': false,
      'volumeControlStream': -2147483648,
      'communicationDevice': 'SPEAKER(2):V2111',
      'outputDevices': ['EARPIECE', 'SPEAKER'],
      'activeCommPlaybackCount': 1,
      'activePlaybackCount': 2,
      'activeRecordings': ['src=7(sid=101,dev=15)'],
      'startupReset': 'skipped_external_comm_playback(1)',
    });

    expect(formatted, contains('play=1/2'));
    expect(formatted, contains('recs=[src=7(sid=101,dev=15)]'));
    expect(formatted, contains('reset=skipped_external_comm_playback(1)'));
  });
}

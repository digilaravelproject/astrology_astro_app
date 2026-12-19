import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:get/get.dart';
import 'package:flutter/foundation.dart';
import 'dart:async';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'dart:io';

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(CallForegroundTaskHandler());
}

class CallForegroundTaskHandler extends TaskHandler {
  int? _startedAtMillis;
  String _sessionType = 'Chat';
  String _title = 'Active Session';
  int _elapsedCounter = 0;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    Logger.d('Foreground Task Started');
    _startedAtMillis = await FlutterForegroundTask.getData<int>(
      key: 'startedAt',
    );
    final type = await FlutterForegroundTask.getData<String>(
      key: 'sessionType',
    );
    if (type != null) _sessionType = type;
    final title = await FlutterForegroundTask.getData<String>(
      key: 'title',
    );
    if (title != null) _title = title;
  }

  @override
  void onReceiveData(Object data) {
    if (data is Map) {
      if (data['startedAt'] != null) {
        _startedAtMillis = data['startedAt'] as int;
        _elapsedCounter = 0; // Reset counter on new session data
      }
      if (data['sessionType'] != null) {
        _sessionType = data['sessionType'] as String;
      }
      if (data['title'] != null) {
        _title = data['title'] as String;
      }
    }
  }

  @override
  void onRepeatEvent(DateTime timestamp) async {
    if (_startedAtMillis == null) {
      _startedAtMillis = await FlutterForegroundTask.getData<int>(key: 'startedAt');
    }
    if (_title == 'Active Session') {
      final savedTitle = await FlutterForegroundTask.getData<String>(key: 'title');
      if (savedTitle != null) _title = savedTitle;
    }

    if (_startedAtMillis != null) {
      final startedAt = DateTime.fromMillisecondsSinceEpoch(_startedAtMillis!);
      final diff = DateTime.now().difference(startedAt).inSeconds;
      
      if (diff >= 0) {
        _elapsedCounter = diff;
      } else {
        _elapsedCounter++;
      }

      if (_elapsedCounter % 10 == 0 || _elapsedCounter <= 1) {
        final String timeString = _formatDuration(_elapsedCounter);
        FlutterForegroundTask.updateService(
          notificationTitle: _title,
          notificationText: 'Ongoing session • $timeString',
        );
      }
      FlutterForegroundTask.sendDataToMain({
        'action': 'timer_update',
        'elapsedSeconds': _elapsedCounter,
      });
    }
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    Logger.d('Foreground Task Destroyed');
  }

  @override
  void onNotificationButtonPressed(String id) {
    if (id == 'hangup_btn') {
      FlutterForegroundTask.sendDataToMain({'action': 'hangup'});
    }
  }

  @override
  void onNotificationPressed() {
    // This is called when the notification itself is tapped.
    FlutterForegroundTask.sendDataToMain({'action': 'tap'});
    FlutterForegroundTask.launchApp();
  }

  String _formatDuration(int totalSeconds) {
    final int minutes = totalSeconds ~/ 60;
    final int seconds = totalSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
}

class ForegroundTaskService {
  static final RxInt globalElapsedSeconds = 0.obs;
  static Future<void> _fgsChain = Future<void>.value();

  static Future<T> _enqueueFgs<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    _fgsChain = _fgsChain.then((_) async {
      try {
        final result = await op();
        if (!completer.isCompleted) completer.complete(result);
      } catch (e, st) {
        debugPrint('ForegroundTaskService queue error: $e');
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<void> init() async {
    FlutterForegroundTask.addTaskDataCallback(_onReceiveTaskData);

    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'active_session_silent_channel_v1',
        channelName: 'Active Consultation Service',
        channelDescription: 'Ongoing active call and chat consultation status',
        channelImportance: NotificationChannelImportance.LOW, // Silent
        priority: NotificationPriority.LOW,
        enableVibration: false,
        playSound: false,
        visibility: NotificationVisibility.VISIBILITY_PUBLIC,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(
          1000,
        ), // Fire onRepeatEvent every 1s
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
        stopWithTask: true,
      ),
    );
  }

  static void _onReceiveTaskData(Object data) {
    if (data is Map && data['action'] == 'timer_update') {
      globalElapsedSeconds.value = data['elapsedSeconds'] as int;
    }
  }

  static Future<void> requestPermissions() async {
    if (Platform.isAndroid) {
      try {
        final NotificationPermission notificationPermissionStatus =
            await FlutterForegroundTask.checkNotificationPermission();
        if (notificationPermissionStatus != NotificationPermission.granted) {
          await FlutterForegroundTask.requestNotificationPermission();
        }
      } catch (e) {
        debugPrint('ForegroundTaskService: requestPermissions failed (likely background isolate): $e');
      }
    }
  }

  /// Start a unified, persistent, and silent notification with a live timer.
  /// Returns `true` if started/updated successfully, `false` on error.
  static Future<bool> startActiveSessionNotification({
    required String title,
    required String type, // 'Chat', 'Call', or 'Live'
    DateTime? startedAt,
  }) {
    // Only WebRTC audio calls and LiveKit broadcasting sessions require an OS-level ForegroundService.
    // Chat sessions must NOT start a ForegroundService because Android 14+ restricts background FGS and crashes.
    if (type != 'Call' && type != 'Live') {
      return Future<bool>.value(false);
    }

    return _enqueueFgs<bool>(() async {
      try {
        try {
          await requestPermissions();
        } catch (e) {
          debugPrint('ForegroundTaskService: Failed to request permissions: $e');
        }

        // Default to now if not provided
        final startTimeMillis =
            (startedAt ?? DateTime.now()).millisecondsSinceEpoch;

        await FlutterForegroundTask.saveData(
          key: 'startedAt',
          value: startTimeMillis,
        );
        await FlutterForegroundTask.saveData(key: 'sessionType', value: type);
        await FlutterForegroundTask.saveData(key: 'title', value: title);

        final List<ForegroundServiceTypes> serviceTypes = [];
        if (type == 'Live') {
          final hasCamera = await AppPermissionService.isCameraGranted();
          final hasMic = await AppPermissionService.isMicrophoneGranted();
          if (hasCamera) serviceTypes.add(ForegroundServiceTypes.camera);
          if (hasMic) serviceTypes.add(ForegroundServiceTypes.microphone);
          if (serviceTypes.isEmpty) {
            serviceTypes.add(ForegroundServiceTypes.mediaPlayback);
          }
        } else {
          final hasMic = await AppPermissionService.isMicrophoneGranted();
          if (hasMic) serviceTypes.add(ForegroundServiceTypes.microphone);
          serviceTypes.add(ForegroundServiceTypes.mediaPlayback);
        }

        try {
          if (await FlutterForegroundTask.isRunningService) {
            final currentType = await FlutterForegroundTask.getData<String>(key: 'sessionType');
            if (currentType != null && currentType != type) {
              await FlutterForegroundTask.stopService();
              await FlutterForegroundTask.startService(
                serviceTypes: serviceTypes,
                notificationTitle: title,
                notificationText: 'Ongoing session • 00:00',
                callback: startCallback,
              );
            } else {
              FlutterForegroundTask.sendDataToTask({
                'startedAt': startTimeMillis,
                'sessionType': type,
                'title': title,
              });
              await FlutterForegroundTask.updateService(
                notificationTitle: title,
                notificationText: 'Ongoing session • 00:00',
              );
            }
          } else {
            await FlutterForegroundTask.startService(
              serviceTypes: serviceTypes,
              notificationTitle: title,
              notificationText: 'Ongoing session • 00:00',
              callback: startCallback,
            );
          }
          return true;
        } catch (e) {
          Logger.e('ForegroundTaskService startService failed (type=$type, serviceTypes=$serviceTypes): $e');
          return false;
        }
      } catch (e) {
        Logger.e('ForegroundTaskService exception (type=$type): $e');
        return false;
      }
    });
  }

  static void listenTaskData(Function(dynamic) callback) {
    FlutterForegroundTask.addTaskDataCallback(callback);
  }

  static Future<void> stopService() {
    return _enqueueFgs(() async {
      try {
        globalElapsedSeconds.value = 0;
        if (await FlutterForegroundTask.isRunningService) {
          await FlutterForegroundTask.stopService();
        }
      } catch (e) {
        Logger.d("ForegroundTaskService stopService failed: $e");
      }
    });
  }

  static void launchApp() {
    FlutterForegroundTask.launchApp();
  }
}

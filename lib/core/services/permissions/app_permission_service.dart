import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:astro_astrologer/core/theme/app_colors.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';

class MediaPermissionResult {
  final bool cameraGranted;
  final bool micGranted;
  final bool cameraPermanentlyDenied;
  final bool micPermanentlyDenied;
  final bool failed;

  const MediaPermissionResult({
    required this.cameraGranted,
    required this.micGranted,
    this.cameraPermanentlyDenied = false,
    this.micPermanentlyDenied = false,
    this.failed = false,
  });

  bool get allGranted => cameraGranted && micGranted && !failed;
  bool get hasAnyPermanentlyDenied =>
      cameraPermanentlyDenied || micPermanentlyDenied;
}

abstract class AppPermissionGateway {
  Future<bool> isGranted(Permission permission);
  Future<bool> isPermanentlyDenied(Permission permission);
  Future<PermissionStatus> request(Permission permission);
  Future<Map<Permission, PermissionStatus>> requestMultiple(
    List<Permission> permissions,
  );
  Future<bool> openSettings();
}

class _DevicePermissionGateway implements AppPermissionGateway {
  const _DevicePermissionGateway();

  @override
  Future<bool> isGranted(Permission permission) => permission.isGranted;

  @override
  Future<bool> isPermanentlyDenied(Permission permission) =>
      permission.isPermanentlyDenied;

  @override
  Future<PermissionStatus> request(Permission permission) =>
      permission.request();

  @override
  Future<Map<Permission, PermissionStatus>> requestMultiple(
    List<Permission> permissions,
  ) =>
      permissions.request();

  @override
  Future<bool> openSettings() => openAppSettings();
}

class AppPermissionService {
  static AppPermissionGateway _gateway = const _DevicePermissionGateway();
  static bool _btConnectPromptAttempted = false;
  static const Set<String> _btAudioOutputTypes = <String>{
    'BT_SCO',
    'BT_A2DP',
    'BLE_HEADSET',
    'BLE_SPEAKER',
  };

  @visibleForTesting
  static void setGatewayForTesting(AppPermissionGateway? gateway) {
    _gateway = gateway ?? const _DevicePermissionGateway();
  }

  @visibleForTesting
  static void resetBluetoothPromptFlagForTesting() {
    _btConnectPromptAttempted = false;
  }

  /// Lazily requests Android 12+ BLUETOOTH_CONNECT permission once per app launch
  /// ONLY when a Bluetooth audio device is present and btPerm is false.
  /// Never blocks calls or triggers on startup.
  static Future<bool> requestBluetoothConnectIfNeeded({
    required Map<String, dynamic>? audioSnapshot,
    @visibleForTesting bool? forceAndroidForTest,
  }) async {
    final isAndroid = forceAndroidForTest ?? GetPlatform.isAndroid;
    if (!isAndroid) return true;
    if (audioSnapshot == null || audioSnapshot['btPerm'] != false) {
      return true;
    }
    final outputs = audioSnapshot['outputDevices'];
    final hasBtDevice = outputs is List &&
        outputs.any((d) => _btAudioOutputTypes.contains(d.toString()));
    if (!hasBtDevice) return true;
    if (_btConnectPromptAttempted) return false;
    _btConnectPromptAttempted = true;
    try {
      if (await _gateway.isGranted(Permission.bluetoothConnect)) {
        return true;
      }
      final status = await _gateway.request(Permission.bluetoothConnect);
      return status.isGranted;
    } catch (e) {
      debugPrint(
        '[AppPermissionService] requestBluetoothConnectIfNeeded error: $e',
      );
      return false;
    }
  }

  /// Single source of truth for required startup permissions.
  /// `systemAlertWindow` is intentionally optional on `astro_astrologer`.
  /// Fails closed (`false`) if the OS check throws.
  static Future<bool> areStartupPermissionsGranted() async {
    try {
      final results = await Future.wait<bool>([
        _gateway.isGranted(Permission.camera),
        _gateway.isGranted(Permission.microphone),
        _gateway.isGranted(Permission.notification),
      ]);
      return results.every((granted) => granted);
    } catch (e) {
      debugPrint('[AppPermissionService] areStartupPermissionsGranted error: $e');
      return false;
    }
  }

  static Future<bool> isMicrophoneGranted() async {
    try {
      return await _gateway.isGranted(Permission.microphone);
    } catch (e) {
      debugPrint('[AppPermissionService] isMicrophoneGranted error: $e');
      return false;
    }
  }

  static Future<bool> isCameraGranted() async {
    try {
      return await _gateway.isGranted(Permission.camera);
    } catch (e) {
      debugPrint('[AppPermissionService] isCameraGranted error: $e');
      return false;
    }
  }

  static Future<bool> isOverlayPermissionGranted() async {
    if (GetPlatform.isIOS) return true;
    try {
      return await _gateway.isGranted(Permission.systemAlertWindow);
    } catch (e) {
      debugPrint('[AppPermissionService] isOverlayPermissionGranted error: $e');
      return false;
    }
  }

  static Future<PermissionStatus> requestOverlayPermission() async {
    if (GetPlatform.isIOS) return PermissionStatus.granted;
    try {
      return await _gateway.request(Permission.systemAlertWindow);
    } catch (e) {
      debugPrint('[AppPermissionService] requestOverlayPermission error: $e');
      return PermissionStatus.denied;
    }
  }

  /// Checks microphone permission, requests OS prompt first if needed,
  /// and shows an actionable dialog when denied or permanently denied.
  /// Never auto-opens OS Settings on a soft denial.
  static Future<bool> ensureMicrophonePermission({
    String message = 'Please allow microphone permission to make a call',
    bool showFeedback = true,
    BuildContext? context,
  }) async {
    try {
      if (await _gateway.isGranted(Permission.microphone)) {
        return true;
      }

      final status = await _gateway.request(Permission.microphone);
      if (status.isGranted) {
        return true;
      }

      final isPermDenied = status.isPermanentlyDenied ||
          await _gateway.isPermanentlyDenied(Permission.microphone);

      if (showFeedback) {
        final shouldRetry = await _showPermissionPrompt(
          title: 'Microphone Permission Required'.tr,
          message: message.tr,
          isPermanentlyDenied: isPermDenied,
          context: context,
        );
        if (shouldRetry && !isPermDenied) {
          return await ensureMicrophonePermission(
            message: message,
            showFeedback: showFeedback,
            context: context,
          );
        }
      }
      return false;
    } catch (e) {
      debugPrint('[AppPermissionService] ensureMicrophonePermission error: $e');
      if (showFeedback) {
        await _showPermissionPrompt(
          title: 'Microphone Permission Required'.tr,
          message: message.tr,
          isPermanentlyDenied: false,
          context: context,
        );
      }
      return false;
    }
  }

  /// Checks camera (+ optional microphone) permission, requests OS prompt first,
  /// and fails closed on errors. Never auto-opens OS Settings on denial.
  static Future<MediaPermissionResult> ensureCameraAndMicPermissions({
    bool requireMic = true,
    String cameraMessage = 'Please allow camera permission to go live',
    String micMessage = 'Please allow microphone permission to go live',
    bool showFeedback = true,
    BuildContext? context,
  }) async {
    try {
      bool camGranted = await _gateway.isGranted(Permission.camera);
      bool micGranted =
          requireMic ? await _gateway.isGranted(Permission.microphone) : true;

      if (!camGranted || (requireMic && !micGranted)) {
        final toRequest = <Permission>[
          if (!camGranted) Permission.camera,
          if (requireMic && !micGranted) Permission.microphone,
        ];
        final statuses = await _gateway.requestMultiple(toRequest);
        camGranted = camGranted ||
            (statuses[Permission.camera]?.isGranted ?? false) ||
            await _gateway.isGranted(Permission.camera);
        if (requireMic) {
          micGranted = micGranted ||
              (statuses[Permission.microphone]?.isGranted ?? false) ||
              await _gateway.isGranted(Permission.microphone);
        }
      }

      final camPermDenied = !camGranted &&
          await _gateway.isPermanentlyDenied(Permission.camera);
      final micPermDenied = requireMic &&
          !micGranted &&
          await _gateway.isPermanentlyDenied(Permission.microphone);

      if (showFeedback && (!camGranted || (requireMic && !micGranted))) {
        final String title = !camGranted
            ? 'Camera Permission Required'.tr
            : 'Microphone Permission Required'.tr;
        final String msg = !camGranted ? cameraMessage.tr : micMessage.tr;
        final bool permDenied = !camGranted ? camPermDenied : micPermDenied;
        final shouldRetry = await _showPermissionPrompt(
          title: title,
          message: msg,
          isPermanentlyDenied: permDenied,
          context: context,
        );
        if (shouldRetry && !permDenied) {
          return await ensureCameraAndMicPermissions(
            requireMic: requireMic,
            cameraMessage: cameraMessage,
            micMessage: micMessage,
            showFeedback: false,
            context: context,
          );
        }
      }

      return MediaPermissionResult(
        cameraGranted: camGranted,
        micGranted: micGranted,
        cameraPermanentlyDenied: camPermDenied,
        micPermanentlyDenied: micPermDenied,
      );
    } catch (e) {
      debugPrint(
        '[AppPermissionService] ensureCameraAndMicPermissions error: $e',
      );
      if (showFeedback) {
        await _showPermissionPrompt(
          title: 'Camera Permission Required'.tr,
          message: cameraMessage.tr,
          isPermanentlyDenied: false,
          context: context,
        );
      }
      return const MediaPermissionResult(
        cameraGranted: false,
        micGranted: false,
        failed: true,
      );
    }
  }

  static Future<bool> openSettings() async {
    try {
      return await _gateway.openSettings();
    } catch (e) {
      debugPrint('[AppPermissionService] openSettings error: $e');
      return false;
    }
  }

  static Future<bool> _showPermissionPrompt({
    required String title,
    required String message,
    required bool isPermanentlyDenied,
    BuildContext? context,
  }) async {
    final targetContext = context ?? Get.overlayContext ?? Get.context;
    if (targetContext == null || !targetContext.mounted) {
      return false;
    }
    if (Get.isDialogOpen ?? false) {
      return false;
    }

    final result = await showDialog<bool>(
      context: targetContext,
      barrierDismissible: true,
      builder: (dialogContext) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: AppText(
            title,
            fontSize: 17,
            fontWeight: FontWeight.w700,
          ),
          content: AppText(
            isPermanentlyDenied
                ? '$message. Please enable it in Settings.'.tr
                : message,
            fontSize: 14,
            color: Colors.grey.shade700,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: AppText(
                'Cancel'.tr,
                color: Colors.grey.shade600,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (isPermanentlyDenied)
              ElevatedButton(
                onPressed: () async {
                  Navigator.of(dialogContext).pop(false);
                  await openSettings();
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primaryColor,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: AppText(
                  'Open Settings'.tr,
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              )
            else
              ElevatedButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primaryColor,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: AppText(
                  'Allow Permission'.tr,
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
        );
      },
    );
    return result == true;
  }
}

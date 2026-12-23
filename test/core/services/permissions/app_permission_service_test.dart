import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

class _FakePermissionGateway implements AppPermissionGateway {
  final Map<Permission, bool> granted;
  final Map<Permission, bool> permanentlyDenied;
  final Map<Permission, PermissionStatus> requestResult;
  final bool throwOnCheck;
  final bool throwOnRequest;
  int requestCalls = 0;
  int requestMultipleCalls = 0;
  int openSettingsCalls = 0;

  _FakePermissionGateway({
    Map<Permission, bool>? granted,
    Map<Permission, bool>? permanentlyDenied,
    Map<Permission, PermissionStatus>? requestResult,
    this.throwOnCheck = false,
    this.throwOnRequest = false,
  })  : granted = Map<Permission, bool>.from(granted ?? {}),
        permanentlyDenied = Map<Permission, bool>.from(permanentlyDenied ?? {}),
        requestResult = Map<Permission, PermissionStatus>.from(requestResult ?? {});

  @override
  Future<bool> isGranted(Permission permission) async {
    if (throwOnCheck) throw Exception('OS permission check failed');
    return granted[permission] ?? false;
  }

  @override
  Future<bool> isPermanentlyDenied(Permission permission) async {
    if (throwOnCheck) throw Exception('OS permanentlyDenied check failed');
    return permanentlyDenied[permission] ?? false;
  }

  @override
  Future<PermissionStatus> request(Permission permission) async {
    requestCalls++;
    if (throwOnRequest) throw Exception('OS permission request failed');
    final status = requestResult[permission] ?? PermissionStatus.denied;
    if (status.isGranted) {
      granted[permission] = true;
    } else if (status.isPermanentlyDenied) {
      permanentlyDenied[permission] = true;
    }
    return status;
  }

  @override
  Future<Map<Permission, PermissionStatus>> requestMultiple(
    List<Permission> permissions,
  ) async {
    requestMultipleCalls++;
    if (throwOnRequest) throw Exception('OS requestMultiple failed');
    final results = <Permission, PermissionStatus>{};
    for (final p in permissions) {
      final status = requestResult[p] ?? PermissionStatus.denied;
      results[p] = status;
      if (status.isGranted) {
        granted[p] = true;
      } else if (status.isPermanentlyDenied) {
        permanentlyDenied[p] = true;
      }
    }
    return results;
  }

  @override
  Future<bool> openSettings() async {
    openSettingsCalls++;
    return true;
  }
}

void main() {
  tearDown(() {
    AppPermissionService.setGatewayForTesting(null);
    AppPermissionService.resetBluetoothPromptFlagForTesting();
  });

  group('AppPermissionService (astro_astrologer)', () {
    test('areStartupPermissionsGranted requires camera, mic, and notification but NOT systemAlertWindow', () async {
      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(
          granted: {
            Permission.camera: true,
            Permission.microphone: true,
            Permission.notification: true,
            Permission.systemAlertWindow: false,
          },
        ),
      );
      expect(await AppPermissionService.areStartupPermissionsGranted(), isTrue);

      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(
          granted: {
            Permission.camera: false,
            Permission.microphone: true,
            Permission.notification: true,
            Permission.systemAlertWindow: true,
          },
        ),
      );
      expect(await AppPermissionService.areStartupPermissionsGranted(), isFalse);
    });

    test('areStartupPermissionsGranted fails closed on exception', () async {
      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(throwOnCheck: true),
      );
      expect(await AppPermissionService.areStartupPermissionsGranted(), isFalse);
    });

    test('isCameraGranted and isOverlayPermissionGranted reflect gateway and fail closed', () async {
      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(
          granted: {
            Permission.camera: true,
            Permission.systemAlertWindow: false,
          },
        ),
      );
      expect(await AppPermissionService.isCameraGranted(), isTrue);
      expect(await AppPermissionService.isOverlayPermissionGranted(), isFalse);

      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(throwOnCheck: true),
      );
      expect(await AppPermissionService.isCameraGranted(), isFalse);
      expect(await AppPermissionService.isOverlayPermissionGranted(), isFalse);
    });

    test('ensureMicrophonePermission returns immediately when granted', () async {
      final gw = _FakePermissionGateway(granted: {Permission.microphone: true});
      AppPermissionService.setGatewayForTesting(gw);

      expect(
        await AppPermissionService.ensureMicrophonePermission(showFeedback: false),
        isTrue,
      );
      expect(gw.requestCalls, 0);
      expect(gw.openSettingsCalls, 0);
    });

    test('ensureMicrophonePermission requests OS prompt and returns false on soft deny', () async {
      final gw = _FakePermissionGateway(
        granted: {Permission.microphone: false},
        requestResult: {Permission.microphone: PermissionStatus.denied},
      );
      AppPermissionService.setGatewayForTesting(gw);

      expect(
        await AppPermissionService.ensureMicrophonePermission(showFeedback: false),
        isFalse,
      );
      expect(gw.requestCalls, 1);
      expect(gw.openSettingsCalls, 0);
    });

    test('ensureCameraAndMicPermissions succeeds when both granted after request', () async {
      final gw = _FakePermissionGateway(
        granted: {Permission.camera: false, Permission.microphone: false},
        requestResult: {
          Permission.camera: PermissionStatus.granted,
          Permission.microphone: PermissionStatus.granted,
        },
      );
      AppPermissionService.setGatewayForTesting(gw);

      final result = await AppPermissionService.ensureCameraAndMicPermissions(
        requireMic: true,
        showFeedback: false,
      );
      expect(result.allGranted, isTrue);
      expect(gw.requestMultipleCalls, 1);
      expect(gw.openSettingsCalls, 0);
    });

    test('ensureCameraAndMicPermissions blocks silent video-only publishing when mic denied', () async {
      final gw = _FakePermissionGateway(
        granted: {Permission.camera: true, Permission.microphone: false},
        requestResult: {Permission.microphone: PermissionStatus.denied},
      );
      AppPermissionService.setGatewayForTesting(gw);

      final result = await AppPermissionService.ensureCameraAndMicPermissions(
        requireMic: true,
        showFeedback: false,
      );
      expect(result.cameraGranted, isTrue);
      expect(result.micGranted, isFalse);
      expect(result.allGranted, isFalse);
      expect(gw.openSettingsCalls, 0);
    });

    test('ensureCameraAndMicPermissions handles permanentlyDenied and exception fail-closed', () async {
      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(
          granted: {Permission.camera: false, Permission.microphone: false},
          requestResult: {
            Permission.camera: PermissionStatus.permanentlyDenied,
            Permission.microphone: PermissionStatus.denied,
          },
        ),
      );
      final permResult = await AppPermissionService.ensureCameraAndMicPermissions(
        requireMic: true,
        showFeedback: false,
      );
      expect(permResult.cameraPermanentlyDenied, isTrue);
      expect(permResult.allGranted, isFalse);

      AppPermissionService.setGatewayForTesting(
        _FakePermissionGateway(throwOnRequest: true),
      );
      final errResult = await AppPermissionService.ensureCameraAndMicPermissions(
        requireMic: true,
        showFeedback: false,
      );
      expect(errResult.failed, isTrue);
      expect(errResult.allGranted, isFalse);
    });

    test('requestBluetoothConnectIfNeeded prompts only once when BT device present and btPerm false', () async {
      final gw = _FakePermissionGateway(
        granted: {Permission.bluetoothConnect: false},
        requestResult: {Permission.bluetoothConnect: PermissionStatus.granted},
      );
      AppPermissionService.setGatewayForTesting(gw);

      // No BT device -> no prompt
      expect(
        await AppPermissionService.requestBluetoothConnectIfNeeded(
          audioSnapshot: {
            'btPerm': false,
            'outputDevices': ['EARPIECE', 'SPEAKER'],
          },
          forceAndroidForTest: true,
        ),
        isTrue,
      );
      expect(gw.requestCalls, 0);

      // BT device present & btPerm already true -> no prompt
      expect(
        await AppPermissionService.requestBluetoothConnectIfNeeded(
          audioSnapshot: {
            'btPerm': true,
            'outputDevices': ['EARPIECE', 'SPEAKER', 'BT_SCO'],
          },
          forceAndroidForTest: true,
        ),
        isTrue,
      );
      expect(gw.requestCalls, 0);

      // BT device present & btPerm false -> prompts once
      expect(
        await AppPermissionService.requestBluetoothConnectIfNeeded(
          audioSnapshot: {
            'btPerm': false,
            'outputDevices': ['EARPIECE', 'SPEAKER', 'BT_SCO'],
          },
          forceAndroidForTest: true,
        ),
        isTrue,
      );
      expect(gw.requestCalls, 1);

      // Second call in same session -> does not re-prompt
      expect(
        await AppPermissionService.requestBluetoothConnectIfNeeded(
          audioSnapshot: {
            'btPerm': false,
            'outputDevices': ['BT_SCO'],
          },
          forceAndroidForTest: true,
        ),
        isFalse,
      );
      expect(gw.requestCalls, 1);
    });

    test('requestBluetoothConnectIfNeeded fails closed on exception', () async {
      final gw = _FakePermissionGateway(throwOnRequest: true);
      AppPermissionService.setGatewayForTesting(gw);

      expect(
        await AppPermissionService.requestBluetoothConnectIfNeeded(
          audioSnapshot: {
            'btPerm': false,
            'outputDevices': ['BT_A2DP'],
          },
          forceAndroidForTest: true,
        ),
        isFalse,
      );
    });
  });
}

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:intl/intl.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/services/network/api_checker.dart';
import 'package:astro_astrologer/features/live/domain/usecases/live_usecases.dart';
import 'package:astro_astrologer/features/live/data/models/live_session_model.dart';
import 'package:astro_astrologer/routes/app_routes.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_session_controller.dart';

class LiveBroadcastController extends GetxController {
  final CreateLiveSessionUseCase _createSessionUseCase;
  final DeleteLiveSessionUseCase _deleteSessionUseCase;
  final StartLiveSessionUseCase _startSessionUseCase;
  final StopLiveSessionUseCase _stopSessionUseCase;
  final UpdateLiveSessionUseCase _updateSessionUseCase;
  final StartBroadcastUseCase _startBroadcastUseCase;
  final StopBroadcastUseCase _stopBroadcastUseCase;

  LiveBroadcastController(
    this._createSessionUseCase,
    this._deleteSessionUseCase,
    this._startSessionUseCase,
    this._stopSessionUseCase,
    this._updateSessionUseCase,
    this._startBroadcastUseCase,
    this._stopBroadcastUseCase,
  );

  final RxBool isCreating = false.obs;

  LiveSessionController get _sessionCtrl => Get.find<LiveSessionController>();

  /// Pre-check and request camera & microphone permissions before starting any broadcast.
  /// Fails closed (`false`) if permissions are denied or an error occurs.
  Future<bool> _ensureMediaPermissions() async {
    try {
      final preCamGranted = await AppPermissionService.isCameraGranted();
      final preMicGranted = await AppPermissionService.isMicrophoneGranted();

      final result = await AppPermissionService.ensureCameraAndMicPermissions(
        requireMic: true,
        cameraMessage: 'Please allow camera permission to go live',
        micMessage: 'Please allow microphone permission to go live',
      );
      if (!result.allGranted) {
        return false;
      }

      if (!preCamGranted || !preMicGranted) {
        // Brief delay so OS hardware states settle before initializing WebRTC/LiveKit
        await Future.delayed(const Duration(milliseconds: 400));
      }
      return true;
    } catch (e) {
      debugPrint('[LIVE] Permission check error: $e');
      return false;
    }
  }

  Future<void> createSession({
    required String title,
    required String description,
    DateTime? scheduledAt,
    required String sessionType,
    required int duration,
    required int maxParticipants,
    bool isInstant = false,
    bool forceNew = false,
  }) async {
    try {
      if (isInstant) {
        if (!forceNew) {
          await _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
          final existing = _sessionCtrl.currentActiveSession.value;
          if (existing != null && existing.status == 'ongoing') {
            final choice = await Get.dialog<String>(
              AlertDialog(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18),
                ),
                title: Text(
                  'Active Live Session Found'.tr,
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
                ),
                content: Text(
                  'You are currently live in "${existing.title}". What would you like to do?'
                      .tr,
                ),
                actionsAlignment: MainAxisAlignment.end,
                actions: [
                  TextButton(
                    onPressed: () => Get.back(result: 'cancel'),
                    child: Text(
                      'Cancel'.tr,
                      style: const TextStyle(color: Colors.grey),
                    ),
                  ),
                  TextButton(
                    onPressed: () => Get.back(result: 'new'),
                    child: Text(
                      'New Live'.tr,
                      style: const TextStyle(
                        color: Colors.red,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  ElevatedButton(
                    onPressed: () => Get.back(result: 'rejoin'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green.shade600,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    child: Text(
                      'Rejoin'.tr,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              barrierDismissible: true,
            );

            if (choice == 'rejoin') {
              if (Get.isBottomSheetOpen ?? false) Get.back();
              await Future.delayed(const Duration(milliseconds: 120));
              await _sessionCtrl.rejoinSession(existing);
              return;
            } else if (choice == 'new') {
              isCreating.value = true;
              await stopBroadcast(existing.id);
              final ended = await stopSession(existing.id);
              isCreating.value = false;
              if (!ended) {
                CustomSnackBar.showError(
                  'Could not end your previous live session. Please try again.',
                );
                return;
              }
            } else {
              return;
            }
          }
        }

        final hasPermissions = await _ensureMediaPermissions();
        if (!hasPermissions) return;
      }

      isCreating.value = true;

      final Map<String, dynamic> data = {
        'title': title,
        'description': description,
        'session_type': sessionType,
        'duration_minutes': duration,
        'max_participants': maxParticipants,
      };

      if (isInstant) {
        data['is_instant'] = true;
      } else if (scheduledAt != null) {
        data['scheduled_at'] = DateFormat(
          'yyyy-MM-dd HH:mm:ss',
        ).format(scheduledAt);
      }

      final result = await _createSessionUseCase.call(data);

      if (result.isSuccess) {
        ApiChecker.handleResponse(result, showSuccess: true);

        // Close bottom sheet or dialog FIRST before pushing live room
        if (Get.isBottomSheetOpen ?? false) {
          Get.back();
        } else if (Get.isDialogOpen ?? false) {
          Get.back();
        }

        // 1. Parse the created session directly from result.body
        LiveSessionModel? sessionToOpen;
        if (result.body is Map) {
          final bodyMap = result.body as Map<String, dynamic>;
          final sessionMap = bodyMap.containsKey('id') && bodyMap['id'] != null
              ? bodyMap
              : (bodyMap['data'] is Map<String, dynamic>
                  ? bodyMap['data'] as Map<String, dynamic>
                  : (bodyMap['session'] is Map<String, dynamic>
                      ? bodyMap['session'] as Map<String, dynamic>
                      : null));
          if (sessionMap != null) {
            try {
              sessionToOpen = LiveSessionModel.fromJson(sessionMap);
            } catch (e) {
              print('[LIVE] Error parsing session from createSession: $e');
            }
          }
        }

        if (sessionToOpen != null) {
          _sessionCtrl.currentActiveSession.value = sessionToOpen;
        }

        // Refresh session list in background
        _sessionCtrl.getSessions();

        // Fallback to checkCurrentActiveSession only if body didn't have session
        if (sessionToOpen == null) {
          await _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
          sessionToOpen = _sessionCtrl.currentActiveSession.value;
        }

        if (isInstant && sessionToOpen != null) {
          _sessionCtrl.isRoomOpen = true;
          // Ensure bottom sheet dismissal animation completes
          await Future.delayed(const Duration(milliseconds: 150));
          Get.toNamed(
            AppRoutes.liveRoomScreen,
            arguments: sessionToOpen,
          )?.then((_) {
            _sessionCtrl.isRoomOpen = false;
            _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
          });
        }
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in createSession: $e');
      CustomSnackBar.showError('Something went wrong: $e');
    } finally {
      isCreating.value = false;
    }
  }

  Future<void> deleteSession(int id) async {
    try {
      _sessionCtrl.isLoading.value = true;
      final result = await _deleteSessionUseCase.call(id);

      if (result.isSuccess) {
        ApiChecker.handleResponse(result, showSuccess: true);
        await _sessionCtrl.getSessions();
        await _sessionCtrl.checkCurrentActiveSession();
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in deleteSession: $e');
      CustomSnackBar.showError('Something went wrong: $e');
    } finally {
      _sessionCtrl.isLoading.value = false;
    }
  }

  Future<void> startSession(int id) async {
    try {
      final hasPermissions = await _ensureMediaPermissions();
      if (!hasPermissions) return;

      _sessionCtrl.isLoading.value = true;
      final result = await _startSessionUseCase.call(id);
      if (result.isSuccess) {
        ApiChecker.handleResponse(result, showSuccess: true);

        LiveSessionModel? sessionToOpen;
        if (result.body is Map) {
          final bodyMap = result.body as Map<String, dynamic>;
          final sessionMap = bodyMap.containsKey('id') && bodyMap['id'] != null
              ? bodyMap
              : (bodyMap['data'] is Map<String, dynamic>
                  ? bodyMap['data'] as Map<String, dynamic>
                  : (bodyMap['session'] is Map<String, dynamic>
                      ? bodyMap['session'] as Map<String, dynamic>
                      : null));
          if (sessionMap != null) {
            try {
              sessionToOpen = LiveSessionModel.fromJson(sessionMap);
            } catch (e) {
              print('[LIVE] Error parsing session from start response: $e');
            }
          }
        }

        sessionToOpen ??= _sessionCtrl.upcomingSessions.firstWhereOrNull((s) => s.id == id);

        if (sessionToOpen != null) {
          _sessionCtrl.currentActiveSession.value = sessionToOpen;
        }

        _sessionCtrl.getSessions();
        if (sessionToOpen == null) {
          await _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
          sessionToOpen = _sessionCtrl.currentActiveSession.value;
        }

        if (sessionToOpen != null) {
          _sessionCtrl.showLiveBubbleAndNotification(sessionToOpen);
          _sessionCtrl.isRoomOpen = true;
          Get.toNamed(
            AppRoutes.liveRoomScreen,
            arguments: sessionToOpen,
          )?.then((_) {
            _sessionCtrl.isRoomOpen = false;
            _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
          });
        }
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in startSession: $e');
      CustomSnackBar.showError('Something went wrong: $e');
    } finally {
      _sessionCtrl.isLoading.value = false;
    }
  }

  Future<bool> stopSession(int id) async {
    try {
      _sessionCtrl.isLoading.value = true;

      final result = await _stopSessionUseCase.call(id);
      if (result.isSuccess) {
        _sessionCtrl.isRoomOpen = false;
        _sessionCtrl.currentActiveSession.value = null;
        _sessionCtrl.stopLiveBubbleAndNotification(id);
        ApiChecker.handleResponse(result, showSuccess: true);
        await _sessionCtrl.getSessions();
        await _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
        return true;
      } else {
        ApiChecker.handleResponse(result);
        await _sessionCtrl.checkCurrentActiveSession(autoNavigate: false);
        return false;
      }
    } catch (e) {
      print('[LIVE] Exception in stopSession: $e');
      CustomSnackBar.showError('Something went wrong: $e');
      return false;
    } finally {
      _sessionCtrl.isLoading.value = false;
    }
  }

  Future<void> updateSession({
    required int id,
    required String title,
    required String description,
    required DateTime scheduledAt,
    required String sessionType,
    required int duration,
    required int maxParticipants,
  }) async {
    try {
      isCreating.value = true;
      final formattedDate = DateFormat(
        'yyyy-MM-dd HH:mm:ss',
      ).format(scheduledAt);
      final data = {
        'title': title,
        'description': description,
        'scheduled_at': formattedDate,
        'session_type': sessionType,
        'duration_minutes': duration,
        'max_participants': maxParticipants,
      };
      final result = await _updateSessionUseCase.call(id, data);
      if (result.isSuccess) {
        ApiChecker.handleResponse(result, showSuccess: true);
        await _sessionCtrl.getSessions();
        await _sessionCtrl.checkCurrentActiveSession();
        Get.back();
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in updateSession: $e');
      CustomSnackBar.showError('Something went wrong: $e');
    } finally {
      isCreating.value = false;
    }
  }

  Future<Map<String, dynamic>?> startBroadcast(int id) async {
    try {
      final result = await _startBroadcastUseCase.call(id);
      if (result.isSuccess && result.body != null) {
        final dynamic body = result.body;
        if (body is Map<String, dynamic>) {
          if (body['data'] is Map<String, dynamic>) {
            return body['data'];
          }
          return body;
        }
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in startBroadcast: $e');
    }
    return null;
  }

  Future<bool> stopBroadcast(int id) async {
    try {
      final result = await _stopBroadcastUseCase.call(id);
      if (result.isSuccess) {
        return true;
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in stopBroadcast: $e');
    }
    return false;
  }
}

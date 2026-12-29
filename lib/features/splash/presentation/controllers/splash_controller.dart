import 'dart:async';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/services/storage/shared_prefs.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/routes/route_helper.dart';
import 'package:astro_astrologer/routes/app_routes.dart';
import 'package:astro_astrologer/core/services/callkit_service.dart';
import 'package:astro_astrologer/features/splash/data/datasources/splash_service.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart';
import 'package:astro_astrologer/core/services/fcm_notification_service.dart';
import 'package:astro_astrologer/core/services/cold_start_detector.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/core/bindings/initial_bindings.dart';
import 'package:astro_astrologer/features/call/presentation/controllers/call_controller.dart';
import 'package:astro_astrologer/core/enums/session_status_enums.dart';
import 'package:astro_astrologer/core/services/sound_vibration_service.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/features/chat/presentation/widgets/floating_chat_bubble.dart';
import 'package:astro_astrologer/core/services/foreground_task_service.dart';
import 'package:astro_astrologer/features/chat/presentation/pages/chat_screen.dart';
import 'package:astro_astrologer/features/chat/presentation/bindings/chat_binding.dart';
import 'package:astro_astrologer/features/chat/presentation/pages/assistance_chat_room_screen.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:astro_astrologer/core/services/local_notification_service.dart';
import 'package:astro_astrologer/features/home/presentation/controllers/dashboard_controller.dart';
import 'package:astro_astrologer/features/auth/data/models/user_model.dart';
import 'package:astro_astrologer/features/auth/presentation/screens/pending_approval_screen.dart';
import 'package:astro_astrologer/core/services/storage/token_manger.dart';

class SplashController extends GetxController {
  final SplashService _splashService;

  SplashController(this._splashService);

  final isLoading = true.obs;

  @override
  void onInit() {
    super.onInit();
    initApp();
  }

  Future<void> initApp() async {
    try {
      isLoading.value = true;

      // ── FAST PATH: Cold-Start Communication (Call/Chat) ──────────────────
      final intent = ColdStartDetector.currentIntent;
      final isLoggedIn = SharedPrefs.getBool(AppConstants.isLoggedIn) ?? false;
      final userData = SharedPrefs.getString(AppConstants.userData);

      if (isLoggedIn && userData != null && userData.isNotEmpty && intent != null && intent.type != ColdStartType.none) {
        final bool isEnded = intent.sessionId > 0 && (SharedPrefs.getBool('session_ended_${intent.sessionId}') ?? false);
        if (isEnded) {
          print('[SPLASH] Stale ended session intent detected: ${intent.sessionId}. Purging CallKit and skipping fast path.');
          FlutterCallkitIncoming.endCall(intent.sessionId.toString());
          FlutterCallkitIncoming.endAllCalls();
          ColdStartDetector.currentIntent = null;
        } else {
          final bool requiresMic = intent.type == ColdStartType.call;
          final bool hasRequiredPerm = requiresMic
              ? await AppPermissionService.isMicrophoneGranted()
              : await AppPermissionService.areStartupPermissionsGranted();

          if (!hasRequiredPerm) {
            print('[SPLASH] Cold-start intent (${intent.type}) deferred — required permissions missing. Preserving intent for PermissionScreen.');
            Get.offAllNamed(RouteHelper.getPermissionRoute());
            return;
          }

          print('[SPLASH] Cold-start communication intent detected: ${intent.type} (sessionId=${intent.sessionId}). Executing ZERO-LAG fast path.');
          ColdStartDetector.currentIntent = null; // consume

          // Connect WebSocket in background so signalling/messages are received
          try {
            if (Get.isRegistered<WebSocketService>()) {
              Get.find<WebSocketService>().connect();
            } else {
              Get.put(WebSocketService()).connect();
            }
          } catch (e) {
            print('[SPLASH] WebSocket fast path connect error: $e');
          }

          try {
            FCMNotificationService.registerDeviceToken(null);
          } catch (_) {}

          // Wait briefly for navigator mounting if onInit fired before frame
          int retries = 0;
          while (Get.context == null && retries < 20) {
            await Future.delayed(const Duration(milliseconds: 25));
            retries++;
          }

          if (intent.type == ColdStartType.call) {
            _dispatchColdStartCall(intent);
          } else if (intent.type == ColdStartType.chat) {
            _dispatchColdStartChat(intent);
          } else if (intent.type == ColdStartType.assistanceChat) {
            _dispatchColdStartAssistance(intent);
          }
          return;
        }
      }

      // Initialize splash service
      final isReady = await _splashService.initialize();

      // Only wait 2 seconds if NOT handling an accepted call or chat via CallKit!
      if (!CallkitService.isHandlingAcceptedCall && !CallkitService.isHandlingAcceptedChat) {
        await Future.delayed(const Duration(seconds: 2));
      }

      final bool startupPermsGranted =
          await AppPermissionService.areStartupPermissionsGranted();

      if (startupPermsGranted) {
        if (isReady) {
          print(
            '[SPLASH] isLoggedIn: $isLoggedIn, hasUserData: ${userData != null && userData.isNotEmpty}',
          );

          if (isLoggedIn && userData != null && userData.isNotEmpty) {
            // Block non-approved astrologers from entering Dashboard on app restart
            final storedUser = UserModel.fromJsonString(userData);
            final astroStatus =
                storedUser?.astrologer?.status.trim().toLowerCase() ?? '';
            if (storedUser == null || astroStatus != 'approved') {
              await SharedPrefs.clear();
              await TokenManager.clearToken();
              await SharedPrefs.setBool(AppConstants.isLoggedIn, false);
              Get.offAll(() => PendingApprovalScreen(
                status: astroStatus.isEmpty ? 'pending' : astroStatus,
              ));
              return;
            }

            try {
              if (Get.isRegistered<WebSocketService>()) {
                Get.find<WebSocketService>().connect();
              } else {
                Get.put(WebSocketService()).connect();
              }
            } catch (e) {
              print('[SPLASH] WebSocketService init error: $e');
            }
            try {
              FCMNotificationService.registerDeviceToken(null);
            } catch (_) {}
            
            // Check if a call or chat screen is already opened or being handled from CallKit/notification
            final String currentRoute = Get.currentRoute.toLowerCase();
            final bool isCallOrChatActive = currentRoute.contains('call') ||
                currentRoute.contains('chat') ||
                CallkitService.isHandlingAcceptedCall ||
                CallkitService.isHandlingAcceptedChat;

            if (isCallOrChatActive) {
              print('[SPLASH] Active call/chat detected ($currentRoute). Preserving navigation stack — skipping stack reset.');
              return;
            }

            // Navigate to dashboard — DashboardController.onReady() will handle
            // any ongoing chat session via server API (more reliable than SharedPrefs)
            Get.offAllNamed(RouteHelper.getDashboardRoute());
            Future.delayed(const Duration(milliseconds: 500), () {
               final String activeRoute = Get.currentRoute.toLowerCase();
               if (activeRoute.contains('call') ||
                   activeRoute.contains('chat') ||
                   CallkitService.isHandlingAcceptedCall ||
                   CallkitService.isHandlingAcceptedChat) {
                 return;
               }
               // Check if there's a pending chat assistance notification
               final Map<String, dynamic>? data = FCMNotificationService.pendingNotificationData;
               if (data != null) {
                 final type = data['type']?.toString();
                 final notificationType = data['notification_type']?.toString();
                 if (type == 'assistance_chat' ||
                     type == 'chat_assistance' ||
                     notificationType == 'assistance_chat') {
                    FCMNotificationService.pendingNotificationData = null;
                    final String rawSessionId = data['session_id']?.toString() ??
                        data['chat_session_id']?.toString() ??
                        data['chat_assistance_session_id']?.toString() ??
                        data['id']?.toString() ??
                        '';
                    final int? sId = int.tryParse(rawSessionId);
                    if (sId != null && sId > 0) {
                      final userName = data['user_name']?.toString() ?? data['sender_name']?.toString() ?? 'User';
                      final userImage = data['user_avatar']?.toString() ?? data['sender_image']?.toString() ?? '';
                      Get.to(() => AssistanceChatRoomScreen(
                        sessionId: sId,
                        userName: userName,
                        userImage: userImage,
                      ));
                    }
                 }
               }
            });
          } else {
            Get.offAllNamed(RouteHelper.getLoginRoute());
          }
        } else {
          // Handle maintenance or version issues
          // For now, just navigate to login
          Get.offAllNamed(RouteHelper.getLoginRoute());
        }
      } else {
        Get.offAllNamed(RouteHelper.getPermissionRoute());
      }
    } catch (e) {
      print('[SPLASH] Error during initialization: $e');
      final isLoggedIn = SharedPrefs.getBool(AppConstants.isLoggedIn) ?? false;
      final userData = SharedPrefs.getString(AppConstants.userData);
      if (isLoggedIn && userData != null && userData.isNotEmpty) {
        // Fail closed: route to PermissionScreen instead of bypassing straight to Dashboard
        Get.offAllNamed(RouteHelper.getPermissionRoute());
      } else {
        Get.offAllNamed(RouteHelper.getLoginRoute());
      }
    } finally {
      isLoading.value = false;
    }
  }

  void _dispatchColdStartCall(ColdStartIntent intent) {
    final String sidStr = intent.sessionId.toString();
    if (LocalNotificationService.isSessionCancelled(sidStr) ||
        (SharedPrefs.getBool('session_ended_$sidStr') ?? false)) {
      AudioDebugLogger.instance.logAsync(
        'Splash',
        'cold_start_accept_already_ended',
        extra: {'sessionId': intent.sessionId},
      );
      DashboardController.markColdBootChecked();
      Get.offAllNamed(RouteHelper.getDashboardRoute());
      return;
    }
    if (!Get.isRegistered<CallController>()) {
      InitialBindings().dependencies();
    }
    final ctrl = Get.find<CallController>();
    ctrl.sessionId = intent.sessionId;
    ctrl.webrtcService.activeSessionId = intent.sessionId;
    ctrl.isAcceptedLocally = true;
    ctrl.isCallScreenVisible = true;
    ctrl.status.value = CallStatus.ongoing;
    ctrl.session.startCallTimer();
    if (intent.name != null && intent.name!.isNotEmpty) {
      ctrl.consumerName = intent.name;
    }
    if (intent.avatar != null && intent.avatar!.isNotEmpty) {
      ctrl.consumerImage = intent.avatar;
    }
    if (intent.offerSdp != null && intent.offerSdp!.isNotEmpty) {
      ctrl.incomingOfferSdp = intent.offerSdp;
    }

    // Direct instant transition to CallScreen (replacing Splash directly)
    DashboardController.markColdBootChecked();
    Get.offAllNamed(AppRoutes.callScreen);

    // Only run accept API if CallkitService has NOT already started accepting this session!
    if (CallkitService.startedAcceptSessionId != intent.sessionId.toString()) {
      CallkitService.isHandlingAcceptedCall = true;
      CallkitService.lastAcceptedSessionId = intent.sessionId.toString();
      CallkitService.startedAcceptSessionId = intent.sessionId.toString();
      Future(() async {
        try {
          unawaited(ctrl.webrtcService.prewarmIceConfig());
          await SoundVibrationService().stopRingtone();
          await CallkitService.endCall(intent.sessionId.toString());
          await Future.delayed(const Duration(milliseconds: 120));
          String finalOfferSdp = ctrl.incomingOfferSdp ?? '';
          if (finalOfferSdp.isEmpty) {
            final fetchedSdp = await ctrl.fetchOfferSdpFromCurrentSession();
            if (fetchedSdp != null && fetchedSdp.isNotEmpty) {
              finalOfferSdp = fetchedSdp;
            }
          }
          AudioDebugLogger.instance.logAsync(
            'Splash',
            'cold_start_accept_start',
            extra: {'sessionId': intent.sessionId, 'hasSdp': finalOfferSdp.isNotEmpty},
          );
          final bool success = finalOfferSdp.isNotEmpty
              ? await ctrl.acceptCall(finalOfferSdp)
              : await ctrl.acceptCallDirect(skipFetch: true);
          AudioDebugLogger.instance.logAsync(
            'Splash',
            'cold_start_accept_result',
            extra: {'sessionId': intent.sessionId, 'success': success},
          );
          if (!success &&
              ctrl.webrtcService.peerConnection == null &&
              !ctrl.isEndingCall &&
              !(SharedPrefs.getBool('session_ended_${intent.sessionId}') ?? false)) {
            await ctrl.checkCurrentActiveCallSession();
          }
        } catch (e) {
          print('[SPLASH] Cold start call accept error: $e');
        }
      });
    } else {
      Future(() async {
        await SoundVibrationService().stopRingtone();
        await CallkitService.endCall(intent.sessionId.toString());
      });
      print('[SPLASH] CallKit is already handling accept for session ${intent.sessionId}. Skipping redundant accept call.');
      AudioDebugLogger.instance.logAsync(
        'Splash',
        'cold_start_accept_skipped',
        extra: {
          'sessionId': intent.sessionId,
          'handling': CallkitService.isHandlingAcceptedCall,
          'lastAccepted': CallkitService.lastAcceptedSessionId,
        },
      );
    }
  }

  void _dispatchColdStartChat(ColdStartIntent intent) {
    final cleanName = intent.name?.isNotEmpty == true ? intent.name! : 'User';
    FloatingChatBubble.name = cleanName;
    SoundVibrationService().stopRingtone();
    FlutterCallkitIncoming.endCall(intent.sessionId.toString());

    final fallbackAcceptedAt = DateTime.now();
    final String startedAtStr = fallbackAcceptedAt.toUtc().toIso8601String();

    final chatScreen = ChatScreen(
      sessionId: intent.sessionId,
      initialStatus: 'ongoing',
      userName: cleanName,
      userImage: intent.avatar ?? '',
      startedAtString: startedAtStr,
    );

    // Direct transition to ChatScreen (replacing Splash directly)
    DashboardController.markColdBootChecked();
    Get.offAll(() => chatScreen, binding: ChatBinding());

    // Run accept API in background
    Future(() async {
      try {
        if (Get.isRegistered<ApiClient>()) {
          await Get.find<ApiClient>().post(
            AppUrls.acceptChatSession(intent.sessionId),
            handleError: false,
            showErrorScreen: false,
          );
        }
        ForegroundTaskService.startActiveSessionNotification(
          title: 'Active Chat',
          type: 'Chat',
          startedAt: fallbackAcceptedAt,
        );
      } catch (e) {
        print('[SPLASH] Cold start chat accept error: $e');
      }
    });
  }

  void _dispatchColdStartAssistance(ColdStartIntent intent) {
    final userName = intent.name?.isNotEmpty == true ? intent.name! : 'User';
    final userImage = intent.avatar ?? '';
    Get.offAll(() => AssistanceChatRoomScreen(
      sessionId: intent.sessionId,
      userName: userName,
      userImage: userImage,
    ));
  }
}

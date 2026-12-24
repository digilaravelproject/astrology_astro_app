import 'dart:async';
import 'dart:io';
import 'package:astro_astrologer/core/services/foreground_task_service.dart';
import 'package:astro_astrologer/core/enums/session_status_enums.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/features/chat/presentation/widgets/floating_chat_bubble.dart';
import 'package:astro_astrologer/features/call/presentation/widgets/floating_call_bubble.dart';
import 'package:astro_astrologer/features/call/presentation/controllers/call_controller.dart';
import 'package:astro_astrologer/features/call/presentation/pages/call_screen.dart';
import 'package:astro_astrologer/features/chat/presentation/controllers/chat_controller.dart';
import 'package:astro_astrologer/features/chat/presentation/pages/chat_screen.dart';
import 'package:astro_astrologer/features/chat/presentation/bindings/chat_binding.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/bindings/initial_bindings.dart';
import 'package:astro_astrologer/core/services/sound_vibration_service.dart';
import 'package:astro_astrologer/features/splash/presentation/controllers/splash_controller.dart';
import 'package:astro_astrologer/features/home/presentation/controllers/dashboard_controller.dart';
import 'package:astro_astrologer/routes/route_helper.dart';
import 'package:astro_astrologer/routes/app_routes.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';

class CallkitService {
  static String? lastAcceptedSessionId;
  static String? startedAcceptSessionId;
  static bool isHandlingAcceptedCall = false;
  static bool isHandlingAcceptedChat = false;
  static int? pendingAcceptedSessionId;
  static String? pendingAcceptedCallerName;
  static String? pendingAcceptedCallerAvatar;
  static final Map<String, int> _recentCallkitSessions = {};
  static StreamSubscription<CallEvent?>? _eventSubscription;
  static bool _isInitialized = false;
  static String? _activeAcceptKey;

  static void resetAcceptedFlags() {
    isHandlingAcceptedCall = false;
    isHandlingAcceptedChat = false;
    startedAcceptSessionId = null;
    pendingAcceptedSessionId = null;
    pendingAcceptedCallerName = null;
    pendingAcceptedCallerAvatar = null;
    _activeAcceptKey = null;
  }

  static void _navigateDirectlyToCallScreen(CallController ctrl) async {
    int retries = 0;
    while (Get.context == null && retries < 40) {
      await Future.delayed(const Duration(milliseconds: 25));
      retries++;
    }
    if (Get.context != null && Get.currentRoute != AppRoutes.callScreen) {
      debugPrint('CallKit: Navigating INSTANTLY to CallScreen (currentRoute=${Get.currentRoute})');

      // MUTEX: Auto-terminate any active Chat before entering CallScreen
      if (Get.isRegistered<ChatController>()) {
        try {
          final chatCtrl = Get.find<ChatController>();
          if (chatCtrl.sessionId != null || chatCtrl.status.value == ChatStatus.ongoing) {
            debugPrint('CallKit Mutex: Active chat detected while accepting call. Terminating chat...');
            chatCtrl.cleanUp();
            FloatingChatBubble.dismiss(stopForegroundService: true);
          }
        } catch (e) {
          debugPrint('CallKit Mutex: Error cleaning up chat: $e');
        }
      }

      ctrl.isAcceptedLocally = true;
      ctrl.isCallScreenVisible = true;
      ctrl.status.value = CallStatus.ongoing;
      ctrl.session.startCallTimer();

      DashboardController.markColdBootChecked();
      final current = Get.currentRoute.toLowerCase();
      if (current.contains('chat')) {
        Get.offNamed(AppRoutes.callScreen);
      } else if (Get.currentRoute == AppRoutes.splash || Get.currentRoute == '' || Get.currentRoute == '/') {
        // App started from killed state: directly replace Splash with CallScreen (no Dashboard flash)
        Get.offAllNamed(AppRoutes.callScreen);
      } else {
        Get.toNamed(AppRoutes.callScreen);
      }
    }
  }

  static void _navigateDirectlyToChatScreen(int sId, String userName, String startedAtStr) async {
    int retries = 0;
    while (Get.context == null && retries < 40) {
      await Future.delayed(const Duration(milliseconds: 50));
      retries++;
    }
    if (Get.context != null) {
      debugPrint('CallKit: Navigating directly to ChatScreen (currentRoute=${Get.currentRoute})');

      // MUTEX: Auto-terminate any active Call before entering ChatScreen
      if (Get.isRegistered<CallController>()) {
        try {
          final callCtrl = Get.find<CallController>();
          if (callCtrl.sessionId != null ||
              callCtrl.status.value == CallStatus.ongoing ||
              callCtrl.status.value == CallStatus.ringing) {
            debugPrint('CallKit Mutex: Active call detected while accepting chat. Terminating call...');
            callCtrl.cleanUp();
            FloatingCallBubble.dismiss(stopForegroundService: true);
          }
        } catch (e) {
          debugPrint('CallKit Mutex: Error cleaning up call: $e');
        }
      }

      final chatScreen = ChatScreen(
        sessionId: sId,
        initialStatus: 'ongoing',
        userName: userName,
        userImage: '',
        startedAtString: startedAtStr,
      );

      DashboardController.markColdBootChecked();
      final current = Get.currentRoute.toLowerCase();
      if (current.contains('call')) {
        Get.off(() => chatScreen, binding: ChatBinding());
      } else if (Get.currentRoute == AppRoutes.splash || Get.currentRoute == '' || Get.currentRoute == '/') {
        // App started from killed state: directly replace Splash with ChatScreen (no Dashboard flash)
        Get.offAll(() => chatScreen, binding: ChatBinding());
      } else {
        Get.to(() => chatScreen, binding: ChatBinding());
      }
    }
  }

  static void init() {
    if (_isInitialized && _eventSubscription != null) {
      return;
    }
    _isInitialized = true;
    if (Platform.isIOS) {
      unawaited(syncVoipToken());
    }
    _eventSubscription?.cancel();
    _eventSubscription = FlutterCallkitIncoming.onEvent.listen((CallEvent? event) async {
      switch (event) {
        // ──────────────────────────────────────────────────────────────
        // ACCEPT
        // ──────────────────────────────────────────────────────────────
        case CallEventActionCallAccept():
          debugPrint('CallKit: ACCEPTED');
          AudioDebugLogger.instance.logAsync(
            'CallKit',
            'CallEventActionCallAccept',
            extra: {'sessionId': event.callKitParams.id},
          );
          String? payload = event.callKitParams.extra?['payload'] as String?;
          final callerName = event.callKitParams.nameCaller;
          final sessionId = event.callKitParams.id;
          final handleStr = event.callKitParams.handle;

          // Reconstruct payload if lost during cold boot (Android CallKit issue)
          if (payload == null && sessionId != null) {
            if (handleStr == 'Chat Request' ||
                (callerName != null && callerName.contains('Chat Req'))) {
              payload = 'chat_$sessionId';
            } else {
              payload = 'call_$sessionId';
            }
            debugPrint('CallKit: Reconstructed payload -> $payload');
          }

          // Store clean caller name
          final cleanName = callerName != null
              ? callerName.replaceAll('Chat Req: ', '').replaceAll('Call Req: ', '').trim()
              : 'User';
          FloatingChatBubble.name = cleanName;

          if (payload == null) {
            debugPrint('CallKit: ERROR - Payload is still null after reconstruction attempt!');
            break;
          }
          if (_activeAcceptKey == payload && (isHandlingAcceptedCall || isHandlingAcceptedChat)) {
            debugPrint('CallKit: Ignoring duplicate accept event for $payload');
            break;
          }
          _activeAcceptKey = payload;
          debugPrint('CallKit: Processing payload: $payload');
          
          // Force app to launch into foreground immediately
          ForegroundTaskService.launchApp();

          if (payload.startsWith('call_')) {
            // ── Incoming CALL accepted ──
            isHandlingAcceptedCall = true;
            isHandlingAcceptedChat = false;

            // MUTEX: Auto-terminate any active Chat before accepting Call
            if (Get.isRegistered<ChatController>()) {
              try {
                final chatCtrl = Get.find<ChatController>();
                if (chatCtrl.sessionId != null || chatCtrl.status.value == ChatStatus.ongoing) {
                  debugPrint('CallKit Accept: Active chat detected. Cleaning up...');
                  chatCtrl.cleanUp();
                  FloatingChatBubble.dismiss(stopForegroundService: true);
                }
              } catch (_) {}
            }

            if (!Get.isRegistered<CallController>()) {
              debugPrint('CallKit: Forcing InitialBindings for CallController...');
              InitialBindings().dependencies();
            }
            if (!Get.isRegistered<CallController>()) {
              debugPrint('CallKit: ERROR - CallController still not registered!');
              break;
            }
            final ctrl = Get.find<CallController>();
            
            final sIdStr = payload.replaceFirst('call_', '');
            final sId = int.tryParse(sIdStr);
            if (sId != null) {
              ctrl.sessionId = sId;
              ctrl.webrtcService.activeSessionId = sId;
              ctrl.isAcceptedLocally = true;
              ctrl.isCallScreenVisible = true;
              ctrl.status.value = CallStatus.ongoing;
              ctrl.session.startCallTimer();
              pendingAcceptedSessionId = sId;
              lastAcceptedSessionId = sId.toString();
              startedAcceptSessionId = sId.toString();
            }
            ctrl.consumerName = cleanName;
            pendingAcceptedCallerName = cleanName;

            final String? offerFromExtra = event.callKitParams.extra?['offer'] as String?;
            if (offerFromExtra != null && offerFromExtra.isNotEmpty && (ctrl.incomingOfferSdp == null || ctrl.incomingOfferSdp!.isEmpty)) {
              ctrl.incomingOfferSdp = offerFromExtra;
            }

            // Stop any in-app ringtone immediately (queued synchronously before background accept steps)
            final stopRingFuture = SoundVibrationService().stopRingtone();

            // Direct instant navigation to CallScreen!
            _navigateDirectlyToCallScreen(ctrl);

            // Execute accept call logic in strict order:
            // 1. Wait for ringtone player + vibration to stop & release audio focus
            // 2. End CallKit Telecom notification and wait 150ms for OS audio focus handoff
            // 3. Accept WebRTC call (which starts microphone FGS BEFORE getUserMedia)
            Future(() async {
              try {
                await stopRingFuture;
                if (sessionId != null) {
                  await CallkitService.endCall(sessionId);
                  await Future.delayed(const Duration(milliseconds: 150));
                }
                String finalOfferSdp = (ctrl.incomingOfferSdp != null && ctrl.incomingOfferSdp!.contains('v='))
                    ? ctrl.incomingOfferSdp!
                    : '';
                if (finalOfferSdp.isEmpty || !finalOfferSdp.contains('v=')) {
                  debugPrint('CallKit: incomingOfferSdp is empty or invalid. Fetching from current session...');
                  final fetchedSdp = await ctrl.fetchOfferSdpFromCurrentSession();
                  if (fetchedSdp != null && fetchedSdp.contains('v=')) {
                    finalOfferSdp = fetchedSdp;
                  }
                }

                bool success = false;
                if (finalOfferSdp.isNotEmpty) {
                  debugPrint('CallKit: Calling ctrl.acceptCall(offerSdp)...');
                  success = await ctrl.acceptCall(finalOfferSdp);
                } else {
                  debugPrint('CallKit: Calling ctrl.acceptCallDirect()...');
                  success = await ctrl.acceptCallDirect();
                }
                debugPrint('CallKit: Accept result success = $success');
                AudioDebugLogger.instance.logAsync(
                  'CallKit',
                  'accept_result',
                  extra: {'sessionId': sId, 'success': success, 'hasSdp': finalOfferSdp.isNotEmpty},
                );

                if (!success) {
                  resetAcceptedFlags();
                  if ((ctrl.isCallScreenVisible ||
                          Get.currentRoute == AppRoutes.callScreen ||
                          Get.currentRoute.toLowerCase().contains('call')) &&
                      ctrl.status.value != CallStatus.ongoing) {
                    if (Get.key.currentState?.canPop() ?? false) {
                      Get.back();
                    } else {
                      Get.offAllNamed(RouteHelper.getDashboardRoute());
                    }
                  }
                }
              } catch (e) {
                debugPrint('CallKit: Exception during acceptCall: $e');
                resetAcceptedFlags();
                if ((ctrl.isCallScreenVisible ||
                        Get.currentRoute == AppRoutes.callScreen ||
                        Get.currentRoute.toLowerCase().contains('call')) &&
                    ctrl.status.value != CallStatus.ongoing) {
                  if (Get.key.currentState?.canPop() ?? false) {
                    Get.back();
                  } else {
                    Get.offAllNamed(RouteHelper.getDashboardRoute());
                  }
                }
              }
            });
          } else if (payload.startsWith('chat_')) {
            // ── Incoming CHAT accepted ──
            debugPrint('CallKit: Entered chat_ block');
            isHandlingAcceptedChat = true;
            isHandlingAcceptedCall = false;

            // MUTEX: Auto-terminate any active Call before accepting Chat
            if (Get.isRegistered<CallController>()) {
              try {
                final callCtrl = Get.find<CallController>();
                if (callCtrl.sessionId != null ||
                    callCtrl.status.value == CallStatus.ongoing ||
                    callCtrl.status.value == CallStatus.ringing) {
                  debugPrint('CallKit Accept: Active call detected. Cleaning up...');
                  callCtrl.cleanUp();
                  FloatingCallBubble.dismiss(stopForegroundService: true);
                }
              } catch (_) {}
            }

            final sIdStr = payload.replaceFirst('chat_', '');
            final sId = int.tryParse(sIdStr);
            if (sId == null) {
              debugPrint('CallKit: ERROR - Failed to parse sId from $sIdStr');
              break;
            }
            pendingAcceptedSessionId = sId;
            pendingAcceptedCallerName = cleanName;
            lastAcceptedSessionId = sId.toString();

            // Stop ringtone immediately
            SoundVibrationService().stopRingtone();
            if (sessionId != null) {
              FlutterCallkitIncoming.endCall(sessionId);
            }

            final fallbackAcceptedAt = DateTime.now();
            final String finalStartedAtStr = fallbackAcceptedAt.toUtc().toIso8601String();

            // Direct instant navigation to ChatScreen!
            _navigateDirectlyToChatScreen(sId, cleanName, finalStartedAtStr);

            // Execute accept API and foreground notification in background
            Future(() async {
              try {
                if (!Get.isRegistered<ApiClient>()) {
                  InitialBindings().dependencies();
                }
                if (Get.isRegistered<ApiClient>()) {
                  await Get.find<ApiClient>().post(
                    AppUrls.acceptChatSession(sId),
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
                debugPrint('CallKit: Error calling acceptChatSession API: $e');
              }
            });
          }
          break;

        // ──────────────────────────────────────────────────────────────
        // DECLINE
        // ──────────────────────────────────────────────────────────────
        case CallEventActionCallDecline():
          debugPrint('CallKit: DECLINED');
          AudioDebugLogger.instance.logAsync(
            'CallKit',
            'CallEventActionCallDecline',
            extra: {'sessionId': event.callKitParams.id},
          );
          resetAcceptedFlags();
          String? payload = event.callKitParams.extra?['payload'] as String?;
          final callerName = event.callKitParams.nameCaller;
          final sessionId = event.callKitParams.id;
          final handleStr = event.callKitParams.handle;

          // Reconstruct payload if lost during cold boot (Android CallKit issue)
          if (payload == null && sessionId != null) {
            if (handleStr == 'Chat Request' ||
                (callerName != null && callerName.contains('Chat Req'))) {
              payload = 'chat_$sessionId';
            } else {
              payload = 'call_$sessionId';
            }
            debugPrint('CallKit: Reconstructed payload in DECLINE -> $payload');
          }

          if (_isEndingAllCalls ||
              (sessionId != null && _programmaticallyEndedCalls.contains(sessionId)) ||
              (payload != null && _programmaticallyEndedCalls.contains(payload))) {
            debugPrint('CallKit: Ignoring DECLINE because call was ended programmatically ($sessionId / $payload)');
            break;
          }

          if (payload == null) {
            debugPrint('CallKit: DECLINE ERROR - Payload is null');
            break;
          }

          // Ensure ApiClient is registered if app was killed
          int apiRetries = 0;
          while (!Get.isRegistered<ApiClient>() && apiRetries < 10) {
            await Future.delayed(const Duration(milliseconds: 100));
            apiRetries++;
          }
          if (!Get.isRegistered<ApiClient>()) {
            debugPrint('CallKit: DECLINE - Forcing InitialBindings registration...');
            InitialBindings().dependencies();
          }

          if (payload.startsWith('call_')) {
            // ── Reject incoming call — calls POST /call/{id}/reject ──
            int retries = 0;
            while (!Get.isRegistered<CallController>() && retries < 10) {
              await Future.delayed(const Duration(milliseconds: 100));
              retries++;
            }
            final sIdStr = payload.replaceFirst('call_', '');
            final sId = int.tryParse(sIdStr);

            if (Get.isRegistered<CallController>()) {
              final ctrl = Get.find<CallController>();
              if (sId != null) {
                ctrl.sessionId = sId;
              }
              ctrl.rejectCall();
            } else if (sId != null) {
               // Fallback: call reject API directly
               try {
                 if (Get.isRegistered<ApiClient>()) {
                   await Get.find<ApiClient>().post(
                     AppUrls.rejectCall(sId),
                     handleError: false,
                     showErrorScreen: false,
                   );
                   debugPrint('CallKit: Call reject API called directly for session $sId');
                 }
               } catch (e) {
                 debugPrint('CallKit: Error rejecting call directly: $e');
               }
            }
          } else if (payload.startsWith('chat_')) {
            // ── Reject chat request — use sessionId from payload directly ──
            final chatSessionId = int.tryParse(
              payload.replaceFirst('chat_', ''),
            );
            debugPrint('CallKit: Rejecting chat session $chatSessionId');

            // Stop ringtone immediately
            SoundVibrationService().stopRingtone();
            FloatingChatBubble.dismiss();

            if (chatSessionId != null) {
              // Try via controller first (sets status, cleans up UI)
              if (Get.isRegistered<ChatController>() &&
                  Get.find<ChatController>().sessionId != null) {
                Get.find<ChatController>().rejectChatSession();
              } else {
                // Fallback: call reject API directly using payload sessionId
                try {
                  if (Get.isRegistered<ApiClient>()) {
                    await Get.find<ApiClient>().post(
                      AppUrls.rejectChatSession(chatSessionId),
                      handleError: false,
                      showErrorScreen: false,
                    );
                    debugPrint(
                      'CallKit: Chat reject API called for session $chatSessionId',
                    );
                  }
                } catch (e) {
                  debugPrint('CallKit: Error rejecting chat: $e');
                }
              }
            }
          }
          break;

        case CallEventActionCallEnded():
          debugPrint('CallKit: Call Ended');
          final endedId = event.callKitParams.id;
          AudioDebugLogger.instance.logAsync(
            'CallKit',
            'CallEventActionCallEnded',
            extra: {'sessionId': endedId},
          );
          final activeCtrl = Get.isRegistered<CallController>() ? Get.find<CallController>() : null;
          if (activeCtrl != null &&
              activeCtrl.sessionId != null &&
              endedId.isNotEmpty &&
              endedId != activeCtrl.sessionId.toString()) {
            debugPrint('CallKit: Ignoring CallEnded for stale session $endedId (active=${activeCtrl.sessionId})');
            break;
          }
          if (isHandlingAcceptedCall || (activeCtrl != null && activeCtrl.status.value == CallStatus.ongoing)) {
            debugPrint('CallKit: Call is currently ongoing in app. Ignoring CallKit CallEnded event.');
            break;
          }
          resetAcceptedFlags();
          break;

        case CallEventActionCallTimeout():
          debugPrint('CallKit: Call Timeout');
          final timeoutId = event.id;
          final activeCtrl = Get.isRegistered<CallController>() ? Get.find<CallController>() : null;
          if (activeCtrl != null &&
              activeCtrl.sessionId != null &&
              timeoutId.isNotEmpty &&
              timeoutId != activeCtrl.sessionId.toString()) {
            debugPrint('CallKit: Ignoring timeout for stale session $timeoutId (active=${activeCtrl.sessionId})');
            break;
          }
          if (isHandlingAcceptedCall || (activeCtrl != null && activeCtrl.status.value == CallStatus.ongoing)) {
            debugPrint('CallKit: Call is currently ongoing in app. Ignoring CallKit CallTimeout event.');
            break;
          }
          resetAcceptedFlags();
          if (activeCtrl != null) {
            activeCtrl.cleanUp();
          }
          break;

        case CallEventActionDidUpdateDevicePushTokenVoip():
          if (Platform.isIOS) {
            unawaited(syncVoipToken());
          }
          break;

        default:
          break;
      }
    });
  }

  /// Phase 5C: Upload the iOS PushKit VoIP token to the backend (no-op on Android).
  static Future<void> syncVoipToken() async {
    if (!Platform.isIOS) return;
    try {
      final voipToken = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
      if (voipToken == null || voipToken.trim().isEmpty) return;
      if (!Get.isRegistered<ApiClient>()) return;
      await Get.find<ApiClient>().post(
        AppUrls.registerVoipToken,
        data: {
          'voip_token': voipToken.trim(),
          'apns_env': kReleaseMode ? 'production' : 'sandbox',
        },
        handleError: false,
        showErrorScreen: false,
      );
      debugPrint('CallKit: Synced iOS PushKit VoIP token');
    } catch (e) {
      debugPrint('CallKit: Failed to sync iOS VoIP token: $e');
    }
  }

  static Future<void> showCallkitNotification({
    required String sessionId,
    required String callerName,
    required String avatar,
    required String type, // 'call' or 'chat'
    String? offerSdp,
  }) async {
    if (lastAcceptedSessionId == sessionId) {
      debugPrint('CallKit: Ignoring incoming call for already accepted session $sessionId');
      return;
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    _recentCallkitSessions.removeWhere((_, time) => now - time > 30000);
    if (_recentCallkitSessions.containsKey(sessionId)) {
      final int lastTime = _recentCallkitSessions[sessionId]!;
      if (now - lastTime < 15000) {
        debugPrint('CallKit: Dropping duplicate incoming notification for session $sessionId within 15s');
        return;
      }
    }
    _recentCallkitSessions[sessionId] = now;
    final String notifTitle = type == 'call' ? 'Incoming Call' : 'Chat Request';
    final String nameCallerParam = callerName;
    final String payloadStr = '${type}_$sessionId';
    final String safeAvatar =
        (avatar.isNotEmpty && avatar != 'null')
            ? avatar
            : 'assets/images/app_logo.png';

    CallKitParams callKitParams = CallKitParams(
      id: sessionId,
      nameCaller: nameCallerParam,
      appName: AppConstants.appName,
      avatar: safeAvatar,
      handle: notifTitle,
      type: 0,
      duration: 45000,
      extra: <String, dynamic>{
        'type': type,
        'payload': payloadStr,
        'sessionId': sessionId,
        if (offerSdp != null && offerSdp.isNotEmpty) 'offer': offerSdp,
      },
      headers: <String, dynamic>{'apiKey': 'Abc@123!', 'platform': 'flutter'},
      callingNotification: const NotificationParams(showNotification: false),
      android: const AndroidParams(
        isCustomNotification: true,
        isShowLogo: false,
        isShowFullLockedScreen: true,

        ringtonePath: 'system_ringtone_default',
        backgroundColor: '#0A0A0A',
        backgroundUrl: 'assets/images/background.png',
        actionColor: '#4CAF50',
        textColor: '#FFFFFF',
        textAccept: 'Accept',
        textDecline: 'Decline',
      ),
    );
    await FlutterCallkitIncoming.showCallkitIncoming(callKitParams);
    AudioDebugLogger.instance.logAsync(
      'CallKit',
      'showCallkitIncoming',
      extra: {'sessionId': sessionId, 'type': type},
    );
  }

  static Future<void> showIncomingCall(CallKitParams params) async {
    await FlutterCallkitIncoming.showCallkitIncoming(params);
  }

  static final Set<String> _programmaticallyEndedCalls = {};
  static bool _isEndingAllCalls = false;

  static Future<void> endCall(String sessionId) async {
    if (_programmaticallyEndedCalls.contains(sessionId)) {
      return;
    }
    _programmaticallyEndedCalls.add(sessionId);
    _programmaticallyEndedCalls.add('call_$sessionId');
    _programmaticallyEndedCalls.add('chat_$sessionId');
    try {
      await FlutterCallkitIncoming.hideCallkitIncoming(CallKitParams(id: sessionId));
    } catch (_) {}
    await FlutterCallkitIncoming.endCall(sessionId);
    AudioDebugLogger.instance.logAsync(
      'CallKit',
      'endCall',
      extra: {'sessionId': sessionId},
    );
    Future.delayed(const Duration(milliseconds: 2500), () {
      _programmaticallyEndedCalls.remove(sessionId);
      _programmaticallyEndedCalls.remove('call_$sessionId');
      _programmaticallyEndedCalls.remove('chat_$sessionId');
    });
  }

  static Future<void> endAllCalls() async {
    _isEndingAllCalls = true;
    await FlutterCallkitIncoming.endAllCalls();
    Future.delayed(const Duration(milliseconds: 2500), () {
      _isEndingAllCalls = false;
      _programmaticallyEndedCalls.clear();
    });
  }
}

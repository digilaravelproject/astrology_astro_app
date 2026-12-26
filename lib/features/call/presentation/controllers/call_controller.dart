import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/enums/session_status_enums.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/services/webrtc/call_transport.dart';
import 'package:astro_astrologer/core/services/webrtc/livekit_call_transport.dart';
import 'package:astro_astrologer/core/services/webrtc/telecom_call_bridge.dart';
import 'package:astro_astrologer/core/services/webrtc/webrtc_service.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart';
import 'call_session_controller.dart';
import 'call_webrtc_controller.dart';

class CallController extends GetxController {
  final CallSessionController session;
  final CallWebRTCController webrtc;
  final WebRTCService webrtcService = WebRTCService();
  late final CallTransport p2pTransport = P2PCallTransport(webrtcService);
  LiveKitCallTransport? liveKitTransport;
  CallTransportKind activeTransportKind = CallTransportKind.p2p;

  CallTransport get activeTransport =>
      activeTransportKind == CallTransportKind.livekit && liveKitTransport != null
          ? liveKitTransport!
          : p2pTransport;

  Future<bool> maybeActivateLiveKitTransport({
    required int sessionId,
    required Map<String, dynamic> responseData,
  }) async {
    final livekit = responseData['livekit'];
    final wsUrl = livekit is Map ? livekit['ws_url']?.toString() : null;
    final token = livekit is Map ? livekit['token']?.toString() : null;
    final kind = selectCallTransport(
      serverTransport: responseData['transport']?.toString(),
      clientSupportsLiveKit: AppConstants.supportsLiveKitCalls,
      liveKitUrl: wsUrl,
      liveKitToken: token,
    );
    if (kind != CallTransportKind.livekit) {
      activeTransportKind = CallTransportKind.p2p;
      return false;
    }
    try {
      liveKitTransport ??= LiveKitCallTransport();
      await liveKitTransport!.connect(
        sessionId: sessionId,
        wsUrl: wsUrl!,
        token: token!,
        initialSpeakerOn: isSpeakerOn.value,
      );
      activeTransportKind = CallTransportKind.livekit;
      return true;
    } catch (e) {
      AudioDebugLogger.instance.logAsync(
        'LiveKitCall',
        'activate_fallback_p2p',
        extra: {'sessionId': sessionId, 'error': e.toString()},
      );
      activeTransportKind = CallTransportKind.p2p;
      return false;
    }
  }

  CallController({required this.session, required this.webrtc});

  @override
  void onInit() {
    super.onInit();
    session.attachReconnectListeners(this);
  }

  // Delegate State
  Rx<CallStatus> get status => session.status;
  RxInt get durationSeconds => session.durationSeconds;
  
  bool get isCallScreenVisible => session.isCallScreenVisible;
  set isCallScreenVisible(bool val) => session.isCallScreenVisible = val;

  bool get isAcceptedLocally => session.isAcceptedLocally;
  set isAcceptedLocally(bool val) => session.isAcceptedLocally = val;

  int? get sessionId => session.sessionId;
  set sessionId(int? val) => session.sessionId = val;
  
  String? get consumerName => session.consumerName;
  set consumerName(String? val) => session.consumerName = val;
  
  String? get consumerImage => session.consumerImage;
  set consumerImage(String? val) => session.consumerImage = val;

  int? get consumerId => session.consumerId;
  set consumerId(int? val) => session.consumerId = val;

  String? get incomingOfferSdp => session.incomingOfferSdp;
  set incomingOfferSdp(String? val) => session.incomingOfferSdp = val;
  bool get isPackageCall => session.isPackageCall;
  bool get isChatAlsoActive => session.isChatAlsoActive;
  int? get subSessionId => session.subSessionId;
  
  RxInt get currentPingMs => webrtcService.currentPingMs;
  RxBool get isMicSilencedBySystem => webrtcService.isMicSilencedBySystem;
  RxBool get isRemoteMuted => session.isRemoteMuted;
  RxBool get isReconnecting => session.isReconnecting;
  RxBool isMuted = false.obs;
  RxBool isSpeakerOn = false.obs;

  bool get isEndingCall => webrtc.isEndingCall;
  int get packageMasterSeconds => WebSocketService.packageRemainingSeconds.value;

  void toggleMute() {
    isMuted.value = !isMuted.value;
    unawaited(activeTransport.toggleMute(isMuted.value));
    unawaited(_reportCallMediaStatus(isMuted.value));
  }

  Future<void> _reportCallMediaStatus(bool muted) async {
    final sid = sessionId;
    if (sid == null || sid <= 0) return;
    try {
      String? socketId;
      if (Get.isRegistered<WebSocketService>()) {
        socketId = Get.find<WebSocketService>().getSocketId();
      }
      final apiClient = Get.find<ApiClient>();
      await apiClient.post(
        AppUrls.callMediaStatus(sid),
        data: {'is_muted': muted},
        options:
            socketId != null && socketId.isNotEmpty
                ? Options(headers: {'X-Socket-ID': socketId})
                : null,
        handleError: false,
        showErrorScreen: false,
        showInternetScreen: false,
      );
    } catch (e) {
      debugPrint('[CallController] Failed to report media status: $e');
    }
  }

  void toggleSpeaker() {
    final s = status.value;
    final hasActiveCall = sessionId != null ||
        webrtcService.hasActiveResources ||
        (s != CallStatus.idle &&
            s != CallStatus.completed &&
            s != CallStatus.cancelled &&
            s != CallStatus.rejected &&
            s != CallStatus.missed &&
            s != CallStatus.failed);
    if (!hasActiveCall) {
      AudioDebugLogger.instance.logAsync(
        'CallController',
        'toggleSpeaker_ignored_idle',
        extra: {'status': s.name},
      );
      return;
    }
    isSpeakerOn.value = !isSpeakerOn.value;
    if (TelecomCallBridge.hasActiveTelecomCall) {
      TelecomCallBridge.setSpeaker(isSpeakerOn.value).then((ok) {
        if (!ok) webrtcService.toggleSpeaker(isSpeakerOn.value, force: true);
      });
    } else {
      webrtcService.toggleSpeaker(isSpeakerOn.value, force: true);
    }
  }

  // Delegate Methods
  Future<bool> acceptCall(String offerSdp) => webrtc.acceptCall(offerSdp);
  Future<bool> acceptCallDirect({bool skipFetch = false}) =>
      webrtc.acceptCallDirect(skipFetch: skipFetch);
  Future<void> rejectCall() => webrtc.rejectCall();
  Future<void> cancelCall() => webrtc.cancelCall();
  Future<void> endCall() => webrtc.endCall();
  
  Future<void> terminateChannelOnly() => webrtc.terminateChannelOnly();
  Future<void> terminateEntireSession() => webrtc.terminateEntireSession();

  Future<bool> checkPendingCall() => webrtc.checkPendingCall();
  Future<String?> fetchOfferSdpFromCurrentSession() => webrtc.fetchOfferSdpFromCurrentSession();
  Future<void> checkCurrentActiveCallSession() => webrtc.checkCurrentActiveCallSession();

  void minimizeToBubble(BuildContext context, String name, String image, {bool shouldPop = true}) {
    session.minimizeToBubble(context, name, image, shouldPop: shouldPop);
  }

  void cleanUp() => session.cleanUp();
}

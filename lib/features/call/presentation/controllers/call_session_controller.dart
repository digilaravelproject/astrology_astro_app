import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_state.dart';
import 'package:astro_astrologer/core/services/foreground_task_service.dart';
import 'package:astro_astrologer/core/services/callkit_service.dart';
import 'package:astro_astrologer/core/services/sound_vibration_service.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'package:astro_astrologer/core/utils/call_time_utils.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/enums/session_status_enums.dart';
import 'package:astro_astrologer/core/services/storage/token_manger.dart';
import 'package:astro_astrologer/features/call/presentation/widgets/floating_call_bubble.dart';
import 'package:astro_astrologer/features/call/presentation/pages/call_screen.dart';
import 'package:astro_astrologer/core/services/local_notification_service.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'call_controller.dart';
import 'package:astro_astrologer/routes/app_routes.dart';
import 'package:astro_astrologer/routes/route_helper.dart';
import 'package:astro_astrologer/core/services/storage/shared_prefs.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:astro_astrologer/core/services/webrtc/call_transport.dart';
import 'package:astro_astrologer/core/services/webrtc/telecom_call_bridge.dart';

class CallSessionController extends GetxController with WidgetsBindingObserver {
  final Rx<CallStatus> status = CallStatus.idle.obs;
  final RxInt durationSeconds = 0.obs;
  final RxBool isRemoteMuted = false.obs;
  final RxBool isReconnecting = false.obs;
  DateTime? callStartedAt;
  static const Duration _reconnectGraceDuration = Duration(seconds: 45);
  Timer? _reconnectGraceTimer;
  int? _subscribedCallChannelSessionId;

  bool isMuted = false;
  bool isSpeakerOn = false;
  bool isCallScreenVisible = false;
  bool isAcceptedLocally = false;
  bool isPackageCall = false;
  bool isLiveCall = false;
  int? subSessionId;
  bool isChatAlsoActive = false;
  int? activeChatSessionId;

  int? sessionId;
  int? consumerId;
  String? consumerName;
  String? consumerImage;
  String? incomingOfferSdp;

  Timer? callTimer;
  Timer? ringingTimer;
  bool isSummaryShown = false;
  bool _isCleaningUp = false;
  bool _isLiveCallDialogOpen = false;
  int? _lastHandledIncomingSessionId;
  Future<void>? activeCleanupFuture;
  int _cleanupGen = 0;
  int? _lastEndedSessionId;

  StreamSubscription? _initiatedSubscription;
  StreamSubscription? _dismissedSubscription;
  StreamSubscription? _iceSubscription;
  StreamSubscription? _sdpSubscription;
  StreamSubscription? _mediaStatusSubscription;
  StreamSubscription? _endedSubscription;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  late final void Function(dynamic) _fgsTaskDataCallback;

  CallController get _orchestrator => Get.find<CallController>();

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    setupWebSocketListeners();
    ever(status, (CallStatus st) {
      if (st != CallStatus.ringing) {
        _dismissLiveCallDialog();
      }
    });
    _fgsTaskDataCallback = (data) {
      if (data is Map && data['action'] == 'tap') {
        if (sessionId != null &&
            !isCallScreenVisible &&
            Get.currentRoute != AppRoutes.callScreen &&
            (status.value == CallStatus.ongoing ||
                status.value == CallStatus.dialing ||
                status.value == CallStatus.waiting)) {
          FloatingCallBubble.dismiss(stopForegroundService: false);
          Get.toNamed(AppRoutes.callScreen);
        }
      }
    };
    ForegroundTaskService.listenTaskData(_fgsTaskDataCallback);
  }

  void setupWebSocketListeners() {
    _initiatedSubscription = WebSocketService.callInitiatedEvent.stream.listen((
      data,
    ) {
      if (status.value == CallStatus.idle) {
        final session = data['session'];
        final callerData = data['callerData'];
        if (session != null && callerData != null) {
          final int incomingSessionId =
              int.tryParse(session['id']?.toString() ?? '') ?? 0;
          if (incomingSessionId > 0 &&
              (incomingSessionId == _lastHandledIncomingSessionId ||
                  LocalNotificationService.isSessionCancelled(
                    incomingSessionId.toString(),
                  ))) {
            debugPrint(
              '[CallSessionController] Incoming call $incomingSessionId already handled or cancelled. Skipping.',
            );
            return;
          }
          if (incomingSessionId > 0) {
            _lastHandledIncomingSessionId = incomingSessionId;
          }
          sessionId = incomingSessionId;
          consumerId = int.tryParse(callerData['id']?.toString() ?? '') ?? 0;
          consumerName = callerData['name']?.toString() ?? 'User';
          consumerImage = callerData['profile_photo']?.toString();
          isPackageCall =
              session['is_package'] == true ||
              int.tryParse(session['sub_session_id']?.toString() ?? '') != null;
          isLiveCall = session['session_type'] == 'live';
          subSessionId = int.tryParse(
            session['sub_session_id']?.toString() ?? '',
          );
          final offerSdp = callerData['offer']?.toString();
          if (offerSdp != null) {
            handleIncomingCall(offerSdp, isLiveCall: isLiveCall);
          }
        }
      }
    });

    _dismissedSubscription = WebSocketService.callDismissedData.listen((data) {
      if (data.isNotEmpty) {
        final session = data['session'];
        if (session != null) {
          final incomingId = int.tryParse(session['id']?.toString() ?? '');
          if (incomingId != null && incomingId > 0) {
            LocalNotificationService.markSessionCancelled(
              incomingId.toString(),
            );
            CallkitService.endCall(incomingId.toString());
          }
          if (sessionId != null && sessionId! > 0 && incomingId == sessionId) {
            final reason = data['reason']?.toString() ?? 'dismissed';
            handleCallDismissed(reason, expectedSessionId: incomingId);
          }
        }
      }
    });

    _iceSubscription = WebSocketService.iceCandidateData.listen((data) {
      if (data.isNotEmpty) {
        final session = data['session'];
        if (session != null) {
          final incomingId = int.tryParse(session['id']?.toString() ?? '');
          if (incomingId == sessionId) {
            final candidate = data['candidate']?.toString();
            final receiverId = data['receiverId'] ?? data['receiver_id'];
            if (candidate != null &&
                (receiverId == null ||
                    receiverId == WebSocketService.currentUserId)) {
              _orchestrator.webrtcService.addRemoteCandidate(candidate);
            }
          }
        }
      }
    });

    _sdpSubscription = WebSocketState.sdpUpdateData.listen((data) async {
      if (data.isNotEmpty) {
        final senderId = int.tryParse(
          (data['senderId'] ?? data['sender_id'])?.toString() ?? '',
        );
        if (senderId != null &&
            WebSocketState.currentUserId != null &&
            senderId == WebSocketState.currentUserId) {
          return;
        }
        final session = data['session'];
        final incomingId = int.tryParse(
          session?['id']?.toString() ?? data['session_id']?.toString() ?? '',
        );
        if (incomingId != null && incomingId == sessionId) {
          final sdp = data['sdp']?.toString();
          final type = data['type']?.toString();
          if (sdp != null && sdp.isNotEmpty && type != null) {
            Logger.d(
              'CallSessionController: Received WebRtcSdpUpdated type=$type for session $incomingId',
            );
            if (type == 'offer') {
              final answer = await _orchestrator.webrtcService
                  .handleIncomingOfferAndCreateAnswer(incomingId, sdp);
              if (answer != null) {
                final apiClient = Get.find<ApiClient>();
                final resp = await apiClient.post(
                  AppUrls.updateSdp(incomingId),
                  data: {'sdp': answer.sdp, 'type': 'answer'},
                  handleError: false,
                  showErrorScreen: false,
                );
                if (!resp.isSuccess) {
                  Logger.w(
                    'CallSessionController: updateSdp answer failed for session $incomingId -> ${resp.message}',
                  );
                } else {
                  Logger.d(
                    'CallSessionController: Dispatched renegotiation answer.',
                  );
                }
              }
            } else if (type == 'answer') {
              await _orchestrator.webrtcService.setRemoteAnswer(sdp);
              Logger.d(
                'CallSessionController: Processed renegotiation answer.',
              );
            }
          }
        }
      }
    });

    _mediaStatusSubscription = WebSocketState.callMediaStatusData.listen((data) {
      if (data.isEmpty) return;
      final incomingId = int.tryParse(data['session_id']?.toString() ?? '');
      if (incomingId == null || sessionId == null || incomingId != sessionId) {
        return;
      }
      final role = data['role']?.toString().toLowerCase();
      // Astrologer is 'provider'; ignore self-echoes even if X-Socket-ID was absent.
      if (role == 'provider') return;
      final rawMuted = data['is_muted'];
      if (rawMuted is bool) {
        isRemoteMuted.value = rawMuted;
      } else if (rawMuted != null) {
        isRemoteMuted.value = rawMuted.toString().toLowerCase() == 'true' ||
            rawMuted.toString() == '1';
      }
    });

    _endedSubscription = WebSocketService.callEndedData.listen((data) {
      if (data.isNotEmpty) {
        final session = data['session'];
        if (session != null) {
          final incomingId = int.tryParse(session['id']?.toString() ?? '');
          if (incomingId != null &&
              (sessionId == null || incomingId == sessionId)) {
            handleCallEnded(data);
          }
        }
      }
    });
  }

  void handleIncomingCall(String offerSdp, {bool isLiveCall = false}) {
    if (status.value == CallStatus.ongoing) {
      debugPrint('[CallSessionController] Ignoring incoming call while another call is ongoing.');
      return;
    }
    incomingOfferSdp = offerSdp;
    isSummaryShown = false;
    status.value = CallStatus.ringing;
    startRingtone(isIncoming: true);
    startRingingTimeout();

    if (isLiveCall) {
      _showLiveCallIncomingDialog();
      return;
    }

    final String name =
        (consumerName != null && consumerName!.isNotEmpty)
            ? consumerName!
            : 'User';
    final String userAvatar =
        (consumerImage != null &&
                consumerImage!.isNotEmpty &&
                consumerImage != 'null')
            ? consumerImage!
            : 'assets/images/app_logo.png';

    if (CallkitService.lastAcceptedSessionId == sessionId?.toString()) {
      return;
    }

    CallkitService.showCallkitNotification(
      sessionId: sessionId.toString(),
      callerName: name,
      avatar: userAvatar,
      type: 'call',
      offerSdp: offerSdp,
    );
    unawaited(
      TelecomCallBridge.startCall(
        sessionId: sessionId.toString(),
        displayName: name,
        isIncoming: true,
      ),
    );
  }

  void _dismissLiveCallDialog() {
    if (_isLiveCallDialogOpen && (Get.isDialogOpen ?? false)) {
      _isLiveCallDialogOpen = false;
      try {
        Get.back();
      } catch (_) {}
    } else {
      _isLiveCallDialogOpen = false;
    }
  }

  void _showLiveCallIncomingDialog() {
    if (_isLiveCallDialogOpen ||
        (Get.isDialogOpen ?? false) ||
        status.value != CallStatus.ringing) {
      return;
    }
    _isLiveCallDialogOpen = true;
    Get.dialog(
      Align(
        alignment: Alignment.topCenter,
        child: Container(
          margin: const EdgeInsets.only(top: 50, left: 16, right: 16),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.9),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.green, width: 1.5),
            boxShadow: [
              BoxShadow(
                color: Colors.green.withOpacity(0.2),
                blurRadius: 10,
                spreadRadius: 2,
              ),
            ],
          ),
          child: Material(
            color: Colors.transparent,
            child: Row(
              children: [
                CircleAvatar(
                  radius: 20,
                  backgroundColor: Colors.pink.shade900,
                  backgroundImage:
                      consumerImage != null &&
                              consumerImage!.isNotEmpty &&
                              consumerImage != 'null'
                          ? NetworkImage(
                            consumerImage!.startsWith('http')
                                ? consumerImage!
                                : '${AppUrls.baseImageUrl}$consumerImage',
                          )
                          : null,
                  child:
                      consumerImage == null ||
                              consumerImage!.isEmpty ||
                              consumerImage == 'null'
                          ? const Icon(Icons.person, color: Colors.white)
                          : null,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'Incoming Live Call',
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${consumerName ?? 'User'} is calling you...',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                GestureDetector(
                  onTap: () {
                    _dismissLiveCallDialog();
                    _orchestrator.rejectCall();
                  },
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: const BoxDecoration(
                      color: Colors.red,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.call_end,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                GestureDetector(
                  onTap: () async {
                    _dismissLiveCallDialog();
                    String sdp = incomingOfferSdp ?? '';
                    if (sdp.isEmpty && sessionId != null) {
                      sdp =
                          await _orchestrator
                              .fetchOfferSdpFromCurrentSession() ??
                          '';
                    }
                    await _orchestrator.acceptCall(sdp);
                  },
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: const BoxDecoration(
                      color: Colors.green,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.call,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      barrierDismissible: false,
    ).whenComplete(() {
      _isLiveCallDialogOpen = false;
    });
  }

  void handleCallDismissed(String reason, {int? expectedSessionId}) {
    final activeSid = sessionId;
    if (expectedSessionId != null &&
        expectedSessionId > 0 &&
        activeSid != null &&
        activeSid > 0 &&
        expectedSessionId != activeSid) {
      Logger.d(
        'CallSessionController: Ignoring stale dismissal for session $expectedSessionId (active=$activeSid)',
      );
      return;
    }
    if (activeSid == null &&
        status.value == CallStatus.idle &&
        !_orchestrator.webrtcService.hasActiveResources) {
      return;
    }
    status.value = CallStatus.values.firstWhere(
      (e) => e.name == reason,
      orElse: () => CallStatus.cancelled,
    );
    final sid = activeSid ?? expectedSessionId;
    final wasVisible = isCallScreenVisible;
    cleanUp(markSessionEnded: true);
    if (wasVisible ||
        Get.currentRoute == '/CallScreen' ||
        Get.currentRoute == '/call-screen' ||
        Get.currentRoute == AppRoutes.callScreen) {
      if (Get.isDialogOpen ?? false) Get.back();
      if (Get.key.currentState?.canPop() ?? false) {
        Get.back();
      } else {
        Get.offAllNamed(RouteHelper.getDashboardRoute());
      }
    }
    if (sid != null && sid > 0) {
      SharedPrefs.setBool('session_ended_$sid', true);
    }
  }

  void handleCallEnded(Map<String, dynamic> data) {
    final session = data['session'];
    final int? incomingId =
        int.tryParse(session?['id']?.toString() ?? '') ??
        int.tryParse(data['session_id']?.toString() ?? '') ??
        int.tryParse(data['id']?.toString() ?? '');
    if (incomingId != null &&
        incomingId > 0 &&
        sessionId != null &&
        sessionId! > 0 &&
        incomingId != sessionId) {
      Logger.d(
        'CallSessionController: Ignoring stale call_ended for session $incomingId (active=$sessionId)',
      );
      return;
    }
    final int sId = incomingId ?? sessionId ?? 0;
    if (isSummaryShown) return;
    if (sId > 0 && _lastEndedSessionId == sId) return;
    if (status.value == CallStatus.idle && sessionId == null && !_orchestrator.webrtcService.hasActiveResources) {
      return;
    }
    if (sId > 0) {
      _lastEndedSessionId = sId;
    }
    isSummaryShown = true;
    status.value = CallStatus.completed;

    final wasVisible = isCallScreenVisible;
    cleanUp(markSessionEnded: true);

    if (wasVisible ||
        Get.currentRoute == '/CallScreen' ||
        Get.currentRoute == '/call-screen' ||
        Get.currentRoute == AppRoutes.callScreen) {
      if (Get.isDialogOpen ?? false) {
        Get.back();
      }
      if (Get.key.currentState?.canPop() ?? false) {
        Get.back();
      } else {
        Get.offAllNamed(RouteHelper.getDashboardRoute());
      }
    }
  }

  void startRingingTimeout() {
    ringingTimer?.cancel();
    ringingTimer = Timer(const Duration(seconds: 45), () {
      if (status.value == CallStatus.ringing) {
        status.value = CallStatus.missed;
        cleanUp();
      }
    });
  }

  StreamSubscription? _globalTimerSub;

  void startCallTimer({int? startedAtMillis}) {
    callTimer?.cancel();
    _globalTimerSub?.cancel();
    _globalTimerSub = ForegroundTaskService.globalElapsedSeconds.listen((val) {
      if (val > 0) durationSeconds.value = val;
    });

    final sid = sessionId;
    if (sid == null) return;
    subscribeToCallChannel(sid);

    int? effectiveStartedAtMillis = startedAtMillis;
    if (effectiveStartedAtMillis != null) {
      final candidate = DateTime.fromMillisecondsSinceEpoch(
        effectiveStartedAtMillis,
      );
      if (candidate.isAfter(DateTime.now())) {
        final fallbackSec = durationSeconds.value > 0
            ? durationSeconds.value
            : (ForegroundTaskService.globalElapsedSeconds.value > 0
                ? ForegroundTaskService.globalElapsedSeconds.value
                : 0);
        effectiveStartedAtMillis = CallTimeUtils.safeStartedAt(
          candidate,
          fallbackSeconds: fallbackSec,
        ).millisecondsSinceEpoch;
      }
      SharedPrefs.setInt(
        'active_call_started_at_$sid',
        effectiveStartedAtMillis,
      );
    } else {
      effectiveStartedAtMillis = SharedPrefs.getInt(
        'active_call_started_at_$sid',
      );
      if (effectiveStartedAtMillis == null ||
          DateTime.fromMillisecondsSinceEpoch(
            effectiveStartedAtMillis,
          ).isAfter(DateTime.now())) {
        final fallbackSec = durationSeconds.value > 0 ? durationSeconds.value : 0;
        effectiveStartedAtMillis = DateTime.now()
            .subtract(Duration(seconds: fallbackSec))
            .millisecondsSinceEpoch;
        SharedPrefs.setInt(
          'active_call_started_at_$sid',
          effectiveStartedAtMillis,
        );
      }
    }

    final safeFallback = durationSeconds.value < 0 ? 0 : durationSeconds.value;
    final DateTime startedAt = CallTimeUtils.safeStartedAt(
      DateTime.fromMillisecondsSinceEpoch(effectiveStartedAtMillis),
      fallbackSeconds: safeFallback,
    );
    callStartedAt = startedAt;
    final initialDiff = CallTimeUtils.computeElapsedSeconds(
      startedAt,
      fallbackSeconds: safeFallback,
    );
    if (initialDiff > durationSeconds.value || durationSeconds.value < 0) {
      durationSeconds.value = initialDiff;
    }

    callTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (ForegroundTaskService.globalElapsedSeconds.value == 0) {
        final diff = CallTimeUtils.computeElapsedSeconds(
          startedAt,
          fallbackSeconds: durationSeconds.value,
        );
        if (diff > durationSeconds.value) {
          durationSeconds.value = diff;
        } else {
          durationSeconds.value =
              durationSeconds.value < 0 ? 0 : durationSeconds.value + 1;
        }
      }
    });
  }

  Future<void> showOngoingNotification({bool allowStart = true}) async {
    try {
      final name = consumerName ?? 'User';
      final safeStart = CallTimeUtils.safeStartedAt(
        callStartedAt,
        fallbackSeconds: durationSeconds.value,
      );
      await ForegroundTaskService.startActiveSessionNotification(
        title: 'Active Call with $name',
        type: 'Call',
        startedAt: safeStart,
        allowStart: allowStart,
        sessionId: sessionId,
      );
    } catch (e) {
      debugPrint('Failed to show ongoing notification: $e');
    }
  }

  void startRingtone({required bool isIncoming}) {
    SoundVibrationService().startRingtone(
      'audio/astrolger_app_sound.mp3',
      loop: true,
      vibrate: true,
    );
  }

  Future<void> stopRingtone() => SoundVibrationService().stopRingtone();

  void cleanUp({bool markSessionEnded = false}) {
    if (sessionId == null &&
        status.value == CallStatus.idle &&
        !_orchestrator.webrtcService.hasActiveResources &&
        callTimer == null &&
        ringingTimer == null) {
      return;
    }
    if (_isCleaningUp && sessionId == null && !_orchestrator.webrtcService.hasActiveResources) {
      return;
    }
    _isCleaningUp = true;
    final int gen = ++_cleanupGen;
    final sid = sessionId;
    final statusName = status.value.name;
    _dismissLiveCallDialog();
    _lastHandledIncomingSessionId = null;

    AudioDebugLogger.instance.logAsync(
      'CallSession',
      'cleanUp',
      extra: {'sessionId': sid, 'status': statusName, 'markEnded': markSessionEnded},
    );
    CallkitService.resetAcceptedFlags();
    if (sid != null && sid > 0) {
      if (markSessionEnded) {
        SharedPrefs.setBool('session_ended_$sid', true);
      }
      LocalNotificationService.cancelOngoingCallNotification(sid);
      SharedPrefs.remove('active_call_started_at_$sid');
      CallkitService.endCall(sid.toString());
    }
    callTimer?.cancel();
    _globalTimerSub?.cancel();
    _globalTimerSub = null;
    callTimer = null;
    ringingTimer?.cancel();
    ringingTimer = null;
    durationSeconds.value = 0;
    FloatingCallBubble.dismiss(stopForegroundService: false);

    // Clear session identifiers immediately so no late WebSocket/UI events re-bind
    _orchestrator.isMuted.value = false;
    _orchestrator.isSpeakerOn.value = false;
    isRemoteMuted.value = false;
    isReconnecting.value = false;
    _reconnectGraceTimer?.cancel();
    _reconnectGraceTimer = null;
    unsubscribeFromCallChannel(sid);
    sessionId = null;
    isAcceptedLocally = false;
    consumerId = null;
    consumerName = null;
    consumerImage = null;
    incomingOfferSdp = null;
    isPackageCall = false;
    subSessionId = null;
    isChatAlsoActive = false;
    activeChatSessionId = null;
    isLiveCall = false;
    if (isCallScreenVisible) isCallScreenVisible = false;
    callStartedAt = null;
    status.value = CallStatus.idle;

    // Ordered async hardware teardown: stop ringtone -> dispose WebRTC -> stop FGS (only if no newer session started)
    unawaited(TelecomCallBridge.endCall(sessionId: sid?.toString(), reason: statusName));
    final cleanupCompleter = Completer<void>();
    activeCleanupFuture = cleanupCompleter.future;
    unawaited(() async {
      try {
        await stopRingtone();
        if (gen != _cleanupGen) return;
        await _orchestrator.webrtcService.dispose(fallbackSessionId: sid);
        if (_orchestrator.liveKitTransport != null) {
          await _orchestrator.liveKitTransport!.dispose(fallbackSessionId: sid);
          _orchestrator.activeTransportKind = CallTransportKind.p2p;
        }
        final startedNewSession = gen != _cleanupGen ||
            sessionId != null ||
            isAcceptedLocally ||
            CallkitService.isHandlingAcceptedCall ||
            status.value == CallStatus.ringing ||
            status.value == CallStatus.dialing;
        if (!startedNewSession) {
          await ForegroundTaskService.stopService(
            ownerType: 'Call',
            expectedSessionId: sid,
          );
        }
      } catch (e) {
        Logger.e('CallSessionController: Error during async cleanUp -> $e');
      } finally {
        if (gen == _cleanupGen) {
          final startedNewSession = sessionId != null ||
              isAcceptedLocally ||
              CallkitService.isHandlingAcceptedCall ||
              status.value == CallStatus.ringing ||
              status.value == CallStatus.dialing;
          if (!startedNewSession) {
            status.value = CallStatus.idle;
          }
          _isCleaningUp = false;
          activeCleanupFuture = null;
        }
        if (!cleanupCompleter.isCompleted) {
          cleanupCompleter.complete();
        }
      }
    }());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    AudioDebugLogger.instance.logAsync(
      'AppLifecycle',
      state.name,
      extra: {'callStatus': status.value.name, 'sessionId': sessionId},
    );
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (state == AppLifecycleState.paused &&
          status.value == CallStatus.ongoing) {
        showOngoingNotification(allowStart: false);
      }
      final ctx = Get.context;
      if (ctx == null) return;
      if ((status.value == CallStatus.ongoing ||
              status.value == CallStatus.ringing ||
              status.value == CallStatus.dialing) &&
          sessionId != null &&
          consumerName != null) {
        minimizeToBubble(
          ctx,
          consumerName!,
          consumerImage ?? "",
          shouldPop: false,
          allowStartForegroundService: false,
        );
      }
    } else if (state == AppLifecycleState.resumed) {
      if (status.value == CallStatus.ongoing) {
        if (ForegroundTaskService.lastStartFailed) {
          unawaited(showOngoingNotification());
        }
        unawaited(_orchestrator.webrtcService.reconcileAudioAfterResume());
      }
      if (CallkitService.isHandlingAcceptedCall || _orchestrator.webrtc.isAccepting) {
        return;
      }
      TokenManager.getToken().then((token) {
        if (token.isNotEmpty &&
            !CallkitService.isHandlingAcceptedCall &&
            !_orchestrator.webrtc.isAccepting) {
          _orchestrator.checkPendingCall();
        }
      });
    }
  }

  void minimizeToBubble(
    BuildContext context,
    String name,
    String image, {
    bool shouldPop = true,
    bool allowStartForegroundService = true,
  }) {
    if (_orchestrator.isEndingCall) return;
    if (sessionId == null ||
        (status.value != CallStatus.ongoing &&
            status.value != CallStatus.ringing &&
            status.value != CallStatus.dialing))
      return;

    final safeDuration = durationSeconds.value < 0 ? 0 : durationSeconds.value;
    final parsedExisting = CallTimeUtils.parseServerTimestamp(
      callStartedAt ?? WebSocketService.sessionStartTimes[sessionId!],
    );
    final startStr = parsedExisting != null
        ? CallTimeUtils.safeStartedAt(
            parsedExisting,
            fallbackSeconds: safeDuration,
          ).toUtc().toIso8601String()
        : DateTime.now()
            .toUtc()
            .subtract(Duration(seconds: safeDuration))
            .toIso8601String();
    WebSocketService.sessionStartTimes[sessionId!] = startStr;

    FloatingCallBubble.show(
      context: context,
      sessionId: sessionId!,
      name: name,
      imageUrl: image,
      startedAt: status.value == CallStatus.ongoing ? startStr : null,
      status: status.value.name,
      allowStartForegroundService: allowStartForegroundService,
      onTap: () {
        FloatingCallBubble.dismiss(stopForegroundService: false);
        if (status.value != CallStatus.ringing) {
          Get.toNamed(AppRoutes.callScreen);
        }
      },
    );
    if (shouldPop) Get.back();
  }

  void attachReconnectListeners(CallController orchestrator) {
    orchestrator.webrtcService.onConnectionStateChanged = (state) {
      if (status.value != CallStatus.ongoing) return;
      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _markReconnecting();
      } else if (state ==
              RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        _clearReconnecting();
      }
    };

    _connectivitySubscription?.cancel();
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      results,
    ) {
      if (status.value != CallStatus.ongoing) return;
      final isOffline =
          results.isEmpty ||
          results.every((r) => r == ConnectivityResult.none);
      if (isOffline) {
        _markReconnecting();
      } else if (isReconnecting.value) {
        final sid = sessionId;
        if (sid != null && sid > 0) {
          subscribeToCallChannel(sid);
        }
        if (orchestrator.activeTransportKind != CallTransportKind.livekit) {
          unawaited(orchestrator.webrtcService.restartIce());
        }
        unawaited(orchestrator.activeTransport.reconcileAudioAfterResume());
      }
    });
  }

  void _markReconnecting() {
    if (status.value != CallStatus.ongoing || _orchestrator.isEndingCall) {
      return;
    }
    if (!isReconnecting.value) {
      isReconnecting.value = true;
      AudioDebugLogger.instance.logAsync(
        'CallSession',
        'reconnecting_start',
        extra: {'sessionId': sessionId},
      );
    }
    if (_reconnectGraceTimer == null || !_reconnectGraceTimer!.isActive) {
      final activeSid = sessionId;
      _reconnectGraceTimer = Timer(_reconnectGraceDuration, () {
        if (!isReconnecting.value ||
            status.value != CallStatus.ongoing ||
            sessionId != activeSid ||
            _orchestrator.isEndingCall) {
          return;
        }
        AudioDebugLogger.instance.logAsync(
          'CallSession',
          'reconnect_grace_expired',
          extra: {'sessionId': activeSid},
        );
        CustomSnackBar.showError('Connection lost. Call ended.');
        unawaited(_orchestrator.endCall());
      });
    }
  }

  void _clearReconnecting() {
    _reconnectGraceTimer?.cancel();
    _reconnectGraceTimer = null;
    if (isReconnecting.value) {
      isReconnecting.value = false;
      AudioDebugLogger.instance.logAsync(
        'CallSession',
        'reconnected',
        extra: {'sessionId': sessionId},
      );
    }
  }

  void subscribeToCallChannel(int sid) {
    if (sid <= 0 || _subscribedCallChannelSessionId == sid) return;
    final prev = _subscribedCallChannelSessionId;
    if (prev != null && prev > 0 && prev != sid) {
      unsubscribeFromCallChannel(prev);
    }
    _subscribedCallChannelSessionId = sid;
    try {
      if (Get.isRegistered<WebSocketService>()) {
        unawaited(
          Get.find<WebSocketService>().subscribeToChannel(
            AppUrls.privateCallChannel(sid),
          ),
        );
      }
    } catch (e) {
      Logger.w('CallSessionController: failed to subscribe call channel -> $e');
    }
  }

  void unsubscribeFromCallChannel([int? sid]) {
    final target = sid ?? _subscribedCallChannelSessionId;
    if (target == null || target <= 0) return;
    if (_subscribedCallChannelSessionId == target) {
      _subscribedCallChannelSessionId = null;
    }
    try {
      if (Get.isRegistered<WebSocketService>()) {
        unawaited(
          Get.find<WebSocketService>().unsubscribeFromChannel(
            AppUrls.privateCallChannel(target),
          ),
        );
      }
    } catch (_) {}
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    ForegroundTaskService.removeTaskDataListener(_fgsTaskDataCallback);
    _initiatedSubscription?.cancel();
    _dismissedSubscription?.cancel();
    _iceSubscription?.cancel();
    _sdpSubscription?.cancel();
    _mediaStatusSubscription?.cancel();
    _connectivitySubscription?.cancel();
    _reconnectGraceTimer?.cancel();
    _endedSubscription?.cancel();
    unsubscribeFromCallChannel();
    cleanUp();
    super.onClose();
  }
}

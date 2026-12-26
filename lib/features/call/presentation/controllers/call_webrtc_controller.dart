import 'dart:async';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'package:astro_astrologer/core/utils/call_time_utils.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/services/callkit_service.dart';
import 'package:astro_astrologer/core/services/local_notification_service.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_controller.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_session_controller.dart';
import 'package:astro_astrologer/core/enums/session_status_enums.dart';
import 'package:astro_astrologer/features/chat/presentation/pages/chat_screen.dart';
import 'call_controller.dart';
import 'package:astro_astrologer/routes/app_routes.dart';
import 'package:astro_astrologer/routes/route_helper.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:astro_astrologer/core/services/webrtc/call_recovery_guards.dart';
import 'package:astro_astrologer/core/services/storage/shared_prefs.dart';

class CallWebRTCController extends GetxController {
  final ApiClient _apiClient = Get.find<ApiClient>();

  CallController get _orchestrator => Get.find<CallController>();

  bool isEndingCall = false;
  bool isAccepting = false;
  int? _acceptingSessionId;
  DateTime? _acceptStartedAt;
  bool _isCheckingCurrentSession = false;

  Future<bool> acceptCall(String offerSdp) async {
    final currentSid = _orchestrator.sessionId;
    if (currentSid == null) {
      AudioDebugLogger.instance.logAsync('CallWebRTC', 'accept_skip_null_session');
      return false;
    }
    if (isAccepting) {
      final bool isSameSession = _acceptingSessionId == currentSid;
      final bool isStaleLock = _acceptStartedAt != null &&
          DateTime.now().difference(_acceptStartedAt!) >
              const Duration(seconds: 12);
      if (isSameSession && !isStaleLock) {
        AudioDebugLogger.instance.logAsync(
          'CallWebRTC',
          'accept_skip_already_accepting',
          extra: {'sessionId': currentSid},
        );
        return false;
      }
      if (!isSameSession || isStaleLock) {
        AudioDebugLogger.instance.logAsync(
          'CallWebRTC',
          'accept_stale_lock_released',
          extra: {
            'sessionId': currentSid,
            'prevSid': _acceptingSessionId,
            'stale': isStaleLock,
          },
        );
        isAccepting = false;
        _acceptingSessionId = null;
        _acceptStartedAt = null;
      }
    }
    if (_orchestrator.status.value == CallStatus.ongoing &&
        _orchestrator.webrtcService.peerConnection != null &&
        _orchestrator.webrtcService.pcSessionId == currentSid) {
      debugPrint('[CallWebRTCController] Call is already ongoing and WebRTC active for session $currentSid. Skipping redundant acceptCall.');
      AudioDebugLogger.instance.logAsync('CallWebRTC', 'accept_skip_already_ongoing', extra: {'sessionId': currentSid});
      return true;
    }
    _orchestrator.webrtcService.activeSessionId = currentSid;
    isAccepting = true;
    _acceptingSessionId = currentSid;
    _acceptStartedAt = DateTime.now();
    String stage = 'permission';
    try {
      final hasMicPermission =
          await AppPermissionService.ensureMicrophonePermission();
      if (!hasMicPermission) {
        AudioDebugLogger.instance.logAsync('CallWebRTC', 'accept_skip_mic_denied', extra: {'sessionId': currentSid});
        _orchestrator.session.cleanUp();
        return false;
      }

      stage = 'prep';
      _orchestrator.session.isSummaryShown = false;
      await _orchestrator.session.stopRingtone();
      if (!CallkitService.isHandlingAcceptedCall) {
        await CallkitService.endCall(_orchestrator.sessionId.toString());
        await Future.delayed(const Duration(milliseconds: 120));
      }
      _orchestrator.session.ringingTimer?.cancel();
      _orchestrator.isAcceptedLocally = true;
      _orchestrator.status.value = CallStatus.ongoing;
      if (_orchestrator.durationSeconds.value == 0) {
        _orchestrator.session.startCallTimer();
      }

      String sdpToUse = (offerSdp.isNotEmpty && offerSdp.contains('v='))
          ? offerSdp
          : ((_orchestrator.session.incomingOfferSdp != null && _orchestrator.session.incomingOfferSdp!.contains('v='))
              ? _orchestrator.session.incomingOfferSdp!
              : '');

      if (sdpToUse.isEmpty || !sdpToUse.contains('v=')) {
        sdpToUse = await fetchOfferSdpFromCurrentSession() ?? '';
      }

      if (sdpToUse.isEmpty || !sdpToUse.contains('v=')) {
        Logger.e('acceptCall failed: No offer SDP found locally or via current-session API.');
        AudioDebugLogger.instance.logAsync('CallWebRTC', 'accept_skip_sdp_missing', extra: {'sessionId': currentSid});
        _orchestrator.session.cleanUp();
        if (_acceptingSessionId == currentSid) {
          isAccepting = false;
          _acceptingSessionId = null;
          _acceptStartedAt = null;
        }
        CustomSnackBar.showError('Call could not connect. No money deducted.');
        return false;
      }

      // Start the foreground service BEFORE accessing the microphone,
      // so Android allows microphone access even if the app is in the background.
      await _orchestrator.session.showOngoingNotification();

      // Give LiveRoomScreen time to stop the LiveKit mic hardware when live call
      // or when a live room is currently open. Normal idle incoming calls connect immediately.
      final bool isLiveRoomOpen = Get.isRegistered<LiveController>() &&
          Get.isRegistered<LiveSessionController>() &&
          Get.find<LiveController>().isRoomOpen;
      if (_orchestrator.session.isLiveCall || isLiveRoomOpen) {
        await Future.delayed(const Duration(milliseconds: 800));
      }

      stage = 'webrtc_accept_offer';
      AudioDebugLogger.instance.logAsync('CallWebRTC', 'accept_offer_start', extra: {'sessionId': _orchestrator.sessionId});
      final answerDescription = await _orchestrator.webrtcService.acceptOffer(_orchestrator.sessionId!, sdpToUse);
      
      // Connect WebSocket in background without blocking acceptCall HTTP request
      if (Get.isRegistered<WebSocketService>()) {
        final ws = Get.find<WebSocketService>();
        if (!ws.isConnected) {
          ws.connect();
        }
      }

      stage = 'api_accept_call';
      final response = await _apiClient
          .post(
            AppUrls.acceptCall(_orchestrator.sessionId!),
            data: {'answer': answerDescription.sdp},
            handleError: true,
            showErrorScreen: false,
          )
          .timeout(const Duration(seconds: 15));

      // Ignore stale acceptCall responses if this session was already ended or replaced.
      if (_orchestrator.sessionId != currentSid ||
          _orchestrator.status.value == CallStatus.idle) {
        AudioDebugLogger.instance.logAsync(
          'CallWebRTC',
          'accept_api_stale_ignored',
          extra: {
            'sessionId': currentSid,
            'activeSid': _orchestrator.sessionId,
            'ok': response.isSuccess,
          },
        );
        return false;
      }

      stage = 'post_accept';
      if (response.isSuccess) {
        _orchestrator.session.callStartedAt = DateTime.now();
        final acceptedMillis = DateTime.now().millisecondsSinceEpoch;
        _orchestrator.session.startCallTimer(startedAtMillis: acceptedMillis);
        _orchestrator.webrtcService.toggleSpeaker(
          _orchestrator.isSpeakerOn.value,
        );

        // Process missed ICE candidates from API response
        final bodyMap = response.body;
        final sessionData = bodyMap is Map ? (bodyMap['session'] ?? bodyMap['data']?['session']) : null;
        if (sessionData != null && sessionData['ice_candidates'] is List) {
           final candidatesList = sessionData['ice_candidates'] as List;
           for (var ice in candidatesList) {
             final candidateStr = ice['candidate'];
             if (candidateStr != null) {
               _orchestrator.webrtcService.addRemoteCandidate(candidateStr.toString());
             }
           }
        }

        return true;
      } else {
        final msg = response.message?.toLowerCase() ?? '';
        if (msg.contains('already accepted') ||
            msg.contains('ongoing') ||
            msg.contains('in_progress')) {
          debugPrint('[CallWebRTCController] Server reports call accepted/active ($msg). Preserving session.');
          _orchestrator.status.value = CallStatus.ongoing;
          if (_orchestrator.durationSeconds.value == 0) {
            _orchestrator.session.startCallTimer();
          }
          return true;
        }
        final isTerminalError = msg.contains('no longer valid') ||
            msg.contains('cancelled') ||
            msg.contains('ended') ||
            msg.contains('expired') ||
            msg.contains('declined');
        AudioDebugLogger.instance.logAsync('CallWebRTC', 'accept_api_failed', extra: {'sessionId': currentSid, 'msg': response.message, 'terminal': isTerminalError});
        _orchestrator.session.cleanUp(markSessionEnded: isTerminalError);
        CustomSnackBar.showError(
          isTerminalError
              ? 'Call is no longer available.'
              : 'Failed to accept call: ${response.message}',
        );
        return false;
      }
    } catch (e, st) {
      Logger.e('CallWebRTCController: Exception in acceptCall (stage=$stage) -> $e');
      unawaited(
        AudioDebugLogger.instance.recordNonFatalError(
          source: 'CallWebRTC',
          event: 'accept_exception',
          error: e,
          stackTrace: st,
          keys: {
            'sessionId': currentSid,
            'stage': stage,
          },
        ),
      );
      final isStillSameSession = _orchestrator.sessionId == currentSid;
      if (isStillSameSession) {
        _orchestrator.session.cleanUp();
        CustomSnackBar.showError(
          _friendlyCallErrorMessage(stage: stage, error: e),
        );
      }
      return false;
    } finally {
      if (_acceptingSessionId == currentSid) {
        isAccepting = false;
        _acceptingSessionId = null;
        _acceptStartedAt = null;
      }
    }
  }

  String _friendlyCallErrorMessage({
    required String stage,
    required Object error,
  }) {
    final errLower = error.toString().toLowerCase();
    if (errLower.contains('getusermedia') ||
        errLower.contains('audiorecord') ||
        errLower.contains('microphone') ||
        errLower.contains('notallowederror') ||
        errLower.contains('notreadableerror') ||
        errLower.contains('device in use') ||
        errLower.contains('busy')) {
      return 'Microphone is currently in use by another app or call. Please close it and try again.';
    }
    if (stage == 'api_accept_call') {
      return 'Could not connect the call. Please check your internet and try again.';
    }
    return 'Could not connect call audio. Please try again.';
  }

  Future<bool> acceptCallDirect({bool skipFetch = false}) async {
    final int? sid = _orchestrator.sessionId;
    String sdp = _orchestrator.session.incomingOfferSdp ?? '';
    if (!skipFetch && sdp.isEmpty && sid != null) {
      sdp = await fetchOfferSdpFromCurrentSession() ?? '';
    }
    if (sdp.isNotEmpty) {
      return await acceptCall(sdp);
    }
    if (_orchestrator.status.value == CallStatus.ongoing &&
        _orchestrator.webrtcService.peerConnection != null &&
        _orchestrator.webrtcService.pcSessionId == sid) {
      debugPrint('[CallWebRTCController] acceptCallDirect: WebRTC already active.');
      return true;
    }
    Logger.e('acceptCallDirect failed: No offer SDP available (session=$sid).');
    AudioDebugLogger.instance.logAsync(
      'CallWebRTC',
      'accept_direct_no_sdp',
      extra: {'sessionId': sid, 'skipFetch': skipFetch},
    );
    if (sid != null && sid > 0) {
      LocalNotificationService.markSessionCancelled(sid.toString());
    }
    final bool wasVisible = _orchestrator.isCallScreenVisible;
    CallkitService.resetAcceptedFlags();
    _orchestrator.session.cleanUp(markSessionEnded: true);
    if (wasVisible ||
        Get.currentRoute == '/CallScreen' ||
        Get.currentRoute == '/call-screen' ||
        Get.currentRoute == AppRoutes.callScreen) {
      if (Get.isDialogOpen ?? false) Get.back();
      if (Get.previousRoute.isNotEmpty &&
          Get.previousRoute != '/' &&
          Get.previousRoute != AppRoutes.splash) {
        Get.back();
      } else {
        Get.offAllNamed(RouteHelper.getDashboardRoute());
      }
    }
    CustomSnackBar.showInfo('Call ended or no longer available.');
    return false;
  }

  Future<void> rejectCall() async {
    if (_orchestrator.sessionId == null) return;
    try {
      final response = await _apiClient.post(
        AppUrls.rejectCall(_orchestrator.sessionId!),
        handleError: true,
        showErrorScreen: false,
      );
      if (response.isSuccess) {
        _orchestrator.status.value = CallStatus.rejected;
      }
    } catch (e) {
      Logger.e('CallController: Error rejecting call -> $e');
    } finally {
      _orchestrator.session.cleanUp();
    }
  }

  Future<void> cancelCall() async {
    if (_orchestrator.sessionId == null) return;
    try {
      final response = await _apiClient.post(
        AppUrls.cancelCall(_orchestrator.sessionId!),
        handleError: true,
        showErrorScreen: false,
      );
      if (response.isSuccess) {
        _orchestrator.status.value = CallStatus.cancelled;
      }
    } catch (e) {
      Logger.e('CallController: Error cancelling call -> $e');
    } finally {
      _orchestrator.session.cleanUp();
    }
  }

  Future<void> terminateChannelOnly() async {
    // Unified endpoint: /call/{id}/end handles session_type automatically
    await endCall();
  }

  Future<void> terminateEntireSession() async {
    // Unified endpoint: /call/{id}/end handles both normal & prepaid session_type
    await endCall();
  }


  Future<void> endCall() async {
    if (isEndingCall) return;
    final sId = _orchestrator.sessionId;
    if (sId == null || sId == 0) {
      if (_orchestrator.isCallScreenVisible || Get.currentRoute == '/CallScreen' || Get.currentRoute == '/call-screen' || Get.currentRoute == AppRoutes.callScreen) {
        if (Get.isDialogOpen ?? false) Get.back();
        if (Get.previousRoute.isNotEmpty && Get.previousRoute != '/' && Get.previousRoute != AppRoutes.splash) {
          Get.back();
        } else {
          Get.offAllNamed(RouteHelper.getDashboardRoute());
        }
      }
      return;
    }
    isEndingCall = true;
    SharedPrefs.setBool('session_ended_$sId', true);
    try {
      final response = await _apiClient.post(
        AppUrls.endCallSession(sId),
        handleError: true,
        showErrorScreen: false,
      );
      if (response.isSuccess) {
        if (_orchestrator.session.isSummaryShown) return;
        _orchestrator.session.isSummaryShown = true;
        _orchestrator.status.value = CallStatus.completed;
      }
    } catch (e) {
      Logger.e('CallController: Error ending call -> $e');
    } finally {
      final wasVisible = _orchestrator.isCallScreenVisible;
      CallkitService.resetAcceptedFlags();
      _orchestrator.session.cleanUp(markSessionEnded: true);
      if (wasVisible || Get.currentRoute == '/CallScreen' || Get.currentRoute == '/call-screen' || Get.currentRoute == AppRoutes.callScreen) {
        if (Get.isDialogOpen ?? false) Get.back();
        if (Get.previousRoute.isNotEmpty && Get.previousRoute != '/' && Get.previousRoute != AppRoutes.splash) {
          Get.back();
        } else {
          Get.offAllNamed(RouteHelper.getDashboardRoute());
        }
      }
      isEndingCall = false;
    }
  }

  Future<String?> fetchOfferSdpFromCurrentSession() async {
    final sw = Stopwatch()..start();
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final response = await _apiClient.get(
          AppUrls.currentCallSession,
          handleError: false,
          showErrorScreen: false,
        );
        if (response.isSuccess && response.body != null) {
          final bodyMap = response.body;
          final session = bodyMap is Map
              ? (bodyMap['session'] ?? bodyMap['data']?['session'])
              : null;
          if (session is Map) {
            final serverStatus =
                session['status']?.toString().toLowerCase() ?? '';
            final serverSid = int.tryParse(session['id']?.toString() ?? '');
            final offer = session['offer']?.toString() ??
                session['offer_sdp']?.toString() ??
                session['consumer_sdp']?.toString();
            AudioDebugLogger.instance.logAsync(
              'CallWebRTC',
              'fetch_current_session_offer',
              captureSnapshot: false,
              extra: {
                'attempt': attempt + 1,
                'ms': sw.elapsedMilliseconds,
                'expectedSid': _orchestrator.sessionId,
                'serverSid': serverSid,
                'status': serverStatus,
                'hasOffer': offer != null && offer.isNotEmpty,
              },
            );
            if (serverStatus == 'completed' ||
                serverStatus == 'cancelled' ||
                serverStatus == 'rejected' ||
                serverStatus == 'missed' ||
                serverStatus == 'ended') {
              return null;
            }
            final expectedSid = _orchestrator.sessionId;
            if (expectedSid != null &&
                expectedSid > 0 &&
                serverSid != null &&
                serverSid > 0 &&
                serverSid != expectedSid) {
              return null;
            }
            if (offer != null && offer.isNotEmpty) {
              return offer;
            }
            if (attempt == 0) {
              await Future.delayed(const Duration(milliseconds: 400));
              continue;
            }
            return null;
          }
        }
        AudioDebugLogger.instance.logAsync(
          'CallWebRTC',
          'fetch_current_session_offer',
          captureSnapshot: false,
          extra: {
            'attempt': attempt + 1,
            'ms': sw.elapsedMilliseconds,
            'expectedSid': _orchestrator.sessionId,
            'ok': response.isSuccess,
            'hasOffer': false,
          },
        );
        if (!response.isSuccess && attempt == 0) {
          await Future.delayed(const Duration(milliseconds: 400));
          continue;
        }
        return null;
      } catch (e) {
        AudioDebugLogger.instance.logAsync(
          'CallWebRTC',
          'fetch_current_session_offer',
          captureSnapshot: false,
          extra: {
            'attempt': attempt + 1,
            'ms': sw.elapsedMilliseconds,
            'expectedSid': _orchestrator.sessionId,
            'err': e.toString(),
          },
        );
        if (attempt == 0) {
          await Future.delayed(const Duration(milliseconds: 400));
          continue;
        }
      }
    }
    return null;
  }

  Future<bool> checkPendingCall() async {
    if (CallkitService.isHandlingAcceptedCall ||
        isAccepting ||
        _orchestrator.status.value == CallStatus.ongoing) {
      return false;
    }
    try {
      final response = await _apiClient.get(
        AppUrls.pendingCallSessions,
        handleError: false,
        showErrorScreen: false,
      );
      if (response.isSuccess && response.body != null) {
        final bodyMap = response.body;
        final pendingCalls = bodyMap is Map ? (bodyMap['pending_calls'] ?? bodyMap['data']?['pending_calls']) : null;
        if (pendingCalls is List && pendingCalls.isNotEmpty) {
          final call = pendingCalls.first;
          final int newSessionId = int.tryParse(call['id']?.toString() ?? '') ?? 0;
          final caller = call['caller'];

          if (newSessionId <= 0 ||
              LocalNotificationService.isSessionCancelled(newSessionId.toString()) ||
              (SharedPrefs.getBool('session_ended_$newSessionId') ?? false)) {
            return false;
          }

          if ((_orchestrator.status.value == CallStatus.ringing || _orchestrator.status.value == CallStatus.ongoing) && _orchestrator.sessionId == newSessionId) return true;

          if (_orchestrator.status.value == CallStatus.ringing &&
              _orchestrator.sessionId != null &&
              _orchestrator.sessionId != newSessionId) {
            CallkitService.endCall(_orchestrator.sessionId.toString());
          }

          _orchestrator.session.sessionId = newSessionId;
          _orchestrator.session.consumerId = int.tryParse(caller?['id']?.toString() ?? '') ?? 0;
          _orchestrator.session.consumerName = caller?['name']?.toString() ?? 'User';
          _orchestrator.session.consumerImage = caller?['profile_photo']?.toString();
          final offerSdp = call['offer']?.toString() ?? call['offer_sdp']?.toString();
          if (offerSdp != null && offerSdp.isNotEmpty) {
            _orchestrator.session.incomingOfferSdp = offerSdp;
          }
          _orchestrator.session.isSummaryShown = false;
          _orchestrator.status.value = CallStatus.ringing;

          LocalNotificationService.showOngoingCallNotification(
            sessionId: _orchestrator.sessionId!,
            title: '${_orchestrator.session.consumerName} • Incoming Call',
            body: 'Incoming Audio Call...',
          );

          _orchestrator.session.startRingtone(isIncoming: true);
          _orchestrator.session.startRingingTimeout();
          return true;
        }
      }
    } catch (e) {}
    await checkCurrentActiveCallSession();
    return false;
  }

  Future<void> checkCurrentActiveCallSession({int retries = 0}) async {
    if (CallkitService.isHandlingAcceptedCall || isAccepting) return;
    if (retries == 0 && _isCheckingCurrentSession) return;
    _isCheckingCurrentSession = true;
    try {
      final response = await _apiClient.get(
        AppUrls.currentCallSession,
        handleError: false,
        showErrorScreen: false,
      );
      if (response.isSuccess && response.body != null) {
        final bodyMap = response.body;
        final session = bodyMap is Map ? (bodyMap['session'] ?? bodyMap['data']?['session']) : null;
        if (session != null) {
          final sessionStatus = session['status']?.toString().toLowerCase() ?? 'idle';

          // If session is completed or cancelled, clean up immediately
          if (sessionStatus == 'completed' || sessionStatus == 'cancelled' || sessionStatus == 'rejected' || sessionStatus == 'ended') {
            final sid = int.tryParse(session['id']?.toString() ?? '') ?? _orchestrator.sessionId;
            if (sid != null && sid > 0) {
              SharedPrefs.setBool('session_ended_$sid', true);
            }
            final wasVisible = _orchestrator.isCallScreenVisible;
            _orchestrator.session.cleanUp();
            if (wasVisible || Get.currentRoute == '/CallScreen' || Get.currentRoute == '/call-screen' || Get.currentRoute == AppRoutes.callScreen) {
              if (Get.isDialogOpen ?? false) Get.back();
              if (Get.previousRoute.isNotEmpty && Get.previousRoute != '/' && Get.previousRoute != AppRoutes.splash) {
                Get.back();
              } else {
                Get.offAllNamed(RouteHelper.getDashboardRoute());
              }
            }
            return;
          }

          if (_orchestrator.status.value == CallStatus.completed || _orchestrator.status.value == CallStatus.cancelled || _orchestrator.status.value == CallStatus.rejected) return;

          _orchestrator.session.isSummaryShown = false;
          _orchestrator.session.sessionId = int.tryParse(session['id']?.toString() ?? '');
          _orchestrator.webrtcService.activeSessionId = _orchestrator.sessionId;
          
          final consumerData = session['consumer'] ?? session['caller'];
          if (consumerData != null) {
            _orchestrator.session.consumerName = consumerData['name']?.toString() ?? 'User';
            _orchestrator.session.consumerImage = consumerData['profile_photo']?.toString();
          }
          
          final bool isLocallyActive = _orchestrator.isAcceptedLocally || _orchestrator.status.value == CallStatus.ongoing;

          if (isLocallyActive && (sessionStatus == 'initiated' || sessionStatus == 'ringing')) {
            debugPrint('[CallWebRTCController] Call already accepted locally. Enforcing status=ongoing');
            _orchestrator.status.value = CallStatus.ongoing;
            if (_orchestrator.durationSeconds.value == 0) {
              _orchestrator.session.startCallTimer();
            }
          } else {
            _orchestrator.status.value = CallStatus.values.firstWhere(
              (e) => e.name == (sessionStatus == 'initiated' ? 'ringing' : sessionStatus),
              orElse: () => CallStatus.ongoing,
            );
          }

          if (sessionStatus == 'initiated' && !isLocallyActive) {
            final offerSdp = session['offer']?.toString() ?? session['offer_sdp']?.toString() ?? session['consumer_sdp']?.toString();
            _orchestrator.session.incomingOfferSdp = offerSdp ?? '';
            
            if (retries < 5) {
              await Future.delayed(const Duration(seconds: 2));
              return checkCurrentActiveCallSession(retries: retries + 1);
            }
          } else if (sessionStatus == 'ongoing' || isLocallyActive) {
            final startedAtStr = session['started_at']?.toString();
            final parsedStart = CallTimeUtils.parseServerTimestamp(startedAtStr);
            if (parsedStart != null) {
              final safeStart = CallTimeUtils.safeStartedAt(
                parsedStart,
                fallbackSeconds: _orchestrator.durationSeconds.value,
              );
              final elapsed = CallTimeUtils.computeElapsedSeconds(
                safeStart,
                fallbackSeconds: _orchestrator.durationSeconds.value,
              );
              if (elapsed > _orchestrator.durationSeconds.value) {
                _orchestrator.durationSeconds.value = elapsed;
              }
              _orchestrator.session.startCallTimer(
                startedAtMillis: safeStart.millisecondsSinceEpoch,
              );
            } else {
              _orchestrator.session.startCallTimer();
            }
            
            if (_orchestrator.webrtcService.peerConnection == null &&
                !CallkitService.isHandlingAcceptedCall &&
                !isAccepting &&
                !_orchestrator.webrtcService.isStreamInitializing) {
              final hasMic = await AppPermissionService.isMicrophoneGranted();
              if (!hasMic) {
                Logger.w('CallWebRTCController: Mic permission missing during active call resume.');
                if (_orchestrator.isCallScreenVisible) {
                  await AppPermissionService.ensureMicrophonePermission();
                }
              } else {
                final offerSdp = session['offer']?.toString() ?? session['offer_sdp']?.toString() ?? session['consumer_sdp']?.toString();
                if (offerSdp != null && offerSdp.isNotEmpty) {
                  try {
                    await _orchestrator.webrtcService.acceptOffer(_orchestrator.sessionId!, offerSdp);
                    _orchestrator.webrtcService.toggleSpeaker(_orchestrator.isSpeakerOn.value);
                  } catch (e) {
                    Logger.e('CallWebRTCController: Failed to acceptOffer during resume -> $e');
                  }
                } else if (CallRecoveryGuards.shouldAllowCalleeSessionOfferRecovery(
                  hasEverConnected: _orchestrator.webrtcService.hasEverConnected,
                  isAccepting: isAccepting,
                  isHandlingAcceptedCall: CallkitService.isHandlingAcceptedCall,
                  hasPendingOffer:
                      (_orchestrator.session.incomingOfferSdp ?? '').isNotEmpty,
                )) {
                  try {
                    final newOffer = await _orchestrator.webrtcService.createOffer(_orchestrator.sessionId!);
                    await _apiClient.post(
                      AppUrls.updateSdp(_orchestrator.sessionId!),
                      data: {'sdp': newOffer.sdp, 'type': 'offer'},
                      handleError: false,
                      showErrorScreen: false,
                    );
                    _orchestrator.webrtcService.toggleSpeaker(_orchestrator.isSpeakerOn.value);
                  } catch (e) {
                    Logger.e('CallWebRTCController: Failed to renegotiate active call session -> $e');
                  }
                } else {
                  AudioDebugLogger.instance.logAsync(
                    'CallWebRTC',
                    'callee_resume_offer_skipped_glare_guard',
                    captureSnapshot: false,
                    extra: {
                      'sessionId': _orchestrator.sessionId,
                      'hasEverConnected': _orchestrator.webrtcService.hasEverConnected,
                    },
                  );
                }
              }
            }

            // Process missed ICE candidates from API response
            if (session['ice_candidates'] is List) {
               final candidatesList = session['ice_candidates'] as List;
               for (var ice in candidatesList) {
                 final candidateStr = ice['candidate'];
                 if (candidateStr != null) {
                   _orchestrator.webrtcService.addRemoteCandidate(candidateStr.toString());
                 }
               }
            }

            // Check if it's a live call session
            final sType = session['session_type']?.toString();
            _orchestrator.session.isLiveCall = sType == 'live';

            if (!_orchestrator.session.isLiveCall && !_orchestrator.isCallScreenVisible && _orchestrator.status.value == CallStatus.ongoing) {
              if (Get.currentRoute != AppRoutes.callScreen) {
                Get.toNamed(AppRoutes.callScreen);
              }
            }

            LocalNotificationService.showOngoingCallNotification(
              sessionId: _orchestrator.sessionId!,
              title: '${_orchestrator.session.consumerName} • Active Call',
              body: 'Tap to return to call session',
              startedAtMillis: () {
                final parsed = CallTimeUtils.parseServerTimestamp(startedAtStr);
                if (parsed != null) {
                  return CallTimeUtils.safeStartedAt(
                    parsed,
                    fallbackSeconds: _orchestrator.durationSeconds.value,
                  ).millisecondsSinceEpoch;
                }
                return null;
              }(),
            );
          } else {
            if (!isLocallyActive) {
              final wasVisible = _orchestrator.isCallScreenVisible;
              _orchestrator.session.cleanUp();
              if (wasVisible || Get.currentRoute == '/CallScreen' || Get.currentRoute == '/call-screen' || Get.currentRoute == AppRoutes.callScreen) {
                if (Get.isDialogOpen ?? false) Get.back();
                if (Get.previousRoute.isNotEmpty && Get.previousRoute != '/' && Get.previousRoute != AppRoutes.splash) {
                  Get.back();
                } else {
                  Get.offAllNamed(RouteHelper.getDashboardRoute());
                }
              }
            }
          }
        } else {
          // No active session on server
          final bool isLocallyActive = _orchestrator.isAcceptedLocally || _orchestrator.status.value == CallStatus.ongoing;
          if (!isLocallyActive && (_orchestrator.status.value == CallStatus.ongoing || _orchestrator.status.value == CallStatus.ringing || _orchestrator.isCallScreenVisible)) {
            final wasVisible = _orchestrator.isCallScreenVisible;
            _orchestrator.session.cleanUp();
            if (wasVisible || Get.currentRoute == '/CallScreen' || Get.currentRoute == '/call-screen' || Get.currentRoute == AppRoutes.callScreen) {
              if (Get.isDialogOpen ?? false) Get.back();
              if (Get.previousRoute.isNotEmpty && Get.previousRoute != '/' && Get.previousRoute != AppRoutes.splash) {
                Get.back();
              } else {
                Get.offAllNamed(RouteHelper.getDashboardRoute());
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('checkCurrentActiveCallSession Error: $e');
    } finally {
      _isCheckingCurrentSession = false;
    }
  }
}

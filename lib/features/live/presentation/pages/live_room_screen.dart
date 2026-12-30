import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:astro_astrologer/core/widgets/custom_image_widget.dart';
import 'package:get/get.dart' hide navigator;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:astro_astrologer/core/services/webrtc/native_audio_router.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:astro_astrologer/core/theme/app_colors.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';
import 'package:astro_astrologer/features/live/data/models/live_session_model.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_controller.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/features/auth/presentation/controllers/auth_controller.dart';
import 'package:astro_astrologer/features/call/presentation/controllers/call_controller.dart';
import 'package:astro_astrologer/core/enums/session_status_enums.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:astro_astrologer/core/services/foreground_task_service.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';

class LiveRoomScreen extends StatefulWidget {
  final LiveSessionModel session;

  const LiveRoomScreen({super.key, required this.session});

  @override
  State<LiveRoomScreen> createState() => _LiveRoomScreenState();
}

class _LiveRoomScreenState extends State<LiveRoomScreen>
    with WidgetsBindingObserver {
  late LiveController _controller;
  bool _isCameraOn = true;
  bool _isMuted = false;
  bool _isTogglingCamera = false;
  bool _isTogglingMic = false;

  final List<LiveComment> _comments = [];
  final List<Widget> _giftAnimations = [];
  final ScrollController _scrollController = ScrollController();
  Timer? _simulatedCommentTimer;
  StreamSubscription? _commentsSubscription;
  StreamSubscription? _superChatSubscription;
  StreamSubscription? _userJoinedSubscription;
  StreamSubscription? _userLeftSubscription;
  StreamSubscription? _viewerCountSubscription;
  Worker? _callStatusWorker;
  bool _micPausedForCall = false;
  Future<void> _micHandoverChain = Future<void>.value();
  late int _viewerCount;

  Room? _room;
  LocalVideoTrack? _localVideoTrack;
  LocalAudioTrack? _localAudioTrack;
  bool _isLiveKitConnected = false;
  bool _isReconnecting = false;
  bool _isDisposing = false;
  bool _intentionalDisconnect = false;
  bool _endedExplicitly = false;
  bool _isExitDialogOpen = false;
  Timer? _reconnectGraceTimer;
  Timer? _reconnectRetryTimer;
  int _reconnectAttempts = 0;
  static const Duration _reconnectGraceDuration = Duration(seconds: 45);
  int _cameraInitRetryCount = 0;
  static const int _maxCameraRetries = 3;
  bool _awaitingPermissionRetry = false;
  String? _permissionErrorMessage;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    try {
      WakelockPlus.enable();
    } catch (_) {}
    unawaited(NativeAudioRouter.setLiveSessionActive(true));
    _controller = Get.find<LiveController>();
    _controller.showLiveBubbleAndNotification(widget.session);
    _viewerCount = widget.session.viewerCount;
    _isCameraOn = widget.session.isBroadcasting ? widget.session.isCameraOn : true;
    _isMuted = false;

    if (Get.isRegistered<CallController>()) {
      _callStatusWorker = ever(Get.find<CallController>().status, (status) {
        _micHandoverChain = _micHandoverChain.then((_) async {
          if (!mounted) return;
          final callCtrl = Get.find<CallController>();
          if (status == CallStatus.ongoing) {
            if (_micPausedForCall) return;
            _micPausedForCall = true;
            // Capture publication before removal so backend media status is reported accurately
            final audioPub =
                _room?.localParticipant?.audioTrackPublications.isNotEmpty == true
                    ? _room!.localParticipant!.audioTrackPublications.first
                    : null;
            // Stop and unpublish LiveKit mic to free hardware for the 1-on-1 Call!
            await _cleanupAudioPublications();
            await _reportMediaStatus(audioPub, 'off');
            if (mounted) {
              setState(() {
                _isMuted = true;
              });
            }
          } else if (status == CallStatus.idle && _micPausedForCall) {
            // Wait for CallSessionController.cleanUp() async WebRTC hardware release
            final pendingCleanup = callCtrl.session.activeCleanupFuture;
            if (pendingCleanup != null) {
              try {
                await pendingCleanup.timeout(const Duration(seconds: 4));
              } catch (_) {}
            }
            if (!mounted) return;
            // If call is no longer idle (new call started), keep mic paused
            if (callCtrl.status.value != CallStatus.idle) return;
            // Small safety wait if WebRTC resources are still releasing
            if (callCtrl.webrtcService.hasActiveResources) {
              await Future.delayed(const Duration(milliseconds: 500));
              if (!mounted || callCtrl.status.value != CallStatus.idle) return;
              if (callCtrl.webrtcService.hasActiveResources) return;
            }
            _micPausedForCall = false;
            final restarted = await _restartLiveMic();
            if (!restarted && mounted && callCtrl.status.value == CallStatus.idle) {
              // One delayed retry so live audio never stays permanently dead after a call
              await Future.delayed(const Duration(milliseconds: 800));
              if (mounted && callCtrl.status.value == CallStatus.idle && !_hasActiveCall()) {
                await _restartLiveMic();
              }
            }
          }
        }).catchError((Object e) {
          debugPrint('[LIVE] Mic handover error: $e');
        });
      });
    }

    // Subscribe to dynamic websocket channel
    _subscribeToLiveChannel();

    try {
      _commentsSubscription = WebSocketService.liveCommentsEvent.stream.listen((
        event,
      ) {
        if (mounted) {
          final String userName = event['user_name'] ?? 'User';
          final String message = event['message'] ?? '';
          final String? userAvatar = event['user_avatar'];
          setState(() {
            _comments.add(
              LiveComment(
                user: userName,
                message: message,
                userAvatar: userAvatar,
              ),
            );
          });
          _scrollToBottom();
        }
      });

      _superChatSubscription = WebSocketService.superChatEvent.stream.listen((
        event,
      ) {
        if (mounted) {
          final String userName = event['user_name'] ?? 'User';
          final String giftTitle =
              event['gift'] != null ? event['gift']['title'] ?? 'Gift' : 'Gift';
          final String? userAvatar = event['user_avatar'];
          final String? giftIcon =
              event['gift'] != null ? event['gift']['icon_url'] : null;

          setState(() {
            _comments.add(
              LiveComment(
                user: userName,
                message: 'Sent a $giftTitle',
                userAvatar: userAvatar,
                giftIconUrl: giftIcon,
              ),
            );
          });
          _scrollToBottom();

          if (giftIcon != null) {
            _showGiftAnimation(giftIcon, userName, giftTitle);
          }
        }
      });

      _userJoinedSubscription = WebSocketService.userJoinedEvent.stream.listen((
        event,
      ) {
        if (mounted) {
          final String userName = event['user_name'] ?? 'User';
          final String? userAvatar = event['user_avatar'];
          setState(() {
            _comments.add(
              LiveComment(
                user: userName,
                message: 'joined'.tr,
                userAvatar: userAvatar,
                isSystem: true,
              ),
            );
          });
          _scrollToBottom();
        }
      });

      _userLeftSubscription = WebSocketService.userLeftEvent.stream.listen((
        event,
      ) {
        if (mounted) {
          final String userName = event['user_name'] ?? 'User';
          final String? userAvatar = event['user_avatar'];
          setState(() {
            _comments.add(
              LiveComment(
                user: userName,
                message: 'left'.tr,
                userAvatar: userAvatar,
                isSystem: true,
              ),
            );
          });
          _scrollToBottom();
        }
      });

      _viewerCountSubscription = WebSocketService.liveViewerCounts.listen((
        map,
      ) {
        if (mounted && map.containsKey(widget.session.id)) {
          setState(() {
            _viewerCount = map[widget.session.id]!;
          });
        }
      });
    } catch (e) {
      debugPrint('[LIVE] WebSocket subscription error: $e');
    }

    // Fetch historical comments
    _controller.fetchComments(widget.session.id).then((_) {
      if (mounted) {
        setState(() {
          _comments.addAll(
            _controller.comments.map((json) {
              final String userName = json['user_name'] ?? 'User';
              final String message = json['message'] ?? '';
              final String? userAvatar = json['user_avatar'];
              return LiveComment(
                user: userName,
                message: message,
                userAvatar: userAvatar,
              );
            }),
          );
        });
        _scrollToBottom();
      }
    });

    // Initialize camera stream after the first frame renders to ensure context and platform channels are ready.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _initCamera();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        mounted &&
        !_isConnectingLiveKit &&
        _awaitingPermissionRetry &&
        !_hasActiveCall() &&
        !_isLiveKitConnected) {
      _awaitingPermissionRetry = false;
      _cameraInitRetryCount = 0;
      _initCamera();
    }
  }

  Future<void> _subscribeToLiveChannel() async {
    try {
      final ws = Get.find<WebSocketService>();
      if (ws.getSocketId() == null) {
        debugPrint('[LIVE] Waiting for WebSocket connection / socket_id before authorizing channel...');
        await ws.waitForSocketId();
      }
      await ws.subscribeToChannel('presence-live-session.${widget.session.id}');
    } catch (e) {
      debugPrint('[LIVE] Error subscribing to websocket channel: $e');
    }
  }

  void _scrollToBottom() {
    Future.delayed(const Duration(milliseconds: 100), () {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Widget _buildActiveCallUI(CallController controller) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            const Color(0xFF1E1E2C),
            const Color(0xFF0F0F17),
            Colors.black,
          ],
        ),
      ),
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // Glowing Avatar
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: [Colors.greenAccent.withOpacity(0.5), Colors.blueAccent.withOpacity(0.5)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.greenAccent.withOpacity(0.2),
                    blurRadius: 20,
                    spreadRadius: 5,
                  )
                ],
              ),
              child: CircleAvatar(
                radius: 45,
                backgroundColor: Colors.grey.shade800,
                backgroundImage: controller.session.consumerImage != null && controller.session.consumerImage!.isNotEmpty && controller.session.consumerImage != 'null'
                    ? NetworkImage(
                        controller.session.consumerImage!.startsWith('http')
                            ? controller.session.consumerImage!
                            : '${AppUrls.baseImageUrl}${controller.session.consumerImage}',
                      )
                    : null,
                child: controller.session.consumerImage == null || controller.session.consumerImage!.isEmpty || controller.session.consumerImage == 'null'
                    ? const Icon(Icons.person, color: Colors.white70, size: 45)
                    : null,
              ),
            ),
            const SizedBox(height: 24),
            // User Name
            AppText(
              controller.session.consumerName ?? 'User',
              color: Colors.white,
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.5,
            ),
            const SizedBox(height: 8),
            // Call Timer
            Obx(() {
              final minutes = (controller.durationSeconds.value ~/ 60).toString().padLeft(2, '0');
              final seconds = (controller.durationSeconds.value % 60).toString().padLeft(2, '0');
              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.1),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.mic, color: Colors.greenAccent, size: 14),
                    const SizedBox(width: 6),
                    AppText(
                      '$minutes:$seconds',
                      color: Colors.greenAccent,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.2,
                    ),
                  ],
                ),
              );
            }),
            const SizedBox(height: 40),
            // Action Buttons
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                // Mute Button
                GestureDetector(
                  onTap: () {
                    controller.toggleMute();
                  },
                  child: Obx(() => Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: controller.isMuted.value ? Colors.white : Colors.white.withOpacity(0.15),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white.withOpacity(0.3)),
                        ),
                        child: Icon(
                          controller.isMuted.value ? Icons.mic_off : Icons.mic,
                          color: controller.isMuted.value ? Colors.black : Colors.white,
                          size: 28,
                        ),
                      )),
                ),
                const SizedBox(width: 32),
                // End Call Button
                GestureDetector(
                  onTap: () {
                    controller.terminateEntireSession();
                  },
                  child: Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: Colors.redAccent,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: Colors.redAccent.withOpacity(0.4),
                          blurRadius: 12,
                          spreadRadius: 2,
                        )
                      ],
                    ),
                    child: const Icon(Icons.call_end, color: Colors.white, size: 32),
                  ),
                ),
                const SizedBox(width: 32),
                // Speaker Button
                GestureDetector(
                  onTap: () {
                    controller.toggleSpeaker();
                  },
                  child: Obx(() => Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: controller.isSpeakerOn.value ? Colors.white : Colors.white.withOpacity(0.15),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white.withOpacity(0.3)),
                        ),
                        child: Icon(
                          controller.isSpeakerOn.value ? Icons.volume_up : Icons.volume_down,
                          color: controller.isSpeakerOn.value ? Colors.black : Colors.white,
                          size: 28,
                        ),
                      )),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _showGiftAnimation(
    String giftIconUrl,
    String senderName,
    String giftName,
  ) {
    final key = UniqueKey();
    setState(() {
      _giftAnimations.add(
        _FloatingGiftAnimation(
          key: key,
          giftIconUrl: giftIconUrl,
          senderName: senderName,
          giftName: giftName,
          onComplete: () {
            if (mounted) {
              setState(() {
                _giftAnimations.removeWhere((element) => element.key == key);
              });
            }
          },
        ),
      );
    });
  }

  bool _isConnectingLiveKit = false;

  Future<void> _initCamera() async {
    if (_isConnectingLiveKit || _isDisposing) return;
    _isConnectingLiveKit = true;
    _intentionalDisconnect = false;
    bool willRetry = false;

    try {
      if (_localVideoTrack != null) {
        final prevVideo = _localVideoTrack!;
        _localVideoTrack = null;
        try {
          await prevVideo.stop();
          await prevVideo.dispose();
        } catch (e) {
          debugPrint("Error disposing previous video track: $e");
        }
      }
      if (_localAudioTrack != null) {
        final prevAudio = _localAudioTrack!;
        _localAudioTrack = null;
        try {
          await prevAudio.stop();
          await prevAudio.dispose();
        } catch (e) {
          debugPrint("Error disposing previous audio track: $e");
        }
      }
      if (_room != null) {
        final prevRoom = _room!;
        _room = null;
        try {
          await prevRoom.disconnect();
          await prevRoom.dispose();
        } catch (e) {
          debugPrint("Error disposing previous room: $e");
        }
      }

      final preCamGranted = await AppPermissionService.isCameraGranted();
      final preMicGranted = await AppPermissionService.isMicrophoneGranted();
      final permResult = await AppPermissionService.ensureCameraAndMicPermissions(
        requireMic: true,
        cameraMessage: 'Please allow camera permission to go live',
        micMessage: 'Please allow microphone permission to go live',
        context: mounted ? context : null,
      );

      if (!permResult.allGranted) {
        _awaitingPermissionRetry = true;
        _permissionErrorMessage = !permResult.cameraGranted
            ? 'Please allow camera permission to go live'
            : 'Please allow microphone permission to go live';
        debugPrint(
          '[LIVE] Required live permissions missing (cam=${permResult.cameraGranted}, mic=${permResult.micGranted}, permDenied=${permResult.hasAnyPermanentlyDenied})',
        );
        return;
      }

      _awaitingPermissionRetry = false;
      _permissionErrorMessage = null;
      final bool wasRequestedJustNow = !preCamGranted || !preMicGranted;

      // Hardware needs a slight delay to initialize after permission dialog is dismissed
      if (wasRequestedJustNow) {
        await Future.delayed(const Duration(milliseconds: 800));
      }

      // Start foreground service ONLY after camera + mic permissions are confirmed
      await ForegroundTaskService.startActiveSessionNotification(
        title: 'Astrologer Live Broadcasting',
        type: 'Live',
        sessionId: widget.session.id,
      );

      // 1. Get LiveKit credentials from backend
      final broadcastData = await _controller.startBroadcast(widget.session.id);
      if (broadcastData == null) {
        debugPrint('[LIVE] Failed to get broadcast credentials');
        CustomSnackBar.showError('Failed to get broadcast credentials');
        return;
      }

      final String wsUrl = broadcastData['livekit_ws_url'] ?? '';
      final String token = broadcastData['token'] ?? '';

      if (wsUrl.isEmpty || token.isEmpty) {
        debugPrint('[LIVE] Empty wsUrl or token');
        CustomSnackBar.showError('Empty wsUrl or token from server');
        return;
      }

      // 2. Connect to LiveKit room
      final room = Room();

      List<RTCIceServer> iceServers = [];
      try {
        final apiClient = Get.find<ApiClient>();
        final response = await apiClient.get(
          AppUrls.turnCredentials,
          handleError: false,
          showErrorScreen: false,
        );
        if (response.isSuccess && response.body != null) {
          final data = response.body['data'];
          if (data != null && data['iceServers'] != null) {
            iceServers = (data['iceServers'] as List).map((s) {
              return RTCIceServer(
                urls: List<String>.from(s['urls'] ?? []),
                username: s['username']?.toString(),
                credential: s['credential']?.toString(),
              );
            }).toList();
            debugPrint('[LIVE] Dynamic TURN credentials loaded successfully');
          }
        }
      } catch (e) {
        debugPrint('[LIVE] Error fetching dynamic TURN credentials: $e');
      }

      if (iceServers.isEmpty) {
        debugPrint('[LIVE] Falling back to default TURN credentials');
        iceServers = [
          RTCIceServer(
            urls: [AppConstants.liveKitTurnServerUrl],
            username: AppConstants.liveKitTurnUsername,
            credential: AppConstants.liveKitTurnCredential,
          ),
        ];
      }

      await room.connect(
        wsUrl,
        token,
        connectOptions: ConnectOptions(
          rtcConfiguration: RTCConfiguration(iceServers: iceServers),
        ),
        roomOptions: const RoomOptions(
          adaptiveStream: true,
          dynacast: true,
        ),
      );
      _room = room;

      final listener = room.createListener();
      listener.on<RoomReconnectingEvent>((event) {
        if (_isDisposing) return;
        _startReconnectGraceTimer();
        if (mounted) setState(() => _isReconnecting = true);
        AudioDebugLogger.instance.logAsync(
          'LiveKit',
          'reconnecting',
          extra: {'sessionId': widget.session.id},
        );
      });
      listener.on<RoomReconnectedEvent>((event) {
        _clearReconnectState();
        AudioDebugLogger.instance.logAsync(
          'LiveKit',
          'reconnected',
          extra: {'sessionId': widget.session.id},
        );
      });
      listener.on<RoomDisconnectedEvent>((event) {
        if (_isDisposing || _intentionalDisconnect || !mounted || _room != room) {
          return;
        }
        AudioDebugLogger.instance.logAsync(
          'LiveKit',
          'disconnected',
          extra: {'sessionId': widget.session.id},
        );
        _scheduleIdempotentReconnect();
      });
      listener.on<LocalTrackPublishedEvent>((event) {
        _reportMediaStatus(event.publication, 'on');
      });
      listener.on<LocalTrackUnpublishedEvent>((event) {
        _reportMediaStatus(event.publication, 'off');
      });
      listener.on<TrackMutedEvent>((event) {
        if (event.participant == room.localParticipant) {
          _reportMediaStatus(event.publication, 'off');
        }
      });
      listener.on<TrackUnmutedEvent>((event) {
        if (event.participant == room.localParticipant) {
          _reportMediaStatus(event.publication, 'on');
        }
      });

      // 3. Create local video track with balanced capture parameters (540p 30fps)
      final videoTrack = await LocalVideoTrack.createCameraTrack(
        const CameraCaptureOptions(
          cameraPosition: CameraPosition.front,
          params: VideoParametersPresets.h540_169,
          maxFrameRate: 30.0,
        ),
      );
      final videoPub = await room.localParticipant?.publishVideoTrack(
        videoTrack,
        publishOptions: const VideoPublishOptions(
          simulcast: true,
        ),
      );
      _localVideoTrack = videoTrack;
      if (videoPub != null) {
        _reportMediaStatus(videoPub, 'on');
      }

      // 4. Create local audio track (skip if a 1-on-1 WebRTC call currently owns mic hardware)
      final callOwnsMic = _hasActiveCall();
      if (permResult.micGranted && !callOwnsMic) {
        try {
          final audioTrack = await LocalAudioTrack.create(
            const AudioCaptureOptions(
              autoGainControl: true,
              echoCancellation: true,
              noiseSuppression: true, // Turn on for better quality without much CPU overhead
            ),
          );
          final audioPub = await room.localParticipant?.publishAudioTrack(
            audioTrack,
            publishOptions: const AudioPublishOptions(
              encoding: AudioEncoding.presetSpeech, // Optimize for speech instead of MusicHighQuality
              dtx: false,
            ),
          );
          _localAudioTrack = audioTrack;
          if (audioPub != null) {
            _isMuted = false;
            await _reportMediaStatus(audioPub, 'on');
          } else {
            _isMuted = true;
          }
        } catch (audioErr) {
          debugPrint('[LIVE] Error creating/publishing initial audio track: $audioErr');
          _isMuted = true;
        }
      } else if (callOwnsMic) {
        _micPausedForCall = true;
        _isMuted = true;
      } else {
        _isMuted = true;
      }

      if (mounted) {
        setState(() {
          _isLiveKitConnected = true;
          _cameraInitRetryCount = 0; // Reset on success
        });
        _clearReconnectState();
      }

      // Apply initial mute/enable settings
      if (!_isCameraOn) {
        await _localVideoTrack?.mute();
      }
      if (_isMuted) {
        await _localAudioTrack?.mute();
      }

      // Ensure speakerphone is on after everything is setup (unless an active call controls audio routing)
      if (!callOwnsMic) {
        AudioDebugLogger.instance.cancelPendingSessionCheck();
        try {
          await AudioManager.instance.setSpeakerOutputPreferred(true, force: true);
          AudioDebugLogger.instance.logAsync(
            'LiveKit',
            'connected_speaker_preferred',
            extra: {'sessionId': widget.session.id},
          );
        } catch (e) {
          debugPrint('[LIVE] Error setting speakerphone: $e');
        }
      }
      
    } catch (e) {
      debugPrint('[LIVE] Error connecting to LiveKit / publishing: $e');
      await _disconnectLiveKit();

      // Auto-retry up to _maxCameraRetries times with backoff
      if (!_isDisposing &&
          !_intentionalDisconnect &&
          !(_reconnectGraceTimer?.isActive ?? false) &&
          _cameraInitRetryCount < _maxCameraRetries) {
        _cameraInitRetryCount++;
        final delay = Duration(milliseconds: 1200 * _cameraInitRetryCount);
        debugPrint('[LIVE] Retrying camera init (attempt $_cameraInitRetryCount) after ${delay.inMilliseconds}ms');
        await Future.delayed(delay);
        if (mounted) {
          willRetry = true;
          _isConnectingLiveKit = false; // Allow re-entry
          _initCamera();
          return;
        }
      } else {
        // All retries exhausted — show user-visible error
        debugPrint('[LIVE] Camera init failed after $_maxCameraRetries retries: $e');
        if (mounted) {
          CustomSnackBar.showError('Camera connection failed. Tap the retry button to try again.');
        }
      }
    } finally {
      if (!willRetry) {
        _isConnectingLiveKit = false;
        if (mounted) setState(() {});
      }
    }
  }

  Future<void> _disconnectLiveKit({bool updateState = true}) async {
    final hadRoom = _room != null;
    AudioDebugLogger.instance.logAsync(
      'LiveKit',
      'disconnect_start',
      extra: {'sessionId': widget.session.id, 'hadRoom': hadRoom},
    );
    final videoTrackToDispose = _localVideoTrack;
    _localVideoTrack = null;
    final audioTrackToDispose = _localAudioTrack;
    _localAudioTrack = null;

    if (videoTrackToDispose != null) {
      try {
        await videoTrackToDispose.stop();
        await videoTrackToDispose.dispose();
      } catch (e) {
        debugPrint('[LIVE] Error disposing video track: $e');
      }
    }

    if (audioTrackToDispose != null) {
      try {
        await audioTrackToDispose.stop();
        await audioTrackToDispose.dispose();
      } catch (e) {
        debugPrint('[LIVE] Error disposing audio track: $e');
      }
    }

    final roomToDispose = _room;
    _room = null;
    if (roomToDispose != null) {
      try {
        await roomToDispose.disconnect();
        await roomToDispose.dispose();
      } catch (e) {
        debugPrint('[LIVE] Error disconnecting room: $e');
      }
    }
    if (Platform.isAndroid && !_hasActiveCall()) {
      await NativeAudioRouter.resetAudioRoute();
      if (hadRoom) {
        AudioDebugLogger.instance.schedulePostSessionCheck(
          sessionType: 'livekit',
          sessionId: widget.session.id.toString(),
        );
      }
    }

    if (updateState && mounted) {
      setState(() {
        _isLiveKitConnected = false;
      });
    }
  }

  Future<void> _reportMediaStatus(
    TrackPublication? publication,
    String explicitStatus,
  ) async {
    if (publication == null) return;
    try {
      final type = publication.kind == TrackType.VIDEO ? 'camera' : 'audio';
      final apiClient = Get.find<ApiClient>();
      final url = AppUrls.reportMediaStatus(widget.session.id);
      debugPrint('[LIVE] Reporting media status: $type -> $explicitStatus');
      await apiClient.post(
        url,
        data: {'type': type, 'status': explicitStatus},
        handleError: false,
        showErrorScreen: false,
      );
    } catch (e) {
      debugPrint('[LIVE] Media status report failed: $e');
    }
  }

  Future<void> _toggleCamera() async {
    if (_isTogglingCamera) return;
    _isTogglingCamera = true;
    try {
      final publication =
          _room?.localParticipant?.videoTrackPublications.isNotEmpty == true
              ? _room!.localParticipant!.videoTrackPublications.first
              : null;
      if (publication != null) {
        final newMuted = !publication.muted;
        setState(() {
          _isCameraOn = !newMuted;
        });
        if (newMuted) {
          await publication.mute();
        } else {
          await publication.unmute();
        }
        await _reportMediaStatus(publication, newMuted ? 'off' : 'on');
      }
    } finally {
      _isTogglingCamera = false;
    }
  }

  Future<void> _cleanupAudioPublications() async {
    if (_room?.localParticipant != null) {
      final pubs = List<TrackPublication>.from(_room!.localParticipant!.audioTrackPublications);
      for (var pub in pubs) {
        try {
          await _room!.localParticipant!.removePublishedTrack(pub.sid);
        } catch (e) {
          debugPrint('[LIVE] Error removing audio publication: $e');
        }
      }
    }
    if (_localAudioTrack != null) {
      try {
        await _localAudioTrack?.stop();
        await _localAudioTrack?.dispose();
      } catch (e) {
        debugPrint('[LIVE] Error disposing local audio track: $e');
      }
      _localAudioTrack = null;
    }
  }

  bool _hasActiveCall() {
    if (!Get.isRegistered<CallController>()) return false;
    final callCtrl = Get.find<CallController>();
    return callCtrl.status.value == CallStatus.ongoing ||
        callCtrl.webrtcService.hasActiveResources;
  }

  Future<bool> _restartLiveMic() async {
    if (!mounted || _room == null) return false;
    if (_hasActiveCall()) {
      debugPrint('[LIVE] Skipping _restartLiveMic because WebRTC call still holds audio hardware');
      return false;
    }
    try {
      debugPrint('[LIVE] Restarting LiveKit microphone...');
      // 1. Wait a moment for any active WebRTC call hardware to fully release
      await Future.delayed(const Duration(milliseconds: 600));
      if (!mounted || _room == null || _hasActiveCall()) return false;

      // 2. Clean up any existing / dead audio publications safely
      await _cleanupAudioPublications();
      if (!mounted || _room == null || _hasActiveCall()) return false;

      // 3. Ensure mic permission (handles soft deny + permanentlyDenied cleanly)
      final hasMic = await AppPermissionService.ensureMicrophonePermission(
        message: 'Please allow microphone permission to go live',
        context: mounted ? context : null,
      );
      if (!hasMic) {
        debugPrint('[LIVE] Mic permission denied during _restartLiveMic');
        return false;
      }

      // 4. Create fresh LocalAudioTrack
      final audioTrack = await LocalAudioTrack.create(
        const AudioCaptureOptions(
          autoGainControl: true,
          echoCancellation: true,
          noiseSuppression: true,
        ),
      );

      // 5. Publish to room
      final audioPub = await _room?.localParticipant?.publishAudioTrack(
        audioTrack,
        publishOptions: const AudioPublishOptions(
          encoding: AudioEncoding.presetSpeech,
          dtx: false,
        ),
      );

      _localAudioTrack = audioTrack;
      if (mounted) {
        setState(() {
          _isMuted = false;
        });
      }
      if (audioPub != null) {
        await _reportMediaStatus(audioPub, 'on');
      }
      if (!_hasActiveCall()) {
        try {
          await AudioManager.instance.setSpeakerOutputPreferred(true, force: true);
        } catch (_) {}
      }
      debugPrint('[LIVE] LiveKit microphone restarted successfully!');
      return true;
    } catch (e) {
      debugPrint('[LIVE] Failed to restart live mic: $e');
      return false;
    }
  }

  Future<void> _toggleMic() async {
    if (Get.isRegistered<CallController>()) {
      final callCtrl = Get.find<CallController>();
      if (callCtrl.session.isLiveCall && callCtrl.status.value == CallStatus.ongoing) {
        CustomSnackBar.showError('Live mic is disabled during active calls.');
        return;
      }
    }
    if (_isTogglingMic) return;
    _isTogglingMic = true;
    try {
      if (_isMuted) {
        // User wants to UNMUTE (turn mic on)
        final publication =
            _room?.localParticipant?.audioTrackPublications.isNotEmpty == true
                ? _room!.localParticipant!.audioTrackPublications.first
                : null;
        if (publication != null && _localAudioTrack != null && !(_localAudioTrack?.isDisposed ?? true)) {
          try {
            await publication.unmute();
            if (mounted) {
              setState(() {
                _isMuted = false;
              });
            }
            await _reportMediaStatus(publication, 'on');
            return;
          } catch (e) {
            debugPrint('[LIVE] Error unmuting existing track: $e, will recreate');
          }
        }
        // If track is missing, disposed, or unmute failed, re-create cleanly!
        final success = await _restartLiveMic();
        if (!success && mounted) {
          CustomSnackBar.showError('Failed to turn on microphone. Please try again.');
        }
      } else {
        // User wants to MUTE (turn mic off)
        if (mounted) {
          setState(() {
            _isMuted = true;
          });
        }
        final publication =
            _room?.localParticipant?.audioTrackPublications.isNotEmpty == true
                ? _room!.localParticipant!.audioTrackPublications.first
                : null;
        if (publication != null) {
          try {
            await publication.mute();
            await _reportMediaStatus(publication, 'off');
          } catch (e) {
            debugPrint('[LIVE] Error muting publication: $e');
          }
        }
        try {
          await _localAudioTrack?.mute();
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[LIVE] Exception in _toggleMic: $e');
    } finally {
      _isTogglingMic = false;
    }
  }

  void _startReconnectGraceTimer() {
    if (_reconnectGraceTimer != null && _reconnectGraceTimer!.isActive) return;
    _reconnectGraceTimer = Timer(_reconnectGraceDuration, () {
      if (_isDisposing || _intentionalDisconnect || !mounted) return;
      _reconnectRetryTimer?.cancel();
      _reconnectRetryTimer = null;
      _intentionalDisconnect = true;
      setState(() => _isReconnecting = false);
      unawaited(_disconnectLiveKit());
      CustomSnackBar.showError('Connection lost. Please retry broadcast.');
    });
  }

  void _clearReconnectState() {
    _reconnectGraceTimer?.cancel();
    _reconnectGraceTimer = null;
    _reconnectRetryTimer?.cancel();
    _reconnectRetryTimer = null;
    _reconnectAttempts = 0;
    if (mounted) setState(() => _isReconnecting = false);
  }

  void _scheduleIdempotentReconnect() {
    if (_isDisposing || _intentionalDisconnect || !mounted) return;
    _startReconnectGraceTimer();
    setState(() {
      _isReconnecting = true;
      _isLiveKitConnected = false;
    });
    _reconnectRetryTimer?.cancel();
    final delaySec = (_reconnectAttempts < 4 ? (1 << _reconnectAttempts) : 8).clamp(1, 8);
    _reconnectAttempts++;
    _reconnectRetryTimer = Timer(Duration(seconds: delaySec), () async {
      if (_isDisposing || _intentionalDisconnect || !mounted) return;
      if (!_isConnectingLiveKit && !_isLiveKitConnected) {
        await _initCamera();
        if (_isLiveKitConnected) {
          _clearReconnectState();
        } else if (!_isDisposing &&
            !_intentionalDisconnect &&
            mounted &&
            (_reconnectGraceTimer?.isActive ?? false)) {
          _scheduleIdempotentReconnect();
        }
      }
    });
  }

  @override
  void dispose() {
    _isDisposing = true;
    _intentionalDisconnect = true;
    _reconnectGraceTimer?.cancel();
    _reconnectRetryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _callStatusWorker?.dispose();
    _simulatedCommentTimer?.cancel();
    _commentsSubscription?.cancel();
    _superChatSubscription?.cancel();
    _userJoinedSubscription?.cancel();
    _userLeftSubscription?.cancel();
    _viewerCountSubscription?.cancel();
    _scrollController.dispose();
    _controller.isRoomOpen = false;
    if (_endedExplicitly) {
      _controller.currentActiveSession.value = null;
      _controller.stopBroadcast(widget.session.id);
      _controller.stopLiveBubbleAndNotification(widget.session.id);
    } else {
      // User left screen without ending live: keep session alive for rejoin
      _controller.currentActiveSession.value = widget.session;
      _controller.showLiveBubbleAndNotification(widget.session);
    }
    unawaited(NativeAudioRouter.setLiveSessionActive(false));
    unawaited(_disconnectLiveKit(updateState: false));
    try {
      final ws = Get.find<WebSocketService>();
      ws.unsubscribeFromChannel('presence-live-session.${widget.session.id}');
    } catch (e) {
      debugPrint('[LIVE] WebSocket unsubscribe error: $e');
    }
    try {
      WakelockPlus.disable();
      if (!_hasActiveCall()) {
        ForegroundTaskService.stopService(
          ownerType: 'Live',
          expectedSessionId: widget.session.id,
        );
      }
    } catch (_) {}
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget liveStreamUI = Stack(
      children: [
        // 1. Camera View Area (Renders LiveKit VideoRenderer or fallback)
          Positioned.fill(
            child: Builder(
              builder: (context) {
                Widget cameraView = _isCameraOn && _localVideoTrack != null
                    ? VideoTrackRenderer(
                        _localVideoTrack!,
                        fit: VideoViewFit.cover,
                      )
                    : Container(
                        color: Colors.grey.shade900,
                        child: Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                _isCameraOn
                                    ? (_isConnectingLiveKit
                                        ? Icons.videocam
                                        : Icons.videocam_off_rounded)
                                    : Icons.videocam_off,
                                size: 80,
                                color: Colors.white.withOpacity(0.3),
                              ),
                              const SizedBox(height: 12),
                              AppText(
                                _isCameraOn
                                    ? (_isConnectingLiveKit
                                        ? 'Initializing camera...'
                                        : (_permissionErrorMessage ?? 'Camera failed to start'))
                                    : 'Camera is Stopped',
                                color: Colors.white70,
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                              // Show retry button when camera fails (not loading, not intentionally off)
                              if (_isCameraOn && !_isConnectingLiveKit && !_isLiveKitConnected) ...
                                [
                                  const SizedBox(height: 20),
                                  GestureDetector(
                                    onTap: () {
                                      if (!_isConnectingLiveKit) {
                                        _cameraInitRetryCount = 0;
                                        _initCamera();
                                      }
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 24,
                                        vertical: 12,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.white.withOpacity(0.15),
                                        borderRadius: BorderRadius.circular(30),
                                        border: Border.all(
                                          color: Colors.white.withOpacity(0.3),
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(
                                            Icons.refresh_rounded,
                                            color: Colors.white,
                                            size: 18,
                                          ),
                                          const SizedBox(width: 8),
                                          AppText(
                                            _permissionErrorMessage != null
                                                ? 'Allow Permission'
                                                : 'Retry Camera',
                                            color: Colors.white,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                            ],
                          ),
                        ),
                      );

                return cameraView;
              },
            ),
          ),

          // Top gradient for header visibility
          Positioned(
            top: 0, left: 0, right: 0,
            height: 120,
            child: IgnorePointer(
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.black.withOpacity(0.6), Colors.transparent],
                  ),
                ),
              ),
            ),
          ),

          // Bottom gradient for comments/inputs visibility
          Positioned(
            bottom: 0, left: 0, right: 0,
            height: 400,
            child: IgnorePointer(
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Colors.black.withOpacity(0.7), Colors.transparent],
                  ),
                ),
              ),
            ),
          ),

          // 3. Top Header Bar
          Positioned(
            top: MediaQuery.of(context).padding.top + 10,
            left: 16,
            right: 16,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Astrologer Info Panel (Avatar, Name, LIVE Badge, Viewers)
                Obx(() {
                  final user = Get.find<AuthController>().currentUser.value;
                  final name = user?.name ?? 'Astrologer';
                  final image = user?.profilePhoto;
                  final currentCount = _controller.currentActiveSession.value?.viewerCount ?? _viewerCount;

                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      // Avatar with LIVE badge
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                            child: ClipOval(
                              child: image != null && image.isNotEmpty
                                  ? CachedNetworkImage(
                                      imageUrl: image.startsWith('http') ? image : '${AppUrls.baseImageUrl}$image',
                                      fit: BoxFit.cover,
                                      errorWidget: (_, __, ___) => const Icon(Icons.person, color: Colors.grey),
                                    )
                                  : const Icon(Icons.person, color: Colors.grey),
                            ),
                          ),
                          Positioned(
                            bottom: -4,
                            left: 0,
                            right: 0,
                            child: Center(
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                decoration: BoxDecoration(
                                  color: Colors.red,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  'LIVE',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 8,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(width: 10),
                      // Name and Stats
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                name.isNotEmpty ? (name.length > 15 ? '${name.substring(0, 15)}...' : name) : 'Astrologer',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(width: 4),
                              const Icon(Icons.verified, color: Colors.blue, size: 14),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              const Icon(Icons.visibility, color: Colors.white70, size: 12),
                              const SizedBox(width: 4),
                              Text(
                                '$currentCount',
                                style: const TextStyle(color: Colors.white70, fontSize: 12),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  );
                }),

                // End Session Button
                IconButton(
                  onPressed: () {
                    showDialog(
                      context: context,
                      builder:
                          (context) => AlertDialog(
                            title: AppText('End Stream?'.tr,
                              fontWeight: FontWeight.w700,
                              fontSize: 18,
                            ),
                            content: AppText('Are you sure you want to stop broadcasting?'.tr,
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Get.back(),
                                child: AppText('Cancel'.tr,
                                  color: Colors.grey,
                                ),
                              ),
                              TextButton(
                                onPressed: () async {
                                  _endedExplicitly = true;
                                  _intentionalDisconnect = true;
                                  _reconnectGraceTimer?.cancel();
                                  _reconnectRetryTimer?.cancel();
                                  Get.back();
                                  _controller.isRoomOpen = false;
                                  await _controller.stopBroadcast(
                                    widget.session.id,
                                  );
                                  final stopped = await _controller.stopSession(
                                    widget.session.id,
                                  );
                                  if (!stopped) {
                                    _endedExplicitly = false;
                                    return;
                                  }
                                  if (mounted) {
                                    setState(() {
                                      _isCameraOn = false;
                                      _isMuted = true;
                                    });
                                  }
                                  Get.back();
                                },
                                child: AppText('End Live'.tr,
                                  color: Colors.red,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(20),
                            ),
                          ),
                    );
                  },
                  icon: const Icon(Icons.close, color: Colors.white, size: 28),
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black.withOpacity(0.5),
                  ),
                ),
              ],
            ),
          ),

          // 4. Live Comments & controls layout
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              top: false,
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Colors.transparent, Colors.black.withOpacity(0.9)],
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Title of live stream
                    AppText(
                      widget.session.title,
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                    const SizedBox(height: 4),
                    AppText(
                      widget.session.description ?? 'Broadcasting Live',
                      color: Colors.white70,
                      fontSize: 12,
                    ),
                    const SizedBox(height: 16),

                    // Real-time Comments List
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 180),
                      child: ShaderMask(
                        shaderCallback: (Rect bounds) {
                          return const LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.transparent, Colors.white],
                            stops: [0.0, 0.25],
                          ).createShader(bounds);
                        },
                        blendMode: BlendMode.dstIn,
                        child: ListView.builder(
                          shrinkWrap: true,
                          controller: _scrollController,
                          itemCount: _comments.length,
                          itemBuilder: (context, index) {
                            final c = _comments[index];

                            final avatarUrl =
                                (c.userAvatar != null &&
                                        c.userAvatar!.isNotEmpty)
                                    ? (c.userAvatar!.startsWith('http')
                                        ? c.userAvatar!
                                        : '${AppUrls.baseImageUrl}${c.userAvatar}')
                                    : null;

                            return Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipOval(
                                    child: Container(
                                      width: 24,
                                      height: 24,
                                      color: Colors.grey.shade800,
                                      child:
                                          avatarUrl != null
                                              ? CustomImageWidget(
                                                imagePath: avatarUrl,
                                                fit: BoxFit.cover,
                                                fallbackWidget: const Icon(
                                                  Icons.person,
                                                  size: 12,
                                                  color: Colors.white,
                                                ),
                                              )
                                              : const Icon(
                                                Icons.person,
                                                size: 12,
                                                color: Colors.white,
                                              ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: RichText(
                                      text: TextSpan(
                                        children: [
                                          TextSpan(
                                            text:
                                                c.isSystem
                                                    ? '${c.user} '
                                                    : '${c.user}: ',
                                            style: const TextStyle(
                                              color: Colors.amber,
                                              fontWeight: FontWeight.bold,
                                              fontSize: 13,
                                            ),
                                          ),
                                          TextSpan(
                                            text: c.message,
                                            style: TextStyle(
                                              color:
                                                  c.isSystem
                                                      ? Colors.white70
                                                      : Colors.white,
                                              fontSize: 13,
                                              fontStyle:
                                                  c.isSystem
                                                      ? FontStyle.italic
                                                      : FontStyle.normal,
                                            ),
                                          ),
                                          if (c.giftIconUrl != null)
                                            WidgetSpan(
                                              alignment:
                                                  PlaceholderAlignment.middle,
                                              child: Padding(
                                                padding: const EdgeInsets.only(
                                                  left: 4,
                                                ),
                                                child: CustomImageWidget(
                                                  imagePath: c.giftIconUrl!,
                                                  width: 24,
                                                  height: 24,
                                                  fallbackWidget: const Icon(
                                                    Icons.card_giftcard,
                                                    size: 20,
                                                    color: Colors.orange,
                                                  ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Controls Area
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        // Camera on/off
                        _buildControlButton(
                          icon:
                              _isCameraOn ? Icons.videocam : Icons.videocam_off,
                          color: _isCameraOn ? Colors.white24 : Colors.red,
                          onPressed: _toggleCamera,
                        ),

                        // Flip Camera
                        _buildControlButton(
                          icon: Icons.switch_camera_rounded,
                          color: Colors.white24,
                          onPressed: () {
                            final track = _localVideoTrack;
                            if (track != null) {
                              Helper.switchCamera(track.mediaStreamTrack);
                            }
                          },
                        ),

                        // Mute microphone
                        _buildControlButton(
                          icon: _isMuted ? Icons.mic_off : Icons.mic,
                          color: _isMuted ? Colors.red : Colors.white24,
                          onPressed: _toggleMic,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),

          if (_isReconnecting)
            Positioned(
              top: MediaQuery.of(context).padding.top + 64,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: Colors.amber.withValues(alpha: 0.8),
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              Colors.amber,
                            ),
                          ),
                        ),
                        SizedBox(width: 8),
                        Text(
                          'Reconnecting...',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

          ..._giftAnimations,
        ],
      );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _showLeaveOrEndDialog();
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: Obx(() {
        final callCtrl = Get.isRegistered<CallController>() ? Get.find<CallController>() : null;
        if (callCtrl != null) {
          final status = callCtrl.status.value;
          bool isCallActive = callCtrl.session.isLiveCall && status == CallStatus.ongoing;
          if (isCallActive) {
            return Column(
              children: [
                Expanded(child: liveStreamUI),
                Expanded(child: _buildActiveCallUI(callCtrl)),
              ],
            );
          }
        }
        return liveStreamUI;
      }),
      ),
    );
  }

  Future<void> _showLeaveOrEndDialog() async {
    if (_isExitDialogOpen || !mounted) return;
    _isExitDialogOpen = true;
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        title: AppText(
          'Leave Live Room?'.tr,
          fontWeight: FontWeight.w700,
          fontSize: 18,
        ),
        content: AppText(
          'Your live session will stay active so you can rejoin from Home, or end it now for everyone.'
              .tr,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop('cancel'),
            child: AppText('Cancel'.tr, color: Colors.grey),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('minimize'),
            child: AppText(
              'Keep Live Running'.tr,
              color: Colors.green.shade700,
              fontWeight: FontWeight.w700,
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop('end'),
            child: AppText(
              'End Live'.tr,
              color: Colors.red,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
    _isExitDialogOpen = false;
    if (!mounted) return;

    if (choice == 'minimize') {
      _endedExplicitly = false;
      _intentionalDisconnect = true;
      _controller.currentActiveSession.value = widget.session;
      _controller.showLiveBubbleAndNotification(widget.session);
      Navigator.of(context).pop();
    } else if (choice == 'end') {
      _endedExplicitly = true;
      _intentionalDisconnect = true;
      _reconnectGraceTimer?.cancel();
      _reconnectRetryTimer?.cancel();
      _controller.isRoomOpen = false;
      await _controller.stopBroadcast(widget.session.id);
      final stopped = await _controller.stopSession(widget.session.id);
      if (!stopped) {
        _endedExplicitly = false;
        return;
      }
      if (mounted) {
        setState(() {
          _isCameraOn = false;
          _isMuted = true;
        });
        Navigator.of(context).pop();
      }
    }
  }

  Widget _buildControlButton({
    required IconData icon,
    required Color color,
    required VoidCallback onPressed,
  }) {
    return Container(
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      child: IconButton(
        onPressed: onPressed,
        icon: Icon(icon, color: Colors.white, size: 24),
        padding: const EdgeInsets.all(12),
      ),
    );
  }
}

class LiveComment {
  final String user;
  final String message;
  final String? userAvatar;
  final String? giftIconUrl;
  final bool isSystem;

  LiveComment({
    required this.user,
    required this.message,
    this.userAvatar,
    this.giftIconUrl,
    this.isSystem = false,
  });
}

class _FloatingGiftAnimation extends StatefulWidget {
  final String giftIconUrl;
  final String senderName;
  final String giftName;
  final VoidCallback onComplete;

  const _FloatingGiftAnimation({
    super.key,
    required this.giftIconUrl,
    required this.senderName,
    required this.giftName,
    required this.onComplete,
  });

  @override
  State<_FloatingGiftAnimation> createState() => _FloatingGiftAnimationState();
}

class _FloatingGiftAnimationState extends State<_FloatingGiftAnimation>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;
  late Animation<double> _opacityAnimation;
  late Animation<Offset> _slideAnimation;
  late Animation<double> _rotationAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3000),
    );

    _scaleAnimation = TweenSequence<double>([
      TweenSequenceItem(
        tween: Tween(
          begin: 0.0,
          end: 1.1,
        ).chain(CurveTween(curve: Curves.easeOutBack)),
        weight: 15,
      ),
      TweenSequenceItem(
        tween: Tween(
          begin: 1.1,
          end: 1.0,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 10,
      ),
      TweenSequenceItem(tween: ConstantTween(1.0), weight: 60),
      TweenSequenceItem(
        tween: Tween(
          begin: 1.0,
          end: 0.0,
        ).chain(CurveTween(curve: Curves.easeInBack)),
        weight: 15,
      ),
    ]).animate(_controller);

    _opacityAnimation = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 0.0, end: 1.0), weight: 10),
      TweenSequenceItem(tween: ConstantTween(1.0), weight: 75),
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 0.0), weight: 15),
    ]).animate(_controller);

    _slideAnimation = Tween<Offset>(
      begin: const Offset(0, 0.4),
      end: const Offset(0, -0.6),
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOut));

    _rotationAnimation = TweenSequence<double>([
      TweenSequenceItem(tween: ConstantTween(0.0), weight: 20),
      TweenSequenceItem(
        tween: Tween(
          begin: 0.0,
          end: 0.08,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 10,
      ),
      TweenSequenceItem(
        tween: Tween(
          begin: 0.08,
          end: -0.08,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 20,
      ),
      TweenSequenceItem(
        tween: Tween(
          begin: -0.08,
          end: 0.05,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 20,
      ),
      TweenSequenceItem(
        tween: Tween(
          begin: 0.05,
          end: 0.0,
        ).chain(CurveTween(curve: Curves.easeInOut)),
        weight: 10,
      ),
      TweenSequenceItem(tween: ConstantTween(0.0), weight: 20),
    ]).animate(_controller);

    _controller.forward().then((_) {
      widget.onComplete();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: Center(
        child: SlideTransition(
          position: _slideAnimation,
          child: FadeTransition(
            opacity: _opacityAnimation,
            child: ScaleTransition(
              scale: _scaleAnimation,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  RotationTransition(
                    turns: _rotationAnimation,
                    child: CustomImageWidget(
                      imagePath: widget.giftIconUrl,
                      width: 90,
                      height: 90,
                      fallbackWidget: const Icon(
                        Icons.card_giftcard,
                        size: 60,
                        color: Colors.orange,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          Colors.orange.shade700.withOpacity(0.8),
                          Colors.red.shade600.withOpacity(0.8),
                        ],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(30),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.3),
                          blurRadius: 8,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.star, color: Colors.yellow, size: 14),
                        const SizedBox(width: 6),
                        Text(
                          '${widget.senderName} sent ${widget.giftName}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.3,
                          ),
                        ),
                        const SizedBox(width: 6),
                        const Icon(Icons.star, color: Colors.yellow, size: 14),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

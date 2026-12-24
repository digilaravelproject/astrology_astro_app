import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:get/get.dart' hide navigator;
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/core/services/webrtc/native_audio_router.dart';
import 'package:astro_astrologer/core/services/webrtc/call_recovery_guards.dart';
import 'package:astro_astrologer/core/services/diagnostics/audio_debug_logger.dart';
import 'package:astro_astrologer/core/utils/logger.dart';

class WebRTCService {
  RTCPeerConnection? peerConnection;
  MediaStream? localStream;
  MediaStream? remoteStream;
  Function(MediaStream)? onRemoteStreamAdded;
  Function(RTCIceConnectionState)? onConnectionStateChanged;

  bool _isRemoteDescriptionSet = false;
  bool _androidAudioConfigured = false;
  bool _isDisposing = false;
  Completer<void>? _disposeCompleter;
  Completer<void>? _localStreamInitCompleter;
  DateTime? _lastMuteRecoveryTime;

  final RxInt currentPingMs = 0.obs;
  final RxBool isMicSilencedBySystem = false.obs;
  Timer? _pingTimer;
  Timer? _resumeSilConfirmTimer;
  Timer? _iceCheckingWatchdogTimer;
  final List<RTCIceCandidate> _remoteCandidateQueue = [];
  final Set<String> _seenRemoteCandidates = <String>{};
  final Set<String> _configuredRemoteTrackIds = <String>{};
  int _rtpTelemetryTicks = 0;
  int _consecutiveZeroOutTicks = 0;
  bool _attemptedZeroMicRecovery = false;
  int? _lastInLost;
  int? _pcSessionId;
  int? get pcSessionId => _pcSessionId;
  num? _lastOutEnergy;
  int _iceRestartAttempts = 0;
  bool _isHandlingOffer = false;
  String? _pendingIncomingOffer;
  bool _hasEverConnected = false;
  StreamSubscription<int>? _focusSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  String? _lastConnectivitySignature;
  final RxBool isAudioFocusLost = false.obs;
  Map<String, dynamic>? _cachedDynamicIceConfig;
  DateTime? _cachedDynamicIceConfigAt;
  static const int _maxIceRestartAttempts = 3;
  static const bool _isPolitePeer = false; // Astrologer is impolite peer for SDP glare resolution

  bool get isStreamInitializing =>
      _localStreamInitCompleter != null && !_localStreamInitCompleter!.isCompleted;

  bool get hasEverConnected => _hasEverConnected;

  Future<void> prewarmIceConfig() async {
    try {
      await _resolveIceConfig();
    } catch (_) {}
  }

  bool get hasActiveResources =>
      peerConnection != null ||
      localStream != null ||
      remoteStream != null ||
      _activeSessionId != null ||
      _androidAudioConfigured ||
      _speakerConfigured;

  final Map<String, dynamic> _iceConfig = {
    'iceServers': [
      {
        'urls': [
          AppConstants.webrtcStunServer,
          'stun:stun1.l.google.com:19302',
        ],
      },
      {
        'urls': [
          AppConstants.liveKitTurnServerUrl,
          '${AppConstants.liveKitTurnServerUrl}?transport=udp',
          '${AppConstants.liveKitTurnServerUrl}?transport=tcp',
        ],
        'username': AppConstants.liveKitTurnUsername,
        'credential': AppConstants.liveKitTurnCredential,
      },
    ],
    'sdpSemantics': 'unified-plan',
    'iceCandidatePoolSize': 2,
  };

  /// Fetches short-lived dynamic ICE/TURN servers from the authenticated backend
  /// endpoint, falling back cleanly to [_iceConfig] if unavailable or slow.
  Future<Map<String, dynamic>> _resolveIceConfig() async {
    final now = DateTime.now();
    if (_cachedDynamicIceConfig != null &&
        _cachedDynamicIceConfigAt != null &&
        now.difference(_cachedDynamicIceConfigAt!).inMinutes < 10) {
      return _cachedDynamicIceConfig!;
    }
    try {
      if (!Get.isRegistered<ApiClient>()) return _iceConfig;
      final apiClient = Get.find<ApiClient>();
      final resp = await apiClient
          .get(AppUrls.turnCredentials, handleError: false, showErrorScreen: false)
          .timeout(const Duration(seconds: 3));
      if (resp.isSuccess && resp.body is Map) {
        final body = resp.body as Map;
        final data = body['data'] is Map ? body['data'] as Map : body;
        final rawServers = data['iceServers'];
        if (rawServers is List && rawServers.isNotEmpty) {
          final parsed = rawServers
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
          if (parsed.isNotEmpty) {
            final config = <String, dynamic>{
              'iceServers': parsed,
              'sdpSemantics': 'unified-plan',
              'iceCandidatePoolSize': 2,
            };
            _cachedDynamicIceConfig = config;
            _cachedDynamicIceConfigAt = now;
            return config;
          }
        }
      }
    } catch (e) {
      Logger.w('WebRTCService: Dynamic TURN fetch failed, using fallback -> $e');
    }
    return _iceConfig;
  }

  void _startRuntimeMonitors() {
    _focusSub?.cancel();
    _focusSub = NativeAudioRouter.audioFocusStream.stream.listen((focusCode) {
      if (_isDisposing || peerConnection == null) return;
      if (focusCode == -1 || focusCode == -2) {
        isAudioFocusLost.value = true;
      } else if (focusCode == 1) {
        isAudioFocusLost.value = false;
        if (!currentMuteState) {
          _ensureTracksAudioActive();
        }
        toggleSpeaker(currentSpeakerState, force: false);
      }
    });

    _connectivitySub?.cancel();
    _lastConnectivitySignature = null;
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      if (_isDisposing || peerConnection == null || _activeSessionId == null) {
        return;
      }
      final sig = (results.map((r) => r.name).toList()..sort()).join(',');
      if (_lastConnectivitySignature == null) {
        _lastConnectivitySignature = sig;
        return;
      }
      if (sig == _lastConnectivitySignature) return;
      final prev = _lastConnectivitySignature;
      _lastConnectivitySignature = sig;
      final hasNetwork = results.any((r) => r != ConnectivityResult.none);
      if (hasNetwork && _hasEverConnected) {
        AudioDebugLogger.instance.logAsync(
          'WebRTCService',
          'network_changed_ice_restart',
          captureSnapshot: false,
          extra: {'sessionId': _activeSessionId, 'from': prev, 'to': sig},
        );
        _iceRestartAttempts = 0;
        _lastIceRestartTime = null;
        _scheduleIceRestart();
      }
    });
  }

  final Map<String, dynamic> _constraints = {
    'mandatory': {'OfferToReceiveAudio': true, 'OfferToReceiveVideo': false},
    'optional': [],
  };

  Future<void> _disposeMediaAndPeerConnection() async {
    _stopPingTimer();
    _focusSub?.cancel();
    _focusSub = null;
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _lastConnectivitySignature = null;
    isAudioFocusLost.value = false;
    _iceRecoveryTimer?.cancel();
    _iceRecoveryTimer = null;
    _isRestartingIce = false;
    _lastIceRestartTime = null;
    _lastMuteRecoveryTime = null;
    _configuredRemoteTrackIds.clear();
    _consecutiveZeroOutTicks = 0;
    _attemptedZeroMicRecovery = false;
    _lastOutEnergy = null;
    _iceRestartAttempts = 0;
    _isHandlingOffer = false;
    _pendingIncomingOffer = null;
    _hasEverConnected = false;
    _isRemoteDescriptionSet = false;
    _remoteCandidateQueue.clear();
    _seenRemoteCandidates.clear();

    final local = localStream;
    localStream = null;
    if (local != null) {
      for (final track in local.getTracks()) {
        try {
          track.onMute = null;
          await track.stop();
        } catch (_) {}
      }
      try {
        await local.dispose();
      } catch (_) {}
    }

    final remote = remoteStream;
    remoteStream = null;
    if (remote != null) {
      for (final track in remote.getTracks()) {
        try {
          track.onMute = null;
          await track.stop();
        } catch (_) {}
      }
      try {
        await remote.dispose();
      } catch (_) {}
    }

    final pc = peerConnection;
    peerConnection = null;
    _pcSessionId = null;
    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {}
      try {
        await pc.dispose();
      } catch (_) {}
    }
  }

  Future<void> initLocalStream() async {
    if (_disposeCompleter != null && !_disposeCompleter!.isCompleted) {
      await _disposeCompleter!.future;
    }
    if (_localStreamInitCompleter != null && !_localStreamInitCompleter!.isCompleted) {
      await _localStreamInitCompleter!.future;
      if (localStream != null) return;
    }
    final completer = Completer<void>();
    _localStreamInitCompleter = completer;
    try {
      AudioDebugLogger.instance.cancelPendingSessionCheck();
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'initLocalStream_start',
        extra: {'sessionId': _activeSessionId},
      );

      // Ensure any stale local MediaStream/AudioTrack is disposed before requesting a new mic capture
      final staleLocal = localStream;
      localStream = null;
      if (staleLocal != null) {
        for (final track in staleLocal.getTracks()) {
          try {
            track.onMute = null;
            await track.stop();
          } catch (_) {}
        }
        try {
          await staleLocal.dispose();
        } catch (_) {}
      }

      await _configureAndroidAudio();
      final Map<String, dynamic> mediaConstraints = {
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': true,
          'mandatory': {
            'googEchoCancellation': true, // Speaker acoustic echo cancellation
            'googAutoGainControl': true,
            'googAutoGainControl2': false, // Disable AGC2 to prevent clipping & metallic comb-filtering on Xiaomi/Redmi
            'googNoiseSuppression': true, // Background noise suppression
            'googHighpassFilter': true, // Removes low frequency rumble
            'googTypingNoiseDetection': false,
          },
          'optional': [],
        },
        'video': false,
      };
      localStream = await navigator.mediaDevices.getUserMedia(mediaConstraints);
      Logger.d('WebRTCService: Local audio stream initialized successfully.');

      localStream!.getAudioTracks().forEach((track) {
        track.onMute = () {
          Logger.w('WebRTCService: Local audio track MUTED by system/OS! Auto-recovering...');
          _recoverFromSystemMute(track);
        };
      });

      // Apply current mute and configure single clean audio route via toggleSpeaker/initAudioSession
      toggleMute(currentMuteState);
      await initAudioSession();
    } catch (e) {
      Logger.e('WebRTCService: Error initializing local stream -> $e');
      if (peerConnection == null && localStream == null) {
        _androidAudioConfigured = false;
        _speakerConfigured = false;
        if (Platform.isAndroid) {
          try {
            await NativeAudioRouter.resetAudioRoute();
          } catch (_) {}
        }
      }
      rethrow;
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      if (identical(_localStreamInitCompleter, completer)) {
        _localStreamInitCompleter = null;
      }
    }
  }

  int? _activeSessionId;
  final List<RTCIceCandidate> _queuedIceCandidates = [];
  Timer? _iceRecoveryTimer;
  bool _isRestartingIce = false;
  DateTime? _lastIceRestartTime;

  int? get activeSessionId => _activeSessionId;
  set activeSessionId(int? id) {
    _activeSessionId = id;
    if (id != null && id > 0 && _queuedIceCandidates.isNotEmpty) {
      Logger.d(
        'WebRTCService: Flushing ${_queuedIceCandidates.length} queued ICE candidates for session $id.',
      );
      for (var candidate in _queuedIceCandidates) {
        _sendIceCandidate(id, candidate);
      }
      _queuedIceCandidates.clear();
    }
  }

  void _attachPeerConnectionListeners(RTCPeerConnection pc, int sessionId) {
    pc.onIceCandidate = (candidate) {
      if (_isDisposing || !identical(pc, peerConnection)) return;
      final currentId = activeSessionId ?? sessionId;
      _sendIceCandidate(currentId, candidate);
    };

    pc.onIceConnectionState = (state) {
      if (_isDisposing || !identical(pc, peerConnection)) return;
      Logger.d('WebRTCService: ICE Connection state changed -> $state');
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'ice_state',
        captureSnapshot: false,
        extra: {
          'sessionId': activeSessionId ?? sessionId,
          'state': state.name,
        },
      );
      if (state == RTCIceConnectionState.RTCIceConnectionStateChecking) {
        _iceCheckingWatchdogTimer?.cancel();
        _iceCheckingWatchdogTimer = Timer(
          const Duration(milliseconds: 4500),
          () async {
            if (_isDisposing || !identical(pc, peerConnection)) return;
            if (pc.iceConnectionState !=
                RTCIceConnectionState.RTCIceConnectionStateChecking) {
              return;
            }
            try {
              final stats = await pc.getStats();
              final localCands = <String>{};
              final remoteCands = <String>{};
              for (final report in stats) {
                final candType = report.values['candidateType']?.toString();
                if (candType == null || candType.isEmpty) continue;
                if (report.type == 'local-candidate') {
                  localCands.add(candType);
                } else if (report.type == 'remote-candidate') {
                  remoteCands.add(candType);
                }
              }
              AudioDebugLogger.instance.logAsync(
                'WebRTCService',
                'checking_stall_candidates',
                captureSnapshot: false,
                extra: {
                  'sessionId': activeSessionId ?? sessionId,
                  'local': localCands.isEmpty ? 'none' : localCands.join(','),
                  'remote': remoteCands.isEmpty ? 'none' : remoteCands.join(','),
                },
              );
            } catch (_) {}
          },
        );
      } else {
        _iceCheckingWatchdogTimer?.cancel();
        _iceCheckingWatchdogTimer = null;
      }
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected) {
        _hasEverConnected = true;
        _iceRecoveryTimer?.cancel();
        _iceRecoveryTimer = null;
        _iceRestartAttempts = 0;
        _ensureTracksAudioActive();
        _startPingTimer();
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _stopPingTimer();
        _scheduleIceRestart();
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateClosed) {
        _iceRecoveryTimer?.cancel();
        _iceRecoveryTimer = null;
        _stopPingTimer();
      }
      if (onConnectionStateChanged != null) {
        onConnectionStateChanged!(state);
      }
    };

    pc.onConnectionState = (state) {
      if (_isDisposing || !identical(pc, peerConnection)) return;
      Logger.d('WebRTCService: Peer connection state changed -> $state');
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'pc_state',
        captureSnapshot: false,
        extra: {
          'sessionId': activeSessionId ?? sessionId,
          'state': state.name,
        },
      );
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _hasEverConnected = true;
        _iceRecoveryTimer?.cancel();
        _iceRecoveryTimer = null;
        _iceRestartAttempts = 0;
        _ensureTracksAudioActive();
        _startPingTimer();
        if (!_speakerConfigured) {
          toggleSpeaker(currentSpeakerState);
        }
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _scheduleIceRestart();
      }
    };

    pc.onAddStream = (stream) {
      Logger.d('WebRTCService: Remote stream added via onAddStream.');
      _attachRemoteAudio(stream);
    };

    pc.onTrack = (event) async {
      Logger.d('WebRTCService: Remote track added via onTrack: ${event.track.kind}');
      MediaStream? targetStream =
          event.streams.isNotEmpty ? event.streams[0] : remoteStream;
      if (targetStream == null) {
        try {
          targetStream = await createLocalMediaStream('remote_stream_${event.track.id}');
        } catch (e) {
          Logger.e('WebRTCService: Error creating fallback remote stream -> $e');
        }
      }
      if (targetStream != null) {
        try {
          if (!targetStream.getTracks().any((t) => t.id == event.track.id)) {
            targetStream.addTrack(event.track);
          }
        } catch (_) {}
        _attachRemoteAudio(targetStream, fallbackTrack: event.track);
      }
    };
  }

  Future<RTCSessionDescription> createOffer(int sessionId) async {
    try {
      if (_disposeCompleter != null && !_disposeCompleter!.isCompleted) {
        await _disposeCompleter!.future;
      }
      if (peerConnection != null || localStream != null || remoteStream != null) {
        await _disposeMediaAndPeerConnection();
      }
      _speakerConfigured = false;
      activeSessionId = sessionId;
      await initLocalStream();
      if (_isDisposing) {
        throw StateError('WebRTCService disposed during createOffer');
      }
      final iceConfig = await _resolveIceConfig();
      if (_isDisposing) {
        throw StateError('WebRTCService disposed during ICE config fetch');
      }
      peerConnection = await createPeerConnection(iceConfig, _constraints);
      _pcSessionId = sessionId;
      _attachPeerConnectionListeners(peerConnection!, sessionId);
      _startRuntimeMonitors();

      // Add local tracks
      localStream!.getTracks().forEach((track) {
        peerConnection!.addTrack(track, localStream!);
      });

      RTCSessionDescription offer = await peerConnection!.createOffer(
        _constraints,
      );
      final optimizedSdp = optimizeSdpForAudio(offer.sdp ?? '');
      final modifiedOffer = RTCSessionDescription(optimizedSdp, offer.type);
      await peerConnection!.setLocalDescription(modifiedOffer);
      Logger.d('WebRTCService: SDP Offer created & optimized for Opus FEC.');
      return modifiedOffer;
    } catch (e) {
      Logger.e('WebRTCService: Error creating offer -> $e');
      rethrow;
    }
  }

  String _normalizeSdp(String sdp) {
    String cleanSdp = sdp.trim();
    if (cleanSdp.startsWith('"') && cleanSdp.endsWith('"')) {
      cleanSdp = cleanSdp.substring(1, cleanSdp.length - 1);
    }

    // Convert all escaped newlines to standard LF
    cleanSdp = cleanSdp
        .replaceAll('\\r\\n', '\n')
        .replaceAll('\\n', '\n')
        .replaceAll('\\r', '\n')
        .replaceAll(r'\r\n', '\n')
        .replaceAll(r'\n', '\n')
        .replaceAll(r'\r', '\n');

    // Split by LF and join using CRLF to ensure every line ends with \r\n
    List<String> lines = cleanSdp.split('\n');
    return lines
            .map((line) => line.trim())
            .where((line) => line.isNotEmpty)
            .join('\r\n') +
        '\r\n';
  }

  String fixAudioCodec(String sdp) {
    if (sdp.isEmpty) return sdp;

    // Check if already optimized with current params
    if (sdp.contains('maxaveragebitrate=32000') &&
        sdp.contains('usedtx=0') &&
        sdp.contains('sprop-stereo=0')) {
      return sdp;
    }

    // Keep usedtx=0 for continuous 50 pkt/s voice + FEC so soft syllables aren't clipped on BT_SCO/speakerphone.
    const opusParams = 'useinbandfec=1; usedtx=0; stereo=0; sprop-stereo=0; ptime=20; minptime=10; maxaveragebitrate=32000; maxplaybackrate=48000; sprop-maxcapturerate=48000';

    // Find the Opus payload type number (e.g. 111)
    final opusMatch = RegExp(r'a=rtpmap:(\d+)\s+opus/48000', caseSensitive: false).firstMatch(sdp);
    if (opusMatch != null) {
      final pt = opusMatch.group(1);
      final fmtpRegex = RegExp('a=fmtp:$pt([^\r\n]*)');
      if (fmtpRegex.hasMatch(sdp)) {
        sdp = sdp.replaceAllMapped(
          fmtpRegex,
          (match) => 'a=fmtp:$pt $opusParams',
        );
      } else {
        sdp = sdp.replaceFirst(
          RegExp('a=rtpmap:$pt\\s+opus/48000/2', caseSensitive: false),
          'a=rtpmap:$pt opus/48000/2\r\na=fmtp:$pt $opusParams',
        );
      }
    }
    return sdp;
  }

  String optimizeSdpForAudio(String sdp) => fixAudioCodec(sdp);

  Future<void> setRemoteAnswer(String answerSdp) async {
    try {
      if (peerConnection == null) {
        Logger.e(
          'WebRTCService: peerConnection is null. Cannot set remote answer.',
        );
        return;
      }
      if (peerConnection!.signalingState !=
          RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        Logger.d(
          'WebRTCService: Skipping remote answer (signalingState=${peerConnection!.signalingState}).',
        );
        return;
      }
      final normalized = _normalizeSdp(answerSdp);
      final optimizedAnswerSdp = optimizeSdpForAudio(normalized);
      RTCSessionDescription answer = RTCSessionDescription(
        optimizedAnswerSdp,
        'answer',
      );
      await peerConnection!.setRemoteDescription(answer);
      _isRemoteDescriptionSet = true;
      Logger.d('WebRTCService: Remote Answer SDP set successfully (FEC optimized).');
      _flushRemoteCandidates();
    } catch (e) {
      Logger.e('WebRTCService: Error setting remote answer -> $e');
      rethrow;
    }
  }

  Future<RTCSessionDescription> acceptOffer(
    int sessionId,
    String offerSdp,
  ) async {
    try {
      if (_disposeCompleter != null && !_disposeCompleter!.isCompleted) {
        await _disposeCompleter!.future;
      }
      if (peerConnection != null || localStream != null || remoteStream != null) {
        await _disposeMediaAndPeerConnection();
      }
      _speakerConfigured = false;
      activeSessionId = sessionId;
      await initLocalStream();
      if (_isDisposing) {
        throw StateError('WebRTCService disposed during acceptOffer');
      }
      final iceConfig = await _resolveIceConfig();
      if (_isDisposing) {
        throw StateError('WebRTCService disposed during ICE config fetch');
      }
      peerConnection = await createPeerConnection(iceConfig, _constraints);
      _pcSessionId = sessionId;
      _attachPeerConnectionListeners(peerConnection!, sessionId);
      _startRuntimeMonitors();

      // Add local tracks
      localStream!.getTracks().forEach((track) {
        peerConnection!.addTrack(track, localStream!);
      });

      final normalized = _normalizeSdp(offerSdp);
      final optimizedOfferSdp = fixAudioCodec(normalized);
      Logger.d('WebRTCService: normalized SDP length: ${normalized.length}');
      Logger.d('WebRTCService: normalized SDP value: $normalized');
      RTCSessionDescription offer = RTCSessionDescription(optimizedOfferSdp, 'offer');
      await peerConnection!.setRemoteDescription(offer);
      _isRemoteDescriptionSet = true;
      _flushRemoteCandidates();

      RTCSessionDescription answer = await peerConnection!.createAnswer(
        _constraints,
      );
      final optimizedAnswerSdp = fixAudioCodec(answer.sdp ?? '');
      final modifiedAnswer = RTCSessionDescription(optimizedAnswerSdp, answer.type);
      await peerConnection!.setLocalDescription(modifiedAnswer);

      Logger.d('WebRTCService: SDP Answer created & set as local (FEC optimized).');
      return modifiedAnswer;
    } catch (e) {
      Logger.e('WebRTCService: Error accepting offer -> $e');
      rethrow;
    }
  }

  Future<void> addRemoteCandidate(dynamic candidateData) async {
    try {
      if (candidateData == null) return;
      Map<String, dynamic> candidateMap;
      if (candidateData is Map) {
        candidateMap = Map<String, dynamic>.from(candidateData);
      } else {
        try {
          candidateMap = jsonDecode(candidateData.toString());
        } catch (e) {
          // If it's a plain string, wrap it
          candidateMap = {'candidate': candidateData.toString(), 'sdpMid': '0', 'sdpMLineIndex': 0};
        }
      }

      final candidateStr = candidateMap['candidate']?.toString() ??
          candidateMap['iceCandidate']?.toString() ??
          '';

      if (candidateStr.trim().isEmpty) {
        Logger.d('WebRTCService: Candidate string is empty, skipping.');
        return;
      }

      final sdpMid = candidateMap['sdpMid']?.toString() ?? '0';
      final sdpMLineIndex = candidateMap['sdpMLineIndex'] is int
          ? candidateMap['sdpMLineIndex']
          : int.tryParse(candidateMap['sdpMLineIndex']?.toString() ?? '') ?? 0;
      final dedupeKey = '$sdpMid|$sdpMLineIndex|${candidateStr.trim()}';
      if (!_seenRemoteCandidates.add(dedupeKey)) {
        return;
      }

      RTCIceCandidate candidate = RTCIceCandidate(
        candidateStr,
        sdpMid,
        sdpMLineIndex,
      );

      // Make sure karein ki peerConnection.addCandidate(candidate) tabhi call ho
      // jab setRemoteDescription complete ho chuka ho.
      if (peerConnection != null && _isRemoteDescriptionSet) {
        await peerConnection!.addCandidate(candidate);
        Logger.d('WebRTCService: Ice Candidate added successfully.');
      } else {
        _remoteCandidateQueue.add(candidate);
        Logger.d(
          'WebRTCService: Queued remote ICE candidate (setRemoteDescription not ready). Total queued: ${_remoteCandidateQueue.length}',
        );
      }
    } catch (e) {
      Logger.e('WebRTCService: Error adding remote candidate -> $e');
    }
  }

  void _flushRemoteCandidates() {
    if (_remoteCandidateQueue.isNotEmpty) {
      Logger.d(
        'WebRTCService: Flushing ${_remoteCandidateQueue.length} queued remote candidates.',
      );
      for (var candidate in _remoteCandidateQueue) {
        peerConnection?.addCandidate(candidate).catchError((e) {
          Logger.e(
            'WebRTCService: Error adding flushed remote candidate -> $e',
          );
        });
      }
      _remoteCandidateQueue.clear();
    }
  }

  bool currentMuteState = false;
  bool currentSpeakerState = false;
  bool _speakerConfigured = false;

  void toggleMute(bool isMuted) {
    currentMuteState = isMuted;
    if (localStream != null) {
      localStream!.getAudioTracks().forEach((track) {
        track.enabled = !isMuted;
      });
      Logger.d('WebRTCService: Microphones enabled = ${!isMuted}');
    }
  }

  Future<void> _configureAndroidAudio() async {
    if (!Platform.isAndroid || _androidAudioConfigured) return;
    _androidAudioConfigured = true;
    AudioDebugLogger.instance.logAsync('WebRTCService', 'configureAndroidAudio_start');
    final androidAudioConfig = AndroidAudioConfiguration(
      manageAudioFocus: false,
      androidAudioMode: AndroidAudioMode.inCommunication,
      androidAudioFocusMode: AndroidAudioFocusMode.gainTransient,
      androidAudioStreamType: AndroidAudioStreamType.voiceCall,
      androidAudioAttributesUsageType: AndroidAudioAttributesUsageType.voiceCommunication,
      androidAudioAttributesContentType: AndroidAudioAttributesContentType.speech,
    );
    try {
      await WebRTC.initialize(
        options: {
          'androidUseHardwareAudioProcessing':
              AppConstants.useHardwareAudioProcessing,
          'androidAudioConfiguration': androidAudioConfig.toMap(),
        },
      );
    } catch (e) {
      Logger.w('WebRTCService: WebRTC.initialize skipped -> $e');
    }
    try {
      await Helper.setAndroidAudioConfiguration(androidAudioConfig);
    } catch (e) {
      Logger.w('WebRTCService: setAndroidAudioConfiguration skipped -> $e');
    }
  }

  void _recoverFromSystemMute(MediaStreamTrack track, {bool isRemote = false}) {
    if (peerConnection == null || _activeSessionId == null) return;
    if (!isRemote && currentMuteState) return;
    track.enabled = true;
    if (isRemote) {
      try {
        Helper.setVolume(1.0, track);
      } catch (_) {}
    }
    final now = DateTime.now();
    if (_lastMuteRecoveryTime != null &&
        now.difference(_lastMuteRecoveryTime!).inMilliseconds < 2000) {
      return;
    }
    _lastMuteRecoveryTime = now;
    AudioDebugLogger.instance.logAsync(
      'WebRTCService',
      'recoverFromSystemMute',
      extra: {'isRemote': isRemote, 'speaker': currentSpeakerState},
    );
    toggleSpeaker(currentSpeakerState);
  }

  Future<void> _maybeRequestBluetoothConnectPermission() async {
    if (!Platform.isAndroid) return;
    try {
      final snapshot = await NativeAudioRouter.getAudioStateSnapshot();
      final granted = await AppPermissionService.requestBluetoothConnectIfNeeded(
        audioSnapshot: snapshot,
      );
      if (granted && !_isDisposing && hasActiveResources && !currentSpeakerState) {
        await NativeAudioRouter.setSpeakerphoneOn(false, force: false);
      }
    } catch (e) {
      Logger.w('WebRTCService: Lazy Bluetooth permission check skipped -> $e');
    }
  }

  Future<void> initAudioSession() async {
    AudioDebugLogger.instance.cancelPendingSessionCheck();
    if (Platform.isAndroid) {
      await _configureAndroidAudio();
    }
    await _applySpeakerRoute(currentSpeakerState);
    if (Platform.isAndroid) {
      unawaited(_maybeRequestBluetoothConnectPermission());
    }
    AudioDebugLogger.instance.logAsync(
      'WebRTCService',
      'initAudioSession_done',
      extra: {'speaker': currentSpeakerState},
    );
  }

  Future<void> _applySpeakerRoute(bool isSpeakerOn, {bool force = false}) async {
    if (_isDisposing) return;
    if (Platform.isAndroid &&
        !hasActiveResources &&
        _activeSessionId == null &&
        peerConnection == null &&
        localStream == null) {
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'toggleSpeaker_ignored_idle',
        extra: {'speaker': isSpeakerOn, 'force': force},
      );
      return;
    }
    if (!force && _speakerConfigured && currentSpeakerState == isSpeakerOn) {
      return;
    }
    currentSpeakerState = isSpeakerOn;
    _speakerConfigured = true;
    AudioDebugLogger.instance.logAsync(
      'WebRTCService',
      'toggleSpeaker',
      extra: {'speaker': isSpeakerOn, 'force': force},
    );

    if (Platform.isAndroid) {
      // Android: Single clean routing path via NativeAudioRouter (uses AudioManager.setCommunicationDevice on Android 12+)
      // Avoid calling Helper.setSpeakerphoneOn on Android to prevent Audio HAL race conditions on Android 12+
      await NativeAudioRouter.setSpeakerphoneOn(isSpeakerOn, force: force);
    } else {
      // iOS: Route through WebRTC Helper to configure AVAudioSession output port
      try {
        await Helper.setSpeakerphoneOn(isSpeakerOn);
        Logger.d('WebRTCService: Helper.setSpeakerphoneOn($isSpeakerOn) called on iOS');
      } catch (e) {
        Logger.e('WebRTCService: Helper.setSpeakerphoneOn error -> $e');
      }
    }

    // Ensure remote track volume remains at 100%
    if (remoteStream != null) {
      try {
        remoteStream!.getAudioTracks().forEach((track) {
          try {
            Helper.setVolume(1.0, track);
          } catch (_) {}
        });
      } catch (_) {}
    }
  }

  void toggleSpeaker(bool isSpeakerOn, {bool force = false}) {
    unawaited(_applySpeakerRoute(isSpeakerOn, force: force));
  }

  Future<void> reconcileAudioAfterResume() async {
    final pc = peerConnection;
    if (pc == null || _activeSessionId == null) return;
    if (!currentMuteState) {
      _ensureTracksAudioActive();
    }
    final iceState = pc.iceConnectionState;
    final pcState = pc.connectionState;
    final needsIceRecovery =
        iceState == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
        iceState == RTCIceConnectionState.RTCIceConnectionStateFailed ||
        pcState == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
        pcState == RTCPeerConnectionState.RTCPeerConnectionStateFailed;
    if (needsIceRecovery && !_isRestartingIce &&
        pc.signalingState != RTCSignalingState.RTCSignalingStateClosed) {
      if (_iceRestartAttempts >= _maxIceRestartAttempts &&
          (_lastIceRestartTime == null ||
              DateTime.now().difference(_lastIceRestartTime!).inSeconds > 15)) {
        _iceRestartAttempts = 0;
      }
      _scheduleIceRestart();
    }
    if (Platform.isAndroid) {
      try {
        await NativeAudioRouter.setSpeakerphoneOn(
          currentSpeakerState,
          force: false,
        );
        final snapshot = await NativeAudioRouter.getAudioStateSnapshot();
        final recs = snapshot['activeRecordings'];
        final silencedBySystem = recs is List &&
            recs.any((entry) => entry.toString().contains('sil=true'));
        _resumeSilConfirmTimer?.cancel();
        _resumeSilConfirmTimer = null;
        if (!silencedBySystem) {
          if (isMicSilencedBySystem.value) {
            isMicSilencedBySystem.value = false;
          }
        } else if (!isMicSilencedBySystem.value) {
          final expectedSid = _activeSessionId;
          _resumeSilConfirmTimer = Timer(
            const Duration(milliseconds: 500),
            () async {
              if (_activeSessionId != expectedSid || peerConnection == null) {
                return;
              }
              try {
                final confirmSnap =
                    await NativeAudioRouter.getAudioStateSnapshot();
                final confirmRecs = confirmSnap['activeRecordings'];
                final stillSilenced = confirmRecs is List &&
                    confirmRecs.any(
                      (entry) => entry.toString().contains('sil=true'),
                    );
                isMicSilencedBySystem.value = stillSilenced;
              } catch (_) {}
            },
          );
        }
        unawaited(
          AudioDebugLogger.instance.logEvent(
            'WebRTCService',
            'reconcile_on_resume',
            captureSnapshot: false,
            preCapturedSnapshot: snapshot,
            extra: {
              'sessionId': _activeSessionId,
              'silencedBySystem': silencedBySystem,
              'speaker': currentSpeakerState,
              'iceState': iceState?.name,
              'pcState': pcState?.name,
              if (needsIceRecovery) 'iceRecovery': true,
            },
          ),
        );
      } catch (e) {
        Logger.w('WebRTCService: reconcileAudioAfterResume error -> $e');
      }
    }
  }

  void _scheduleIceRestart() {
    final pc = peerConnection;
    final sessionId = _activeSessionId;
    if (pc == null || sessionId == null || sessionId <= 0) return;
    if (_isRestartingIce) return;
    if (_iceRestartAttempts >= _maxIceRestartAttempts) {
      Logger.w('WebRTCService: Reached max ICE restart attempts ($_maxIceRestartAttempts) for session $sessionId.');
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'restartIce_max_retries',
        captureSnapshot: false,
        extra: {'sessionId': sessionId, 'attempts': _iceRestartAttempts},
      );
      return;
    }
    if (_lastIceRestartTime != null && DateTime.now().difference(_lastIceRestartTime!).inSeconds < 5) {
      Logger.d('WebRTCService: Skipping ICE restart schedule, recently triggered within 5s.');
      return;
    }

    _iceRecoveryTimer?.cancel();
    // Stagger callee (astrologer) behind caller (user) + exponential backoff to avoid SDP glare
    final delayMs = _iceRestartAttempts == 0
        ? 3200
        : (_iceRestartAttempts == 1 ? 5000 : 10000);
    Logger.w('WebRTCService: Connection interrupted/disconnected. Waiting ${delayMs}ms before ICE restart attempt ${_iceRestartAttempts + 1}/$_maxIceRestartAttempts...');
    _iceRecoveryTimer = Timer(Duration(milliseconds: delayMs), () async {
      final currentPc = peerConnection;
      if (currentPc == null) return;
      if (currentPc.iceConnectionState == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          currentPc.connectionState == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        Logger.d('WebRTCService: Connection recovered on its own before ICE restart was needed.');
        _iceRestartAttempts = 0;
        return;
      }
      Logger.w('WebRTCService: Network still disconnected after ${delayMs}ms. Executing automatic restartIce()...');
      await restartIce();
    });
  }

  Future<void> restartIce() async {
    final pc = peerConnection;
    final sessionId = _activeSessionId;
    if (pc == null || sessionId == null || sessionId <= 0) return;
    if (_isRestartingIce) return;
    if (_iceRestartAttempts >= _maxIceRestartAttempts) return;
    if (pc.signalingState != RTCSignalingState.RTCSignalingStateStable) {
      Logger.d('WebRTCService: Skipping restartIce (signalingState=${pc.signalingState}).');
      return;
    }
    final isFailed =
        pc.iceConnectionState == RTCIceConnectionState.RTCIceConnectionStateFailed ||
        pc.connectionState == RTCPeerConnectionState.RTCPeerConnectionStateFailed;
    // Callee (impolite peer) avoids sending a competing ICE-restart offer while the
    // initial handshake is still connecting, preventing SDP glare rollback on the caller.
    if (!_isPolitePeer && !_hasEverConnected && !isFailed) {
      Logger.d(
        'WebRTCService: Skipping callee restartIce before first connection (ice=${pc.iceConnectionState}, pc=${pc.connectionState}).',
      );
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'restartIce_skipped_initial_connect',
        captureSnapshot: false,
        extra: {
          'sessionId': sessionId,
          'iceState': pc.iceConnectionState?.name,
          'pcState': pc.connectionState?.name,
        },
      );
      return;
    }

    _isRestartingIce = true;
    _iceRestartAttempts++;
    _lastIceRestartTime = DateTime.now();
    bool failedImmediately = false;

    try {
      Logger.d('WebRTCService: Triggering peerConnection.restartIce() (attempt $_iceRestartAttempts/$_maxIceRestartAttempts)...');
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'restartIce_start',
        captureSnapshot: false,
        extra: {
          'sessionId': sessionId,
          'attempt': _iceRestartAttempts,
        },
      );
      await pc.restartIce();
      if (_isDisposing || !identical(pc, peerConnection) || _activeSessionId != sessionId) return;

      if (localStream != null) {
        localStream!.getAudioTracks().forEach((track) {
          track.enabled = !currentMuteState;
        });
      }
      toggleSpeaker(currentSpeakerState);

      final RTCSessionDescription offer = await pc.createOffer({
        'iceRestart': true,
        ..._constraints,
      });
      if (_isDisposing || !identical(pc, peerConnection) || _activeSessionId != sessionId) return;
      final optimizedSdp = optimizeSdpForAudio(offer.sdp ?? '');
      final modifiedOffer = RTCSessionDescription(optimizedSdp, offer.type);
      await pc.setLocalDescription(modifiedOffer);
      if (_isDisposing || !identical(pc, peerConnection) || _activeSessionId != sessionId) return;

      Logger.d('WebRTCService: Dispatching renegotiation offer to backend for session $sessionId...');
      final apiClient = Get.find<ApiClient>();
      final resp = await apiClient.post(
        AppUrls.updateSdp(sessionId),
        data: {
          'sdp': modifiedOffer.sdp,
          'type': 'offer',
        },
        handleError: false,
        showErrorScreen: false,
      );
      if (!resp.isSuccess) {
        Logger.w('WebRTCService: Renegotiation offer POST failed for session $sessionId -> ${resp.message}');
        failedImmediately = true;
        final iceRecovered = pc.iceConnectionState ==
                RTCIceConnectionState.RTCIceConnectionStateConnected ||
            pc.iceConnectionState ==
                RTCIceConnectionState.RTCIceConnectionStateCompleted;
        if (!iceRecovered &&
            pc.signalingState == RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
          try {
            await pc.setLocalDescription(RTCSessionDescription('', 'rollback'));
            AudioDebugLogger.instance.logAsync(
              'WebRTCService',
              'restartIce_rollback_on_post_fail',
              captureSnapshot: false,
              extra: {'sessionId': sessionId},
            );
          } catch (_) {}
        } else if (iceRecovered) {
          AudioDebugLogger.instance.logAsync(
            'WebRTCService',
            'restartIce_skip_rollback_already_connected',
            captureSnapshot: false,
            extra: {'sessionId': sessionId},
          );
        }
      } else {
        Logger.d('WebRTCService: Renegotiation offer dispatched successfully.');
      }
    } catch (e) {
      failedImmediately = true;
      if (pc.signalingState == RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        try {
          await pc.setLocalDescription(RTCSessionDescription('', 'rollback'));
        } catch (_) {}
      }
      Logger.e('WebRTCService: Error executing restartIce -> $e');
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'restartIce_error',
        captureSnapshot: false,
        extra: {'sessionId': sessionId, 'err': e.toString()},
      );
    } finally {
      if (failedImmediately) {
        _isRestartingIce = false;
      } else {
        Future.delayed(const Duration(seconds: 4), () {
          _isRestartingIce = false;
        });
      }
    }
  }

  Future<RTCSessionDescription?> handleIncomingOfferAndCreateAnswer(int sessionId, String offerSdp) async {
    final pc = peerConnection;
    if (pc == null ||
        _isDisposing ||
        (_activeSessionId != null && _activeSessionId != sessionId) ||
        pc.signalingState == RTCSignalingState.RTCSignalingStateClosed) {
      return null;
    }
    if (_isHandlingOffer) {
      _pendingIncomingOffer = offerSdp;
      return null;
    }
    _isHandlingOffer = true;
    try {
      if (pc.signalingState == RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        if (_isPolitePeer) {
          await pc.setLocalDescription(RTCSessionDescription('', 'rollback'));
          AudioDebugLogger.instance.logAsync(
            'WebRTCService',
            'sdp_glare_rollback',
            captureSnapshot: false,
            extra: {'sessionId': sessionId},
          );
        } else {
          AudioDebugLogger.instance.logAsync(
            'WebRTCService',
            'sdp_glare_ignored',
            captureSnapshot: false,
            extra: {'sessionId': sessionId},
          );
          return null;
        }
      }

      final normalized = _normalizeSdp(offerSdp);
      final optimizedOfferSdp = fixAudioCodec(normalized);
      final offer = RTCSessionDescription(optimizedOfferSdp, 'offer');
      await pc.setRemoteDescription(offer);
      _isRemoteDescriptionSet = true;
      _flushRemoteCandidates();

      final RTCSessionDescription answer = await pc.createAnswer(_constraints);
      final optimizedAnswerSdp = optimizeSdpForAudio(answer.sdp ?? '');
      final modifiedAnswer = RTCSessionDescription(optimizedAnswerSdp, answer.type);
      await pc.setLocalDescription(modifiedAnswer);

      // Re-apply audio route
      toggleSpeaker(currentSpeakerState);
      return modifiedAnswer;
    } catch (e) {
      Logger.e('WebRTCService: Error handling incoming renegotiation offer -> $e');
      return null;
    } finally {
      _isHandlingOffer = false;
      final queuedOffer = _pendingIncomingOffer;
      _pendingIncomingOffer = null;
      if (queuedOffer != null && !_isDisposing && peerConnection != null) {
        unawaited(() async {
          final ans = await handleIncomingOfferAndCreateAnswer(sessionId, queuedOffer);
          if (ans?.sdp != null && ans!.sdp!.isNotEmpty && _activeSessionId == sessionId && !_isDisposing) {
            try {
              await Get.find<ApiClient>().post(
                AppUrls.updateSdp(sessionId),
                data: {'sdp': ans.sdp, 'type': 'answer'},
                handleError: false,
                showErrorScreen: false,
              );
            } catch (e) {
              Logger.w('WebRTCService: failed to send queued offer answer -> $e');
            }
          }
        }());
      }
    }
  }

  void _ensureTracksAudioActive({MediaStreamTrack? fallbackRemoteTrack}) {
    if (!currentMuteState && localStream != null) {
      for (final track in localStream!.getAudioTracks()) {
        if (!track.enabled) {
          track.enabled = true;
        }
      }
    }

    final remoteTracks = remoteStream?.getAudioTracks() ?? const <MediaStreamTrack>[];
    final Iterable<MediaStreamTrack> activeRemoteTracks = remoteTracks.isNotEmpty
        ? remoteTracks
        : (fallbackRemoteTrack != null && fallbackRemoteTrack.kind == 'audio'
            ? [fallbackRemoteTrack]
            : const <MediaStreamTrack>[]);
    for (final track in activeRemoteTracks) {
      if (!track.enabled) {
        track.enabled = true;
      }
      try {
        Helper.setVolume(1.0, track);
      } catch (_) {}
    }
  }

  void _attachRemoteAudio(MediaStream stream, {MediaStreamTrack? fallbackTrack}) {
    remoteStream = stream;
    final tracks = stream.getAudioTracks();
    final Iterable<MediaStreamTrack> audioTracks = tracks.isNotEmpty
        ? tracks
        : (fallbackTrack != null && fallbackTrack.kind == 'audio'
            ? [fallbackTrack]
            : const <MediaStreamTrack>[]);

    var attachedNewTrack = false;
    for (final track in audioTracks) {
      final trackKey = track.id ?? '';
      final isNew = trackKey.isEmpty || _configuredRemoteTrackIds.add(trackKey);
      if (!isNew) continue;
      attachedNewTrack = true;
      track.onMute = () {
        Logger.w('WebRTCService: Remote audio track MUTED by OS! Auto-recovering...');
        _recoverFromSystemMute(track, isRemote: true);
      };
    }

    _ensureTracksAudioActive(fallbackRemoteTrack: fallbackTrack);

    if (attachedNewTrack) {
      if (onRemoteStreamAdded != null) {
        onRemoteStreamAdded!(stream);
      }
    }
  }

  void _startPingTimer() {
    _stopPingTimer();
    _pingTimer = Timer.periodic(const Duration(seconds: 3), (timer) async {
      final pc = peerConnection;
      if (pc == null) {
        _stopPingTimer();
        return;
      }
      try {
        final stats = await pc.getStats();
        int? rttMs;
        int? inPkts;
        int? inBytes;
        int? inLost;
        num? inAudioLevel;
        num? inEnergy;
        int? outPkts;
        int? outBytes;
        num? outAudioLevel;
        num? outEnergy;
        String? selectedLocalCandId;
        String? selectedRemoteCandId;
        bool selectedPairNominated = false;
        final candidateTypes = <String, String>{};

        for (final report in stats) {
          final v = report.values;
          final kind = v['kind'] ?? v['mediaType'];
          if (report.type == 'local-candidate' || report.type == 'remote-candidate') {
            final candType = v['candidateType']?.toString();
            if (candType != null && candType.isNotEmpty) {
              candidateTypes[report.id] = candType;
            }
          } else if (report.type == 'candidate-pair' && v['state'] == 'succeeded') {
            final isNominated = v['nominated'] == true;
            if (!selectedPairNominated || isNominated) {
              final num? rtt = v['currentRoundTripTime'] as num?;
              if (rtt != null) {
                rttMs = (rtt * 1000).toInt();
                currentPingMs.value = rttMs;
              }
              selectedLocalCandId = v['localCandidateId']?.toString();
              selectedRemoteCandId = v['remoteCandidateId']?.toString();
              selectedPairNominated = isNominated;
            }
          } else if (report.type == 'inbound-rtp' && kind == 'audio') {
            inPkts = (v['packetsReceived'] as num?)?.toInt();
            inBytes = (v['bytesReceived'] as num?)?.toInt();
            final rawInLost = (v['packetsLost'] as num?)?.toInt();
            // RFC 3550 packetsLost is signed and can be negative on reordered/duplicated packets.
            inLost = rawInLost != null ? (rawInLost < 0 ? 0 : rawInLost) : null;
            inAudioLevel ??= v['audioLevel'] as num?;
            inEnergy ??= v['totalAudioEnergy'] as num?;
          } else if (report.type == 'outbound-rtp' && kind == 'audio') {
            outPkts = (v['packetsSent'] as num?)?.toInt();
            outBytes = (v['bytesSent'] as num?)?.toInt();
          } else if (report.type == 'track' && kind == 'audio') {
            if (v['remoteSource'] == true) {
              inAudioLevel ??= v['audioLevel'] as num?;
              inEnergy ??= v['totalAudioEnergy'] as num?;
            } else {
              outAudioLevel ??= v['audioLevel'] as num?;
              outEnergy ??= v['totalAudioEnergy'] as num?;
            }
          } else if (report.type == 'media-source' && kind == 'audio') {
            outAudioLevel ??= v['audioLevel'] as num?;
            outEnergy ??= v['totalAudioEnergy'] as num?;
          }
        }
        final rawInLostDelta =
            (inLost != null && _lastInLost != null) ? (inLost - _lastInLost!) : null;
        final inLostDelta =
            rawInLostDelta != null ? (rawInLostDelta < 0 ? 0 : rawInLostDelta) : null;
        if (inLost != null) {
          _lastInLost = inLost;
        }
        final localCandType =
            selectedLocalCandId != null ? candidateTypes[selectedLocalCandId] : null;
        final remoteCandType =
            selectedRemoteCandId != null ? candidateTypes[selectedRemoteCandId] : null;

        if (!currentMuteState) {
          _ensureTracksAudioActive();
        }
        final localAudioTracks = localStream?.getAudioTracks() ?? const <MediaStreamTrack>[];
        final remoteAudioTracks = remoteStream?.getAudioTracks() ?? const <MediaStreamTrack>[];
        final bool? localEnabled =
            localAudioTracks.isNotEmpty ? localAudioTracks.any((t) => t.enabled) : null;
        final bool? localMuted =
            localAudioTracks.isNotEmpty ? localAudioTracks.every((t) => t.muted == true) : null;
        final bool? remoteEnabled =
            remoteAudioTracks.isNotEmpty ? remoteAudioTracks.any((t) => t.enabled) : null;
        final bool? remoteMuted =
            remoteAudioTracks.isNotEmpty ? remoteAudioTracks.every((t) => t.muted == true) : null;

        final outEnergyDelta =
            (outEnergy != null && _lastOutEnergy != null) ? (outEnergy - _lastOutEnergy!) : null;
        if (outEnergy != null) {
          _lastOutEnergy = outEnergy;
        }
        final bool hasFlatEnergy = outEnergy != null
            ? (outEnergyDelta != null && outEnergyDelta <= 0.0001)
            : (outAudioLevel ?? 0) == 0;
        final bool hasActiveEnergy = outEnergy != null
            ? (outEnergyDelta != null && outEnergyDelta > 0.0001)
            : (outAudioLevel ?? 0) > 0;
        final hasZeroMic = Platform.isAndroid &&
            !currentMuteState &&
            (outPkts ?? 0) > 20 &&
            hasFlatEnergy;
        if (hasZeroMic) {
          _consecutiveZeroOutTicks++;
          if (_consecutiveZeroOutTicks == 2 || isMicSilencedBySystem.value) {
            final snapshot = await NativeAudioRouter.getAudioStateSnapshot();
            final recs = snapshot['activeRecordings'];
            final bool silencedBySystem = recs is List &&
                recs.any((entry) => entry.toString().contains('sil=true'));
            if (isMicSilencedBySystem.value != silencedBySystem) {
              isMicSilencedBySystem.value = silencedBySystem;
            }
            if (_consecutiveZeroOutTicks == 2) {
              unawaited(
                AudioDebugLogger.instance.logEvent(
                  'WebRTCStats',
                  'zero_mic_level_check',
                  captureSnapshot: false,
                  preCapturedSnapshot: snapshot,
                  extra: {
                    'sessionId': _activeSessionId,
                    'outPkts': outPkts ?? 0,
                    'outBytes': outBytes ?? 0,
                    if (outEnergyDelta != null) 'outED': outEnergyDelta.toStringAsFixed(4),
                    if (inAudioLevel != null) 'inLvl': inAudioLevel.toStringAsFixed(3),
                    'localEnabled': localEnabled,
                    'localMuted': localMuted,
                    'speaker': currentSpeakerState,
                    if (snapshot['hasAudioFocusRequest'] != null) 'focusHeld': snapshot['hasAudioFocusRequest'],
                    if (silencedBySystem) 'silencedBySystem': true,
                  },
                ),
              );
              final bool hasAudioRouteAnomaly =
                  CallRecoveryGuards.shouldAttemptAudioAnomalyRecovery(
                silencedBySystem: silencedBySystem,
                attemptedAlready: _attemptedZeroMicRecovery,
                localMuted: localMuted,
                mode: snapshot['mode'] as int?,
                communicationDevice: snapshot['communicationDevice'],
                focusHeld: snapshot['hasAudioFocusRequest'] as bool?,
              );
              if (hasAudioRouteAnomaly) {
                _attemptedZeroMicRecovery = true;
                toggleMute(currentMuteState);
                unawaited(NativeAudioRouter.setSpeakerphoneOn(currentSpeakerState, force: false));
              }
            }
          }
        } else if (hasActiveEnergy) {
          _consecutiveZeroOutTicks = 0;
          if (isMicSilencedBySystem.value) {
            isMicSilencedBySystem.value = false;
          }
        }

        final includeTrackState = hasZeroMic ||
            ((inPkts ?? 0) > 20 && (inAudioLevel ?? 0) == 0);
        final shouldLogStats = _rtpTelemetryTicks == 0 ||
            _rtpTelemetryTicks % 3 == 0 ||
            (inBytes ?? 0) == 0;
        _rtpTelemetryTicks++;
        if (shouldLogStats) {
          AudioDebugLogger.instance.logAsync(
            'WebRTCStats',
            'rtp_audio',
            extra: {
              'sessionId': _activeSessionId,
              'inPkts': inPkts ?? 0,
              'inBytes': inBytes ?? 0,
              if (inLost != null) 'inLost': inLost,
              if (inLostDelta != null && inLostDelta != 0) 'inLostD': inLostDelta,
              if (inAudioLevel != null) 'inLvl': inAudioLevel.toStringAsFixed(3),
              if (inEnergy != null) 'inE': inEnergy.toStringAsFixed(2),
              'outPkts': outPkts ?? 0,
              'outBytes': outBytes ?? 0,
              if (outAudioLevel != null) 'outLvl': outAudioLevel.toStringAsFixed(3),
              if (outEnergy != null) 'outE': outEnergy.toStringAsFixed(2),
              if (rttMs != null) 'rttMs': rttMs,
              if (localCandType != null || remoteCandType != null)
                'pair': '${localCandType ?? '?'}/${remoteCandType ?? '?'}',
              if (includeTrackState && localEnabled != null) 'localEnabled': localEnabled,
              if (includeTrackState && localMuted != null) 'localMuted': localMuted,
              if (includeTrackState && remoteEnabled != null) 'remoteEnabled': remoteEnabled,
              if (includeTrackState && remoteMuted != null) 'remoteMuted': remoteMuted,
            },
          );
        }
      } catch (e) {
        // PeerConnection may have closed concurrently
        if (peerConnection == null) {
          _stopPingTimer();
        } else {
          Logger.e('WebRTCService: Error getting stats for ping -> $e');
        }
      }
    });
  }

  void _stopPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _resumeSilConfirmTimer?.cancel();
    _resumeSilConfirmTimer = null;
    _iceCheckingWatchdogTimer?.cancel();
    _iceCheckingWatchdogTimer = null;
    _rtpTelemetryTicks = 0;
    _consecutiveZeroOutTicks = 0;
    _attemptedZeroMicRecovery = false;
    _lastInLost = null;
    _lastOutEnergy = null;
    isMicSilencedBySystem.value = false;
    currentPingMs.value = 0;
  }

  Future<void> _sendIceCandidate(
    int sessionId,
    RTCIceCandidate candidate,
  ) async {
    try {
      final apiClient = Get.find<ApiClient>();
      final candidateStr = jsonEncode({
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });

      await apiClient.post(
        AppUrls.sendIceCandidate(sessionId),
        data: {'candidate': candidateStr},
        handleError: false,
        showErrorScreen: false,
      );
      Logger.d('WebRTCService: Ice Candidate sent successfully.');
    } catch (e) {
      Logger.e('WebRTCService: Error sending ice candidate -> $e');
    }
  }

  Future<void> dispose({int? fallbackSessionId}) async {
    if (_isDisposing) {
      if (_disposeCompleter != null && !_disposeCompleter!.isCompleted) {
        await _disposeCompleter!.future;
      }
      return;
    }
    if (!hasActiveResources && fallbackSessionId == null) return;
    _isDisposing = true;
    final disposeCompleter = Completer<void>();
    _disposeCompleter = disposeCompleter;
    try {
      final closedSessionId = _activeSessionId ?? fallbackSessionId;
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'dispose_start',
        extra: {'sessionId': closedSessionId},
      );

      _androidAudioConfigured = false;
      currentMuteState = false;
      currentSpeakerState = false;
      _speakerConfigured = false;

      // 1-2. Stop and dispose all local/remote tracks and peer connection FIRST
      await _disposeMediaAndPeerConnection();

      // 3. Reset audio route LAST so C++ WebRTC destructor cannot re-assert MODE_IN_COMMUNICATION.
      // ForegroundTaskService.stopService() is awaited by CallSessionController.cleanUp().
      if (Platform.isAndroid) {
        await NativeAudioRouter.resetAudioRoute();
      } else {
        try {
          Helper.setSpeakerphoneOn(false);
        } catch (_) {}
      }

      _queuedIceCandidates.clear();
      _activeSessionId = null;
      AudioDebugLogger.instance.logAsync(
        'WebRTCService',
        'dispose_complete',
        extra: {'sessionId': closedSessionId},
      );
      if (Platform.isAndroid) {
        AudioDebugLogger.instance.schedulePostSessionCheck(
          sessionType: 'call',
          sessionId: closedSessionId?.toString(),
        );
      }
      Logger.d('WebRTCService: Disposed peer connection & streams and reset audio route to normal.');
    } catch (e) {
      Logger.e('WebRTCService: Error disposing WebRTC resources -> $e');
    } finally {
      _isDisposing = false;
      if (!disposeCompleter.isCompleted) {
        disposeCompleter.complete();
      }
      if (identical(_disposeCompleter, disposeCompleter)) {
        _disposeCompleter = null;
      }
    }
  }
}

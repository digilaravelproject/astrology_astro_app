import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:get/get.dart' hide navigator;
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/services/webrtc/native_audio_router.dart';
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
  Timer? _pingTimer;
  final List<RTCIceCandidate> _remoteCandidateQueue = [];
  final Set<String> _configuredRemoteTrackIds = <String>{};
  int _rtpTelemetryTicks = 0;
  int _consecutiveZeroOutTicks = 0;
  bool _attemptedZeroMicRecovery = false;

  bool get isStreamInitializing =>
      _localStreamInitCompleter != null && !_localStreamInitCompleter!.isCompleted;

  bool get hasActiveResources =>
      peerConnection != null ||
      localStream != null ||
      remoteStream != null ||
      _activeSessionId != null ||
      _androidAudioConfigured ||
      _speakerConfigured;

  final Map<String, dynamic> _iceConfig = {
    'iceServers': [
      {'urls': AppConstants.webrtcStunServer},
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
  };

  final Map<String, dynamic> _constraints = {
    'mandatory': {'OfferToReceiveAudio': true, 'OfferToReceiveVideo': false},
    'optional': [],
  };

  Future<void> _disposeMediaAndPeerConnection() async {
    _stopPingTimer();
    _iceRecoveryTimer?.cancel();
    _iceRecoveryTimer = null;
    _isRestartingIce = false;
    _lastIceRestartTime = null;
    _lastMuteRecoveryTime = null;
    _configuredRemoteTrackIds.clear();
    _consecutiveZeroOutTicks = 0;
    _attemptedZeroMicRecovery = false;
    _isRemoteDescriptionSet = false;
    _remoteCandidateQueue.clear();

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
      final currentId = activeSessionId ?? sessionId;
      _sendIceCandidate(currentId, candidate);
    };

    pc.onIceConnectionState = (state) {
      Logger.d('WebRTCService: ICE Connection state changed -> $state');
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected) {
        _iceRecoveryTimer?.cancel();
        _iceRecoveryTimer = null;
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
      Logger.d('WebRTCService: Peer connection state changed -> $state');
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _iceRecoveryTimer?.cancel();
        _iceRecoveryTimer = null;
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
      peerConnection = await createPeerConnection(_iceConfig, _constraints);
      _attachPeerConnectionListeners(peerConnection!, sessionId);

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
    if (sdp.contains('maxaveragebitrate=64000') && sdp.contains('sprop-stereo=0')) {
      return sdp;
    }

    const opusParams = 'useinbandfec=1; usedtx=0; stereo=0; sprop-stereo=0; ptime=20; minptime=10; maxaveragebitrate=64000; maxplaybackrate=48000; sprop-maxcapturerate=48000';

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
      if (_isRemoteDescriptionSet ||
          peerConnection!.signalingState == RTCSignalingState.RTCSignalingStateStable) {
        Logger.d('WebRTCService: Remote answer already applied (state stable). Skipping duplicate.');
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
      peerConnection = await createPeerConnection(_iceConfig, _constraints);
      _attachPeerConnectionListeners(peerConnection!, sessionId);

      // Add local tracks
      localStream!.getTracks().forEach((track) {
        peerConnection!.addTrack(track, localStream!);
      });

      Logger.d('WebRTCService: offerSdp (raw) length: ${offerSdp.length}');
      Logger.d('WebRTCService: offerSdp value: $offerSdp');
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
      
      RTCIceCandidate candidate = RTCIceCandidate(
        candidateStr,
        candidateMap['sdpMid']?.toString() ?? '0',
        candidateMap['sdpMLineIndex'] is int
            ? candidateMap['sdpMLineIndex']
            : int.tryParse(candidateMap['sdpMLineIndex']?.toString() ?? '') ?? 0,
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
          'androidUseHardwareAudioProcessing': true,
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

  Future<void> initAudioSession() async {
    AudioDebugLogger.instance.cancelPendingSessionCheck();
    if (Platform.isAndroid) {
      await _configureAndroidAudio();
    }
    await _applySpeakerRoute(currentSpeakerState);
    AudioDebugLogger.instance.logAsync(
      'WebRTCService',
      'initAudioSession_done',
      extra: {'speaker': currentSpeakerState},
    );
  }

  Future<void> _applySpeakerRoute(bool isSpeakerOn, {bool force = false}) async {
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

  void _scheduleIceRestart() {
    final pc = peerConnection;
    final sessionId = _activeSessionId;
    if (pc == null || sessionId == null || sessionId <= 0) return;
    if (_isRestartingIce) return;
    if (_lastIceRestartTime != null && DateTime.now().difference(_lastIceRestartTime!).inSeconds < 5) {
      Logger.d('WebRTCService: Skipping ICE restart schedule, recently triggered within 5s.');
      return;
    }

    _iceRecoveryTimer?.cancel();
    Logger.w('WebRTCService: Connection interrupted/disconnected. Waiting 1800ms for transient network recovery...');
    _iceRecoveryTimer = Timer(const Duration(milliseconds: 1800), () async {
      final currentPc = peerConnection;
      if (currentPc == null) return;
      if (currentPc.iceConnectionState == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          currentPc.connectionState == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        Logger.d('WebRTCService: Connection recovered on its own before ICE restart was needed.');
        return;
      }
      Logger.w('WebRTCService: Network still disconnected after 1800ms. Executing automatic restartIce()...');
      await restartIce();
    });
  }

  Future<void> restartIce() async {
    final pc = peerConnection;
    final sessionId = _activeSessionId;
    if (pc == null || sessionId == null || sessionId <= 0) return;
    if (_isRestartingIce) return;

    _isRestartingIce = true;
    _lastIceRestartTime = DateTime.now();

    try {
      Logger.d('WebRTCService: Triggering peerConnection.restartIce()...');
      await pc.restartIce();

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
      final optimizedSdp = optimizeSdpForAudio(offer.sdp ?? '');
      final modifiedOffer = RTCSessionDescription(optimizedSdp, offer.type);
      await pc.setLocalDescription(modifiedOffer);

      Logger.d('WebRTCService: Dispatching renegotiation offer to backend for session $sessionId...');
      final apiClient = Get.find<ApiClient>();
      await apiClient.post(
        AppUrls.updateSdp(sessionId),
        data: {
          'sdp': modifiedOffer.sdp,
          'type': 'offer',
        },
        handleError: false,
        showErrorScreen: false,
      );
      Logger.d('WebRTCService: Renegotiation offer dispatched successfully.');
    } catch (e) {
      Logger.e('WebRTCService: Error executing restartIce -> $e');
    } finally {
      Future.delayed(const Duration(seconds: 4), () {
        _isRestartingIce = false;
      });
    }
  }

  Future<RTCSessionDescription?> handleIncomingOfferAndCreateAnswer(int sessionId, String offerSdp) async {
    final pc = peerConnection;
    if (pc == null) return null;
    try {
      final normalized = _normalizeSdp(offerSdp);
      final optimizedOfferSdp = fixAudioCodec(normalized);
      final offer = RTCSessionDescription(optimizedOfferSdp, 'offer');
      await pc.setRemoteDescription(offer);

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
        int? outPkts;
        int? outBytes;
        num? outAudioLevel;

        for (final report in stats) {
          final v = report.values;
          final kind = v['kind'] ?? v['mediaType'];
          if (report.type == 'candidate-pair' && v['state'] == 'succeeded') {
            final num? rtt = v['currentRoundTripTime'] as num?;
            if (rtt != null) {
              rttMs = (rtt * 1000).toInt();
              currentPingMs.value = rttMs;
            }
          } else if (report.type == 'inbound-rtp' && kind == 'audio') {
            inPkts = (v['packetsReceived'] as num?)?.toInt();
            inBytes = (v['bytesReceived'] as num?)?.toInt();
            inLost = (v['packetsLost'] as num?)?.toInt();
            inAudioLevel ??= v['audioLevel'] as num?;
          } else if (report.type == 'outbound-rtp' && kind == 'audio') {
            outPkts = (v['packetsSent'] as num?)?.toInt();
            outBytes = (v['bytesSent'] as num?)?.toInt();
          } else if (report.type == 'track' && kind == 'audio') {
            if (v['remoteSource'] == true) {
              inAudioLevel ??= v['audioLevel'] as num?;
            } else {
              outAudioLevel ??= v['audioLevel'] as num?;
            }
          } else if (report.type == 'media-source' && kind == 'audio') {
            outAudioLevel ??= v['audioLevel'] as num?;
          }
        }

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

        final hasZeroMic = Platform.isAndroid &&
            !currentMuteState &&
            (outPkts ?? 0) > 20 &&
            (outAudioLevel ?? 0) == 0;
        if (hasZeroMic) {
          _consecutiveZeroOutTicks++;
          if (_consecutiveZeroOutTicks == 2) {
            AudioDebugLogger.instance.logAsync(
              'WebRTCStats',
              'zero_mic_level_check',
              captureSnapshot: true,
              extra: {
                'sessionId': _activeSessionId,
                'outPkts': outPkts ?? 0,
                'outBytes': outBytes ?? 0,
                'localEnabled': localEnabled,
                'localMuted': localMuted,
                'speaker': currentSpeakerState,
              },
            );
            if (!_attemptedZeroMicRecovery) {
              _attemptedZeroMicRecovery = true;
              toggleMute(currentMuteState);
              unawaited(NativeAudioRouter.setSpeakerphoneOn(currentSpeakerState, force: true));
            }
          }
        } else if ((outAudioLevel ?? 0) > 0) {
          _consecutiveZeroOutTicks = 0;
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
              if (inAudioLevel != null) 'inLvl': inAudioLevel.toStringAsFixed(3),
              'outPkts': outPkts ?? 0,
              'outBytes': outBytes ?? 0,
              if (outAudioLevel != null) 'outLvl': outAudioLevel.toStringAsFixed(3),
              if (rttMs != null) 'rttMs': rttMs,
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
    _rtpTelemetryTicks = 0;
    _consecutiveZeroOutTicks = 0;
    _attemptedZeroMicRecovery = false;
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

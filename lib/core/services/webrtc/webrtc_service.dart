import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:get/get.dart' hide navigator;
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/constants/app_urls.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/core/services/webrtc/native_audio_router.dart';
import 'package:astro_astrologer/core/services/foreground_task_service.dart';
import 'package:astro_astrologer/core/utils/logger.dart';

class WebRTCService {
  RTCPeerConnection? peerConnection;
  MediaStream? localStream;
  MediaStream? remoteStream;
  Function(MediaStream)? onRemoteStreamAdded;
  Function(RTCIceConnectionState)? onConnectionStateChanged;

  bool _isRemoteDescriptionSet = false;
  bool _androidAudioConfigured = false;
  DateTime? _lastMuteRecoveryTime;

  final RxInt currentPingMs = 0.obs;
  Timer? _pingTimer;
  final List<RTCIceCandidate> _remoteCandidateQueue = [];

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

  Future<void> initLocalStream() async {
    try {
      await _configureAndroidAudio();
      final Map<String, dynamic> mediaConstraints = {
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': false, // Hardware DSP handles mic gain; software AGC disabled to prevent OEM collisions
          'mandatory': {
            'googEchoCancellation': true, // Speaker acoustic echo cancellation
            'googAutoGainControl': false, // Disable software AGC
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

      // Apply current mute and configure single clean audio route (earpiece default if false)
      toggleMute(currentMuteState);
      await initAudioSession();
    } catch (e) {
      Logger.e('WebRTCService: Error initializing local stream -> $e');
      rethrow;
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

  Future<RTCSessionDescription> createOffer(int sessionId) async {
    try {
      _isRemoteDescriptionSet = false;
      _remoteCandidateQueue.clear();
      activeSessionId = sessionId;
      await initLocalStream();
      peerConnection = await createPeerConnection(_iceConfig, _constraints);

      // Listeners
      peerConnection!.onIceCandidate = (candidate) {
        _sendIceCandidate(sessionId, candidate);
      };

      peerConnection!.onIceConnectionState = (state) {
        Logger.d('WebRTCService: ICE Connection state changed -> $state');
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected) {
          _iceRecoveryTimer?.cancel();
          _iceRecoveryTimer = null;
          _startPingTimer();
          toggleSpeaker(currentSpeakerState);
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

      peerConnection!.onConnectionState = (state) {
        Logger.d('WebRTCService: Peer connection state changed -> $state');
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _iceRecoveryTimer?.cancel();
          _iceRecoveryTimer = null;
          _startPingTimer();
          toggleSpeaker(currentSpeakerState);
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
                   state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          _scheduleIceRestart();
        }
      };

      peerConnection!.onAddStream = (stream) {
        Logger.d('WebRTCService: Remote stream added via onAddStream.');
        remoteStream = stream;
        remoteStream!.getAudioTracks().forEach((track) {
          track.enabled = true;
          try {
            Helper.setVolume(1.0, track);
          } catch (_) {}
          track.onMute = () {
            Logger.w('WebRTCService: Remote audio track MUTED by OS! Auto-recovering...');
            _recoverFromSystemMute(track, isRemote: true);
          };
        });
        toggleSpeaker(currentSpeakerState);
        if (onRemoteStreamAdded != null) {
          onRemoteStreamAdded!(stream);
        }
      };

      peerConnection!.onTrack = (event) async {
        Logger.d('WebRTCService: Remote track added via onTrack: ${event.track.kind}');
        if (event.track.kind == 'audio') {
          event.track.enabled = true;
          try {
            Helper.setVolume(1.0, event.track);
          } catch (_) {}
        }
        if (event.streams.isNotEmpty) {
          remoteStream = event.streams[0];
        } else if (remoteStream == null) {
          try {
            remoteStream = await createLocalMediaStream('remote_stream_${event.track.id}');
          } catch (e) {
            Logger.e('WebRTCService: Error creating fallback remote stream -> $e');
          }
        }
        if (remoteStream != null) {
          try {
            if (!remoteStream!.getTracks().any((t) => t.id == event.track.id)) {
              remoteStream!.addTrack(event.track);
            }
          } catch (_) {}
          remoteStream!.getAudioTracks().forEach((track) {
            track.enabled = true;
            try {
              Helper.setVolume(1.0, track);
            } catch (_) {}
            track.onMute = () {
              Logger.w('WebRTCService: Remote audio track MUTED by OS! Auto-recovering...');
              _recoverFromSystemMute(track, isRemote: true);
            };
          });
          toggleSpeaker(currentSpeakerState);
          if (onRemoteStreamAdded != null) {
            onRemoteStreamAdded!(remoteStream!);
          }
        }
      };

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
      _isRemoteDescriptionSet = false;
      _remoteCandidateQueue.clear();
      activeSessionId = sessionId;
      await initLocalStream();
      peerConnection = await createPeerConnection(_iceConfig, _constraints);

      // Listeners
      peerConnection!.onIceCandidate = (candidate) {
        _sendIceCandidate(sessionId, candidate);
      };

      peerConnection!.onIceConnectionState = (state) {
        Logger.d('WebRTCService: ICE Connection state changed -> $state');
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected) {
          _iceRecoveryTimer?.cancel();
          _iceRecoveryTimer = null;
          _startPingTimer();
          toggleSpeaker(currentSpeakerState);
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

      peerConnection!.onConnectionState = (state) {
        Logger.d('WebRTCService: Peer connection state changed -> $state');
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _iceRecoveryTimer?.cancel();
          _iceRecoveryTimer = null;
          _startPingTimer();
          toggleSpeaker(currentSpeakerState);
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
                   state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          _scheduleIceRestart();
        }
      };

      peerConnection!.onAddStream = (stream) {
        Logger.d('WebRTCService: Remote stream added via onAddStream.');
        remoteStream = stream;
        remoteStream!.getAudioTracks().forEach((track) {
          track.enabled = true;
          try {
            Helper.setVolume(1.0, track);
          } catch (_) {}
          track.onMute = () {
            Logger.w('WebRTCService: Remote audio track MUTED by OS! Auto-recovering...');
            _recoverFromSystemMute(track, isRemote: true);
          };
        });
        toggleSpeaker(currentSpeakerState);
        if (onRemoteStreamAdded != null) {
          onRemoteStreamAdded!(stream);
        }
      };

      peerConnection!.onTrack = (event) async {
        Logger.d('WebRTCService: Remote track added via onTrack: ${event.track.kind}');
        if (event.track.kind == 'audio') {
          event.track.enabled = true;
          try {
            Helper.setVolume(1.0, event.track);
          } catch (_) {}
        }
        if (event.streams.isNotEmpty) {
          remoteStream = event.streams[0];
        } else if (remoteStream == null) {
          try {
            remoteStream = await createLocalMediaStream('remote_stream_${event.track.id}');
          } catch (e) {
            Logger.e('WebRTCService: Error creating fallback remote stream -> $e');
          }
        }
        if (remoteStream != null) {
          try {
            if (!remoteStream!.getTracks().any((t) => t.id == event.track.id)) {
              remoteStream!.addTrack(event.track);
            }
          } catch (_) {}
          remoteStream!.getAudioTracks().forEach((track) {
            track.enabled = true;
            try {
              Helper.setVolume(1.0, track);
            } catch (_) {}
            track.onMute = () {
              Logger.w('WebRTCService: Remote audio track MUTED by OS! Auto-recovering...');
              _recoverFromSystemMute(track, isRemote: true);
            };
          });
          toggleSpeaker(currentSpeakerState);
          if (onRemoteStreamAdded != null) {
            onRemoteStreamAdded!(remoteStream!);
          }
        }
      };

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
          'androidUseHardwareAudioProcessing': false,
          'audioSampleRate': 48000,
          'audioOutputSampleRate': 48000,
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
    toggleSpeaker(currentSpeakerState);
  }

  Future<void> initAudioSession() async {
    if (Platform.isAndroid) {
      await _configureAndroidAudio();
      _speakerConfigured = true;
      await NativeAudioRouter.setSpeakerphoneOn(currentSpeakerState);
    }
  }

  void toggleSpeaker(bool isSpeakerOn, {bool force = false}) {
    if (!force && _speakerConfigured && currentSpeakerState == isSpeakerOn) {
      return;
    }
    currentSpeakerState = isSpeakerOn;
    _speakerConfigured = true;

    if (Platform.isAndroid) {
      // Android: Single clean routing path via NativeAudioRouter (uses AudioManager.setCommunicationDevice on Android 12+)
      // Avoid calling Helper.setSpeakerphoneOn on Android to prevent Audio HAL race conditions on Android 12+
      NativeAudioRouter.setSpeakerphoneOn(isSpeakerOn);
    } else {
      // iOS: Route through WebRTC Helper to configure AVAudioSession output port
      try {
        Helper.setSpeakerphoneOn(isSpeakerOn);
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
        for (var report in stats) {
          if (report.type == 'candidate-pair' && report.values['state'] == 'succeeded') {
            final double? rtt = report.values['currentRoundTripTime'];
            if (rtt != null) {
              currentPingMs.value = (rtt * 1000).toInt();
            }
            break;
          }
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

  Future<void> dispose() async {
    try {
      _stopPingTimer();
      _iceRecoveryTimer?.cancel();
      _iceRecoveryTimer = null;
      _isRestartingIce = false;
      _lastIceRestartTime = null;
      _lastMuteRecoveryTime = null;
      _androidAudioConfigured = false;
      currentMuteState = false;
      currentSpeakerState = false;
      _speakerConfigured = false;

      // 1. Stop and dispose all local and remote audio tracks FIRST
      final local = localStream;
      localStream = null;
      if (local != null) {
        for (final track in local.getTracks()) {
          await track.stop();
        }
        await local.dispose();
      }

      final remote = remoteStream;
      remoteStream = null;
      if (remote != null) {
        for (final track in remote.getTracks()) {
          await track.stop();
        }
        await remote.dispose();
      }

      // 2. Close and dispose peer connection
      final pc = peerConnection;
      peerConnection = null;
      if (pc != null) {
        await pc.close();
        await pc.dispose();
      }

      // 3. Stop foreground task service
      try {
        ForegroundTaskService.stopService();
      } catch (_) {}

      // 4. Reset audio route LAST so C++ WebRTC destructor cannot re-assert MODE_IN_COMMUNICATION
      if (Platform.isAndroid) {
        await NativeAudioRouter.resetAudioRoute();
      } else {
        try {
          Helper.setSpeakerphoneOn(false);
        } catch (_) {}
      }

      _isRemoteDescriptionSet = false;
      _remoteCandidateQueue.clear();
      _queuedIceCandidates.clear();
      _activeSessionId = null;
      Logger.d('WebRTCService: Disposed peer connection & streams and reset audio route to normal.');
    } catch (e) {
      Logger.e('WebRTCService: Error disposing WebRTC resources -> $e');
    }
  }
}

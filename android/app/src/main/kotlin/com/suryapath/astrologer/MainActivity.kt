package com.suryapath.astrologer

import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.util.Log
import android.view.KeyEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.suryapath.astrologer/app_retain"
    private val AUDIO_CHANNEL = "com.suryapath.app/audio_router"

    private var audioFocusRequest: AudioFocusRequest? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var isCallAudioActive = false
    private var currentSpeakerTarget: Boolean? = null
    private var hasAppliedInitialVolume = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        volumeControlStream = AudioManager.USE_DEFAULT_STREAM_TYPE
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        try {
            com.cloudwebrtc.webrtc.audio.AudioSwitchManager.setAudioSessionManagementEnabled(false)
        } catch (e: Exception) {
            Log.w("AudioRouter", "Could not disable AudioSwitchManager: ${e.message}")
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "bringToForeground") {
                val intent = Intent(context, MainActivity::class.java)
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                context.startActivity(intent)
                result.success(null)
            } else if (call.method == "sendToBackground") {
                moveTaskToBack(true)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_CHANNEL).setMethodCallHandler { call, result ->
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            when (call.method) {
                "setSpeakerphoneOn" -> {
                    val enable = call.argument<Boolean>("enable") ?: false
                    val res = setSpeakerphone(audioManager, enable)
                    result.success(res)
                }
                "setCallVolume" -> {
                    val ratio = call.argument<Double>("ratio") ?: 1.0
                    val maxVolume = audioManager.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)
                    val target = (maxVolume * ratio).toInt().coerceIn(1, maxVolume)
                    audioManager.setStreamVolume(AudioManager.STREAM_VOICE_CALL, target, 0)
                    Log.d("AudioRouter", "setCallVolume ratio=$ratio -> $target/$maxVolume")
                    result.success(true)
                }
                "resetAudioRoute" -> {
                    resetAudio(audioManager)
                    result.success(true)
                }
                "isSpeakerphoneOn" -> {
                    result.success(isSpeakerOn(audioManager))
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun acquireCallResources(audioManager: AudioManager) {
        try {
            // 1. Explicit Voice Communication Audio Focus so OS does not mute stream in background
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (audioFocusRequest == null) {
                    val playbackAttributes = AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                    val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                        .setAudioAttributes(playbackAttributes)
                        .setAcceptsDelayedFocusGain(true)
                        .setOnAudioFocusChangeListener { focusChange ->
                            Log.d("AudioRouter", "onAudioFocusChange: $focusChange")
                            if (focusChange == AudioManager.AUDIOFOCUS_LOSS) {
                                audioFocusRequest = null
                            }
                        }
                        .build()
                    audioFocusRequest = request
                    val res = audioManager.requestAudioFocus(request)
                    Log.d("AudioRouter", "requestAudioFocus result: $res")
                }
            } else {
                @Suppress("DEPRECATION")
                val res = audioManager.requestAudioFocus(
                    null,
                    AudioManager.STREAM_VOICE_CALL,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
                )
                Log.d("AudioRouter", "requestAudioFocus legacy result: $res")
            }

            // 2. Partial WakeLock so CPU doesn't throttle or sleep in background
            if (wakeLock == null) {
                val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = powerManager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SuryaPath:CallWakeLock").apply {
                    setReferenceCounted(false)
                }
            }
            if (wakeLock?.isHeld != true) {
                wakeLock?.acquire(2 * 60 * 60 * 1000L) // 2 hours max
                Log.d("AudioRouter", "WakeLock acquired for call")
            }

            // 3. High-Performance WifiLock so WebRTC UDP sockets don't throttle in background
            if (wifiLock == null) {
                val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                @Suppress("DEPRECATION")
                wifiLock = wifiManager.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "SuryaPath:CallWifiLock").apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock?.isHeld != true) {
                wifiLock?.acquire()
                Log.d("AudioRouter", "WifiLock acquired for call")
            }
        } catch (e: Exception) {
            Log.e("AudioRouter", "Error acquiring call resources: ${e.message}", e)
        }
    }

    private fun releaseCallResources(audioManager: AudioManager) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            } else {
                @Suppress("DEPRECATION")
                audioManager.abandonAudioFocus(null)
            }
            audioFocusRequest = null
            Log.d("AudioRouter", "AudioFocus released")
        } catch (e: Exception) {
            Log.w("AudioRouter", "Error releasing AudioFocus: ${e.message}")
        }

        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
                Log.d("AudioRouter", "WakeLock released")
            }
        } catch (e: Exception) {
            Log.w("AudioRouter", "Error releasing WakeLock: ${e.message}")
        }

        try {
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
                Log.d("AudioRouter", "WifiLock released")
            }
        } catch (e: Exception) {
            Log.w("AudioRouter", "Error releasing WifiLock: ${e.message}")
        }
    }

    private fun setSpeakerphone(audioManager: AudioManager, enable: Boolean): Boolean {
        return try {
            if (!isCallAudioActive || audioFocusRequest == null) {
                acquireCallResources(audioManager)
                isCallAudioActive = true
            }
            if (volumeControlStream != AudioManager.STREAM_VOICE_CALL) {
                volumeControlStream = AudioManager.STREAM_VOICE_CALL
            }
            if (audioManager.mode != AudioManager.MODE_IN_COMMUNICATION) {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            }
            var routed = true

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val devices = audioManager.availableCommunicationDevices
                val currentComm = audioManager.communicationDevice
                if (enable) {
                    val speakerDevice = devices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    }
                    if (speakerDevice != null) {
                        if (currentComm?.id != speakerDevice.id) {
                            routed = audioManager.setCommunicationDevice(speakerDevice)
                            Log.d("AudioRouter", "setCommunicationDevice(SPEAKER) -> $routed")
                        }
                    } else {
                        Log.w("AudioRouter", "No TYPE_BUILTIN_SPEAKER in availableCommunicationDevices")
                    }
                } else {
                    // When speaker is OFF, prioritize wired or Bluetooth headset if connected; otherwise clearCommunicationDevice for clean platform default earpiece
                    val preferred = devices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                        it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                        it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                        it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                    }
                    if (preferred != null) {
                        if (currentComm?.id != preferred.id) {
                            routed = audioManager.setCommunicationDevice(preferred)
                            Log.d("AudioRouter", "setCommunicationDevice(${preferred.type}) -> $routed")
                        }
                    } else if (currentComm != null) {
                        audioManager.clearCommunicationDevice()
                        Log.d("AudioRouter", "Cleared communicationDevice for platform default earpiece")
                    }
                }
            } else {
                if (currentSpeakerTarget != enable) {
                    @Suppress("DEPRECATION")
                    audioManager.isSpeakerphoneOn = enable
                    Log.d("AudioRouter", "Legacy audioManager.isSpeakerphoneOn = $enable")
                }
            }
            currentSpeakerTarget = enable

            // Only boost initial voice call volume once if it starts too low; never override user's hardware volume keys mid-call
            if (!hasAppliedInitialVolume) {
                hasAppliedInitialVolume = true
                try {
                    val maxVolume = audioManager.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)
                    val currentVolume = audioManager.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
                    val minFloor = (maxVolume * 0.5).toInt().coerceAtLeast(1)
                    if (currentVolume < minFloor) {
                        val targetVolume = (maxVolume * 0.85).toInt().coerceAtLeast(1)
                        audioManager.setStreamVolume(AudioManager.STREAM_VOICE_CALL, targetVolume, 0)
                        Log.d("AudioRouter", "Boosted low initial STREAM_VOICE_CALL volume $currentVolume -> $targetVolume/$maxVolume")
                    }
                } catch (volEx: Exception) {
                    Log.w("AudioRouter", "Could not check initial STREAM_VOICE_CALL volume: ${volEx.message}")
                }
            }

            routed
        } catch (e: Exception) {
            Log.e("AudioRouter", "Error setting speakerphone: ${e.message}", e)
            false
        }
    }

    private fun resetAudio(audioManager: AudioManager) {
        try {
            isCallAudioActive = false
            currentSpeakerTarget = null
            hasAppliedInitialVolume = false
            releaseCallResources(audioManager)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.clearCommunicationDevice()
            } else {
                @Suppress("DEPRECATION")
                audioManager.stopBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn = false
            }
            audioManager.mode = AudioManager.MODE_NORMAL
            volumeControlStream = AudioManager.USE_DEFAULT_STREAM_TYPE
            Log.d("AudioRouter", "resetAudio completed")
        } catch (e: Exception) {
            Log.e("AudioRouter", "Error resetting audio: ${e.message}", e)
        }
    }

    private fun isSpeakerOn(audioManager: AudioManager): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val comm = audioManager.communicationDevice
                if (comm != null) {
                    comm.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                } else {
                    @Suppress("DEPRECATION")
                    audioManager.isSpeakerphoneOn
                }
            } else {
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn
            }
        } catch (e: Exception) {
            false
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (isCallAudioActive && (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN)) {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val direction = if (keyCode == KeyEvent.KEYCODE_VOLUME_UP) {
                AudioManager.ADJUST_RAISE
            } else {
                AudioManager.ADJUST_LOWER
            }
            audioManager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL, direction, AudioManager.FLAG_SHOW_UI)
            return true
        }
        return super.onKeyDown(keyCode, event)
    }

    override fun onDestroy() {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            resetAudio(audioManager)
        } catch (_: Exception) {}
        super.onDestroy()
    }
}

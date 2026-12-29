package com.suryapath.astrologer

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import android.view.KeyEvent
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.suryapath.astrologer/app_retain"
    private val AUDIO_CHANNEL = "com.suryapath.app/audio_router"
    private val TELECOM_CHANNEL = "com.suryapath.app/telecom"
    private var telecomChannel: MethodChannel? = null
    private var coreTelecomManager: CoreTelecomCallManager? = null

    private var audioFocusRequest: AudioFocusRequest? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var proximityWakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var isCallAudioActive = false
    private var isLiveSessionActive = false
    private var hasCapturedAudioInProcess = false
    private var currentSpeakerTarget: Boolean? = null
    private var hasAppliedInitialVolume = false
    private var audioMethodChannel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { command -> mainHandler.post(command) }
    private var pendingResetRunnable: Runnable? = null
    private var pendingRouteVerifyRunnable: Runnable? = null
    private var pendingFocusBtRetryRunnable: Runnable? = null
    private var pendingFocusReacquireRunnable: Runnable? = null
    private var focusReacquireAttempts = 0
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private var resetVerifyAttempt = 0
    private var commDeviceListener: Any? = null
    private var lastConfirmedCommDevice: String? = null
    private var lastRouteDebug: String = "none"
    private var startupResetStatus: String = "not_checked"

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        volumeControlStream = AudioManager.USE_DEFAULT_STREAM_TYPE
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            registerCommDeviceListener()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            registerAudioDeviceCallback()
        }
        resetAudioIfIdle()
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

        val audioChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_CHANNEL)
        audioMethodChannel = audioChannel
        audioChannel.setMethodCallHandler { call, result ->
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            when (call.method) {
                "setSpeakerphoneOn" -> {
                    val enable = call.argument<Boolean>("enable") ?: false
                    val force = call.argument<Boolean>("force") ?: false
                    val res = setSpeakerphone(audioManager, enable, force)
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
                "setLiveSessionActive" -> {
                    val active = call.argument<Boolean>("active") ?: false
                    isLiveSessionActive = active
                    Log.d("AudioRouter", "setLiveSessionActive -> $active")
                    result.success(true)
                }
                "isSpeakerphoneOn" -> {
                    result.success(isSpeakerOn(audioManager))
                }
                "getAudioStateSnapshot" -> {
                    result.success(buildAudioStateSnapshot(audioManager))
                }
                "setProximityEnabled" -> {
                    val enable = call.argument<Boolean>("enable") ?: false
                    updateProximityLock(enable)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        val tc = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TELECOM_CHANNEL)
        telecomChannel = tc
        if (coreTelecomManager == null) {
            coreTelecomManager = CoreTelecomCallManager(this) { event, payload ->
                runOnUiThread {
                    try {
                        telecomChannel?.invokeMethod(event, payload)
                    } catch (e: Exception) {
                        Log.w("CoreTelecom", "Failed emitting $event: ${e.message}")
                    }
                }
            }
        }
        tc.setMethodCallHandler { call, result ->
            val mgr = coreTelecomManager
            when (call.method) {
                "ensureRegistered" -> result.success(mgr?.ensureRegistered() ?: false)
                "startCall" -> {
                    val sid = call.argument<String>("sessionId") ?: ""
                    val name = call.argument<String>("displayName") ?: "User"
                    val incoming = call.argument<Boolean>("isIncoming") ?: true
                    val address = call.argument<String>("addressUri")
                    result.success(mgr?.startCall(sid, name, incoming, address) ?: false)
                }
                "setActive" -> result.success(mgr?.setActive(call.argument<String>("sessionId")) ?: false)
                "setSpeaker" -> result.success(mgr?.setSpeaker(call.argument<Boolean>("enable") ?: false) ?: false)
                "endCall" -> result.success(
                    mgr?.endCall(
                        call.argument<String>("sessionId"),
                        call.argument<String>("reason") ?: "local",
                    ) ?: false
                )
                else -> result.notImplemented()
            }
        }
    }

    private fun acquireCallResources(audioManager: AudioManager) {
        hasCapturedAudioInProcess = true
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
                                scheduleFocusReacquireAfterLoss(audioManager)
                            } else if (focusChange == AudioManager.AUDIOFOCUS_GAIN && isCallAudioActive) {
                                cancelPendingFocusReacquire()
                                focusReacquireAttempts = 0
                                mainHandler.post {
                                    if (isCallAudioActive) {
                                        ensureLocksHeld()
                                        val targetSpeaker = currentSpeakerTarget
                                        if (targetSpeaker != null) {
                                            Log.d("AudioRouter", "AUDIOFOCUS_GAIN while call active; restoring route targetSpeaker=$targetSpeaker")
                                            setSpeakerphone(audioManager, targetSpeaker, force = false)
                                            if (!targetSpeaker) {
                                                scheduleBluetoothRestoreAfterFocusGain(audioManager)
                                            }
                                        }
                                    }
                                }
                            }
                            emitAudioFocusEvent(focusChange, audioManager)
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

            // 3. Low-latency WifiLock (API 29+) so WebRTC UDP sockets don't throttle in background
            if (wifiLock == null) {
                val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
                val lockMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wifiManager.createWifiLock(lockMode, "SuryaPath:CallWifiLock").apply {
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

        updateProximityLock(false)
    }

    private fun updateProximityLock(enable: Boolean) {
        try {
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            if (enable) {
                if (!powerManager.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) {
                    return
                }
                if (proximityWakeLock == null) {
                    proximityWakeLock = powerManager.newWakeLock(
                        PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK,
                        "SuryaPath:CallProximityWakeLock"
                    ).apply { setReferenceCounted(false) }
                }
                if (proximityWakeLock?.isHeld != true) {
                    proximityWakeLock?.acquire(2 * 60 * 60 * 1000L)
                    Log.d("AudioRouter", "Proximity wake lock acquired")
                }
            } else {
                if (proximityWakeLock?.isHeld == true) {
                    proximityWakeLock?.release()
                    Log.d("AudioRouter", "Proximity wake lock released")
                }
            }
        } catch (e: Exception) {
            Log.w("AudioRouter", "updateProximityLock($enable) error: ${e.message}")
        }
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun registerCommDeviceListener() {
        if (commDeviceListener != null) return
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val listener = AudioManager.OnCommunicationDeviceChangedListener { device ->
                val desc = device?.let { "${deviceTypeName(it.type)}(${it.type}):${it.productName}" }
                lastConfirmedCommDevice = desc ?: "null"
                Log.d("AudioRouter", "onCommunicationDeviceChanged -> $lastConfirmedCommDevice (active=$isCallAudioActive)")
                emitCommDeviceChangedEvent(lastConfirmedCommDevice ?: "null", audioManager)

                // If Android HAL re-asserts speakerphone after call teardown when idle, clear it cleanly
                // Never interfere if an external SIM/Telecom call (MODE_IN_CALL) is active
                if (!isCallAudioActive && !isLiveSessionActive && audioFocusRequest == null &&
                    device?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER &&
                    audioManager.mode != AudioManager.MODE_IN_CALL &&
                    !hasActiveCommStreams(audioManager)
                ) {
                    Log.w("AudioRouter", "Unexpected SPEAKER communicationDevice while idle; re-applying reset")
                    applyResetCommands(audioManager)
                }
            }
            audioManager.addOnCommunicationDeviceChangedListener(mainExecutor, listener)
            commDeviceListener = listener
        } catch (e: Exception) {
            Log.w("AudioRouter", "Could not register OnCommunicationDeviceChangedListener: ${e.message}")
        }
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun unregisterCommDeviceListener() {
        val listener = commDeviceListener as? AudioManager.OnCommunicationDeviceChangedListener ?: return
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.removeOnCommunicationDeviceChangedListener(listener)
        } catch (e: Exception) {
            Log.w("AudioRouter", "Could not unregister OnCommunicationDeviceChangedListener: ${e.message}")
        } finally {
            commDeviceListener = null
        }
    }

    private fun hasActiveCommPlayback(audioManager: AudioManager): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                audioManager.activePlaybackConfigurations.any {
                    it.audioAttributes.usage == AudioAttributes.USAGE_VOICE_COMMUNICATION ||
                        it.audioAttributes.usage == AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING
                }
            } catch (_: Exception) {
                false
            }
        } else {
            false
        }
    }

    private fun hasActiveCommStreams(audioManager: AudioManager): Boolean {
        val hasCommPlayback = hasActiveCommPlayback(audioManager)
        val hasRecordings = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            try {
                audioManager.activeRecordingConfigurations.isNotEmpty()
            } catch (_: Exception) {
                false
            }
        } else {
            false
        }
        return hasCommPlayback || hasRecordings
    }

    private fun cancelPendingRouteVerify() {
        pendingRouteVerifyRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingRouteVerifyRunnable = null
        pendingFocusBtRetryRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingFocusBtRetryRunnable = null
    }

    private fun ensureLocksHeld() {
        try {
            if (wakeLock?.isHeld != true) {
                wakeLock?.acquire(2 * 60 * 60 * 1000L)
                Log.d("AudioRouter", "Re-acquired WakeLock after focus gain")
            }
            if (wifiLock?.isHeld != true) {
                wifiLock?.acquire()
                Log.d("AudioRouter", "Re-acquired WifiLock after focus gain")
            }
        } catch (e: Exception) {
            Log.w("AudioRouter", "Error ensuring locks held: ${e.message}")
        }
    }

    private fun hasConnectedBluetoothAudioDevice(audioManager: AudioManager): Boolean {
        if (!hasBluetoothConnectPermission()) return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                        it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                        it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                }
            } else {
                false
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun scheduleBluetoothRestoreAfterFocusGain(audioManager: AudioManager) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        if (!hasConnectedBluetoothAudioDevice(audioManager)) return
        val currentCommType = audioManager.communicationDevice?.type
        if (currentCommType == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            currentCommType == AudioDeviceInfo.TYPE_BLE_HEADSET ||
            currentCommType == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
            currentCommType == AudioDeviceInfo.TYPE_USB_HEADSET
        ) {
            return
        }
        pendingFocusBtRetryRunnable?.let { mainHandler.removeCallbacks(it) }
        val retry = Runnable {
            try {
                if (isCallAudioActive && currentSpeakerTarget == false) {
                    val btDevice = findPreferredNonSpeakerDevice(audioManager.availableCommunicationDevices)
                    if (btDevice != null && audioManager.communicationDevice?.id != btDevice.id) {
                        Log.d("AudioRouter", "Delayed post-focus BT restore -> ${deviceTypeName(btDevice.type)}")
                        setSpeakerphone(audioManager, false, force = false)
                    }
                }
            } catch (e: Exception) {
                Log.w("AudioRouter", "Delayed BT restore error: ${e.message}")
            }
        }
        pendingFocusBtRetryRunnable = retry
        mainHandler.postDelayed(retry, 450L)
    }

    @RequiresApi(Build.VERSION_CODES.M)
    private fun registerAudioDeviceCallback() {
        if (audioDeviceCallback != null) return
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val callback = object : AudioDeviceCallback() {
                override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
                    if (!isCallAudioActive || currentSpeakerTarget != false) return
                    val hasCommAccessory = addedDevices.any {
                        it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                            it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                            it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                            it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                    }
                    if (hasCommAccessory) {
                        Log.d("AudioRouter", "Headset/BT added mid-call; reconciling non-speaker route")
                        setSpeakerphone(audioManager, false, force = false)
                    }
                }

                override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
                    if (!isCallAudioActive || currentSpeakerTarget != false) return
                    val removedCommAccessory = removedDevices.any {
                        it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                            it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                            it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                            it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                    }
                    if (removedCommAccessory) {
                        Log.d("AudioRouter", "Headset/BT removed mid-call; reconciling fallback route")
                        setSpeakerphone(audioManager, false, force = false)
                    }
                }
            }
            audioManager.registerAudioDeviceCallback(callback, mainHandler)
            audioDeviceCallback = callback
        } catch (e: Exception) {
            Log.w("AudioRouter", "Could not register AudioDeviceCallback: ${e.message}")
        }
    }

    @RequiresApi(Build.VERSION_CODES.M)
    private fun unregisterAudioDeviceCallback() {
        val cb = audioDeviceCallback ?: return
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.unregisterAudioDeviceCallback(cb)
        } catch (e: Exception) {
            Log.w("AudioRouter", "Could not unregister AudioDeviceCallback: ${e.message}")
        } finally {
            audioDeviceCallback = null
        }
    }

    private fun cancelPendingFocusReacquire() {
        pendingFocusReacquireRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingFocusReacquireRunnable = null
    }

    private fun scheduleFocusReacquireAfterLoss(audioManager: AudioManager) {
        if (!isCallAudioActive || focusReacquireAttempts >= 2) return
        if (audioManager.mode == AudioManager.MODE_IN_CALL) return
        cancelPendingFocusReacquire()
        focusReacquireAttempts++
        val attempt = focusReacquireAttempts
        val runnable = Runnable {
            try {
                if (!isCallAudioActive || audioFocusRequest != null) return@Runnable
                if (audioManager.mode == AudioManager.MODE_IN_CALL) return@Runnable
                Log.d("AudioRouter", "Re-acquiring transient call audio focus after unexpected loss (attempt=$attempt)")
                acquireCallResources(audioManager)
                if (audioFocusRequest != null) {
                    currentSpeakerTarget?.let { target ->
                        setSpeakerphone(audioManager, target, force = false)
                    }
                }
            } catch (e: Exception) {
                Log.w("AudioRouter", "scheduleFocusReacquireAfterLoss failed: ${e.message}")
            }
        }
        pendingFocusReacquireRunnable = runnable
        mainHandler.postDelayed(runnable, 700L)
    }

    private fun cancelPendingReset() {
        cancelPendingFocusReacquire()
        pendingResetRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingResetRunnable = null
        resetVerifyAttempt = 0
    }

    private fun resetAudioIfIdle() {
        try {
            if (isCallAudioActive || audioFocusRequest != null) {
                startupResetStatus = "skipped_active_call_audio"
                return
            }
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (audioManager.mode == AudioManager.MODE_IN_CALL) {
                startupResetStatus = "skipped_external_in_call"
                return
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val commPlaybacks = try {
                    audioManager.activePlaybackConfigurations.count {
                        it.audioAttributes.usage == AudioAttributes.USAGE_VOICE_COMMUNICATION
                    }
                } catch (_: Exception) {
                    0
                }
                if (commPlaybacks > 0) {
                    startupResetStatus = "skipped_external_comm_playback($commPlaybacks)"
                    return
                }
            }
            val currentMode = audioManager.mode
            val currentSpk = isSpeakerOn(audioManager)
            if (currentMode != AudioManager.MODE_NORMAL || currentSpk) {
                Log.d("AudioRouter", "Clearing stale audio state on startup (mode=$currentMode, spk=$currentSpk)")
                resetAudio(audioManager)
                startupResetStatus = "cleared_stale_state(prevMode=$currentMode,prevSpk=$currentSpk)"
            } else {
                startupResetStatus = "idle_already_normal"
            }
        } catch (e: Exception) {
            startupResetStatus = "error:${e.message}"
            Log.w("AudioRouter", "resetAudioIfIdle skipped: ${e.message}")
        }
    }

    private fun hasBluetoothConnectPermission(): Boolean {
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED
    }

    private fun findPreferredNonSpeakerDevice(devices: List<AudioDeviceInfo>): AudioDeviceInfo? {
        val allowBluetooth = hasBluetoothConnectPermission()
        return devices.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                (allowBluetooth && (
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                        it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                    ))
        } ?: devices.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
        }
    }

    private fun isCurrentRouteMatching(audioManager: AudioManager, enable: Boolean): Boolean {
        if (!isCallAudioActive || audioFocusRequest == null) return false
        if (currentSpeakerTarget != enable) return false
        if (audioManager.mode != AudioManager.MODE_IN_COMMUNICATION) return false
        if (volumeControlStream != AudioManager.STREAM_VOICE_CALL) return false

        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val currentComm = audioManager.communicationDevice
            if (enable) {
                currentComm?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
            } else {
                val devices = audioManager.availableCommunicationDevices
                val target = findPreferredNonSpeakerDevice(devices)
                if (target != null) {
                    currentComm?.id == target.id
                } else {
                    currentComm?.type != AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                }
            }
        } else {
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn == enable
        }
    }

    private fun setSpeakerphone(audioManager: AudioManager, enable: Boolean, force: Boolean = false): Boolean {
        return try {
            cancelPendingReset()
            cancelPendingRouteVerify()
            focusReacquireAttempts = 0
            // Never override an active cellular/SIM call route or mode
            if (audioManager.mode == AudioManager.MODE_IN_CALL) {
                lastRouteDebug = "skipped_external_in_call"
                Log.d("AudioRouter", "setSpeakerphone($enable) skipped: external MODE_IN_CALL active")
                return false
            }
            if (coreTelecomManager?.isCallActive == true) {
                lastRouteDebug = "delegated_to_core_telecom"
                return coreTelecomManager?.setSpeaker(enable) ?: false
            }
            if (!force && isCurrentRouteMatching(audioManager, enable)) {
                Log.d("AudioRouter", "setSpeakerphone($enable) skipped (already routed)")
                return true
            }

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
                val availDesc = devices.joinToString(",") { deviceTypeName(it.type) }
                val currentComm = audioManager.communicationDevice
                if (enable) {
                    val speakerDevice = devices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    }
                    if (speakerDevice != null) {
                        if (force || currentComm?.id != speakerDevice.id) {
                            routed = audioManager.setCommunicationDevice(speakerDevice)
                            if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.S_V2) {
                                @Suppress("DEPRECATION")
                                audioManager.isSpeakerphoneOn = true
                            }
                            Log.d("AudioRouter", "setCommunicationDevice(SPEAKER) -> $routed")
                        }
                        lastRouteDebug = "spk=true routed=$routed avail=[$availDesc]"
                        val verifySpeakerModeRunnable = Runnable {
                            try {
                                if (isCallAudioActive &&
                                    currentSpeakerTarget == true &&
                                    audioManager.mode != AudioManager.MODE_IN_CALL &&
                                    audioManager.mode != AudioManager.MODE_IN_COMMUNICATION
                                ) {
                                    audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                                    val spkDev = audioManager.availableCommunicationDevices.firstOrNull {
                                        it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                                    }
                                    if (spkDev != null) {
                                        audioManager.setCommunicationDevice(spkDev)
                                    }
                                    Log.w("AudioRouter", "Post-route verify: restored MODE_IN_COMMUNICATION for speaker")
                                }
                            } catch (_: Exception) {}
                        }
                        pendingRouteVerifyRunnable = verifySpeakerModeRunnable
                        mainHandler.postDelayed(verifySpeakerModeRunnable, 150L)
                    } else {
                        Log.w("AudioRouter", "No TYPE_BUILTIN_SPEAKER in availableCommunicationDevices")
                        lastRouteDebug = "spk=true missing_speaker avail=[$availDesc]"
                        routed = false
                    }
                } else {
                    // On Android 12/12L (API 31-32), clear legacy speakerphone route client as well so HAL releases SPEAKER(2)
                    if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.S_V2) {
                        @Suppress("DEPRECATION")
                        audioManager.isSpeakerphoneOn = false
                    }
                    val targetDevice = findPreferredNonSpeakerDevice(devices)
                    if (targetDevice != null) {
                        // Only clearCommunicationDevice() before setCommunicationDevice() on API 31-32 (Android 12/12L)
                        // where Vivo V2111 kept SPEAKER(2) latched; on API 33+ switching directly avoids dropping the sink.
                        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.S_V2 &&
                            currentComm?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                        ) {
                            try {
                                audioManager.clearCommunicationDevice()
                            } catch (_: Exception) {}
                        }
                        if (force || currentComm?.id != targetDevice.id) {
                            routed = try {
                                audioManager.setCommunicationDevice(targetDevice)
                            } catch (secEx: SecurityException) {
                                Log.w("AudioRouter", "Bluetooth/device permission denied, falling back: ${secEx.message}")
                                val earpiece = devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
                                if (earpiece != null) audioManager.setCommunicationDevice(earpiece) else {
                                    audioManager.clearCommunicationDevice()
                                    false
                                }
                            }
                            Log.d("AudioRouter", "setCommunicationDevice(${deviceTypeName(targetDevice.type)}) -> $routed")
                        }
                        lastRouteDebug = "spk=false target=${deviceTypeName(targetDevice.type)} routed=$routed avail=[$availDesc]"
                    } else {
                        if (currentComm != null) {
                            audioManager.clearCommunicationDevice()
                            Log.d("AudioRouter", "Cleared communicationDevice (no earpiece/headset listed)")
                        }
                        lastRouteDebug = "spk=false cleared_no_target avail=[$availDesc]"
                    }

                    // Async HAL verification on API 31+: retry if SPEAKER stays latched OR communicationDevice is null/failed
                    val verifyRouteRunnable = Runnable {
                        try {
                            if (isCallAudioActive &&
                                audioManager.mode != AudioManager.MODE_IN_CALL &&
                                audioManager.mode != AudioManager.MODE_IN_COMMUNICATION
                            ) {
                                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                            }
                            if (isCallAudioActive && currentSpeakerTarget == false &&
                                audioManager.mode != AudioManager.MODE_IN_CALL &&
                                (audioManager.communicationDevice == null ||
                                    audioManager.communicationDevice?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
                            ) {
                                if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.S_V2) {
                                    @Suppress("DEPRECATION")
                                    audioManager.isSpeakerphoneOn = false
                                }
                                val retryTarget = findPreferredNonSpeakerDevice(audioManager.availableCommunicationDevices)
                                val retryOk = if (retryTarget != null) {
                                    try {
                                        audioManager.setCommunicationDevice(retryTarget)
                                    } catch (secEx: SecurityException) {
                                        Log.w("AudioRouter", "Post-route retry BT permission denied: ${secEx.message}")
                                        audioManager.clearCommunicationDevice()
                                        false
                                    }
                                } else {
                                    audioManager.clearCommunicationDevice()
                                    true
                                }
                                lastRouteDebug = "$lastRouteDebug;retry=$retryOk"
                                Log.w("AudioRouter", "Post-route verify: route not settled, retry -> $retryOk")
                            }
                        } catch (_: Exception) {}
                    }
                    pendingRouteVerifyRunnable = verifyRouteRunnable
                    mainHandler.postDelayed(verifyRouteRunnable, 150L)
                }
            } else {
                @Suppress("DEPRECATION")
                if (force || currentSpeakerTarget != enable || audioManager.isSpeakerphoneOn != enable) {
                    @Suppress("DEPRECATION")
                    audioManager.isSpeakerphoneOn = enable
                    if (hasBluetoothConnectPermission()) {
                        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                        val hasBtHeadset = outputs.any {
                            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP
                        }
                        val hasWiredHeadset = outputs.any {
                            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                                it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                                it.type == AudioDeviceInfo.TYPE_USB_HEADSET
                        }
                        try {
                            if (!enable && hasBtHeadset && !hasWiredHeadset && audioManager.isBluetoothScoAvailableOffCall) {
                                @Suppress("DEPRECATION")
                                audioManager.startBluetoothSco()
                                @Suppress("DEPRECATION")
                                audioManager.isBluetoothScoOn = true
                            } else {
                                @Suppress("DEPRECATION")
                                audioManager.stopBluetoothSco()
                                @Suppress("DEPRECATION")
                                audioManager.isBluetoothScoOn = false
                            }
                        } catch (_: SecurityException) {
                        } catch (_: Exception) {}
                    }
                    Log.d("AudioRouter", "Legacy audioManager.isSpeakerphoneOn = $enable")
                }
                lastRouteDebug = "legacy=$enable"
            }
            currentSpeakerTarget = enable
            updateProximityLock(!enable && isCallAudioActive)

            // Only boost initial voice call volume once if it starts critically low; avoid clipping on 6-step speaker scales
            if (!hasAppliedInitialVolume) {
                hasAppliedInitialVolume = true
                try {
                    val maxVolume = audioManager.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)
                    val currentVolume = audioManager.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
                    val minFloor = (maxVolume * 0.30).toInt().coerceAtLeast(1)
                    if (currentVolume < minFloor) {
                        val targetVolume = (maxVolume * 0.65).roundToInt().coerceIn(1, maxVolume)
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

    private fun applyResetCommands(audioManager: AudioManager) {
        if (audioManager.mode == AudioManager.MODE_IN_CALL) {
            Log.d("AudioRouter", "applyResetCommands skipped: external MODE_IN_CALL active")
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                audioManager.clearCommunicationDevice()
            } catch (_: Exception) {}
        }
        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.S_V2) {
            try {
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn = false
            } catch (_: Exception) {}
        }
        if (hasBluetoothConnectPermission()) {
            try {
                @Suppress("DEPRECATION")
                audioManager.stopBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
            } catch (_: SecurityException) {
            } catch (_: Exception) {}
        }
        audioManager.mode = AudioManager.MODE_NORMAL
        volumeControlStream = AudioManager.USE_DEFAULT_STREAM_TYPE
    }

    private fun scheduleResetVerify(audioManager: AudioManager) {
        val delaysMs = longArrayOf(250L, 700L, 1500L)
        if (resetVerifyAttempt >= delaysMs.size) return
        val delay = delaysMs[resetVerifyAttempt]
        val attemptNumber = resetVerifyAttempt + 1
        resetVerifyAttempt++

        val verifyRunnable = Runnable {
            try {
                if (isCallAudioActive || isLiveSessionActive || audioFocusRequest != null) return@Runnable
                val stillStuck = audioManager.mode != AudioManager.MODE_NORMAL || isSpeakerOn(audioManager)
                if (stillStuck) {
                    // Only defer if an active voice playback stream is still tearing down; never skip reset due to external recordings
                    if (hasActiveCommPlayback(audioManager) && attemptNumber == 1) {
                        Log.d("AudioRouter", "Post-reset verify #$attemptNumber waiting: comm playback still tearing down")
                    } else {
                        Log.d("AudioRouter", "Post-reset verify #$attemptNumber re-applying MODE_NORMAL (mode=${audioManager.mode}, spk=${isSpeakerOn(audioManager)})")
                        applyResetCommands(audioManager)
                    }
                    scheduleResetVerify(audioManager)
                } else {
                    Log.d("AudioRouter", "Post-reset verify #$attemptNumber confirmed MODE_NORMAL")
                }
            } catch (_: Exception) {}
        }
        pendingResetRunnable = verifyRunnable
        mainHandler.postDelayed(verifyRunnable, delay)
    }

    private fun resetAudio(audioManager: AudioManager) {
        try {
            cancelPendingReset()
            cancelPendingRouteVerify()
            focusReacquireAttempts = 0
            isCallAudioActive = false
            currentSpeakerTarget = null
            hasAppliedInitialVolume = false
            releaseCallResources(audioManager)
            // Always restore volume control stream even if an external GSM call owns MODE_IN_CALL
            volumeControlStream = AudioManager.USE_DEFAULT_STREAM_TYPE
            if (audioManager.mode == AudioManager.MODE_IN_CALL) {
                Log.d("AudioRouter", "resetAudio skipped mode/route reset: external MODE_IN_CALL active")
                return
            }
            if (isLiveSessionActive) {
                // Keep loudspeaker route intact for active LiveKit broadcast/playback after a live call ends
                if (audioManager.mode != AudioManager.MODE_NORMAL) {
                    audioManager.mode = AudioManager.MODE_NORMAL
                }
                Log.d("AudioRouter", "resetAudio preserved speaker route because live session is active")
                return
            }
            applyResetCommands(audioManager)
            scheduleResetVerify(audioManager)
            Log.d("AudioRouter", "resetAudio completed")
        } catch (e: Exception) {
            Log.e("AudioRouter", "Error resetting audio: ${e.message}", e)
        }
    }

    private fun isSpeakerOn(audioManager: AudioManager): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.communicationDevice?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
            } else {
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn
            }
        } catch (e: Exception) {
            false
        }
    }

    private fun emitAudioFocusEvent(focusChange: Int, audioManager: AudioManager) {
        val focusName = when (focusChange) {
            AudioManager.AUDIOFOCUS_GAIN -> "AUDIOFOCUS_GAIN"
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT -> "AUDIOFOCUS_GAIN_TRANSIENT"
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK -> "AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK"
            AudioManager.AUDIOFOCUS_LOSS -> "AUDIOFOCUS_LOSS"
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> "AUDIOFOCUS_LOSS_TRANSIENT"
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> "AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK"
            else -> "FOCUS_$focusChange"
        }
        val snapshot = buildAudioStateSnapshot(audioManager)
        runOnUiThread {
            try {
                audioMethodChannel?.invokeMethod(
                    "onAudioFocusChanged",
                    mapOf(
                        "focusChange" to focusChange,
                        "focusName" to focusName,
                        "snapshot" to snapshot
                    )
                )
            } catch (e: Exception) {
                Log.w("AudioRouter", "Failed emitting audio focus event: ${e.message}")
            }
        }
    }

    private fun emitCommDeviceChangedEvent(commDevice: String, audioManager: AudioManager) {
        val snapshot = buildAudioStateSnapshot(audioManager)
        runOnUiThread {
            try {
                audioMethodChannel?.invokeMethod(
                    "onCommunicationDeviceChanged",
                    mapOf(
                        "commDevice" to commDevice,
                        "snapshot" to snapshot
                    )
                )
            } catch (e: Exception) {
                Log.w("AudioRouter", "Failed emitting comm device event: ${e.message}")
            }
        }
    }

    private fun buildAudioStateSnapshot(audioManager: AudioManager): Map<String, Any?> {
        return try {
            val mode = audioManager.mode
            val modeName = when (mode) {
                AudioManager.MODE_NORMAL -> "MODE_NORMAL"
                AudioManager.MODE_RINGTONE -> "MODE_RINGTONE"
                AudioManager.MODE_IN_CALL -> "MODE_IN_CALL"
                AudioManager.MODE_IN_COMMUNICATION -> "MODE_IN_COMMUNICATION"
                AudioManager.MODE_CALL_SCREENING -> "MODE_CALL_SCREENING"
                else -> "MODE_$mode"
            }
            val commDev = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.communicationDevice?.let {
                    "${deviceTypeName(it.type)}(${it.type}):${it.productName}"
                }
            } else {
                null
            }
            val outputs = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                    .map { deviceTypeName(it.type) }
                    .distinct()
            } else {
                emptyList()
            }
            val hasBtRouteDevice = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && (
                audioManager.communicationDevice?.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    audioManager.availableCommunicationDevices.any {
                        it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                            it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                    }
                )
            @Suppress("DEPRECATION")
            val scoOn = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !hasBtRouteDevice) {
                false
            } else {
                audioManager.isBluetoothScoOn
            }
            @Suppress("DEPRECATION")
            val wiredOn = audioManager.isWiredHeadsetOn

            var activePlayCount = 0
            var activeCommPlayCount = 0
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                try {
                    val playConfigs = audioManager.activePlaybackConfigurations
                    activePlayCount = playConfigs.size
                    activeCommPlayCount = playConfigs.count {
                        it.audioAttributes.usage == AudioAttributes.USAGE_VOICE_COMMUNICATION ||
                        it.audioAttributes.usage == AudioAttributes.USAGE_VOICE_COMMUNICATION_SIGNALLING
                    }
                } catch (_: Exception) {}
            }

            val activeRecSummary = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                try {
                    audioManager.activeRecordingConfigurations.map { cfg ->
                        val devType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            cfg.audioDevice?.type?.toString() ?: "null"
                        } else {
                            "na"
                        }
                        val silenced = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            ",sil=${cfg.isClientSilenced}"
                        } else {
                            ""
                        }
                        "src=${cfg.clientAudioSource}(sid=${cfg.clientAudioSessionId},dev=$devType$silenced)"
                    }
                } catch (_: Exception) {
                    emptyList()
                }
            } else {
                emptyList()
            }

            mapOf(
                "mode" to mode,
                "modeName" to modeName,
                "voiceCallVol" to audioManager.getStreamVolume(AudioManager.STREAM_VOICE_CALL),
                "voiceCallMax" to audioManager.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL),
                "musicVol" to audioManager.getStreamVolume(AudioManager.STREAM_MUSIC),
                "musicMax" to audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC),
                "ringVol" to audioManager.getStreamVolume(AudioManager.STREAM_RING),
                "ringMax" to audioManager.getStreamMaxVolume(AudioManager.STREAM_RING),
                "isSpeakerphoneOn" to isSpeakerOn(audioManager),
                "isBluetoothScoOn" to scoOn,
                "isWiredHeadsetOn" to wiredOn,
                "isMicrophoneMute" to audioManager.isMicrophoneMute,
                "isCallAudioActive" to isCallAudioActive,
                "hasAudioFocusRequest" to (audioFocusRequest != null),
                "volumeControlStream" to volumeControlStream,
                "communicationDevice" to commDev,
                "outputDevices" to outputs,
                "activePlaybackCount" to activePlayCount,
                "activeCommPlaybackCount" to activeCommPlayCount,
                "activeRecordings" to activeRecSummary,
                "startupReset" to "$startupResetStatus|route=$lastRouteDebug",
                "pid" to android.os.Process.myPid(),
                "btPerm" to hasBluetoothConnectPermission(),
                "hasCaptured" to hasCapturedAudioInProcess,
                "sdkInt" to Build.VERSION.SDK_INT
            )
        } catch (e: Exception) {
            mapOf("snapshotError" to e.message)
        }
    }

    private fun deviceTypeName(type: Int): String {
        return when (type) {
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "EARPIECE"
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "SPEAKER"
            AudioDeviceInfo.TYPE_WIRED_HEADSET -> "WIRED_HEADSET"
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "WIRED_HEADPHONES"
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "BT_SCO"
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "BT_A2DP"
            AudioDeviceInfo.TYPE_USB_HEADSET -> "USB_HEADSET"
            AudioDeviceInfo.TYPE_USB_DEVICE -> "USB_DEVICE"
            AudioDeviceInfo.TYPE_BLE_HEADSET -> "BLE_HEADSET"
            AudioDeviceInfo.TYPE_BLE_SPEAKER -> "BLE_SPEAKER"
            AudioDeviceInfo.TYPE_HEARING_AID -> "HEARING_AID"
            AudioDeviceInfo.TYPE_TELEPHONY -> "TELEPHONY"
            else -> "TYPE_$type"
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
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            unregisterCommDeviceListener()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            unregisterAudioDeviceCallback()
        }
        if (!isChangingConfigurations && !(isCallAudioActive && !isFinishing)) {
            try {
                val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
                resetAudio(audioManager)
            } catch (_: Exception) {}
        }
        super.onDestroy()
    }
}

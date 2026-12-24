package com.suryapath.astrologer

import android.content.Context
import android.net.Uri
import android.os.Build
import android.telecom.DisconnectCause
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlResult
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Opt-in Android Core-Telecom (CallsManager) bridge for Phase 5A.
 *
 * NOTE: Legacy [com.hiennv.flutter_callkit_incoming.CallkitConnectionService] remains
 * explicitly disabled (`android:enabled="false"`) in AndroidManifest.xml to avoid
 * HyperOS / Funtouch OS volume-key and VoIP HAL locks.
 *
 * Guarded behind [AppConstants.enableCoreTelecom] (false by default). Fails closed
 * (returns false) on API < 26 or any OS/OEM exception so Dart falls back cleanly to
 * the existing MainActivity.kt audio router.
 */
class CoreTelecomCallManager(
    private val context: Context,
    private val onEvent: (String, Map<String, Any?>) -> Unit,
) {
    private val tag = "CoreTelecom"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private var callsManager: Any? = null
    private var activeCallScope: CallControlScope? = null
    private var activeSessionId: String? = null
    private val registered = AtomicBoolean(false)

    val isCallActive: Boolean
        get() = activeCallScope != null

    fun ensureRegistered(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        return try {
            ensureRegisteredApi26()
        } catch (t: Throwable) {
            Log.w(tag, "ensureRegistered failed: ${t.message}")
            false
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun ensureRegisteredApi26(): Boolean {
        if (registered.get() && callsManager != null) return true
        val manager = CallsManager(context.applicationContext)
        manager.registerAppWithTelecom(CallsManager.CAPABILITY_BASELINE)
        callsManager = manager
        registered.set(true)
        Log.d(tag, "Registered app with Core-Telecom CallsManager")
        return true
    }

    fun startCall(
        sessionId: String,
        displayName: String,
        isIncoming: Boolean,
        addressUri: String? = null,
    ): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        return try {
            startCallApi26(sessionId, displayName, isIncoming, addressUri)
        } catch (t: Throwable) {
            Log.w(tag, "startCall failed (falling back to AudioManager): ${t.message}")
            false
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun startCallApi26(
        sessionId: String,
        displayName: String,
        isIncoming: Boolean,
        addressUri: String?,
    ): Boolean {
        if (!ensureRegisteredApi26()) return false
        val manager = callsManager as? CallsManager ?: return false

        activeSessionId = sessionId
        val direction = if (isIncoming) {
            CallAttributesCompat.DIRECTION_INCOMING
        } else {
            CallAttributesCompat.DIRECTION_OUTGOING
        }
        val uri = try {
            Uri.parse(addressUri?.takeIf { it.isNotBlank() } ?: "sip:$sessionId@suryapath.app")
        } catch (_: Exception) {
            Uri.parse("sip:call@suryapath.app")
        }

        val attributes = CallAttributesCompat(
            displayName = displayName.ifBlank { "Surya Path Call" },
            address = uri,
            direction = direction,
            callType = CallAttributesCompat.CALL_TYPE_AUDIO_CALL,
            callCapabilities = CallAttributesCompat.SUPPORTS_SET_INACTIVE,
        )

        scope.launch {
            try {
                manager.addCall(
                    callAttributes = attributes,
                    onAnswer = { _ ->
                        onEvent("onAnswer", mapOf("sessionId" to sessionId))
                    },
                    onDisconnect = { cause ->
                        onEvent(
                            "onDisconnect",
                            mapOf("sessionId" to sessionId, "code" to cause.code),
                        )
                        if (activeSessionId == sessionId) {
                            activeCallScope = null
                            activeSessionId = null
                        }
                    },
                    onSetActive = {
                        onEvent("onSetActive", mapOf("sessionId" to sessionId))
                    },
                    onSetInactive = {
                        onEvent("onSetInactive", mapOf("sessionId" to sessionId))
                    },
                ) {
                    activeCallScope = this
                    activeSessionId = sessionId
                    Log.d(tag, "Call registered with Core-Telecom sessionId=$sessionId incoming=$isIncoming")
                    onEvent("onCallAdded", mapOf("sessionId" to sessionId))
                    if (!isIncoming) {
                        launch {
                            val res = setActive()
                            Log.d(tag, "Outgoing setActive result=$res")
                        }
                    }
                    launch {
                        currentCallEndpoint.collect { endpoint ->
                            onEvent(
                                "onEndpointChanged",
                                mapOf(
                                    "sessionId" to sessionId,
                                    "type" to endpoint.type,
                                    "name" to endpoint.name.toString(),
                                ),
                            )
                        }
                    }
                }
            } catch (t: Throwable) {
                Log.w(tag, "addCall threw for sessionId=$sessionId: ${t.message}")
                if (activeSessionId == sessionId) {
                    activeCallScope = null
                    activeSessionId = null
                }
                onEvent("onError", mapOf("sessionId" to sessionId, "message" to t.message))
            }
        }
        return true
    }

    fun setActive(sessionId: String? = null): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val callScope = activeCallScope ?: return false
        if (sessionId != null && activeSessionId != null && activeSessionId != sessionId) return false
        scope.launch {
            try {
                val res = callScope.setActive()
                if (res is CallControlResult.Error) {
                    Log.w(tag, "setActive failed: ${res.errorCode}")
                }
            } catch (t: Throwable) {
                Log.w(tag, "setActive exception: ${t.message}")
            }
        }
        return true
    }

    fun setSpeaker(enable: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val callScope = activeCallScope ?: return false
        scope.launch {
            try {
                val endpoints = callScope.availableEndpoints.first()
                val target: CallEndpointCompat? = if (enable) {
                    endpoints.firstOrNull { it.type == CallEndpointCompat.TYPE_SPEAKER }
                } else {
                    endpoints.firstOrNull {
                        it.type == CallEndpointCompat.TYPE_BLUETOOTH ||
                            it.type == CallEndpointCompat.TYPE_WIRED_HEADSET
                    } ?: endpoints.firstOrNull { it.type == CallEndpointCompat.TYPE_EARPIECE }
                }
                if (target != null) {
                    val res = callScope.requestEndpointChange(target)
                    Log.d(tag, "requestEndpointChange(${target.name}) -> $res")
                } else {
                    Log.w(tag, "No matching Telecom endpoint for enable=$enable")
                }
            } catch (t: Throwable) {
                Log.w(tag, "setSpeaker($enable) exception: ${t.message}")
            }
        }
        return true
    }

    fun endCall(sessionId: String? = null, reason: String = "local"): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val callScope = activeCallScope ?: return false
        if (sessionId != null && activeSessionId != null && activeSessionId != sessionId) return false
        val causeCode = when (reason.lowercase()) {
            "remote" -> DisconnectCause.REMOTE
            "missed" -> DisconnectCause.MISSED
            "rejected" -> DisconnectCause.REJECTED
            "canceled", "cancelled" -> DisconnectCause.CANCELED
            "busy" -> DisconnectCause.BUSY
            else -> DisconnectCause.LOCAL
        }
        activeCallScope = null
        activeSessionId = null
        scope.launch {
            try {
                callScope.disconnect(DisconnectCause(causeCode))
                Log.d(tag, "Disconnected Core-Telecom call reason=$reason")
            } catch (t: Throwable) {
                Log.w(tag, "disconnect exception: ${t.message}")
            }
        }
        return true
    }
}

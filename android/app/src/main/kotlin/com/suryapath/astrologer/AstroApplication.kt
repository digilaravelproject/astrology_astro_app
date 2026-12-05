package com.suryapath.astrologer

import android.util.Log
import io.flutter.app.FlutterApplication

class AstroApplication : FlutterApplication() {
    override fun onCreate() {
        super.onCreate()
        try {
            com.cloudwebrtc.webrtc.audio.AudioSwitchManager.setAudioSessionManagementEnabled(false)
        } catch (e: Exception) {
            Log.w("AstroApplication", "Could not disable AudioSwitchManager: ${e.message}")
        }
    }
}

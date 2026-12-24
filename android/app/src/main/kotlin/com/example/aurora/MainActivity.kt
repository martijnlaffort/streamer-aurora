package com.example.aurora

import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.View
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var cast: CastBridge? = null
    private var localMedia: LocalMediaBridge? = null

    /**
     * Reports whether we are running on a television, so the Flutter layer can
     * switch to the D-pad / 10-foot UI (PRD Phase 3).
     *
     * This has to come from the platform: screen size is not a usable proxy — a
     * tablet or the Windows desktop build is just as large — and Flutter exposes
     * no equivalent. UI_MODE_TYPE_TELEVISION is exactly what Android reports on
     * a leanback device such as the Google TV Streamer.
     */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dawnplayer/platform",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isTelevision" -> result.success(isTelevision())
                "deviceName" -> result.success(deviceName())
                else -> result.notImplemented()
            }
        }
        cast = CastBridge(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        localMedia = LocalMediaBridge(this, flutterEngine.dartExecutor.binaryMessenger).also {
            // The playlist that launched the app, if one did.
            it.handleIntent(intent)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Android draws its own border around whatever has focus when a remote
        // is used, and to Android the whole app is one view: some boxes put a
        // frame around the entire screen. The app shows focus itself.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val app: View? = findViewById(FLUTTER_VIEW_ID)
            app?.defaultFocusHighlightEnabled = false
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        localMedia?.handleIntent(intent)
    }

    @Deprecated("Paired with startActivityForResult in LocalMediaBridge.")
    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (localMedia?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        cast?.dispose()
        cast = null
        super.onDestroy()
    }

    /** The name its owner gave this device, else its model: "Living Room TV". */
    private fun deviceName(): String =
        Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)
            ?.takeIf { it.isNotBlank() }
            ?: Build.MODEL

    private fun isTelevision(): Boolean {
        val uiModeManager = getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
        if (uiModeManager?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION) {
            return true
        }
        // Some leanback devices report a normal ui mode; the system features are
        // a second opinion rather than a replacement. Cheap Android boxes claim
        // none of the television ones, but they have no touch screen, and the
        // phone layout cannot be operated with their remote at all.
        return packageManager.hasSystemFeature("android.software.leanback") ||
            packageManager.hasSystemFeature("amazon.hardware.fire_tv") ||
            !packageManager.hasSystemFeature("android.hardware.touchscreen") &&
            !packageManager.hasSystemFeature("android.hardware.faketouch")
    }
}

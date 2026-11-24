package com.bsat.app

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.core.app.ActivityCompat
import com.bsat.ussd.NativeLogger
import com.bsat.ussd.UssdRunner
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val LOGGER_CHANNEL = "bsat_logger"
    private val UPDATE_CHANNEL = "bsat_app_update"
    private val REQUEST_CALL = 1

    companion object {
        /** Process-wide main engine; it owns the LAN forwarding listener. */
        private const val MAIN_ENGINE_ID = "bsat_main_engine"
    }

    /**
     * Keeps the main Flutter engine (and the LAN listener running in its
     * isolate) alive for as long as the process lives, instead of tying it to
     * this activity. Closing the screen, pressing Back or swiping BSAT out of
     * Recents destroys only the activity; the foreground background service
     * keeps the process alive, so paired phones stay connected over LAN.
     * Reopening BSAT re-attaches to the same running engine.
     */
    override fun provideFlutterEngine(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(MAIN_ENGINE_ID)?.let { return it }
        val engine = FlutterEngine(context.applicationContext)
        // Engine-scoped channels: registered once, not on every re-attach.
        val messenger = engine.dartExecutor.binaryMessenger
        LanIdentityKeyWrapper.register(messenger, applicationContext)
        LanNetworkLocks.register(messenger, applicationContext)
        cache.put(MAIN_ENGINE_ID, engine)
        // The activity delegate runs the Dart entrypoint on first attach only.
        return engine
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        NativeLogger.loggerMethodChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LOGGER_CHANNEL)
        NativeLogger.sendLog("info", "MainActivity", "Android Engine Configured!")

        UssdRunner.requestPermissions = { permissions ->
            ActivityCompat.requestPermissions(this, permissions, REQUEST_CALL)
        }

        // In-app updates: Android asks once per app before it installs an APK
        // the app downloaded ("Install unknown apps").
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "canInstallPackages" ->
                        result.success(packageManager.canRequestPackageInstalls())
                    "openInstallPermission" -> {
                        try {
                            startActivity(
                                Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName")
                                )
                            )
                        } catch (e: Exception) {
                            startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES))
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        super.onDestroy()
        // The plugins have now detached from this activity, but the cached
        // engine keeps running (LAN forwarding). Restore the Telephony
        // channel, which its plugin drops on activity detach.
        FlutterEngineCache.getInstance().get(MAIN_ENGINE_ID)?.let {
            TelephonyChannelRestorer.restore(it, applicationContext)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        // The engine (and LAN listener with its Wi-Fi/multicast locks) outlives
        // this activity, so the LAN locks are intentionally kept. Only
        // activity-bound hooks are cleared here.
        UssdRunner.requestPermissions = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}

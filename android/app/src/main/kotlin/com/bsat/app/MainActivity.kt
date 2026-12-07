package com.bsat.app

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import com.bsat.alarm.AlarmRinger
import com.bsat.ussd.NativeLogger
import com.bsat.ussd.UssdRunner
import com.crazecoder.openfile.OpenFilePlugin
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
        CpuWakeLock.register(messenger, applicationContext)
        cache.put(MAIN_ENGINE_ID, engine)
        // The activity delegate runs the Dart entrypoint on first attach only.
        return engine
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // The screen stays on while BSAT is on it. Set on every new activity:
        // the cached engine does not rebuild the Dart screens when BSAT is
        // reopened, so a keep-awake request from Dart reached only the first
        // activity's window.
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        showOverLockScreenIfAlarm(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        showOverLockScreenIfAlarm(intent)
    }

    /**
     * An app alert (bsat_alarm) opens BSAT with its pulse dialog even on the
     * lock screen. Only then: opened any other way, BSAT stays behind the
     * lock as usual, and leaving the screen puts it back behind the lock.
     */
    private fun showOverLockScreenIfAlarm(intent: Intent?) {
        if (intent?.getBooleanExtra(AlarmRinger.EXTRA_FROM_ALARM, false) != true) return
        setLockScreenVisibility(true)
    }

    override fun onStop() {
        super.onStop()
        setLockScreenVisibility(false)
    }

    @Suppress("DEPRECATION")
    private fun setLockScreenVisibility(show: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(show)
            setTurnScreenOn(show)
        } else {
            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (show) window.addFlags(flags) else window.clearFlags(flags)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // open_filex drops its "open_file" channel whenever the activity
        // detaches (closing the screen, or just rotating it) and only builds
        // it again on engine attach, which the cached engine never repeats.
        // The in-app updater then crashed with MissingPluginException when
        // opening the downloaded APK. This runs after the plugins are attached
        // to this activity, so the plugin also has its activity again.
        try {
            PluginEngineBinding.reattach(flutterEngine, this, OpenFilePlugin::class.java)
        } catch (e: Exception) {
            android.util.Log.e("MainActivity",
                "Could not restore the open_file channel: ${e.javaClass.simpleName}")
        }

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

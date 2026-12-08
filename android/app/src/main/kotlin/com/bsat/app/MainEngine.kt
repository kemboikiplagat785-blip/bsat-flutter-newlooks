package com.bsat.app

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * The process-wide main Flutter engine. Its isolate owns the LAN forwarding
 * listener, so it must run whenever BSAT's process runs, not only after the
 * screen was opened.
 *
 * - Opened from the screen: [MainActivity] takes the engine from
 *   [getOrCreate] and runs `main()` on it, as before.
 * - Started without the screen (phone restarted, Android restarted the
 *   foreground service after killing the process, or an SMS or FCM message
 *   started the process): [BsatApplication] calls [scheduleHeadlessStart].
 *   When this phone has a LAN pairing and the screen has not created the
 *   engine meanwhile, the engine runs `lanHeadlessMain()`, which starts the
 *   services (LAN listener included) but not the screens. When the screen
 *   later attaches, [uiAttached] tells Dart to start them.
 */
object MainEngine {
    const val ID = "bsat_main_engine"
    private const val CHANNEL = "com.bsat.app/main_engine"
    private const val HEADLESS_ENTRYPOINT = "lanHeadlessMain"
    private const val TAG = "BsatMainEngine"

    /** Gives the screen time to create the engine itself on a normal launch. */
    private const val HEADLESS_START_DELAY_MS = 3000L

    private var startedHeadless = false
    private var dartReady = false
    private var uiRequested = false
    private var channel: MethodChannel? = null

    /** The cached main engine, created with BSAT's channels on first use. */
    @Synchronized
    fun getOrCreate(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(ID)?.let { return it }
        val app = context.applicationContext
        val engine = FlutterEngine(app)
        // Engine-scoped channels: registered once, not on every re-attach.
        val messenger = engine.dartExecutor.binaryMessenger
        LanIdentityKeyWrapper.register(messenger, app)
        LanNetworkLocks.register(messenger, app)
        CpuWakeLock.register(messenger, app)
        WhatsappBotBridge.register(messenger, app)
        channel = MethodChannel(messenger, CHANNEL).also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    // Sent by lanHeadlessMain once its services run: answers
                    // whether the screen is already waiting for its UI.
                    "headlessReady" -> {
                        dartReady = true
                        result.success(uiRequested)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        FlutterEngineCache.getInstance().put(ID, engine)
        return engine
    }

    fun scheduleHeadlessStart(context: Context) {
        val app = context.applicationContext
        Handler(Looper.getMainLooper()).postDelayed(
            { startHeadless(app) },
            HEADLESS_START_DELAY_MS,
        )
    }

    /**
     * Runs the main engine now if it is not running (the WhatsApp bot got a
     * message, or its listener connected, while BSAT's screen was closed).
     */
    fun ensureStarted(context: Context) {
        Handler(Looper.getMainLooper()).post { startHeadless(context.applicationContext, force = true) }
    }

    private fun startHeadless(context: Context, force: Boolean = false) {
        if (FlutterEngineCache.getInstance().get(ID) != null) return
        if (!force && !LanNetworkLocks.autoStartWanted(context) &&
            !WhatsappBotBridge.isEnabled(context)) return
        try {
            val engine = getOrCreate(context)
            val loader = FlutterInjector.instance().flutterLoader()
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), HEADLESS_ENTRYPOINT)
            )
            startedHeadless = true
            Log.i(TAG, "Main engine started without the screen")
        } catch (e: Exception) {
            Log.e(TAG, "Could not start the main engine: ${e.javaClass.simpleName}: ${e.message}")
        }
    }

    /** The screen attached to the engine: start the UI of a headless start. */
    fun uiAttached() {
        if (!startedHeadless || uiRequested) return
        uiRequested = true
        if (dartReady) channel?.invokeMethod("startUi", null)
    }
}

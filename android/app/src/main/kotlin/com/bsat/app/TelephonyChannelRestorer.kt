package com.bsat.app

import android.content.Context
import android.util.Log
import com.shounakmulay.telephony.TelephonyPlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin

/**
 * Keeps the `another_telephony` channel working in the main engine after
 * BSAT's screen closes.
 *
 * The main engine outlives the activity (see [MainActivity]) so LAN
 * forwarding keeps running in the background. But `TelephonyPlugin` removes
 * its method-call handler in `onDetachedFromActivity` and never restores it,
 * so every Telephony call from the main isolate (SIM list for USSD, sending
 * SMS replies, reading the inbox) then fails with MissingPluginException —
 * e.g. a LAN-forwarded job could not dial.
 *
 * After the activity detaches this re-runs the plugin's own engine setup, so
 * the channel gets a fresh handler without an activity: like the background
 * isolates, it checks permissions instead of prompting. When the screen
 * reopens, the plugin's normal `onAttachedToActivity` gives that same handler
 * the activity again (permission prompts work). Incoming SMS keep going to
 * the background handler while the screen is closed, as before.
 */
object TelephonyChannelRestorer {
    private const val TAG = "TelephonyRestorer"

    fun restore(engine: FlutterEngine, context: Context) {
        try {
            val plugin = engine.plugins.get(TelephonyPlugin::class.java) ?: return
            plugin.onAttachedToEngine(binding(engine, context.applicationContext))
            Log.i(TAG, "Telephony channel restored for the background engine")
        } catch (e: Exception) {
            Log.e(TAG, "Could not restore the Telephony channel: ${e.javaClass.simpleName}")
        }
    }

    /** The binding TelephonyPlugin reads: application context and messenger. */
    private fun binding(engine: FlutterEngine, context: Context) =
        FlutterPlugin.FlutterPluginBinding(
            context,
            engine,
            engine.dartExecutor,
            engine.renderer,
            engine.platformViewsController.registry,
            Assets,
            null,
        )

    private object Assets : FlutterPlugin.FlutterAssets {
        private val loader get() = FlutterInjector.instance().flutterLoader()

        override fun getAssetFilePathByName(assetFileName: String): String =
            loader.getLookupKeyForAsset(assetFileName)

        override fun getAssetFilePathByName(assetFileName: String, packageName: String): String =
            loader.getLookupKeyForAsset(assetFileName, packageName)

        override fun getAssetFilePathBySubpath(assetSubpath: String): String =
            loader.getLookupKeyForAsset(assetSubpath)

        override fun getAssetFilePathBySubpath(assetSubpath: String, packageName: String): String =
            loader.getLookupKeyForAsset(assetSubpath, packageName)
    }
}

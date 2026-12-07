package com.bsat.app

import android.content.Context
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin

/**
 * Re-runs a plugin's engine setup on the cached main engine.
 *
 * The main engine outlives the activity (see [MainActivity]). Some plugins
 * drop their method channel when the activity detaches and only create it
 * again in `onAttachedToEngine`, which a cached engine never calls a second
 * time. Calling it here with an equivalent binding gives them a fresh channel.
 */
object PluginEngineBinding {

    /** Returns false when the plugin is not registered on [engine]. */
    fun reattach(
        engine: FlutterEngine,
        context: Context,
        pluginClass: Class<out FlutterPlugin>,
    ): Boolean {
        val plugin = engine.plugins.get(pluginClass) ?: return false
        plugin.onAttachedToEngine(binding(engine, context.applicationContext))
        return true
    }

    /** The binding plugins read: application context and messenger. */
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

package com.bsat.alarm

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.telecom.TelecomManager
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter attaches a plugin to every engine: the app's screen, the background
 * service, and the SMS and Firebase background handlers. Any of them can so
 * raise an alert whether or not BSAT's screen exists.
 */
class BsatAlarmPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private lateinit var context: Context

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "ring" -> {
                    AlarmRinger.ring(
                        context,
                        AlarmRequest(
                            title = call.argument<String>("title") ?: "BSAT alert",
                            body = call.argument<String>("body") ?: "",
                            loud = call.argument<Boolean>("loud") ?: true,
                            playTone = call.argument<Boolean>("playTone") ?: true,
                            tone = call.argument<String>("tone") ?: "alarm",
                            volume = call.argument<Double>("volume") ?: 0.8,
                            vibrate = call.argument<Boolean>("vibrate") ?: true,
                            wakeScreen = call.argument<Boolean>("wakeScreen") ?: true,
                        )
                    )
                    result.success(null)
                }
                "stop" -> {
                    AlarmRinger.stop(context, cancelNotification = true)
                    result.success(null)
                }
                "isRinging" -> result.success(AlarmRinger.isRinging())
                "canUseFullScreen" -> result.success(AlarmRinger.canUseFullScreen(context))
                "openFullScreenSettings" -> {
                    openFullScreenSettings()
                    result.success(null)
                }
                "isAccessibilityEnabled" -> result.success(isAccessibilityEnabled())
                "signalLevels" -> result.success(signalLevels())
                "placeCall" -> result.success(placeCall(call.argument<String>("number") ?: ""))
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("bsat_alarm", e.message, null)
        }
    }

    /** Whether one of BSAT's own accessibility services is switched on. */
    private fun isAccessibilityEnabled(): Boolean {
        val resolver = context.contentResolver
        if (Settings.Secure.getInt(resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0) != 1) {
            return false
        }
        val enabled = Settings.Secure.getString(
            resolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
        ) ?: return false
        return enabled.split(':').any { it.startsWith("${context.packageName}/") }
    }

    /**
     * Each active SIM's signal bars, 0 (none) to 4 (great); -1 where Android
     * does not say (before Android 9, or without phone permission).
     */
    private fun signalLevels(): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return emptyList()
        if (context.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) !=
            PackageManager.PERMISSION_GRANTED
        ) return emptyList()
        val subscriptions = context.getSystemService(SubscriptionManager::class.java)
            ?.activeSubscriptionInfoList ?: return emptyList()
        val telephony = context.getSystemService(TelephonyManager::class.java)
            ?: return emptyList()
        return subscriptions.map { info ->
            val level = try {
                telephony.createForSubscriptionId(info.subscriptionId).signalStrength?.level ?: -1
            } catch (_: Exception) {
                -1
            }
            mapOf(
                "slot" to info.simSlotIndex,
                "subscriptionId" to info.subscriptionId,
                "carrier" to (info.carrierName?.toString() ?: ""),
                "level" to level,
            )
        }
    }

    /** Calls [number] straight away (no dialer screen). False without permission. */
    private fun placeCall(number: String): Boolean {
        if (number.isBlank()) return false
        if (context.checkSelfPermission(Manifest.permission.CALL_PHONE) !=
            PackageManager.PERMISSION_GRANTED
        ) return false
        val telecom = context.getSystemService(TelecomManager::class.java) ?: return false
        telecom.placeCall(Uri.fromParts("tel", number, null), Bundle())
        return true
    }

    private fun openFullScreenSettings() {
        val intent = if (Build.VERSION.SDK_INT >= 34) {
            Intent(
                Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                Uri.parse("package:${context.packageName}")
            )
        } else {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        }
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private companion object {
        const val CHANNEL = "com.bsat.app/alarm"
    }
}

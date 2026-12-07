package com.bsat.app

import android.content.Context
import android.os.PowerManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * A partial wake lock: keeps the CPU running with the screen off, so the
 * background service's retry timer, incoming payments and USSD dialing go on
 * while the phone sleeps. The screen itself may turn off.
 *
 * Held while BSAT is running (not paused). Not reference-counted, so repeated
 * acquire/release calls are safe. The lock is process-wide: acquired from the
 * main engine, it also keeps the background service's isolate running.
 */
object CpuWakeLock {
    const val CHANNEL = "com.bsat.app/cpu_wake_lock"
    private const val TAG = "bsat:cpu"

    private var wakeLock: PowerManager.WakeLock? = null

    fun register(messenger: BinaryMessenger, context: Context) {
        val appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "acquire" -> {
                        acquire(appContext)
                        result.success(null)
                    }
                    "release" -> {
                        release()
                        result.success(null)
                    }
                    "isHeld" -> result.success(wakeLock?.isHeld == true)
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("cpu_wake_lock", e.message, null)
            }
        }
    }

    // No timeout: BSAT releases it when paused.
    @Synchronized
    @Suppress("WakelockTimeout")
    private fun acquire(context: Context) {
        val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        val lock = wakeLock ?: power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, TAG)
            .also {
                it.setReferenceCounted(false)
                wakeLock = it
            }
        if (!lock.isHeld) lock.acquire()
    }

    @Synchronized
    fun release() {
        wakeLock?.let { if (it.isHeld) it.release() }
    }
}

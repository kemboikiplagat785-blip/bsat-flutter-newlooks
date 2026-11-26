package com.bsat.alarm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.util.Log
import kotlin.math.roundToInt

/** What one alert asks the phone to do. */
data class AlarmRequest(
    val title: String,
    val body: String,
    /** Plays the tone, vibrates and wakes the screen as set; false = a quiet pop-up. */
    val loud: Boolean,
    val playTone: Boolean,
    /** "alarm" or "ringtone". */
    val tone: String,
    /** 0.0 to 1.0 of the alarm stream's range. */
    val volume: Double,
    val vibrate: Boolean,
    val wakeScreen: Boolean,
)

/**
 * Rings BSAT's app alerts. One alarm at a time: a new one replaces the one
 * ringing. Sound and vibration stop on Stop, on swiping the notification
 * away, from the app, or by themselves after [MAX_RING_MS].
 *
 * The tone plays on the alarm stream at the volume the user chose. The
 * stream's own volume is set for the ring and put back afterwards, so a phone
 * left with its alarm volume at zero still rings.
 */
object AlarmRinger {
    private const val TAG = "BsatAlarm"
    private const val CHANNEL_ID = "bsat_app_alerts"
    private const val QUIET_CHANNEL_ID = "bsat_app_popups"
    const val ALARM_NOTIFICATION_ID = 73100
    private const val POPUP_NOTIFICATION_ID = 73101
    const val ACTION_STOP = "com.bsat.alarm.STOP"

    /** Set on the intent that opens BSAT from an alarm, so it may show over the lock screen. */
    const val EXTRA_FROM_ALARM = "bsat_alarm"
    private const val MAX_RING_MS = 2 * 60 * 1000L
    private const val WAKE_MS = 30 * 1000L

    private val handler = Handler(Looper.getMainLooper())
    private var player: MediaPlayer? = null
    private var vibrator: Vibrator? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var savedAlarmVolume: Int? = null
    private var appContext: Context? = null
    private val autoStop = Runnable { appContext?.let { stop(it, cancelNotification = false) } }

    @Synchronized
    fun isRinging(): Boolean = player != null || vibrator != null

    @Synchronized
    fun ring(context: Context, request: AlarmRequest) {
        val app = context.applicationContext
        appContext = app
        if (!request.loud) {
            notify(app, request, POPUP_NOTIFICATION_ID, QUIET_CHANNEL_ID, ringing = false)
            return
        }

        stop(app, cancelNotification = false)
        notify(app, request, ALARM_NOTIFICATION_ID, CHANNEL_ID, ringing = request.playTone || request.vibrate)
        if (request.wakeScreen) wakeScreen(app)
        if (request.playTone) playTone(app, request.tone, request.volume)
        if (request.vibrate) vibrate(app)
        if (request.playTone || request.vibrate) handler.postDelayed(autoStop, MAX_RING_MS)
    }

    @Synchronized
    fun stop(context: Context, cancelNotification: Boolean) {
        val app = context.applicationContext
        handler.removeCallbacks(autoStop)
        player?.let {
            try {
                it.stop()
            } catch (_: Exception) {
            }
            it.release()
        }
        player = null
        vibrator?.cancel()
        vibrator = null
        restoreVolume(app)
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        if (cancelNotification) {
            app.getSystemService(NotificationManager::class.java)?.cancel(ALARM_NOTIFICATION_ID)
        }
    }

    // --- Sound -----------------------------------------------------------

    private fun playTone(context: Context, tone: String, volume: Double) {
        val uri = toneUri(context, tone) ?: return
        val audio = context.getSystemService(AudioManager::class.java)
        if (audio != null) {
            try {
                val max = audio.getStreamMaxVolume(AudioManager.STREAM_ALARM)
                val target = (max * volume.coerceIn(0.0, 1.0)).roundToInt().coerceIn(1, max)
                savedAlarmVolume = audio.getStreamVolume(AudioManager.STREAM_ALARM)
                audio.setStreamVolume(AudioManager.STREAM_ALARM, target, 0)
            } catch (e: Exception) {
                // Do Not Disturb policy can refuse it; the stream's own volume is used.
                savedAlarmVolume = null
                Log.w(TAG, "Alarm volume not set: ${e.javaClass.simpleName}")
            }
        }
        try {
            player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_ALARM)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                )
                setDataSource(context, uri)
                isLooping = true
                prepare()
                start()
            }
        } catch (e: Exception) {
            Log.e(TAG, "Tone did not play: ${e.javaClass.simpleName}")
            player?.release()
            player = null
            restoreVolume(context)
        }
    }

    private fun toneUri(context: Context, tone: String): Uri? {
        val preferred = if (tone == "ringtone") {
            RingtoneManager.getActualDefaultRingtoneUri(context, RingtoneManager.TYPE_RINGTONE)
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        } else {
            RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
        }
        return preferred
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
            ?: Settings.System.DEFAULT_NOTIFICATION_URI
    }

    private fun restoreVolume(context: Context) {
        val saved = savedAlarmVolume ?: return
        savedAlarmVolume = null
        try {
            context.getSystemService(AudioManager::class.java)
                ?.setStreamVolume(AudioManager.STREAM_ALARM, saved, 0)
        } catch (_: Exception) {
        }
    }

    // --- Vibration and screen ----------------------------------------------

    @Suppress("DEPRECATION")
    private fun vibrate(context: Context) {
        val v = context.getSystemService(Vibrator::class.java) ?: return
        if (!v.hasVibrator()) return
        v.vibrate(
            VibrationEffect.createWaveform(longArrayOf(0, 900, 600), 0),
            AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build()
        )
        vibrator = v
    }

    @Suppress("DEPRECATION")
    private fun wakeScreen(context: Context) {
        val power = context.getSystemService(PowerManager::class.java) ?: return
        // A full-screen notification opens BSAT where Android allows it; this
        // turns the screen on even where it does not.
        wakeLock = power.newWakeLock(
            PowerManager.SCREEN_BRIGHT_WAKE_LOCK or
                PowerManager.ACQUIRE_CAUSES_WAKEUP or
                PowerManager.ON_AFTER_RELEASE,
            "bsat:app-alert"
        ).apply {
            setReferenceCounted(false)
            acquire(WAKE_MS)
        }
    }

    // --- Notification ------------------------------------------------------

    fun canUseFullScreen(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 34) return true
        return context.getSystemService(NotificationManager::class.java)
            ?.canUseFullScreenIntent() ?: false
    }

    private fun notify(
        context: Context,
        request: AlarmRequest,
        id: Int,
        channelId: String,
        ringing: Boolean,
    ) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        ensureChannels(manager)

        val open = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra(EXTRA_FROM_ALARM, request.loud && request.wakeScreen)
        }
        val openPending = open?.let {
            PendingIntent.getActivity(
                context, id, it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        }

        val builder = Notification.Builder(context, channelId)
            .setSmallIcon(context.applicationInfo.icon)
            .setContentTitle(request.title)
            .setContentText(request.body)
            .setStyle(Notification.BigTextStyle().bigText(request.body))
            .setAutoCancel(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(if (request.loud) Notification.CATEGORY_ALARM else Notification.CATEGORY_STATUS)
        openPending?.let { builder.setContentIntent(it) }

        if (ringing) {
            val stop = PendingIntent.getBroadcast(
                context, 0,
                Intent(context, AlarmStopReceiver::class.java).setAction(ACTION_STOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            builder.addAction(Notification.Action.Builder(null, "Stop alarm", stop).build())
            builder.setDeleteIntent(stop)
        }
        if (request.loud && request.wakeScreen && openPending != null && canUseFullScreen(context)) {
            builder.setFullScreenIntent(openPending, true)
        }

        try {
            manager.notify(id, builder.build())
        } catch (e: SecurityException) {
            // Notifications not allowed: the tone, vibration and call still work.
            Log.w(TAG, "Alert notification refused")
        }
    }

    private fun ensureChannels(manager: NotificationManager) {
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "BSAT alarms", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Failed transactions, low airtime, low units and disconnections"
                    // BSAT plays the chosen tone and vibration itself.
                    setSound(null, null)
                    enableVibration(false)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                }
            )
        }
        if (manager.getNotificationChannel(QUIET_CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(QUIET_CHANNEL_ID, "BSAT pop-ups", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Weak or fair network signal"
                }
            )
        }
    }
}

/** The alarm notification's Stop button, and swiping the notification away. */
class AlarmStopReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        AlarmRinger.stop(context, cancelNotification = true)
    }
}

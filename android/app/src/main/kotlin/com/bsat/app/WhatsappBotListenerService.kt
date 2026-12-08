package com.bsat.app

import android.app.Notification
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

/**
 * WhatsApp sales bot: reads incoming WhatsApp (and WhatsApp Business)
 * messages from their notifications and keeps each chat's reply action, so
 * the bot can answer in the chat. Messages are queued on disk and handed to
 * Dart (see [WhatsappBotBridge]); nothing is lost while BSAT starts.
 *
 * Skipped: group chats, summary notifications, the business's own messages
 * (no sender) and messages already seen (WhatsApp re-posts a chat's
 * notification with its earlier messages).
 */
class WhatsappBotListenerService : NotificationListenerService() {

    companion object {
        private const val TAG = "BsatWhatsappBot"
        val PACKAGES = setOf("com.whatsapp", "com.whatsapp.w4b")

        /** The latest reply action of each chat (by chat key). */
        private val replyActions = ConcurrentHashMap<String, Notification.Action>()

        /**
         * Replies in [chatKey] with [text] through the chat's notification.
         * False when the chat has no reply action (notification cleared, or
         * none seen since BSAT started).
         */
        fun reply(context: Context, chatKey: String, text: String): Boolean {
            val action = replyActions[chatKey] ?: return false
            val inputs = action.remoteInputs ?: return false
            if (inputs.isEmpty()) return false
            return try {
                val intent = Intent()
                val results = Bundle()
                for (input in inputs) results.putCharSequence(input.resultKey, text)
                RemoteInput.addResultsToIntent(inputs, intent, results)
                action.actionIntent.send(context, 0, intent)
                true
            } catch (e: PendingIntent.CanceledException) {
                replyActions.remove(chatKey)
                Log.w(TAG, "Reply action of a chat expired")
                false
            } catch (e: Exception) {
                Log.e(TAG, "Reply failed: ${e.javaClass.simpleName}: ${e.message}")
                false
            }
        }

        fun hasReplyAction(chatKey: String) = replyActions.containsKey(chatKey)
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        // The bot needs Dart running even when BSAT was never opened.
        if (WhatsappBotBridge.isEnabled(this)) MainEngine.ensureStarted(this)
        // Pick up reply actions of chats already showing.
        try {
            activeNotifications?.forEach { onNotificationPosted(it) }
        } catch (e: Exception) {
            Log.w(TAG, "Could not read active notifications: ${e.message}")
        }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null || sbn.packageName !in PACKAGES) return
        val notification = sbn.notification ?: return
        WhatsappBotBridge.markSeen(this)
        if (notification.flags and Notification.FLAG_GROUP_SUMMARY != 0) return
        if (!WhatsappBotBridge.isEnabled(this)) return
        try {
            handle(sbn, notification)
        } catch (e: Exception) {
            Log.e(TAG, "WhatsApp notification not read: ${e.javaClass.simpleName}: ${e.message}")
        }
    }

    private fun handle(sbn: StatusBarNotification, notification: Notification) {
        val extras = notification.extras
        val style = NotificationCompat.MessagingStyle
            .extractMessagingStyleFromNotification(notification)
        val isGroup = style?.isGroupConversation == true ||
            extras.getBoolean(Notification.EXTRA_IS_GROUP_CONVERSATION, false) ||
            (sbn.tag ?: "").endsWith("@g.us") ||
            (notification.shortcutId ?: "").endsWith("@g.us")
        if (isGroup) return

        val title = (style?.conversationTitle
            ?: extras.getCharSequence(Notification.EXTRA_TITLE))?.toString()?.trim() ?: ""
        // A stable key per chat: WhatsApp's shortcut (the chat's JID) or tag.
        val chatKey = listOf(notification.shortcutId, sbn.tag, title)
            .firstOrNull { !it.isNullOrBlank() } ?: return
        val phone = phoneOf(notification.shortcutId) ?: phoneOf(sbn.tag) ?: phoneOf(title)

        val action = replyActionOf(notification)
        if (action != null) replyActions[chatKey] = action

        val incoming = mutableListOf<Pair<Long, String>>()
        if (style != null) {
            for (m in style.messages) {
                // No sender, or the user: the business's own message.
                val person = m.person ?: continue
                if (person.key != null && person.key == style.user.key) continue
                if (person.name != null && person.name == style.user.name) continue
                val text = m.text?.toString()?.trim() ?: continue
                if (text.isNotEmpty()) incoming.add(m.timestamp to text)
            }
        } else {
            val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()?.trim()
            if (!text.isNullOrEmpty()) incoming.add(sbn.postTime to text)
        }
        if (incoming.isEmpty()) return

        val fresh = WhatsappBotBridge.takeNew(this, chatKey, incoming)
        for ((time, text) in fresh) {
            WhatsappBotBridge.enqueue(this, JSONObject().apply {
                put("chatKey", chatKey)
                put("phone", phone ?: JSONObject.NULL)
                put("name", title)
                put("text", text)
                put("time", time)
                put("package", sbn.packageName)
            })
        }
        if (fresh.isNotEmpty()) WhatsappBotBridge.nudge(this)
    }

    private fun replyActionOf(notification: Notification): Notification.Action? {
        val actions = notification.actions ?: return null
        return actions.firstOrNull { a ->
            a.remoteInputs?.any { it.allowFreeFormInput } == true
        }
    }

    /** 07XXXXXXXX / 01XXXXXXXX from a JID, tag or title with a Kenyan number. */
    private fun phoneOf(value: String?): String? {
        val digits = (value ?: return null).substringBefore('@').replace(Regex("[^\\d]"), "")
        val local = when {
            digits.length == 12 && digits.startsWith("254") -> digits.substring(3)
            digits.length == 10 && digits.startsWith("0") -> digits.substring(1)
            else -> digits
        }
        return if (Regex("^[17]\\d{8}$").matches(local)) "0$local" else null
    }
}

/**
 * The bot's link between [WhatsappBotListenerService] and Dart, on the main
 * engine's channel. Incoming messages are kept in a queue on disk until Dart
 * takes them.
 */
object WhatsappBotBridge {
    private const val CHANNEL = "com.bsat.app/whatsapp_bot"
    private const val PREFS = "bsat_whatsapp_bot"
    private const val KEY_ENABLED = "enabled"
    private const val KEY_QUEUE = "queue"
    private const val KEY_LAST_SEEN = "last_whatsapp_notification"
    private const val KEY_SEEN_PREFIX = "seen_"
    private const val MAX_QUEUE = 500
    private const val TAG = "BsatWhatsappBot"

    private var channel: io.flutter.plugin.common.MethodChannel? = null
    private var dartReady = false

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isEnabled(context: Context) = prefs(context).getBoolean(KEY_ENABLED, false)

    fun markSeen(context: Context) {
        prefs(context).edit().putLong(KEY_LAST_SEEN, System.currentTimeMillis()).apply()
    }

    /**
     * The messages of [incoming] newer than the last one taken from [chatKey]
     * (by time, then text), remembered as taken.
     */
    @Synchronized
    fun takeNew(
        context: Context,
        chatKey: String,
        incoming: List<Pair<Long, String>>,
    ): List<Pair<Long, String>> {
        val p = prefs(context)
        val key = KEY_SEEN_PREFIX + chatKey
        val last = p.getString(key, null)?.let { JSONObject(it) }
        val lastTime = last?.optLong("time", 0L) ?: 0L
        val lastTexts = last?.optJSONArray("texts")
        val textsAtLast = mutableSetOf<String>()
        if (lastTexts != null) for (i in 0 until lastTexts.length()) textsAtLast.add(lastTexts.getString(i))

        val sorted = incoming.sortedBy { it.first }
        val fresh = sorted.filter { (time, text) ->
            time > lastTime || (time == lastTime && text !in textsAtLast)
        }
        if (fresh.isEmpty()) return fresh
        val newest = fresh.maxOf { it.first }
        val texts = JSONArray()
        sorted.filter { it.first == newest }.forEach { texts.put(it.second) }
        p.edit().putString(key, JSONObject().put("time", newest).put("texts", texts).toString()).apply()
        return fresh
    }

    @Synchronized
    fun enqueue(context: Context, message: JSONObject) {
        val p = prefs(context)
        val queue = JSONArray(p.getString(KEY_QUEUE, "[]"))
        queue.put(message)
        // Never grows without bound while Dart is away.
        val trimmed = JSONArray()
        val from = maxOf(0, queue.length() - MAX_QUEUE)
        for (i in from until queue.length()) trimmed.put(queue.get(i))
        p.edit().putString(KEY_QUEUE, trimmed.toString()).apply()
    }

    @Synchronized
    private fun drain(context: Context): String {
        val p = prefs(context)
        val queue = p.getString(KEY_QUEUE, "[]") ?: "[]"
        p.edit().putString(KEY_QUEUE, "[]").apply()
        return queue
    }

    /** Tells Dart that messages are waiting; starts Dart if it is not running. */
    fun nudge(context: Context) {
        val app = context.applicationContext
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            val c = channel
            if (c != null && dartReady) {
                c.invokeMethod("messagesWaiting", null)
            } else {
                MainEngine.ensureStarted(app)
            }
        }
    }

    fun register(messenger: io.flutter.plugin.common.BinaryMessenger, context: Context) {
        val app = context.applicationContext
        channel = io.flutter.plugin.common.MethodChannel(messenger, CHANNEL).also {
            it.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "ready" -> {
                            dartReady = true
                            result.success(null)
                        }
                        "drain" -> result.success(drain(app))
                        "setEnabled" -> {
                            val on = call.argument<Boolean>("enabled") ?: false
                            prefs(app).edit().putBoolean(KEY_ENABLED, on).apply()
                            result.success(null)
                        }
                        "reply" -> {
                            val chatKey = call.argument<String>("chatKey") ?: ""
                            val text = call.argument<String>("text") ?: ""
                            result.success(
                                chatKey.isNotEmpty() && text.isNotEmpty() &&
                                    WhatsappBotListenerService.reply(app, chatKey, text)
                            )
                        }
                        "hasReplyAction" -> result.success(
                            WhatsappBotListenerService.hasReplyAction(
                                call.argument<String>("chatKey") ?: ""
                            )
                        )
                        "status" -> {
                            val enabledListeners = androidx.core.app.NotificationManagerCompat
                                .getEnabledListenerPackages(app)
                            val installed = WhatsappBotListenerService.PACKAGES.filter { pkg ->
                                try {
                                    app.packageManager.getPackageInfo(pkg, 0); true
                                } catch (e: Exception) {
                                    false
                                }
                            }
                            result.success(
                                mapOf(
                                    "permission" to enabledListeners.contains(app.packageName),
                                    "installed" to installed,
                                    "lastSeen" to prefs(app).getLong(KEY_LAST_SEEN, 0L),
                                )
                            )
                        }
                        "openPermission" -> {
                            app.startActivity(
                                Intent(android.provider.Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            result.success(null)
                        }
                        "openWhatsappNotifications" -> {
                            val pkg = call.argument<String>("package") ?: "com.whatsapp"
                            app.startActivity(
                                Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                                    .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, pkg)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    Log.e(TAG, "${call.method} failed: ${e.javaClass.simpleName}: ${e.message}")
                    result.error("bot", e.message, null)
                }
            }
        }
    }
}

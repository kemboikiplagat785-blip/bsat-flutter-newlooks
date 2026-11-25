package com.bsat.ussd

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telephony.SubscriptionInfo
import android.telephony.SubscriptionManager
import android.widget.Toast
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.ArrayDeque

class UssdRequest(
    val sequence: String,
    val subscriptionId: Int,
    val procedure: List<SignatureMatcher.RecordedStep>,
    val autoSwitch: Boolean,
    val isGettingSignature: Boolean,
    val isOneCall: Boolean,
) {
    companion object {
        fun from(call: MethodCall) = UssdRequest(
            sequence = call.argument<String>("sequence") ?: "",
            subscriptionId = call.argument<Int>("subscriptionId") ?: 0,
            procedure = (call.argument<List<Map<String, Any?>>>("acceptedProcedure") ?: listOf())
                .map {
                    SignatureMatcher.RecordedStep(
                        it["options"]?.toString() ?: "",
                        it["choice"]?.toString() ?: ""
                    )
                },
            autoSwitch = call.argument<Boolean>("autoSwitch") ?: false,
            isGettingSignature = call.argument<Boolean>("isGettingSignature") ?: false,
            isOneCall = call.argument<Boolean>("isOneCall") ?: false,
        )
    }
}

/**
 * Dials a USSD sequence and waits for USSDResponderService to walk it. Needs
 * no screen of this app. Calls from all Flutter engines arrive here on the main
 * thread, so one queue keeps USSD sessions from overlapping across engines.
 */
object UssdRunner {
    private const val TAG = "UssdSession"
    private const val WAIT_CHECK_MILLIS = 1000L

    /** Cap on a whole normal session; below the Dart backstop of 90 s. */
    private const val SESSION_WAIT_CHECKS = 60

    /** Longer than any session is expected to take; a recording can be long. */
    private const val MAX_SCREEN_ON_MILLIS = 3 * 60 * 1000L

    private val mainHandler = Handler(Looper.getMainLooper())
    private val queue = ArrayDeque<() -> Unit>()
    private var screenOn: PowerManager.WakeLock? = null

    /** Set while the app's screen exists, which can show a permission prompt. */
    var requestPermissions: ((Array<String>) -> Unit)? = null

    fun run(context: Context, request: UssdRequest, result: MethodChannel.Result) {
        val start = { start(context, request, result) }
        if (UssdSession.ussdSteps.isNotEmpty() || UssdSession.isRunning || UssdSession.currentStepIndex > 0 ||
            UssdSession.draining
        ) {
            NativeLogger.sendLog("debug", TAG, "USSD session active; queued request (${queue.size + 1} waiting)")
            queue.addLast(start)
        } else {
            start()
        }
    }

    private fun start(context: Context, request: UssdRequest, result: MethodChannel.Result) {
        NativeLogger.sendLog("debug", TAG, "Starting new USSD session")
        UssdSession.procedure = request.procedure
        UssdSession.autoSwitch = request.autoSwitch
        UssdSession.isGettingSignature = request.isGettingSignature
        UssdSession.isOneCall = request.isOneCall
        NativeLogger.sendLog(
            "debug",
            TAG,
            "Signature steps: ${request.procedure.size}, AutoSwitch: ${request.autoSwitch}, Recording: ${request.isGettingSignature}"
        )

        UssdSession.currentStepIndex = 1
        val code = request.sequence.removeSuffix("#")
        UssdSession.ussdSteps = (if (request.isOneCall) listOf(code) else code.split("*"))
            .filter { it.isNotEmpty() }.toMutableList()
        UssdSession.usedUssdSteps.clear()
        NativeLogger.sendLog("debug", TAG, "UssdSteps: ${UssdSession.ussdSteps}")

        if (UssdSession.ussdSteps.isEmpty()) {
            fail(result, "EMPTY_USSD_SEQUENCE", "USSD sequence is empty. No USSD code was provided.")
            return
        }

        val firstCode = if (request.isOneCall) request.sequence else "*${UssdSession.ussdSteps[0]}#"
        UssdSession.ussdDialed = firstCode

        val missing = arrayOf(Manifest.permission.CALL_PHONE, Manifest.permission.READ_PHONE_STATE)
            .filter { context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isNotEmpty()) {
            requestPermissions?.invoke(missing.toTypedArray())
            fail(result, "PERMISSION_DENIED", "Phone call and state permissions are required for USSD.")
            return
        }

        val subscription = activeSubscription(context, request.subscriptionId)
        if (subscription == null) {
            Toast.makeText(context, "Invalid subscriptionId: ${request.subscriptionId}", Toast.LENGTH_SHORT).show()
            fail(result, "INVALID_SUBSCRIPTION", "Invalid subscriptionId: ${request.subscriptionId}")
            return
        }
        val account = phoneAccount(context, subscription)
        if (account == null) {
            Toast.makeText(context, "Could not resolve SIM for subscriptionId: ${request.subscriptionId}", Toast.LENGTH_SHORT).show()
            fail(result, "SIM_RESOLUTION_FAILED", "Could not resolve SIM for subscriptionId: ${request.subscriptionId}")
            return
        }

        // Without the accessibility service nobody answers the dialog: the
        // session would hang, and its dialog could not be closed and would
        // block every session after it. Refuse before dialing.
        if (UssdSession.cancelOpenDialog == null) {
            fail(
                result,
                "ACCESSIBILITY_OFF",
                "BSAT's accessibility service is off. Turn it on in Settings > Accessibility to send USSD."
            )
            return
        }

        UssdSession.isRunning = true
        keepScreenOn(context)
        try {
            dial(context, firstCode, subscription, account)
        } catch (error: Exception) {
            finish(dialed = true, cancelled = false) {
                result.error("USSD_START_FAILED", error.message ?: "Could not start USSD.", null)
            }
            return
        }
        waitForResponse(result, 1, 1, UssdSession.screensHandled)
    }

    /**
     * With the screen off Android does not show the USSD dialog, so
     * USSDResponderService never sees the reply. The screen stays on for the
     * session only.
     */
    @Suppress("DEPRECATION")
    private fun keepScreenOn(context: Context) {
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        if (power.isInteractive) return
        screenOn = power.newWakeLock(
            PowerManager.SCREEN_DIM_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
            "bsat:ussd"
        ).apply {
            setReferenceCounted(false)
            acquire(MAX_SCREEN_ON_MILLIS)
        }
    }

    private fun activeSubscription(context: Context, subscriptionId: Int): SubscriptionInfo? {
        val manager = context.getSystemService(Context.TELEPHONY_SUBSCRIPTION_SERVICE) as SubscriptionManager
        return try {
            manager.activeSubscriptionInfoList?.find { it.subscriptionId == subscriptionId }
        } catch (_: SecurityException) {
            null
        }
    }

    private fun phoneAccount(context: Context, subscription: SubscriptionInfo): PhoneAccountHandle? {
        val telecom = context.getSystemService(Context.TELECOM_SERVICE) as TelecomManager
        val handles = telecom.callCapablePhoneAccounts
        val subscriptionId = subscription.subscriptionId.toString()
        val iccId = subscription.iccId

        // By iccId; by subscriptionId patterns seen on OEMs; by SIM slot.
        val account = handles.firstOrNull { !iccId.isNullOrBlank() && it.id.contains(iccId, ignoreCase = true) }
            ?: handles.firstOrNull {
                it.id == subscriptionId || it.id.endsWith(":$subscriptionId") || it.id.contains("subId_$subscriptionId")
            }
            ?: handles.getOrNull(subscription.simSlotIndex)
        NativeLogger.sendLog("debug", TAG, "Selected PhoneAccountHandle: $account")
        return account
    }

    /**
     * placeCall needs no activity, which Android restricts apps from starting
     * while in the background. Starting the call activity remains the fallback.
     */
    private fun dial(
        context: Context,
        code: String,
        subscription: SubscriptionInfo,
        account: PhoneAccountHandle,
    ) {
        val uri = Uri.parse("tel:" + code.replace("#", Uri.encode("#")))
        // Best-effort: provide all widely respected extras.
        val extras = Bundle().apply {
            putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, account)
            putInt("android.telephony.extra.SUBSCRIPTION_INDEX", subscription.subscriptionId)
            putInt("subscription", subscription.subscriptionId)
            putInt("com.android.phone.extra.slot", subscription.simSlotIndex)
            putInt("slot", subscription.simSlotIndex)
            putInt("simSlot", subscription.simSlotIndex)
            putInt("simSlotIndex", subscription.simSlotIndex)
        }
        NativeLogger.sendLog("debug", TAG, "Dialing USSD code: $code with subscriptionId: ${subscription.subscriptionId}")
        try {
            val telecom = context.getSystemService(Context.TELECOM_SERVICE) as TelecomManager
            telecom.placeCall(uri, extras)
        } catch (error: Exception) {
            NativeLogger.sendLog("warn", TAG, "placeCall failed, starting the call activity: $error")
            context.startActivity(
                Intent(Intent.ACTION_CALL, uri)
                    .putExtras(extras)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        }
    }

    /**
     * [check] counts seconds since the last answered screen, [total] since the
     * dial. A recording walks every step of the code, so only a normal
     * session has a total cap.
     */
    private fun waitForResponse(result: MethodChannel.Result, check: Int, total: Int, lastScreens: Int) {
        if (UssdSession.finalResponse.isNotEmpty()) {
            finish(dialed = true, cancelled = false) { result.success(response()) }
            return
        }
        val overTotal = !UssdSession.isGettingSignature && total >= SESSION_WAIT_CHECKS
        // Counts screens, not step index: a "next page" answer keeps the index.
        // A screen answered since the last look restarts the wait before it
        // is checked, so a screen that comes just in time is never cut off.
        val screens = UssdSession.screensHandled
        val waited = if (screens != lastScreens) 0 else check
        // The first screen gets longer: some menus (*188#) take ~10 s to open.
        val stepWait = UssdHang.screenWaitSeconds(screens)
        if (waited >= stepWait || overTotal) {
            // Timeout: the session hung mid-way (a screen that never got an
            // answer, or a reply the service could not read). Press Cancel on
            // the USSD dialog so it does not stay open and block the next
            // session, then return whatever we have (possibly empty), and
            // whether the input that buys may have gone: only when it has
            // not may the caller dial again at once.
            val stepsSent = UssdSession.currentStepIndex
            val mayHaveCompleted = UssdHang.mayHaveCompleted(
                UssdSession.isOneCall, UssdSession.currentStepIndex, UssdSession.ussdSteps.size
            )
            val cancelled = cancelStalledDialog()
            NativeLogger.sendLog(
                "warn",
                TAG,
                "USSD hung after $stepsSent of ${UssdSession.ussdSteps.size} steps; may have completed: $mayHaveCompleted"
            )
            finish(dialed = true, cancelled = true) {
                result.success(response().apply {
                    put("timeout", true)
                    put("cancelled", cancelled)
                    put("mayHaveCompleted", mayHaveCompleted)
                    put("stepsSent", stepsSent)
                })
            }
            return
        }

        mainHandler.postDelayed({
            waitForResponse(result, waited + 1, total + 1, screens)
        }, WAIT_CHECK_MILLIS)
    }

    private fun cancelStalledDialog(): Boolean {
        val cancel = UssdSession.cancelOpenDialog
        if (cancel == null) {
            NativeLogger.sendLog("warn", TAG, "USSD session timed out; accessibility service not running, cannot cancel the dialog")
            return false
        }
        return try {
            cancel().also {
                NativeLogger.sendLog("warn", TAG, "USSD session timed out at step ${UssdSession.currentStepIndex}; dialog cancelled: $it")
            }
        } catch (error: Exception) {
            NativeLogger.sendLog("warn", TAG, "Could not cancel the stalled USSD dialog: $error")
            false
        }
    }

    private fun response(): MutableMap<String, Any?> = mutableMapOf(
        "lastresponse" to UssdSession.finalResponse,
        "conversation" to UssdSession.conversation.toList(),
        "signatureComplete" to UssdSession.signatureComplete,
        "offerChanged" to UssdSession.offerChanged,
    )

    /** Before anything was dialed. */
    private fun fail(result: MethodChannel.Result, code: String, message: String) {
        finish(dialed = false, cancelled = false) { result.error(code, message, null) }
    }

    /**
     * The engine that asked may be gone by now; the queue must still move on.
     * After a dial the next session waits until this one's dialog has closed,
     * so the two never share a dialog or a late reply.
     */
    private fun finish(dialed: Boolean, cancelled: Boolean, reply: () -> Unit) {
        try {
            reply()
        } catch (error: Exception) {
            NativeLogger.sendLog("warn", TAG, "Could not deliver the USSD result: $error")
        }
        // Set before the steps are cleared, so the service never sees a
        // moment with neither a session nor a drain.
        if (dialed) UssdSession.draining = true
        reset()
        if (dialed) drainThenNext(0, cancelled) else queue.pollFirst()?.invoke()
    }

    /**
     * Waits until no USSD dialog is on screen, pressing Cancel again every
     * [UssdHang.DRAIN_RECANCEL_MILLIS]; past [UssdHang.DRAIN_MAX_MILLIS] a hung session's dialog is
     * closed with Back and Home. Then, after a short pause, starts the next
     * queued session.
     */
    private fun drainThenNext(waited: Long, cancelled: Boolean) {
        val open = try {
            UssdSession.isDialogOpen?.invoke() ?: false
        } catch (error: Exception) {
            NativeLogger.sendLog("warn", TAG, "Could not check for an open USSD dialog: $error")
            false
        }
        if (open && waited < UssdHang.DRAIN_MAX_MILLIS) {
            if (waited > 0 && waited % UssdHang.DRAIN_RECANCEL_MILLIS == 0L) {
                try {
                    UssdSession.cancelOpenDialog?.invoke()
                } catch (_: Exception) {
                }
            }
            mainHandler.postDelayed({ drainThenNext(waited + UssdHang.DRAIN_CHECK_MILLIS, cancelled) }, UssdHang.DRAIN_CHECK_MILLIS)
            return
        }
        if (open) {
            if (cancelled) {
                NativeLogger.sendLog("warn", TAG, "USSD dialog still open ${waited} ms after the session ended; closing it with Back and Home")
                try {
                    UssdSession.forceCloseDialog?.invoke()
                } catch (error: Exception) {
                    NativeLogger.sendLog("warn", TAG, "Could not close the USSD dialog: $error")
                }
            } else {
                NativeLogger.sendLog("warn", TAG, "A phone dialog is still open ${waited} ms after the session ended; going on")
            }
        } else if (waited > 0) {
            NativeLogger.sendLog("debug", TAG, "USSD dialog closed ${waited} ms after the session ended")
        }
        mainHandler.postDelayed({
            UssdSession.draining = false
            queue.pollFirst()?.invoke()
        }, UssdHang.settleMillis(cancelled || waited > 0))
    }

    private fun reset() {
        screenOn?.release()
        screenOn = null
        UssdSession.finalResponse = ""
        UssdSession.ussdSteps.clear()
        UssdSession.currentStepIndex = 0
        UssdSession.isRunning = false
        UssdSession.conversation.clear()
        UssdSession.procedure = listOf()
        UssdSession.isGettingSignature = false
        UssdSession.isOneCall = false
        UssdSession.signatureComplete = false
        UssdSession.offerChanged = false
        UssdSession.pagesTakenOnStep = 0
        UssdSession.screensHandled = 0
        UssdSession.lastScreenWindowId = -1
        UssdSession.lastScreenText = ""
    }
}

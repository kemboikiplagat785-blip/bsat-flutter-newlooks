package com.bsat.app

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

import com.bsat.ussd.SignatureMatcher
import com.bsat.ussd.UssdSession
import com.bsat.app.UssdResponseHandler

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.EditText
import android.content.Context

import com.bsat.ussd.NativeLogger

class USSDResponderService : AccessibilityService() {

    private companion object {
        /** Wait after the last event before re-reading the dialog. */
        const val RECHECK_MILLIS = 1500L
    }

    val allowedClasses = listOf(
        "androidx.appcompat.app.AlertDialog",
        "android.app.AlertDialog",
        "com.originui.widget.dialog.n",
        "androidx.appcompat.app.e",
        "com.android.internal.widget.AlertDialog",
        "com.android.systemui.dialogs.AlertDialog",
        "com.transsion.widgetslib.dialog.PromptDialog",
        "miuix.appcompat.app.AlertDialog",
        "miuix.appcompat.app.n",
        "com.android.phone.MMIDialogActivity",
        "androidx.appcompat.app.n",
        "androidx.appcompat.app.k"
    )

    val allowedPackages = listOf(
        "com.android.phone",
        "com.android.internal.telephony",
        "com.android.dialer",
        "com.android.mms",
        "com.android.messaging",
        "com.google.android.apps.messaging",
        "com.google.android.dialer",
        "com.google.android.apps.tachyon"
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val recheck = Runnable { recheckOpenDialog() }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        val packageName = event?.packageName?.toString()
        val className = event?.className?.toString()
        val eventType = event?.eventType ?: return

        // Some phones (seen on a Samsung A12) show the next screen of a
        // session without a window-state event, so content changes count too.
        val isNewWindow = eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED && isUssdDialogClass(className)
        val isContentChange = eventType == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED
        if ((!isNewWindow && !isContentChange) || packageName !in allowedPackages) return

        // Content changes come often (every keystroke); they are logged only when answered.
        if (isNewWindow) {
            NativeLogger.sendLog(
                "debug",
                "USSDResponderService",
                "Received event: package=$packageName, class=$className, eventType=$eventType, device=${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}"
            )
        }

        if (UssdSession.ussdSteps.isEmpty()) {
            // Between sessions: a USSD screen now is a late reply to the one
            // that ended. Answering it would type the next session's input
            // into it, so it is closed instead.
            if (UssdSession.draining && isUssdDialogOpen()) {
                NativeLogger.sendLog("debug", "UssdSession", "USSD screen between sessions; closing it.")
                cancelOpenUssdDialog()
                return
            }
            if (isNewWindow) {
                NativeLogger.sendLog("debug", "UssdSession", "No active USSD session, ignoring event.")
            }
            return
        }

        // If no event at all arrives for the next screen, look for it anyway.
        scheduleRecheck()

        val root = rootInActiveWindow ?: return
        answerScreen(root, if (isNewWindow) "window event" else "content change")
    }

    /** Re-reads the open dialog while a session runs, in case its screen raised no event. */
    private fun recheckOpenDialog() {
        if (UssdSession.ussdSteps.isEmpty()) return
        rootInActiveWindow?.let { answerScreen(it, "recheck") }
        if (UssdSession.ussdSteps.isNotEmpty()) scheduleRecheck()
    }

    private fun scheduleRecheck() {
        mainHandler.removeCallbacks(recheck)
        mainHandler.postDelayed(recheck, RECHECK_MILLIS)
    }

    private fun answerScreen(root: AccessibilityNodeInfo, source: String) {
        val rootPackageName = root.packageName?.toString()
        if (rootPackageName !in allowedPackages) {
            return
        }

        val sendBtn = findButtonByText(root, "Send")
            ?: findButtonByText(root, "OK")
            ?: findButtonByText(root, "Done")
            ?: findButtonByText(root, "Got it")

        if (sendBtn == null) return

        // The same dialog showing the same text has been answered already:
        // it raises events while the answer is typed and until Safaricom
        // replies. A new dialog, or new text in it, is the next screen.
        val screenText = extractAllTextNodes(root, skipInput = true)
        if (root.windowId == UssdSession.lastScreenWindowId && screenText == UssdSession.lastScreenText) return
        UssdSession.lastScreenWindowId = root.windowId
        UssdSession.lastScreenText = screenText
        UssdSession.screensHandled++
        if (source != "window event") {
            NativeLogger.sendLog("debug", "UssdSession", "Screen found by $source (no window event for it).")
        }

        logNodeTree(root)

        val responseText = extractAllTextNodes(root)

        if (responseText.contains("connection problem", ignoreCase = true)  || responseText.contains("connection code", ignoreCase = true) || responseText.contains("technical difficulties", ignoreCase = true) || responseText.contains("application23", ignoreCase = true) ||responseText.contains("Error from application", ignoreCase = true) || responseText.contains("invalid mmi code", ignoreCase = true)) {
            val okBtn = findButtonByText(root, "OK")
            if (okBtn != null) {
                // These cannot continue; report it instead of waiting for the timeout.
                if (UssdSession.isGettingSignature || UssdSession.isOneCall) {
                    UssdSession.finalResponse = responseText
                }
                okBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                NativeLogger.sendLog(
                    "debug",
                    "USSDResponderService",
                    "Connection code problem dialog detected. Pressing OK button."
                )
                return
            }
        }

        if (UssdSession.currentStepIndex < UssdSession.ussdSteps.size) {
            var nextInput = UssdSession.ussdSteps[UssdSession.currentStepIndex++]

            // ---------------------------------------------------------
            // 1. DYNAMIC INPUT INTERCEPTOR (Runs BEFORE Menu Logic)
            // ---------------------------------------------------------
            val isPhoneNumberPrompt = responseText.contains("number", ignoreCase = true)
            val isLikelyMenu = Regex("\\b[1-9][\\.\\-\\) :]+[A-Za-z]").findAll(responseText).count() >= 2

            if (isPhoneNumberPrompt && !isLikelyMenu) {
                val isCurrentInputPhone = nextInput.matches(Regex("^[0-9]{9,12}$"))

                if (!isCurrentInputPhone) {
                    val upcomingPhoneNumber = UssdSession.ussdSteps.find { it.matches(Regex("^[0-9]{9,12}$")) }
                    if (upcomingPhoneNumber != null) {
                        NativeLogger.sendLog(
                            "debug",
                            "UssdSession",
                            "Phone number prompt detected. Resyncing nextInput from '$nextInput' to '$upcomingPhoneNumber'"
                        )
                        nextInput = upcomingPhoneNumber


                        // if response text contains "Invalid choice. Try again."
                        if (responseText.contains("Invalid choice. Try again.")) {

                            val splitNumb = splitNumber(upcomingPhoneNumber)
                            nextInput = splitNumb
                            UssdSession.currentStepIndex = UssdSession.currentStepIndex - 1
                            NativeLogger.sendLog(
                                "debug",
                                "UssdSession",
                                "Sending split number $splitNumb"
                            )
                        }

                        // Re-sync the index so we stay aligned on the next loops
                        val phoneIndex = UssdSession.ussdSteps.indexOf(upcomingPhoneNumber)
                        if (phoneIndex >= UssdSession.currentStepIndex - 1) {
                            UssdSession.currentStepIndex = phoneIndex + 1
                        }
                    }
                }
            }

            val inputNode = findNodeByClass(root, EditText::class.java.name)

            // No input field: Safaricom ended the session with a message.
            if (inputNode == null) {
                UssdSession.finalResponse = responseText
                NativeLogger.sendLog("debug", "UssdSession", "Input node is null, returning early.")
                UssdResponseHandler.sendSuccess(responseText)
                sendBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                return
            }

            val stepIndex = UssdSession.currentStepIndex - 2

            if (UssdSession.isGettingSignature) {
                UssdSession.recordStep(stepIndex, responseText, nextInput)

                // The last input is what buys the bundle: record it, never send it.
                if (UssdSession.currentStepIndex == UssdSession.ussdSteps.size) {
                    NativeLogger.sendLog("debug", "UssdSession", "Signature recorded: ${UssdSession.conversation.size} steps.")
                    UssdSession.signatureComplete = true
                    cancelSession(root, responseText)
                    return
                }
            } else {
                val decision = SignatureMatcher.decide(
                    screen = responseText,
                    plannedInput = nextInput,
                    procedure = UssdSession.procedure,
                    stepIndex = stepIndex,
                    autoSwitch = UssdSession.autoSwitch,
                    pagesTaken = UssdSession.pagesTakenOnStep
                )
                NativeLogger.sendLog("debug", "UssdSession", "Step ${stepIndex + 1}: planned $nextInput, decision $decision")

                when (decision) {
                    is SignatureMatcher.Decision.Send -> {
                        nextInput = decision.input
                        UssdSession.currentStepIndex += decision.stepsSkipped
                        UssdSession.pagesTakenOnStep = 0
                    }
                    is SignatureMatcher.Decision.NextPage -> {
                        nextInput = decision.input
                        UssdSession.currentStepIndex -= 1
                        UssdSession.pagesTakenOnStep += 1
                    }
                    is SignatureMatcher.Decision.Stop -> {
                        UssdSession.offerChanged = true
                        cancelSession(root, decision.reason)
                        return
                    }
                }
                UssdSession.recordStep(stepIndex, responseText, nextInput)
            }

            NativeLogger.sendLog(
                "debug",
                "UssdSession",
                "Next input: $nextInput, Response text: $responseText"
            )

            inputNode.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                    nextInput
                )
            })

            sendBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)
        } else {
            // A recording never sends anything past the steps of the code.
            if (UssdSession.isGettingSignature) {
                cancelSession(root, responseText)
                return
            }

            // A menu after a one-call code: nothing more will be sent, so
            // it must not stay open and block the next session.
            if (UssdSession.isOneCall && findNodeByClass(root, EditText::class.java.name) != null) {
                cancelSession(root, responseText)
                return
            }

            NativeLogger.sendLog("debug", "UssdSession", "Final response: $responseText")
            NativeLogger.sendLog("debug", "UssdSession", "Whole conversation: ${UssdSession.conversation}")
            UssdSession.finalResponse = responseText
            UssdResponseHandler.sendSuccess(responseText)

            sendBtn?.performAction(AccessibilityNodeInfo.ACTION_CLICK)
        }
    }

    /**
     * The USSD popup's class differs per phone. AppCompat dialogs are minified
     * to one-letter names that change between builds (".e", ".k", ".m", ".n"
     * ...), so any AppCompat class or any "*Dialog*" class counts, on top of
     * the known list. Only events from [allowedPackages] get here.
     */
    private fun isUssdDialogClass(className: String?): Boolean {
        if (className == null) return false
        if (className in allowedClasses) return true
        if (className.startsWith("androidx.appcompat.app.")) return true
        return className.contains("Dialog", ignoreCase = true)
    }

    override fun onInterrupt() {}

    override fun onServiceConnected() {
        super.onServiceConnected()
        UssdSession.cancelOpenDialog = { cancelOpenUssdDialog() }
        UssdSession.isDialogOpen = { isUssdDialogOpen() }
        UssdSession.forceCloseDialog = { forceCloseUssdDialog() }
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        clearSessionHooks()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(recheck)
        clearSessionHooks()
        super.onDestroy()
    }

    private fun clearSessionHooks() {
        UssdSession.cancelOpenDialog = null
        UssdSession.isDialogOpen = null
        UssdSession.forceCloseDialog = null
    }

    /**
     * Whether the window in front is a USSD dialog: one of [allowedPackages]
     * with a dialog button (Send, Cancel, OK...) or USSD text. The dialer's
     * own screens and a messaging app have no such text button.
     */
    private fun isUssdDialogOpen(): Boolean {
        val root = rootInActiveWindow ?: return false
        if (root.packageName?.toString() !in allowedPackages) return false
        if (listOf("Send", "Cancel", "OK", "Dismiss", "Close").any { findButtonByText(root, it) != null }) return true
        return extractAllTextNodes(root).contains("USSD", ignoreCase = true)
    }

    /** For a dialog Cancel did not close: Back, then Home if it is still there. */
    private fun forceCloseUssdDialog() {
        performGlobalAction(GLOBAL_ACTION_BACK)
        mainHandler.postDelayed({
            if (isUssdDialogOpen()) {
                NativeLogger.sendLog("warn", "USSDResponderService", "USSD dialog survived Back; pressing Home.")
                performGlobalAction(GLOBAL_ACTION_HOME)
            }
        }, 300L)
    }

    /**
     * Closes a USSD dialog left open by a session that stalled mid-way. Only
     * touches a window of the phone/dialer packages, so nothing else on
     * screen is dismissed. Returns whether such a dialog was found.
     */
    private fun cancelOpenUssdDialog(): Boolean {
        val root = rootInActiveWindow ?: return false
        if (root.packageName?.toString() !in allowedPackages) return false
        val cancelBtn = findButtonByText(root, "Cancel")
            ?: findButtonByText(root, "Close")
            ?: findButtonByText(root, "Dismiss")
            ?: (if (findNodeByClass(root, EditText::class.java.name) == null) {
                findButtonByText(root, "OK")
            } else null)
        if (cancelBtn == null || !cancelBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
            performGlobalAction(GLOBAL_ACTION_BACK)
        }
        NativeLogger.sendLog("debug", "USSDResponderService", "Stalled USSD dialog cancelled.")
        return true
    }

    private fun cancelSession(root: AccessibilityNodeInfo?, message: String) {
        val cancelBtn = findButtonByText(root, "Cancel") ?: findButtonByText(root, "Close")
        UssdSession.finalResponse = message
        UssdResponseHandler.sendSuccess(message)
        if (cancelBtn == null || !cancelBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
            performGlobalAction(GLOBAL_ACTION_BACK)
        }
    }

    private fun findNodeByClass(
        root: AccessibilityNodeInfo?,
        className: String
    ): AccessibilityNodeInfo? {
        if (root == null) return null
        if (root.className == className && allowedPackages.contains(root.packageName?.toString())) return root

        for (i in 0 until root.childCount) {
            val result = findNodeByClass(root.getChild(i), className)
            if (result != null) return result
        }
        return null
    }

    private fun findButtonByText(
        root: AccessibilityNodeInfo?,
        text: String
    ): AccessibilityNodeInfo? {
        if (root == null) return null
        if (root.text?.toString()?.equals(text, ignoreCase = true) == true) {
            if (root.className == "android.widget.Button" || root.className == "android.widget.ImageButton") {
                return root
            }
            var parent = root.parent
            while (parent != null) {
                if (parent.className == "android.widget.Button" || parent.className == "android.widget.ImageButton") {
                    return parent
                }
                parent = parent.parent
            }
            return root
        }
        for (i in 0 until root.childCount) {
            val result = findButtonByText(root.getChild(i), text)
            if (result != null) return result
        }
        return null
    }

    /** [skipInput] leaves out the input box, so typing an answer does not change the result. */
    fun extractAllTextNodes(root: AccessibilityNodeInfo?, skipInput: Boolean = false): String {
        if (root == null) return ""

        val texts = mutableListOf<String>()

        fun recurse(node: AccessibilityNodeInfo) {
            if (skipInput && node.className == EditText::class.java.name) return
            node.text?.toString()?.let {
                if (it.isNotBlank() && node.className != "android.widget.Button" && node.parent?.className != "android.widget.Button") texts.add(
                    it
                )
            }
            for (i in 0 until node.childCount) {
                node.getChild(i)?.let { recurse(it) }
            }
        }

        recurse(root)
        return texts.joinToString(" ")
    }

    fun logNodeTree(node: AccessibilityNodeInfo?, depth: Int = 0) {
        if (node == null) return
        val indent = " ".repeat(depth * 2)
        NativeLogger.sendLog(
            "debug",
            "NodeTree",
            "${node.packageName}$indent${node.className}: ${node.text}"
        )
        for (i in 0 until node.childCount) {
            logNodeTree(node.getChild(i), depth + 1)
        }
    }

    private fun splitNumber(number: String): String {
        // add a space after the 4th character

        return "${number.substring(0, 4)} ${number.substring(4)}"
    }
}

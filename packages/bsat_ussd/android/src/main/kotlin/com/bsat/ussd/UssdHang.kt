package com.bsat.ussd

/**
 * Rules for a USSD session that hung (no new screen in time). Kept apart
 * from Android so they can be unit tested.
 */
object UssdHang {
    /**
     * Whether the input that completes the request may have reached
     * Safaricom. [nextStepIndex] is the index in the code's steps of the next
     * input to send; the first step goes in the dial. A one-call code sends
     * everything in the dial, so it may always have completed.
     *
     * When false, nothing that buys was sent: cancelling and dialing again
     * cannot sell twice. When true, only Safaricom's confirmation can tell.
     */
    fun mayHaveCompleted(isOneCall: Boolean, nextStepIndex: Int, stepCount: Int): Boolean =
        isOneCall || nextStepIndex >= stepCount

    /**
     * Seconds the first screen, Safaricom's reply to the dial, may take.
     * Measured: *180# ~2 s, but *188# ~9–10 s, longer still when the
     * network is busy. Cut shorter, a slow menu is taken for a hang: the
     * session is cancelled, the reply comes after it and is thrown away,
     * and every redial fails the same way.
     */
    const val FIRST_SCREEN_WAIT_SECONDS = 20

    /**
     * Seconds each later screen may take. Measured on Safaricom (*180#,
     * *188#): 0.5–1 s, never over 1.5 s. Restarts after every answered
     * screen, so a stall mid-way is cancelled soon after the last good step.
     */
    const val NEXT_SCREEN_WAIT_SECONDS = 5

    /** Seconds to wait for the next screen, with [screensHandled] screens answered so far. */
    fun screenWaitSeconds(screensHandled: Int): Int =
        if (screensHandled == 0) FIRST_SCREEN_WAIT_SECONDS else NEXT_SCREEN_WAIT_SECONDS

    /** How often to look whether the dialog of an ended session has closed. */
    const val DRAIN_CHECK_MILLIS = 250L

    /**
     * Cancel is pressed again at this interval while the dialog stays open:
     * the first press often does not close it.
     */
    const val DRAIN_RECANCEL_MILLIS = 500L

    /** Past this, Back and Home close the dialog. */
    const val DRAIN_MAX_MILLIS = 4000L

    /**
     * Pause once the dialog has closed before the next dial: the phone
     * needs a moment to release the USSD session, or it refuses the next
     * with "USSD session already in progress". Longer after a cancel.
     */
    fun settleMillis(cancelled: Boolean): Long = if (cancelled) 800L else 300L
}

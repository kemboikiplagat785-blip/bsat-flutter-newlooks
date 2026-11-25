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

    /** How often to look whether the dialog of an ended session has closed. */
    const val DRAIN_CHECK_MILLIS = 250L

    /** Cancel is pressed again at this interval while the dialog stays open. */
    const val DRAIN_RECANCEL_MILLIS = 1000L

    /** Past this, Back and Home close the dialog. */
    const val DRAIN_MAX_MILLIS = 4000L

    /**
     * Pause once the dialog has closed before the next dial: the phone
     * needs a moment to release the USSD session, or it refuses the next
     * with "USSD session already in progress". Longer after a cancel.
     */
    fun settleMillis(cancelled: Boolean): Long = if (cancelled) 800L else 300L
}

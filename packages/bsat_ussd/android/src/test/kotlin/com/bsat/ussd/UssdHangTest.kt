package com.bsat.ussd

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UssdHangTest {
    // *180*5*2*n*2*1#: six steps; the first goes in the dial, the last buys.
    private val steps = 6

    @Test
    fun hangBeforeTheFirstReplySentNothingThatBuys() {
        assertFalse(UssdHang.mayHaveCompleted(isOneCall = false, nextStepIndex = 1, stepCount = steps))
    }

    @Test
    fun hangOnTheConfirmScreenSentNothingThatBuys() {
        // Steps 1-4 answered; the next to send is the last, "1" (confirm).
        assertFalse(UssdHang.mayHaveCompleted(isOneCall = false, nextStepIndex = 5, stepCount = steps))
    }

    @Test
    fun hangAfterTheLastInputMayHaveBought() {
        assertTrue(UssdHang.mayHaveCompleted(isOneCall = false, nextStepIndex = 6, stepCount = steps))
    }

    @Test
    fun aOneStepCodeBuysInTheDial() {
        assertTrue(UssdHang.mayHaveCompleted(isOneCall = false, nextStepIndex = 1, stepCount = 1))
    }

    @Test
    fun aOneCallCodeMayAlwaysHaveBought() {
        assertTrue(UssdHang.mayHaveCompleted(isOneCall = true, nextStepIndex = 1, stepCount = 1))
    }

    @Test
    fun aCancelledSessionSettlesLonger() {
        assertTrue(UssdHang.settleMillis(cancelled = true) > UssdHang.settleMillis(cancelled = false))
    }

    @Test
    fun theFirstScreenMayTakeLongerThanTheRest() {
        // *188# takes ~10 s to open; later screens about a second.
        assertTrue(UssdHang.screenWaitSeconds(screensHandled = 0) >= 15)
        assertTrue(UssdHang.screenWaitSeconds(screensHandled = 1) <= 10)
        assertTrue(UssdHang.screenWaitSeconds(screensHandled = 4) <= 10)
    }
}

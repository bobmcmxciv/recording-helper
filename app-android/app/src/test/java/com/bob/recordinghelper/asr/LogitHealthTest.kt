package com.bob.recordinghelper.asr

import org.junit.Assert.assertEquals
import org.junit.Test

class LogitHealthTest {
    @Test fun finiteScoresKeepFirstMaximumAndAllowMaskedCandidates() {
        assertEquals(1, LogitHealth.argmax(floatArrayOf(Float.NEGATIVE_INFINITY, 3f, 3f, -20f)))
        assertEquals(0, LogitHealth.argmax(floatArrayOf(2f, 1f)))
    }

    @Test(expected = NonFiniteLogitsException::class)
    fun nanAtBlankTokenCannotSilentlyEraseSpeech() {
        LogitHealth.argmax(floatArrayOf(Float.NaN, 9f, 8f))
    }

    @Test(expected = NonFiniteLogitsException::class)
    fun nanOutsideBestTokenStillRejectsBrokenDelegateOutput() {
        LogitHealth.argmax(floatArrayOf(10f, Float.NaN, 1f))
    }

    @Test(expected = NonFiniteLogitsException::class)
    fun overflowingScoreCannotBecomeAFalseToken() {
        LogitHealth.argmax(floatArrayOf(1f, Float.POSITIVE_INFINITY))
    }

    @Test(expected = NonFiniteLogitsException::class)
    fun entirelyMaskedFrameCannotBecomeBlankSuccess() {
        LogitHealth.argmax(floatArrayOf(Float.NEGATIVE_INFINITY, Float.NEGATIVE_INFINITY))
    }
}

package com.bob.recordinghelper

import org.junit.Assert.*
import org.junit.Test

class LivePreviewTest {
    @Test fun previewEvictionPreservesUnicodeAndTheCompleteFinalResult() {
        val complete = "😀甲".repeat(20000) + "尾声"
        LiveAsr.llmBegin("长记录", "selected-model", "analysis")
        LiveAsr.llmToken(complete)
        LiveAsr.llmFinish("finished", complete)
        val state = LiveAsr.snapshot()
        assertEquals(complete, state.llmFinalSummary)
        assertTrue(state.llmText.length < complete.length)
        assertFalse(state.llmText.first().isLowSurrogate())
        assertTrue(state.llmText.endsWith("尾声"))
    }

    @Test fun aNewJobCannotDisplayThePreviousJobsTokens() {
        LiveAsr.llmBegin("first", "selected-model", "analysis")
        LiveAsr.llmToken("第一条的私有内容")
        LiveAsr.llmFinish("finished")
        LiveAsr.llmBegin("second", "selected-model", "analysis")
        LiveAsr.llmToken("第二条的内容")
        assertEquals("第二条的内容", LiveAsr.snapshot().llmText)
        LiveAsr.llmFinish("finished")
    }
}

package com.bob.recordinghelper.local

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

class AnalysisDispatchTest {
    @Before fun reset() = AnalysisState.clearAll()
    @After fun cleanup() = AnalysisState.clearAll()

    private fun candidates(vararg ids: String): List<String> = AnalysisState.pollOrder(
        ids.filterNot { AnalysisState.isActive(it) }.map { JSONObject().put("id", it) },
        onlyRequested = true,
    ).map { it.getString("id") }

    @Test fun preparingSingleRequestedRecordingDoesNotClaimOrStarveIt() {
        AnalysisState.enqueuePriority("rec-long", forcePolishTarget = true)
        AnalysisState.onWorkerStarted(true)
        AnalysisState.onPhase("rec-long", "正在连接", title = "长录音", model = "在线模型")
        assertEquals(listOf("rec-long"), candidates("rec-history", "rec-long"))
        assertTrue(AnalysisState.isQueued("rec-long"))
        assertTrue(AnalysisState.forcePolishRequested("rec-long"))
        AnalysisState.onJobStarted("rec-long")
        assertTrue(candidates("rec-history", "rec-long").isEmpty())
        assertTrue(AnalysisState.isActive("rec-long"))
        AnalysisState.onJobFinished("rec-long")
        AnalysisState.onWorkerFinished()
        assertFalse(AnalysisState.snapshot().running)
        assertFalse(AnalysisState.hasActiveJobs())
    }

    @Test fun failedAdmissionKeepsRequestedRecordingRetryable() {
        AnalysisState.enqueuePriority("rec-long")
        AnalysisState.onWorkerStarted(true)
        AnalysisState.onPhase("rec-long", "正在等待模型")
        AnalysisState.onWorkerFinished()
        assertFalse(AnalysisState.snapshot().running)
        assertFalse(AnalysisState.isActive("rec-long"))
        assertEquals(listOf("rec-long"), candidates("rec-history", "rec-long"))
    }

    @Test fun progressCannotClaimAnotherPendingRecording() {
        AnalysisState.enqueuePriority("rec-next")
        AnalysisState.onJobStarted("rec-current")
        AnalysisState.onPhase("rec-current", "正在整理")
        AnalysisState.onPrefill("rec-next", 1, 1, "准备中")
        assertTrue(AnalysisState.isActive("rec-current"))
        assertFalse(AnalysisState.isActive("rec-next"))
        assertEquals(listOf("rec-next"), candidates("rec-current", "rec-next"))
    }
}

package com.bob.recordinghelper.llm

import com.bob.recordinghelper.local.LocalAnalysis
import org.junit.Assert.*
import org.junit.Test

class LlmEngineTerminationTest {
    private fun stats(reason: LlmEngine.StopReason, generated: Long = 8) =
        LlmEngine.Stats.fromNative(longArrayOf(40, generated, 20, 30, 6, 2, 4, reason.code))

    @Test fun naturalEndReturnsEvenAnEmptyAnswerAndPreservesAllCounters() {
        val st = stats(LlmEngine.StopReason.EOG)
        assertEquals(40L, st.promptTokens)
        assertEquals(8L, st.generatedTokens)
        assertEquals(20L, st.prefillMs)
        assertEquals(30L, st.generateMs)
        assertEquals(6L, st.forwardSteps)
        assertEquals(2L, st.speculativeAcceptedTokens)
        assertEquals(4L, st.speculativeDraftedTokens)
        assertEquals(LlmEngine.StopReason.EOG, st.stopReason)
        assertEquals("", st.completedText(""))
        assertEquals("完整答复", st.completedText("完整答复"))
    }

    @Test fun budgetBoundaryCannotMasqueradeAsSuccessEvenWithBalancedJson() {
        val partial = """{"edits":[]}"""
        val st = stats(LlmEngine.StopReason.MAX_TOKENS)
        try { st.completedText(partial); fail("Budget stop accepted as natural end") }
        catch (e: LlmEngine.GenerationException) {
            assertSame(st, e.stats)
            assertEquals(partial, e.partialOutput)
            assertTrue(LocalAnalysis.isBudgetOrTruncationError(e))
        }
    }

    @Test fun cancellationBeforeOrAfterOutputRemainsInterruptedAndRetainsPartial() {
        for (partial in listOf(null, "半段答复", """{"edits":[]}""")) {
            val st = stats(LlmEngine.StopReason.CANCELLED, if (partial == null) 0 else 8)
            try { st.completedText(partial); fail("Cancellation accepted") }
            catch (e: LlmEngine.GenerationCancelledException) {
                assertSame(st, e.stats)
                assertEquals(partial.orEmpty(), e.partialOutput)
            }
        }
    }

    @Test fun decodeFailureIsNotRecoverableBudgetOrCompletedOutput() {
        for (partial in listOf(null, "部分结果", """{"edits":[]}""")) {
            val st = stats(LlmEngine.StopReason.ERROR)
            try { st.completedText(partial); fail("Decode error accepted") }
            catch (e: LlmEngine.GenerationException) {
                assertEquals(LlmEngine.StopReason.ERROR, e.stats.stopReason)
                assertEquals(partial.orEmpty(), e.partialOutput)
                assertFalse(LocalAnalysis.isBudgetOrTruncationError(e))
            }
        }
    }

    @Test fun contextFailureAllowsExistingBatchSplitHandling() {
        try { stats(LlmEngine.StopReason.CONTEXT_LIMIT, 0).completedText(null); fail("Context failure accepted") }
        catch (e: LlmEngine.GenerationException) {
            assertEquals("", e.partialOutput)
            assertTrue(LocalAnalysis.isBudgetOrTruncationError(e))
        }
    }

    @Test fun missingOutputOrMissingTerminationNeverBecomesSuccessfulEmptyText() {
        for ((reason, output) in listOf(LlmEngine.StopReason.EOG to null, LlmEngine.StopReason.NOT_STARTED to "text")) {
            try { stats(reason).completedText(output); fail("Missing completion evidence accepted") }
            catch (_: LlmEngine.GenerationException) {}
        }
    }

    @Test fun mismatchedOrUnknownNativeContractFailsExplicitly() {
        for (values in listOf(longArrayOf(1, 2, 3, 4), longArrayOf(1, 2, 3, 4, 5, 6, 7, 999))) {
            try { LlmEngine.Stats.fromNative(values); fail("Unrecognized native stats accepted") }
            catch (_: IllegalStateException) {}
        }
    }
}

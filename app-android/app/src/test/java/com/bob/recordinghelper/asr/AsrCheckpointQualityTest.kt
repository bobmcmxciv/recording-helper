package com.bob.recordinghelper.asr

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class AsrCheckpointQualityTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test fun legacyBlankResultsAreNotReusedOrDeleted() {
        val file = temporary.newFile("partial.jsonl")
        val legacy = "{\"i\":0,\"s\":0,\"n\":160000,\"t\":\"\",\"ids\":[0,0]}\n"
        file.writeText(legacy)
        val checkpoint = AsrCheckpoint(file)
        assertTrue(checkpoint.load().isEmpty())
        assertEquals(legacy, file.readText())
        checkpoint.save(AsrCheckpoint.Entry(0, 0, 160000, "保留完整发言", intArrayOf(0, 7, 7, 0), true))
        val recovered = AsrCheckpoint(file).load().getValue(0)
        assertEquals("保留完整发言", recovered.text)
        assertArrayEquals(intArrayOf(0, 7, 7, 0), recovered.ids)
        assertTrue(recovered.cpuFallback)
    }

    @Test fun verifiedCpuRepairAndSilenceResumeWithOriginalBoundaries() {
        val checkpoint = AsrCheckpoint(temporary.newFile("verified.jsonl"))
        checkpoint.save(AsrCheckpoint.Entry(0, 0, 16000, "正常发言", intArrayOf(2, 0), true))
        checkpoint.save(AsrCheckpoint.Entry(1, 16000, 8000, "", null))
        val restored = checkpoint.load()
        assertEquals(setOf(0, 1), restored.keys)
        assertEquals(16000L, restored.getValue(1).start)
        assertEquals(8000, restored.getValue(1).n)
        assertEquals("", restored.getValue(1).text)
        assertTrue(restored.getValue(0).cpuFallback)
        assertFalse(restored.getValue(1).cpuFallback)
    }
}

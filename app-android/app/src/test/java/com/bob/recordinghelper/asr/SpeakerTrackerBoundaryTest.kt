package com.bob.recordinghelper.asr

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.sin

class SpeakerTrackerBoundaryTest {
    private val pcm = FloatArray(33600) { i ->
        if (i in 4800 until 28800) (2000 * sin(2 * PI * 180 * i / 16000)).toFloat() else 0f
    }
    private fun voice(axis: Int) = FloatArray(SpeakerTracker.DIM) { if (it == axis) 1f else 0f }

    @Test
    fun shortSeparatedRepliesAreNotAbsorbedAndSpeakerCountIsNotForcedToTwo() {
        val sequence = List(24) { voice(0) } + List(2) { voice(1) } + List(2) { voice(2) } + List(2) { voice(0) }
        var emitted = 0
        val tracker = SpeakerTracker(SpeakerTracker.Embedder { sequence[emitted++] })
        for (i in sequence.indices) {
            tracker.addPiece(i, 123456L + i * 48000L, pcm, pcm.size)
            tracker.recluster()
        }
        val a = tracker.pieceSpeaker(0)
        val b = tracker.pieceSpeaker(24)
        val c = tracker.pieceSpeaker(26)
        assertEquals(3, tracker.speakers)
        assertTrue(a > 0 && b > 0 && c > 0 && a != b && a != c && b != c)
        assertEquals(a, tracker.pieceSpeaker(29))
        assertEquals(b, tracker.pieceSpeaker(25))
        assertEquals(c, tracker.pieceSpeaker(27))
        // Nonzero source origin and gaps must not move the labels to a different piece or frame.
        for (i in sequence.indices) {
            val label = tracker.pieceSpeaker(i)
            val frames = tracker.frameSpeakers(i, pcm.size / 960)
            assertEquals(pcm.size / 960, frames.size)
            assertTrue("piece $i lost its source timeline", frames.all { it == label })
        }
    }

    @Test
    fun singleVoiceRemainsOneSpeakerThroughOnlineReclustering() {
        val tracker = SpeakerTracker(SpeakerTracker.Embedder { voice(0) })
        var stable = 0
        for (i in 0 until 8) {
            tracker.addPiece(i, i * 48000L, pcm, pcm.size)
            tracker.recluster()
            assertEquals(1, tracker.speakers)
            if (i == 0) stable = tracker.pieceSpeaker(i)
            assertEquals(stable, tracker.pieceSpeaker(i))
            assertEquals(stable, tracker.pieceSpeaker(0))
        }
    }

    @Test
    fun silenceStaysUnknownWithoutInvokingTheEmbedder() {
        val tracker = SpeakerTracker(SpeakerTracker.Embedder { error("silence must not be embedded") })
        tracker.addPiece(0, 270000L, FloatArray(32000), 32000)
        tracker.recluster()
        assertEquals(0, tracker.windowCount)
        assertEquals(0, tracker.speakers)
        assertEquals(0, tracker.pieceSpeaker(0))
        assertTrue(tracker.frameSpeakers(0, 34).all { it == 0 })
    }

    private fun continuousRun(sequence: List<FloatArray>): SpeakerTracker {
        val audio = FloatArray(128000) { i ->
            if (i in 16000 until 112000) (2000 * sin(2 * PI * 180 * i / 16000)).toFloat() else 0f
        }
        var emitted = 0
        return SpeakerTracker(SpeakerTracker.Embedder { sequence[emitted++] }).also {
            it.addPiece(0, 0L, audio, audio.size)
            it.recluster()
            assertEquals(sequence.size, emitted)
        }
    }

    @Test
    fun discardedTemporalOutlierDoesNotCreateAnInvisibleSpeaker() {
        val tracker = continuousRun(listOf(voice(0), voice(0), voice(0), voice(1), voice(0), voice(0), voice(0)))
        val assigned = tracker.frameSpeakers(0, 134).toSet()
        assertEquals(2, tracker.candidateSpeakers)
        assertEquals(1, tracker.speakers)
        assertEquals(setOf(tracker.pieceSpeaker(0)), assigned)
        assertEquals(assigned, tracker.names(emptyMap()).keys)
    }

    @Test
    fun sustainedShortTurnSurvivesTheSameTemporalFilter() {
        val tracker = continuousRun(listOf(voice(0), voice(0), voice(1), voice(1), voice(0), voice(0), voice(0)))
        val assigned = tracker.frameSpeakers(0, 134).toSet()
        assertEquals(2, tracker.candidateSpeakers)
        assertEquals(2, tracker.speakers)
        assertEquals(2, assigned.size)
        assertEquals(assigned, tracker.names(emptyMap()).keys)
    }
}

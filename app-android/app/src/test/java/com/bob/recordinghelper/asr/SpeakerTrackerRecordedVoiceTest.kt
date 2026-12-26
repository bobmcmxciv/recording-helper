package com.bob.recordinghelper.asr

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.sin

/** Actual public CAM++ vectors replayed through online clustering, not an audio/model accuracy test. */
class SpeakerTrackerRecordedVoiceTest {
    @Test
    fun heldoutVoicesRetainAbabIdentityAcrossReclustersAndBatches() {
        val fixture = JSONObject(javaClass.classLoader!!.getResource("speaker-heldout-abab.json")!!.readText())
        val turns = fixture.getJSONArray("turns")
        val vectors = ArrayList<FloatArray>()
        val ranges = ArrayList<IntRange>()
        for (t in 0 until turns.length()) {
            val rows = turns.getJSONObject(t).getJSONArray("vectors")
            val from = vectors.size
            for (r in 0 until rows.length()) {
                val row = rows.getJSONArray(r)
                vectors.add(FloatArray(row.length()) { row.getDouble(it).toFloat() })
            }
            ranges.add(from until vectors.size)
        }
        val single = replay(vectors, ranges, 1)
        val batched = replay(vectors, ranges, 8)
        assertTrue("batching or final partial batch changed attribution", single.contentEquals(batched))
        val dominant = ranges.map { range -> range.groupingBy { single[it] }.eachCount().maxByOrNull { it.value }!!.key }
        assertTrue(dominant[0] > 0 && dominant[1] > 0 && dominant[0] != dominant[1])
        assertEquals(dominant[0], dominant[2])
        assertEquals(dominant[1], dominant[3])
        for ((t, range) in ranges.withIndex()) {
            assertTrue("heldout turn $t lost its identity", range.count { single[it] == dominant[t] }.toDouble() / range.count() >= .8)
        }
        assertEquals(2, single.toSet().size)
    }

    private fun replay(vectors: List<FloatArray>, turns: List<IntRange>, batchSize: Int): IntArray {
        var emitted = 0
        val tracker = SpeakerTracker(object : SpeakerTracker.Embedder {
            override val batch = batchSize
            override fun embed(features: FloatArray) = vectors[emitted++].copyOf()
        })
        // One 1.5 s voiced window per piece, surrounded by silence so VAD does not mistake speech for noise.
        // This carrier only exercises window scheduling; the embeddings above are recorded model outputs.
        val pcm = FloatArray(33600) { i ->
            if (i in 4800 until 28800) (2000 * sin(2 * PI * 180 * i / 16000)).toFloat() else 0f
        }
        for (turn in turns) {
            for (i in turn) tracker.addPiece(i, i * pcm.size.toLong(), pcm, pcm.size)
            tracker.recluster()
            val before = IntArray(turn.last + 1) { tracker.pieceSpeaker(it) }
            tracker.recluster()
            assertTrue("recluster without new windows changed speaker numbers", before.contentEquals(IntArray(before.size) { tracker.pieceSpeaker(it) }))
        }
        assertEquals(vectors.size, emitted)
        assertEquals(vectors.size, tracker.windowCount)
        return IntArray(vectors.size) { tracker.pieceSpeaker(it) }
    }
}

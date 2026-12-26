package com.bob.recordinghelper.local

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SyncPayloadTest {
    @Test fun uploadExcludesPrivateMetadataAndAcknowledgementPreservesIt() {
        val local = JSONObject().put("id", "rec-abcdefgh").put("title", "原题").put("text", "原文")
            .put("status", "ready").put("sourceKey", "/private/call.m4a").put("audioBytes", 400)
            .put("analysisTrace", "私有推理").put("quickExtracted", true)
        val wire = SyncPayload.body("recording", local)
        assertEquals(setOf("id", "title", "text", "status"), wire.keys().asSequence().toSet())
        val received = SyncPayload.received("recording", JSONObject(wire.toString()).put("title", "远端改题"), local)
        assertEquals("远端改题", received.getString("title"))
        assertEquals("/private/call.m4a", received.getString("sourceKey"))
        assertEquals("私有推理", received.getString("analysisTrace"))
        assertTrue(received.getBoolean("quickExtracted"))
    }
    @Test fun batchingUsesUtf8BudgetAndEventuallySendsEveryChange() {
        val changes = (1..15).map { n -> JSONObject().put("id", "rec-test$n").put("text", "汉".repeat(500)) }
        val first = SyncPayload.batch("phoneA", changes, 4000)
        assertTrue(first.size <= 4000)
        assertEquals(2, JSONObject(String(first, Charsets.UTF_8)).getJSONArray("changes").length())
        var remaining = changes
        val ids = mutableListOf<String>()
        while (remaining.isNotEmpty()) {
            val payload = SyncPayload.batch("phoneA", remaining, 4000)
            val rows = JSONObject(String(payload, Charsets.UTF_8)).getJSONArray("changes")
            for (i in 0 until rows.length()) ids.add(rows.getJSONObject(i).getString("id"))
            remaining = remaining.drop(rows.length())
        }
        assertEquals(changes.map { it.getString("id") }, ids)
    }
    @Test fun oversizedSingleChangeIsNotSilentlyDropped() {
        try { SyncPayload.batch("phoneA", listOf(JSONObject().put("text", "汉".repeat(500))), 1000); fail("Oversized entry accepted") }
        catch (_: IllegalStateException) {}
    }
}

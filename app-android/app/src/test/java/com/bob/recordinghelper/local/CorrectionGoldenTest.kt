package com.bob.recordinghelper.local

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CorrectionGoldenTest {
    @Test fun sharedSourceSpansTrustAndReviewSemantics() {
        val body = javaClass.getResourceAsStream("/correction-golden.json")!!.bufferedReader(Charsets.UTF_8).use { it.readText() }
        val root = JSONObject(body); val catalog = PeopleCatalog.decode(body); val cases = root.getJSONArray("cases")
        for (i in 0 until cases.length()) {
            val case = cases.getJSONObject(i); val name = case.getString("id"); val source = case.getString("source")
            assertEquals(name, case.getString("sourceHash"), TranscriptCorrections.hash(source))
            val segment = TranscriptCorrections.segments(source).single { it.id == case.getInt("segment") }
            val row = JSONObject().put("segment", segment.id).put("before", case.getString("before")).put("after", case.getString("after"))
                .put("kind", case.getString("kind")).put("personId", case.getString("personId")).put("reason", "fixture")
            val response = JSONObject().put("edits", JSONArray().put(row)).toString()
            if (case.optBoolean("error")) {
                try { TranscriptCorrections.proposals(response, segment, source, "", catalog, catalog.people); fail(name) }
                catch (_: IllegalArgumentException) {}
                continue
            }
            val edit = TranscriptCorrections.proposals(response, segment, source, "", catalog, catalog.people).single()
            assertEquals(name, case.getInt("start"), edit.start); assertEquals(name, case.getString("status"), edit.status)
            assertEquals(name, edit.before, source.substring(edit.start, edit.start + edit.before.length))
            val document = TranscriptCorrections.Document(case.getString("sourceHash"), "golden", listOf(edit))
            val replacement = source.replaceRange(edit.start, edit.start + edit.before.length, edit.after)
            assertEquals(name, if (edit.applied) replacement else source, document.rendered(source))
            assertEquals(name, document, TranscriptCorrections.decode(document.encode(), source))
            if (edit.status != "blocked") {
                assertEquals(name, replacement, document.review(edit.id, true).rendered(source))
                assertEquals(name, source, document.review(edit.id, false).rendered(source))
            } else {
                try { document.review(edit.id, true); fail(name) }
                catch (_: IllegalArgumentException) {}
            }
        }
    }
}

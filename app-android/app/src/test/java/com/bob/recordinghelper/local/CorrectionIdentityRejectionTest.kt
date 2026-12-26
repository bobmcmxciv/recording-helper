package com.bob.recordinghelper.local

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CorrectionIdentityRejectionTest {
    private fun proposal(before: String, after: String, kind: String, personId: String) =
        JSONObject().put("segment", 1).put("before", before).put("after", after)
            .put("kind", kind).put("personId", personId).put("reason", "模型提案")

    private fun response(vararg edits: JSONObject) = JSONObject().put("edits", JSONArray(edits.toList())).toString()

    @Test fun invalidIdentityMetadataCannotChangeOrBeAcceptedAsAName() {
        val source = "请陈小宁提交汇抱。"
        val segment = TranscriptCorrections.segments(source).single()
        val catalog = PeopleCatalog(listOf(KnownPerson("p", "陈晓宁")))
        for ((kind, personId, after) in listOf(
            Triple("person", "", "陈晓宁"),
            Triple("person", "invented", "陈晓宁"),
            Triple("person", "p", "陈小凝"),
            Triple("word", "p", "陈晓宁")
        )) {
            val candidates = if (personId == "p") catalog.people else emptyList()
            val edits = TranscriptCorrections.proposals(response(proposal("陈小宁", after, kind, personId)), segment, source, "", catalog, candidates)
            val document = TranscriptCorrections.finalized(source, "fixture", edits, catalog)
            val edit = document.edits.single()
            assertEquals("blocked", edit.status)
            assertEquals(kind, edit.kind)
            assertEquals(personId, edit.personId)
            assertEquals(source, document.rendered(source))
            try { document.review(edit.id, true); fail("Blocked identity was accepted") }
            catch (_: IllegalArgumentException) {}
            assertEquals(document, TranscriptCorrections.decode(document.encode(), source))
        }
    }

    @Test fun blockedIdentityKeepsValidWordsAndDropsWholeOverlappingCluster() {
        val source = "请陈小宁提交汇抱。"
        val segment = TranscriptCorrections.segments(source).single()
        val name = proposal("陈小宁", "陈晓宁", "person", "")
        val word = proposal("汇抱", "汇报", "word", "")
        val catalog = PeopleCatalog()
        val edits = TranscriptCorrections.proposals(response(name, word), segment, source, "", catalog, emptyList())
        val document = TranscriptCorrections.finalized(source, "fixture", edits, catalog)
        assertEquals(listOf("blocked", "automatic"), document.edits.map { it.status })
        assertEquals("请陈小宁提交汇报。", document.rendered(source))
        assertEquals("请陈小宁提交汇报。", document.corrected(segment))
        // The inner word fix would otherwise bypass the identity gate that blocked the outer name edit.
        val drops = mutableListOf<Pair<Int, String>>()
        val kept = TranscriptCorrections.proposals(response(name, proposal("小", "晓", "word", ""), word, word), segment, source, "", catalog,
            emptyList()) { count, note -> drops.add(count to note) }
        assertEquals(listOf("汇抱"), kept.map { it.before })
        assertEquals(listOf(2), drops.map { it.first })
        assertTrue(drops[0].second.contains("陈小宁 → 陈晓宁") && drops[0].second.contains("小 → 晓"))
        val nestedAndTouching = TranscriptCorrections.proposals(response(proposal("提交汇抱", "提交汇报", "word", ""), word,
            proposal("陈小宁", "陈小宁先生", "style", "")), segment, source, "", catalog, emptyList())
        assertEquals(listOf("陈小宁"), nestedAndTouching.map { it.before })
        // "交汇" overlaps only the long first edit, not its neighbour "小": the cluster must use the running maximum end.
        val transitive = mutableListOf<Int>()
        val none = TranscriptCorrections.proposals(response(proposal("陈小宁提交", "陈晓宁提交", "word", ""), proposal("小", "晓", "word", ""),
            proposal("交汇", "交会", "word", "")), segment, source, "", catalog, emptyList()) { count, _ -> transitive.add(count) }
        assertTrue(none.isEmpty())
        assertEquals(listOf(3), transitive)
        // The persisted ledger still rejects overlap for every status, even when one side is blocked.
        val blockedName = TranscriptCorrections.Edit("a", 1, 1, "陈小宁", "陈晓宁", "person", "", "未入库", "blocked")
        val innerWord = TranscriptCorrections.Edit("b", 1, 2, "小", "晓", "word", "", "内部", "automatic")
        try {
            TranscriptCorrections.Document(TranscriptCorrections.hash(source), "fixture", listOf(blockedName, innerWord)).validate(source)
            fail("A ledger with overlapping edits was accepted")
        } catch (_: IllegalArgumentException) {}
    }

    @Test fun identityMetadataBoundIsEnforcedBeforePersistenceAndOnReload() {
        val source = "请陈小宁提交报告。"
        val segment = TranscriptCorrections.segments(source).single()
        val oversized = "x".repeat(101)
        try {
            TranscriptCorrections.proposals(response(proposal("陈小宁", "陈晓宁", "person", oversized)), segment, source, "", PeopleCatalog(), emptyList())
            fail("Unbounded identity metadata was accepted")
        } catch (_: IllegalArgumentException) {}
        val edit = TranscriptCorrections.Edit("oversized", 1, 1, "陈小宁", "陈晓宁", "person", oversized, "超限编号", "blocked")
        val document = TranscriptCorrections.Document(TranscriptCorrections.hash(source), "fixture", listOf(edit))
        try { TranscriptCorrections.decode(document.encode(), source); fail("Unbounded ledger metadata was accepted") }
        catch (_: IllegalArgumentException) {}
    }
}

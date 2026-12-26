package com.bob.recordinghelper.llm

import com.bob.recordinghelper.local.*
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PolisherTest {
    private val person = KnownPerson("person-lin", "林铭", aliases = listOf(PersonAlias("林明", true)))
    private val catalog = PeopleCatalog(listOf(person))
    private fun proposal(segment: Int, before: String, after: String, kind: String = "word", personId: String = "") =
        JSONObject().put("segment", segment).put("before", before).put("after", after).put("kind", kind).put("personId", personId).put("reason", "受控校对候选")
    private fun edits(source: String, vararg rows: JSONObject, people: PeopleCatalog = catalog): List<TranscriptCorrections.Edit> =
        TranscriptCorrections.proposals(JSONObject().put("edits", JSONArray(rows.toList())).toString(), TranscriptCorrections.segments(source).single(), source, "", people, people.people)
    private fun document(source: String, edits: List<TranscriptCorrections.Edit>) = TranscriptCorrections.Document(TranscriptCorrections.hash(source), "fixture", edits)
    private fun rejects(action: () -> Unit) { try { action(); fail("Unsafe operation accepted") } catch (_: IllegalArgumentException) {} }

    @Test fun productionFencedNullIdentityProposalsReachReviewAndRendering() {
        val source = "张明：嗯这个这个我们第三三次会议讨论一下接口的的设计方案。\n李华：好的好的，那个那个我同意，呃，按这个方案推进。"
        val raw = """```json
            {"edits":[
              {"segment":1,"before":"第三三次","after":"第三次","kind":"word","personId":null,"reason":"重复听错"},
              {"segment":1,"before":"接口的的设计方案","after":"接口的设计方案","kind":"word","personId":null,"reason":"重复听错"}
            ]}
            ```""".trimIndent()
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length / 2
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                onText(raw)
                return raw
            }
        }
        val result = Polisher(model, PeopleCatalog(emptyList()), "", "fixture", { true }).polish(source)
        assertEquals(listOf("", ""), result.document.edits.map { it.personId })
        // The quantity change still needs human review; null parsing must not bypass that safety gate.
        assertEquals(listOf("pending", "automatic"), result.document.edits.map { it.status })
        assertEquals(source.replace("接口的的设计方案", "接口的设计方案"), result.text)
        val restored = TranscriptCorrections.decode(result.document.encode(), source)
        assertEquals(result.document, restored)
        assertEquals(source.replace("第三三次", "第三次").replace("接口的的设计方案", "接口的设计方案"),
            restored.review(restored.edits.first().id, true).rendered(source))
    }

    @Test fun missingNullAndBlankIdentitiesMeanNoPersonOnly() {
        val source = "请提交汇抱。"
        val absent = proposal(1, "汇抱", "汇报").also { it.remove("personId") }
        for (row in listOf(absent, proposal(1, "汇抱", "汇报").put("personId", JSONObject.NULL),
            proposal(1, "汇抱", "汇报"), proposal(1, "汇抱", "汇报").put("personId", " \t\n"))) {
            val change = edits(source, row).single()
            assertEquals("", change.personId)
            assertEquals("automatic", change.status)
            assertEquals("请提交汇报。", document(source, listOf(change)).rendered(source))
        }
        for (identity in listOf(JSONObject.NULL, "", " \t")) {
            val change = edits("请林明提交报告。", proposal(1, "林明", "林铭", "person").put("personId", identity)).single()
            assertEquals("blocked", change.status)
        }
    }

    @Test fun literalIdentifiersAreNotNormalizedOrCoerced() {
        for (identity in listOf("null", "NULL", " null ", " person-lin ", "invented")) {
            val change = edits("请提交汇抱。", proposal(1, "汇抱", "汇报").put("personId", identity)).single()
            assertEquals(identity, change.personId)
            assertEquals("blocked", change.status)
            assertEquals("请提交汇抱。", document("请提交汇抱。", listOf(change)).rendered("请提交汇抱。"))
        }
        val literalCatalog = PeopleCatalog(listOf(person.copy(id = "null")))
        val named = edits("请林明提交报告。", proposal(1, "林明", "林铭", "person", "null"), people = literalCatalog).single()
        assertEquals("null", named.personId)
        assertEquals("automatic", named.status)
        for (identity in listOf(42, true, JSONObject(), JSONArray())) {
            rejects { edits("请提交汇抱。", proposal(1, "汇抱", "汇报").put("personId", identity)) }
        }
    }

    @Test fun originalUtf16SpansSurviveProjectionReviewAndRoundTrip() {
        val source = "😀 e\u0301 请林明提交汇抱。"
        val changes = edits(source, proposal(1, "林明", "林铭", "person", person.id), proposal(1, "汇抱", "汇报"))
        assertEquals(listOf("automatic", "automatic"), changes.map { it.status })
        assertEquals(source.indexOf("林明"), changes.first().start)
        val doc = document(source, changes)
        assertEquals("😀 e\u0301 请林铭提交汇报。", doc.rendered(source))
        val restored = TranscriptCorrections.decode(doc.encode(), source)
        assertEquals(doc, restored)
        val rejected = restored.review(changes.first().id, false)
        assertEquals("😀 e\u0301 请林明提交汇报。", rejected.rendered(source))
        assertEquals("😀 e\u0301 请林铭提交汇报。", rejected.review(changes.first().id, true).rendered(source))
        rejects { restored.rendered(source + "新内容") }
    }

    @Test fun partialDateAmountAndNegationChangesStayPendingUntilReviewed() {
        for ((source, before, after) in listOf(Triple("周五提交预算。", "五", "一"), Triple("预算五万元。", "五", "十五"), Triple("方案不能通过。", "不能", "能够"))) {
            val change = edits(source, proposal(1, before, after)).single()
            assertEquals("pending", change.status)
            val doc = document(source, listOf(change))
            assertEquals(source, doc.rendered(source))
            assertEquals(source.replace(before, after), doc.review(change.id, true).rendered(source))
            assertEquals(source, doc.review(change.id, false).rendered(source))
        }
    }

    @Test fun speakerIdentityIsBlockedEvenForConfirmedAlias() {
        val source = "林明：提交报告。"
        val change = edits(source, proposal(1, "林明", "林铭", "person", person.id)).single()
        assertEquals("blocked", change.status)
        assertEquals(source, document(source, listOf(change)).rendered(source))
        rejects { document(source, listOf(change)).review(change.id, true) }
    }

    @Test fun newPhoneticNameAndAmbiguousConfirmedAliasDoNotAutoMerge() {
        val source = "请林明提交报告。"
        val unconfirmed = PeopleCatalog(listOf(person.copy(aliases = listOf(PersonAlias("林明", false)))))
        val change = edits(source, proposal(1, "林明", "林铭", "person", person.id), people = unconfirmed).single()
        assertEquals("pending", change.status)
        assertFalse(unconfirmed.people.single().aliases.single().confirmed)
        val ambiguous = PeopleCatalog(listOf(person, KnownPerson("other", "林敏", aliases = listOf(PersonAlias("林明", true)))))
        assertEquals("pending", edits(source, proposal(1, "林明", "林铭", "person", person.id), people = ambiguous).single().status)
    }

    @Test fun confirmedAliasCannotSliceLongerNameOrIgnoreUnconfirmedConflict() {
        val longer = PeopleCatalog(listOf(person, KnownPerson("long", "林明远")))
        assertEquals("pending", edits("请林明远提交报告。", proposal(1, "林明", "林铭", "person", person.id), people = longer).single().status)
        val conflict = PeopleCatalog(listOf(person, KnownPerson("other", "林敏", aliases = listOf(PersonAlias("林明", false)))))
        assertEquals("pending", edits("请林明提交报告。", proposal(1, "林明", "林铭", "person", person.id), people = conflict).single().status)
    }

    @Test fun combinedEditsCannotAssembleIdentityOrAmount() {
        val names = PeopleCatalog(listOf(person.copy(aliases = emptyList())))
        val source = "请木茗提交报告。"
        val changes = edits(source, proposal(1, "木", "林"), proposal(1, "茗", "铭"), people = names)
        assertEquals(listOf("pending", "pending"), changes.map { it.status })
        assertEquals(source, document(source, changes).rendered(source))
        val amount = edits("预算是圆。", proposal(1, "是", "十"), proposal(1, "圆", "元"), people = PeopleCatalog(emptyList()))
        assertEquals(listOf("pending", "pending"), amount.map { it.status })
    }

    @Test fun ambiguousMissingAndSurrogateSplitAnchorsAreRejectedWhileOverlapsAreDropped() {
        rejects { edits("汇抱汇抱。", proposal(1, "汇抱", "汇报")) }
        assertEquals(emptyList<TranscriptCorrections.Edit>(), edits("提交汇抱。", proposal(1, "提交汇抱", "提交汇报"), proposal(1, "汇抱", "汇报")))
        rejects { edits("提交报告。", proposal(1, "不存在", "更正")) }
        rejects { edits("😀提交报告。", proposal(1, "\uD83D", "字")) }
    }

    @Test fun boundedSegmentsPreserveExactUnicodeSourceSlices() {
        val source = "甲".repeat(279) + "😀" + "乙".repeat(290) + "。\r\n下一段。"
        val segments = TranscriptCorrections.segments(source)
        assertEquals(listOf(279, 280, 13, 4), segments.map { it.raw.length })
        for (segment in segments) assertEquals(segment.raw, source.substring(segment.start, segment.start + segment.raw.length))
        assertEquals("😀", segments[1].raw.substring(0, 2))
    }

    @Test fun correctedAnalysisUsesOriginalQuoteAndRejectsFreeformEvidence() {
        val original = "请林明提交汇抱。"
        val doc = document(original, edits(original, proposal(1, "林明", "林铭", "person", person.id), proposal(1, "汇抱", "汇报")))
        val segment = TranscriptCorrections.segments(original).single()
        assertEquals("请林铭提交汇报。", doc.corrected(segment))
        val response = """{"summary":"林铭提交汇报","todos":[{"title":"林铭提交汇报","evidenceId":1,"evidence":"伪造引用"}]}"""
        assertEquals(original, LocalAnalysis.parse(response, original, listOf(segment.raw)).getJSONArray("todos").getJSONObject(0).getString("evidence"))
        try { LocalAnalysis.parse("""{"summary":"事项","todos":[{"title":"提交报告","evidence":"请林明"}]}""", original); fail("Freeform quote accepted") }
        catch (_: org.json.JSONException) {}
    }

    @Test fun distantIntroductionProvidesCandidateWithoutInventingConfirmedAlias() {
        val source = "林铭负责预算对接。" + "讨论项目进展。".repeat(60) + "请小林提交报告。"
        val localCatalog = PeopleCatalog(listOf(person.copy(aliases = emptyList())))
        val finalSegment = TranscriptCorrections.segments(source).last()
        val response = JSONObject().put("edits", JSONArray().put(proposal(finalSegment.id, "小林", "林铭", "person", person.id))).toString()
        val finalBatch = TranscriptCorrections.batches(source).size
        var calls = 0
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length / 2
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String =
                if (++calls == finalBatch) response else "{\"edits\":[]}"
        }
        val result = Polisher(model, localCatalog, "", "fixture", { true }).polish(source)
        val edit = result.document.edits.single()
        assertEquals("pending", edit.status)
        assertEquals(source, result.text)
        assertTrue(result.document.review(edit.id, true).rendered(source).endsWith("请林铭提交报告。"))
        assertFalse(localCatalog.automaticPerson(localCatalog.people.single(), "小林"))
    }

    @Test fun batchesKeepOriginalIdsAndRejectForeignOrInvalidEditsAsAWhole() {
        val source = "请提交汇抱。请发送汇抱。"
        val group = TranscriptCorrections.batches(source).single()
        val raw = JSONObject().put("edits", JSONArray()
            .put(proposal(1, "汇抱", "汇报")).put(proposal(2, "汇抱", "汇报"))).toString()
        val changes = TranscriptCorrections.proposals(raw, group, source, "", catalog, emptyList())
        assertEquals("请提交汇报。请发送汇报。", document(source, changes).rendered(source))
        val foreign = JSONObject().put("edits", JSONArray().put(proposal(3, "汇抱", "汇报"))).toString()
        rejects { TranscriptCorrections.proposals(foreign, group, source, "", catalog, emptyList()) }
        val invalid = JSONObject().put("edits", JSONArray()
            .put(proposal(1, "汇抱", "汇报")).put(proposal(2, "不存在", "汇报"))).toString()
        rejects { TranscriptCorrections.proposals(invalid, group, source, "", catalog, emptyList()) }
        val longSource = ("甲".repeat(279) + "😀" + "乙".repeat(290) + "。").repeat(5)
        val batches = TranscriptCorrections.batches(longSource)
        assertTrue(batches.all { it.size <= 16 && it.sumOf { row -> row.raw.length + 1 } <= 600 })
        assertEquals(TranscriptCorrections.segments(longSource), batches.flatten())
    }

    @Test fun crossSegmentEditsCannotAssembleAnUnreviewedKnownName() {
        val source = "甲".repeat(279) + "木茗提交报告。"
        val response = JSONObject().put("edits", JSONArray()
            .put(proposal(1, "木", "林")).put(proposal(2, "茗", "铭"))).toString()
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length / 2
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit) = response
        }
        val result = Polisher(model, catalog, "", "fixture", { true }).polish(source)
        assertEquals(listOf("pending", "pending"), result.document.edits.map { it.status })
        assertEquals(source, result.text)
    }

    @Test fun revocationDuringModelCallDiscardsEvenCatalogFreeCorrections() {
        var allowed = true
        var calls = 0
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length / 2
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                calls++
                allowed = false
                return """{"edits":[{"segment":1,"before":"汇抱","after":"汇报","kind":"word","personId":"","reason":"错字"}]}"""
            }
        }
        try {
            Polisher(model, PeopleCatalog(emptyList()), "", "fixture", { allowed }).polish("请提交汇抱。")
            fail("Revoked correction result accepted")
        } catch (_: IllegalStateException) {}
        assertEquals(1, calls)
    }

    @Test fun remotePeopleConsentIsCheckedBeforeModelInvocation() {
        var calls = 0
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String { calls++; return "{\"edits\":[]}" }
        }
        try { Polisher(model, catalog, "", "fixture", { false }).polish("请林明提交报告。"); fail("Private catalog request allowed") }
        catch (_: IllegalStateException) {}
        assertEquals(0, calls)
    }

    @Test fun concurrentBatchesReassembleEditsInStrictOrderAndClampMaxConcurrency() {
        assertEquals(256, LlmSettings.clampRemoteConcurrency(2500))
        assertEquals(1, LlmSettings.clampRemoteConcurrency(0))
        assertEquals(16, LlmSettings.clampRemoteConcurrency(16))
        val firstBatch = "甲".repeat(260) + "。" + "丙".repeat(260) + "请提交汇抱。"
        val secondBatch = "乙".repeat(260) + "请核对数剧。"
        val source = "$firstBatch\n$secondBatch"
        val batches = TranscriptCorrections.batches(source)
        assertEquals(2, batches.size)
        val seg1 = batches[0].last().id
        val seg2 = batches[1].last().id
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length / 2
            override fun maxConcurrency() = 8
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                return if (!prompt.contains("请核对数剧。")) {
                    Thread.sleep(60)
                    JSONObject().put("edits", JSONArray().put(proposal(seg1, "汇抱", "汇报"))).toString()
                } else {
                    JSONObject().put("edits", JSONArray().put(proposal(seg2, "数剧", "数据"))).toString()
                }
            }
        }
        val out = Polisher(model, PeopleCatalog(emptyList()), "", "deepseek-flash", { true }).polish(source)
        assertEquals(listOf(seg1, seg2), out.document.edits.map { it.segment })
        assertEquals(listOf("汇报", "数据"), out.document.edits.map { it.after })
    }
}

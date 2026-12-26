package com.bob.recordinghelper.llm

import com.bob.recordinghelper.local.LocalAnalysis
import com.bob.recordinghelper.local.PeopleCatalog
import com.bob.recordinghelper.local.TranscriptCorrections
import org.json.JSONArray
import org.json.JSONObject

/** Generates source-anchored edits, never an unchecked replacement transcript. */
class Polisher(private val model: TextModel, private val people: PeopleCatalog,
               private val title: String, private val modelLabel: String, private val peopleAuthorized: () -> Boolean) {
    data class Progress(val chunk: Int, val chunks: Int, val partial: String)
    /** [conflictNote] is empty, or states how many conflicting proposals were dropped instead of applied. */
    data class Result(val text: String, val document: TranscriptCorrections.Document, val chunks: Int, val ms: Long, val conflictNote: String)
    @Volatile private var cancelled = false
    fun cancel() { cancelled = true; model.cancel() }

    fun polish(text: String, onProgress: (Progress) -> Unit = {}): Result {
        val started = System.currentTimeMillis()
        val groups = TranscriptCorrections.batches(text)
        val sessionPeople = people.candidates(text, title)
        val concurrency = model.maxConcurrency().coerceIn(1, 256)
        data class GroupOutcome(val edits: List<TranscriptCorrections.Edit>, val conflicts: Int, val conflictProposals: Int)

        fun salvageProposals(raw: String, group: List<TranscriptCorrections.Segment>, candidates: List<com.bob.recordinghelper.local.KnownPerson>): GroupOutcome {
            var groupConflicts = 0
            var groupConflictProposals = 0
            val parsed = try {
                TranscriptCorrections.proposals(raw, group, text, title, people, candidates) { count, _ ->
                    groupConflicts++; groupConflictProposals += count
                }
            } catch (_: IllegalArgumentException) {
                val arr = runCatching { JSONObject(LocalAnalysis.extractJson(raw)).optJSONArray("edits") }.getOrNull() ?: return GroupOutcome(emptyList(), 0, 0)
                val kept = JSONArray()
                for (i in 0 until minOf(arr.length(), 16)) {
                    val item = arr.optJSONObject(i) ?: continue
                    val singleRaw = JSONObject().put("edits", JSONArray().put(item)).toString()
                    val ok = runCatching {
                        TranscriptCorrections.proposals(singleRaw, group, text, title, people, candidates)
                    }.isSuccess
                    if (ok) kept.put(item)
                }
                if (kept.length() == 0) return GroupOutcome(emptyList(), 0, 0)
                runCatching {
                    TranscriptCorrections.proposals(JSONObject().put("edits", kept).toString(), group, text, title, people, candidates) { count, _ ->
                        groupConflicts++; groupConflictProposals += count
                    }
                }.getOrDefault(emptyList())
            }
            return GroupOutcome(parsed, groupConflicts, groupConflictProposals)
        }

        fun processGroup(group: List<TranscriptCorrections.Segment>, batchIndex: Int, totalBatches: Int): GroupOutcome {
            if (cancelled) throw InterruptedException("校对已取消")
            val start = group.first().start
            val end = group.last().let { it.start + it.raw.length }
            var left = maxOf(0, start - 80)
            var right = minOf(text.length, end + 80)
            if (left > 0 && text[left].isLowSurrogate()) left--
            if (right < text.length && text[right - 1].isHighSurrogate()) right++
            val context = text.substring(left, start) + "\n（组内原文见下方）\n" + text.substring(end, right)
            val candidates = (people.candidates(text.substring(left, right), title) + sessionPeople).distinctBy { it.id }.take(12).toMutableList()
            check(peopleAuthorized()) { "当前模型连接、在线校对或人物资料授权已改变；原文和已有决定保留" }
            var user = TranscriptCorrections.user(group, context, title, people, candidates)
            while (model.countTokens(TranscriptCorrections.SYSTEM + user) > 2200 && candidates.size > 1) {
                candidates.removeAt(candidates.lastIndex)
                user = TranscriptCorrections.user(group, context, title, people, candidates)
            }
            if (model.countTokens(TranscriptCorrections.SYSTEM + user) > 2500 && group.size > 1) {
                val mid = group.size / 2
                val l = processGroup(group.subList(0, mid), batchIndex, totalBatches)
                val r = processGroup(group.subList(mid, group.size), batchIndex, totalBatches)
                return GroupOutcome(l.edits + r.edits, l.conflicts + r.conflicts, l.conflictProposals + r.conflictProposals)
            }
            check(model.countTokens(TranscriptCorrections.SYSTEM + user) <= 2500) { "单段校对超出所选模型上下文；原文和已有决定保留" }
            onProgress(Progress(batchIndex, totalBatches, ""))
            val partial = StringBuilder()
            try {
                val raw = model.chat(TranscriptCorrections.SYSTEM, user, 1400) { piece ->
                    partial.append(piece); onProgress(Progress(batchIndex, totalBatches, partial.toString()))
                } ?: error("校对模型未返回内容；原文和上次校对保留")
                if (cancelled) throw InterruptedException("校对已取消")
                check(peopleAuthorized()) { "当前模型连接、在线校对或人物资料授权已改变；原文和已有决定保留" }
                val outcome = salvageProposals(raw, group, candidates)
                require(outcome.edits.size <= 2000) { "修改项过多，请分段核对" }
                return outcome
            } catch (e: Exception) {
                if (e is InterruptedException || cancelled) throw InterruptedException("校对已取消")
                if (LocalAnalysis.isBudgetOrTruncationError(e) && group.size > 1) {
                    val mid = group.size / 2
                    val l = processGroup(group.subList(0, mid), batchIndex, totalBatches)
                    val r = processGroup(group.subList(mid, group.size), batchIndex, totalBatches)
                    return GroupOutcome(l.edits + r.edits, l.conflicts + r.conflicts, l.conflictProposals + r.conflictProposals)
                } else {
                    throw e
                }
            }
        }

        val outcomes = OnlineExecution.mapOrdered(groups, concurrency, { cancel() }) { index, group ->
            processGroup(group, index, groups.size)
        }
        val edits = mutableListOf<TranscriptCorrections.Edit>()
        var conflicts = 0; var conflictProposals = 0
        for (outcome in outcomes) {
            require(edits.size + outcome.edits.size <= 2000) { "修改项过多，请分段核对" }
            edits.addAll(outcome.edits)
            conflicts += outcome.conflicts
            conflictProposals += outcome.conflictProposals
        }
        val document = TranscriptCorrections.finalized(text, modelLabel, edits, people)
        val note = if (conflicts == 0) "" else "；$conflicts 处重叠冲突（$conflictProposals 项提案）未采用"
        return Result(document.rendered(text), document, groups.size, System.currentTimeMillis() - started, note)
    }
}

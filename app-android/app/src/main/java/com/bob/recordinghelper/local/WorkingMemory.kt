package com.bob.recordinghelper.local

import android.content.Context
import com.bob.recordinghelper.ui.Ui
import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.temporal.ChronoUnit

/**
 * L3 Cross-Recording Working Memory & L4 Formatted Deliverable Exporter (ported from 1.x server pipeline to on-device).
 *
 * Provides:
 * 1. Contact & Entity Disambiguation (with owner-identity anchor so the phone owner is never confused with third parties)
 * 2. Project Attribution & Event Instruction Timeline (tracking `supersede` where new instructions override old ones)
 * 3. Cross-Recording Commitment Ledger (open/overdue/completed promises with verbatim source evidence)
 * 4. Pre-Call / Pre-Meeting Brief (by contact or project)
 * 5. Weekly Project Report & Formatted Deliverable Export (Markdown / Word-compatible HTML-Doc)
 */
object WorkingMemory {

    data class InstructionUpdate(
        val recordingId: String,
        val recordingTitle: String,
        val occurredAt: String,
        val content: String,
        val superseded: Boolean,
        val supersededByRecordingTitle: String? = null,
        val overrideNote: String? = null,
    )

    data class EventTimeline(
        val id: String,
        val title: String,
        val project: String,
        val entities: List<String>,
        val latestInstruction: String,
        val updates: List<InstructionUpdate>,
        val openCommitments: List<CommitmentItem>,
        val doneCount: Int,
    ) {
        val supersededCount: Int get() = updates.count { it.superseded }
    }

    data class CommitmentItem(
        val todoId: String,
        val title: String,
        val due: String,
        val category: String,
        val done: Boolean,
        val overdue: Boolean,
        val evidence: String,
        val recordingId: String,
        val recordingTitle: String,
        val occurredAt: String,
        val contact: String?,
        val project: String,
    )

    data class EntitySummary(
        val name: String,
        val aliases: List<String>,
        val recordingCount: Int,
        val openCommitmentCount: Int,
        val latestOccurredAt: String,
        val projects: List<String>,
    )

    data class Snapshot(
        val generatedAtMs: Long,
        val ownerName: String,
        val entities: List<EntitySummary>,
        val events: List<EventTimeline>,
        val openCommitments: List<CommitmentItem>,
        val overdueCommitments: List<CommitmentItem>,
    )

    private val CALL_NAME_NUM_REGEX = Regex("""^([^(（_\-:：]{1,20})[（(](\d{5,})[)）]""")
    private val WECHAT_CALL_REGEX = Regex("""^微信录音[ _]([^_]{1,20})_\d{6,}""")
    private val PREFIX_CONTACT_REGEX = Regex("""^(?:通话录音|长通话|录音|会谈)[：:\s]+([^\s(（_\-]{2,12})""")
    private val CHANGE_KEYWORDS = listOf("改期", "改为", "改成", "调整为", "推迟", "延后", "取消", "不再", "最新口径", "重新", "变更", "替换")

    /** Extracts a canonical contact name from a recording title or filename if present. */
    fun contactFromTitle(title: String, ownerName: String = "", ownerAliases: Set<String> = emptySet()): String? {
        val clean = title.trim()
        if (clean.isEmpty()) return null
        val candidates = ArrayList<String>(3)
        CALL_NAME_NUM_REGEX.find(clean)?.groupValues?.getOrNull(1)?.trim()?.let { candidates.add(it) }
        WECHAT_CALL_REGEX.find(clean)?.groupValues?.getOrNull(1)?.trim()?.let {
            if (it != "语音通话") candidates.add(it)
        }
        PREFIX_CONTACT_REGEX.find(clean)?.groupValues?.getOrNull(1)?.trim()?.let { candidates.add(it) }

        val ownerSet = (ownerAliases + ownerName).map { it.trim().lowercase() }.filter { it.isNotEmpty() }.toSet()
        for (c in candidates) {
            if (c.all { it.isDigit() || it in "+- " }) continue
            if (c.lowercase() in ownerSet) continue
            return c
        }
        return null
    }

    /** Infers project/stream name from recording title, summary, and todo text. */
    fun inferProject(title: String, summary: String, todoTitles: List<String> = emptyList()): String {
        val combined = "$title $summary ${todoTitles.joinToString(" ")}"
        return when {
            listOf("孪生", "一张图", "撒点", "大屏", "矢量", "三维").any { combined.contains(it) } -> "数字孪生与一张图"
            listOf("政策AI", "政策", "企服", "一企一档", "企业走访", "诉求").any { combined.contains(it) } -> "政策AI与企服平台"
            listOf("二期", "工程建设", "工可", "详设", "需规", "监理", "验收").any { combined.contains(it) } -> "二期工程与项目交付"
            listOf("漏洞", "安全", "病毒", "天擎", "备案", "通管局", "用印", "合同", "报价", "算力", "SLA").any { combined.contains(it) } -> "安全合规与商务运维"
            listOf("职称", "评审", "论文", "学时", "公需课").any { combined.contains(it) } -> "个人职称与资质申报"
            listOf("家里", "妈妈", "孩子", "上课", "快递", "外卖", "洗碗机", "海尔", "途虎", "轮胎", "医院", "出院", "拆线", "看牙").any { combined.contains(it) } -> "家庭与个人生活"
            else -> "日常沟通与综合协作"
        }
    }

    fun ownerName(ctx: Context): String =
        LocalSettings.prefs(ctx).getString("ownerName", "")?.trim().orEmpty()

    fun setOwnerName(ctx: Context, name: String, aliasesCsv: String = "") {
        LocalSettings.prefs(ctx).edit()
            .putString("ownerName", name.trim())
            .putString("ownerAliases", aliasesCsv.trim())
            .apply()
    }

    fun ownerAliases(ctx: Context): Set<String> =
        LocalSettings.prefs(ctx).getString("ownerAliases", "")
            .orEmpty()
            .split(',', '，', '、', ';', '；')
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .toSet()

    /** Builds the L3 Working Memory snapshot across all local recordings and todos. */
    fun buildSnapshot(
        recordings: List<JSONObject>,
        todos: List<JSONObject>,
        ownerName: String = "",
        ownerAliases: Set<String> = emptySet(),
        aliasMap: Map<String, String> = emptyMap(),
        nowMs: Long = System.currentTimeMillis(),
    ): Snapshot {
        val today = Instant.ofEpochMilli(nowMs).atZone(ZoneId.systemDefault()).toLocalDate()
        val liveRecs = recordings
            .filter { !it.optBoolean("deleted") }
            .sortedBy { it.optString("occurredAt") }
        val recById = liveRecs.associateBy { it.optString("id") }

        val todosByRec = HashMap<String, MutableList<JSONObject>>()
        for (t in todos) {
            if (t.optBoolean("deleted")) continue
            val rid = t.optString("recordingId")
            todosByRec.getOrPut(rid) { ArrayList() }.add(t)
        }

        fun canonicalEntity(raw: String?): String? {
            if (raw.isNullOrBlank()) return null
            val trimmed = raw.trim()
            return aliasMap[trimmed] ?: trimmed
        }

        // 1. Disambiguate contacts/entities and attribute each recording to a project + topic stream
        val entityRecCount = LinkedHashMap<String, Int>()
        val entityAliases = LinkedHashMap<String, LinkedHashSet<String>>()
        val entityLatest = LinkedHashMap<String, String>()
        val entityProjects = LinkedHashMap<String, LinkedHashSet<String>>()
        val recContact = HashMap<String, String>()
        val recProject = HashMap<String, String>()

        for (r in liveRecs) {
            val rid = r.optString("id")
            val title = r.optString("title")
            val summary = r.optString("summary")
            val occ = r.optString("occurredAt")
            val rTodos = todosByRec[rid].orEmpty().map { it.optString("title") }
            val proj = inferProject(title, summary, rTodos)
            recProject[rid] = proj

            val rawContact = contactFromTitle(title, ownerName, ownerAliases)
            val contact = canonicalEntity(rawContact)
            if (contact != null) {
                recContact[rid] = contact
                entityRecCount[contact] = (entityRecCount[contact] ?: 0) + 1
                if (rawContact != null && rawContact != contact) {
                    entityAliases.getOrPut(contact) { LinkedHashSet() }.add(rawContact)
                }
                val prevOcc = entityLatest[contact] ?: ""
                if (occ >= prevOcc) entityLatest[contact] = occ
                entityProjects.getOrPut(contact) { LinkedHashSet() }.add(proj)
            }
        }

        // 2. Build CommitmentItems
        val allCommitments = ArrayList<CommitmentItem>()
        for (t in todos) {
            if (t.optBoolean("deleted")) continue
            val tid = t.optString("id")
            val title = t.optString("title").trim()
            if (title.isEmpty()) continue
            val rid = t.optString("recordingId")
            val rec = recById[rid]
            val recTitle = rec?.optString("title").orEmpty().ifBlank { "手动待办" }
            val occ = rec?.optString("occurredAt").orEmpty()
            val due = t.optString("due").trim()
            val done = t.optBoolean("done")
            val dueDate = DueDates.parse(due, occ.takeIf { it.isNotBlank() }?.let { Ui.localDate(it) } ?: today)
            val overdue = !done && dueDate != null && dueDate.isBefore(today)
            val contact = recContact[rid]
            val proj = recProject[rid] ?: inferProject(title, t.optString("evidence"))
            allCommitments.add(
                CommitmentItem(
                    todoId = tid,
                    title = title,
                    due = due,
                    category = t.optString("category"),
                    done = done,
                    overdue = overdue,
                    evidence = t.optString("evidence"),
                    recordingId = rid,
                    recordingTitle = recTitle,
                    occurredAt = occ,
                    contact = contact,
                    project = proj,
                )
            )
        }

        // 3. Build EventTimelines with instruction evolution & supersede tracking
        data class StreamBucket(
            val key: String,
            val title: String,
            val project: String,
            val entities: LinkedHashSet<String> = LinkedHashSet(),
            val rawUpdates: MutableList<InstructionUpdate> = ArrayList(),
            val commitments: MutableList<CommitmentItem> = ArrayList(),
        )

        val buckets = LinkedHashMap<String, StreamBucket>()
        for (r in liveRecs) {
            val rid = r.optString("id")
            val summary = r.optString("summary").trim()
            val rTodos = todosByRec[rid].orEmpty()
            if (summary.isEmpty() && rTodos.isEmpty()) continue
            val proj = recProject[rid] ?: "日常沟通与综合协作"
            val contact = recContact[rid]
            val bucketKey = if (contact != null && proj == "日常沟通与综合协作") "contact:$contact" else "project:$proj"
            val bucketTitle = if (contact != null && proj == "日常沟通与综合协作") "与${contact}的协作事项" else proj
            val b = buckets.getOrPut(bucketKey) { StreamBucket(bucketKey, bucketTitle, proj) }
            if (contact != null) b.entities.add(contact)
            if (summary.isNotEmpty()) {
                val hasOverrideSignal = b.rawUpdates.isNotEmpty() && CHANGE_KEYWORDS.any { summary.contains(it) || r.optString("title").contains(it) }
                if (hasOverrideSignal) {
                    val lastIdx = b.rawUpdates.lastIndex
                    val prev = b.rawUpdates[lastIdx]
                    if (!prev.superseded) {
                        b.rawUpdates[lastIdx] = prev.copy(
                            superseded = true,
                            supersededByRecordingTitle = r.optString("title"),
                            overrideNote = "被后续沟通「${r.optString("title")}」更新口径",
                        )
                    }
                }
                b.rawUpdates.add(
                    InstructionUpdate(
                        recordingId = rid,
                        recordingTitle = r.optString("title").ifBlank { "录音记录" },
                        occurredAt = r.optString("occurredAt"),
                        content = summary,
                        superseded = false,
                    )
                )
            }
        }

        for (c in allCommitments) {
            val bucketKey = if (c.contact != null && c.project == "日常沟通与综合协作") "contact:${c.contact}" else "project:${c.project}"
            val bucketTitle = if (c.contact != null && c.project == "日常沟通与综合协作") "与${c.contact}的协作事项" else c.project
            val b = buckets.getOrPut(bucketKey) { StreamBucket(bucketKey, bucketTitle, c.project) }
            if (c.contact != null) b.entities.add(c.contact)
            b.commitments.add(c)
        }

        val events = buckets.values.map { b ->
            val openList = b.commitments.filter { !it.done }
            val doneCnt = b.commitments.count { it.done }
            val latest = b.rawUpdates.lastOrNull { !it.superseded }?.content
                ?: openList.firstOrNull()?.title
                ?: "暂无摘要"
            EventTimeline(
                id = b.key,
                title = b.title,
                project = b.project,
                entities = b.entities.toList(),
                latestInstruction = latest,
                updates = b.rawUpdates,
                openCommitments = openList,
                doneCount = doneCnt,
            )
        }.sortedWith(
            compareByDescending<EventTimeline> { it.openCommitments.size }
                .thenByDescending { it.updates.size }
        )

        val openByEntity = allCommitments.filter { !it.done && it.contact != null }
            .groupingBy { it.contact!! }
            .eachCount()

        val entities = entityRecCount.entries.map { (name, count) ->
            EntitySummary(
                name = name,
                aliases = entityAliases[name]?.toList().orEmpty(),
                recordingCount = count,
                openCommitmentCount = openByEntity[name] ?: 0,
                latestOccurredAt = entityLatest[name].orEmpty(),
                projects = entityProjects[name]?.toList().orEmpty(),
            )
        }.sortedWith(
            compareByDescending<EntitySummary> { it.openCommitmentCount }
                .thenByDescending { it.recordingCount }
        )

        val openCommitments = allCommitments.filter { !it.done }
        val overdueCommitments = openCommitments.filter { it.overdue }

        return Snapshot(
            generatedAtMs = nowMs,
            ownerName = ownerName,
            entities = entities,
            events = events,
            openCommitments = openCommitments,
            overdueCommitments = overdueCommitments,
        )
    }

    /** Generates a concise pre-call / pre-meeting brief for a given contact or project keyword. */
    fun buildPreCallBrief(snapshot: Snapshot, query: String): String {
        val q = query.trim()
        val matchedEvents = if (q.isEmpty()) snapshot.events.take(5) else snapshot.events.filter {
            it.title.contains(q, ignoreCase = true) ||
                it.project.contains(q, ignoreCase = true) ||
                it.entities.any { e -> e.contains(q, ignoreCase = true) }
        }
        val matchedCommitments = if (q.isEmpty()) snapshot.openCommitments.take(10) else snapshot.openCommitments.filter {
            it.contact?.contains(q, ignoreCase = true) == true ||
                it.project.contains(q, ignoreCase = true) ||
                it.title.contains(q, ignoreCase = true) ||
                it.recordingTitle.contains(q, ignoreCase = true)
        }
        return buildString {
            appendLine("# 会前/通话前回顾：${if (q.isEmpty()) "全局重点" else q}")
            appendLine()
            appendLine("## 一、未闭环承诺与待办（${matchedCommitments.size} 项）")
            if (matchedCommitments.isEmpty()) {
                appendLine("- 当前无未完成承诺事项。")
            } else {
                for (c in matchedCommitments.take(12)) {
                    val tag = if (c.overdue) "【已逾期 ${c.due}】" else if (c.due.isNotBlank()) "（截止 ${c.due}）" else ""
                    appendLine("- [ ] **${c.title}** $tag — 来源：《${c.recordingTitle}》")
                    if (c.evidence.isNotBlank()) appendLine("  - 原文依据：「${c.evidence}」")
                }
            }
            appendLine()
            appendLine("## 二、事件口径演进与最新指示")
            if (matchedEvents.isEmpty()) {
                appendLine("- 暂无匹配的事件时间线。")
            } else {
                for (ev in matchedEvents.take(6)) {
                    appendLine("### ${ev.title}（涉及：${ev.entities.joinToString("、").ifEmpty { "未标注" }}）")
                    appendLine("- **当前口径**：${ev.latestInstruction}")
                    val history = ev.updates.takeLast(4)
                    for (u in history) {
                        val dateStr = u.occurredAt.take(10)
                        if (u.superseded) {
                            appendLine("  - ~~[$dateStr 《${u.recordingTitle}》] ${u.content}~~ （${u.overrideNote ?: "已被新口径覆盖"}）")
                        } else {
                            appendLine("  - [$dateStr 《${u.recordingTitle}》] ${u.content}")
                        }
                    }
                }
            }
        }.trim()
    }

    /** L4 Formatted Deliverable Export: generates a structured Markdown Weekly/Portfolio Report. */
    fun exportPortfolioMarkdown(snapshot: Snapshot, includeAttribution: Boolean = false): String = buildString {
        val dateStr = LocalDate.now().toString()
        appendLine("# 跨录音工作记忆与项目周报（$dateStr）")
        appendLine()
        appendLine("- **未闭环待办总数**：${snapshot.openCommitments.size} 项（其中逾期 ${snapshot.overdueCommitments.size} 项）")
        appendLine("- **活跃项目/事件流**：${snapshot.events.size} 个")
        appendLine("- **识别高频协作联系人**：${snapshot.entities.size} 人")
        appendLine()

        if (snapshot.entities.isNotEmpty()) {
            appendLine("## 一、关键协作人物台账")
            for (e in snapshot.entities.take(15)) {
                val aliasStr = if (e.aliases.isNotEmpty()) "（别名：${e.aliases.joinToString("/")}）" else ""
                appendLine("- **${e.name}**$aliasStr：共 ${e.recordingCount} 段录音 · 待推进 ${e.openCommitmentCount} 项 · 关联项目：${e.projects.joinToString("、")}")
            }
            appendLine()
        }

        appendLine("## 二、按项目汇总事件与口径演进（新指示覆盖旧口径）")
        for (ev in snapshot.events) {
            appendLine("### ${ev.title}")
            if (ev.entities.isNotEmpty()) {
                appendLine("- **关联联系人**：${ev.entities.joinToString("、")}")
            }
            appendLine("- **最新指示/进展**：${ev.latestInstruction}")
            if (ev.updates.size > 1) {
                appendLine("- **口径时间线**：")
                for (u in ev.updates.takeLast(5)) {
                    val d = u.occurredAt.take(10)
                    if (u.superseded) {
                        appendLine("  - ~~[$d] ${u.content}~~ *（${u.overrideNote ?: "旧口径已覆盖"}）*")
                    } else {
                        appendLine("  - [$d] ${u.content}")
                    }
                }
            }
            if (ev.openCommitments.isNotEmpty()) {
                appendLine("- **待办承诺（${ev.openCommitments.size} 项未完 / ${ev.doneCount} 项已完）**：")
                for (c in ev.openCommitments.take(10)) {
                    val dueTag = if (c.due.isNotBlank()) "（截止：${c.due}）" else ""
                    appendLine("  - [ ] ${c.title}$dueTag — *来源：《${c.recordingTitle}》*")
                }
            }
            appendLine()
        }

        if (includeAttribution) {
            appendLine("---")
            appendLine("*由录音助手生成（含原文依据）*")
        }
    }.trim()

    /** L4 Formatted Deliverable Export for a single recording (Markdown format with verbatim evidence). */
    fun exportRecordingMarkdown(recording: JSONObject, todos: List<JSONObject>, includeAttribution: Boolean = false): String = buildString {
        val title = recording.optString("title").ifBlank { "录音纪要" }
        val occurredAt = recording.optString("occurredAt").take(16).replace('T', ' ')
        val summary = recording.optString("summary").trim()
        val text = recording.optString("polished").ifBlank { recording.optString("text") }.trim()
        val proj = inferProject(title, summary, todos.map { it.optString("title") })

        appendLine("# $title")
        appendLine()
        appendLine("- **时间**：$occurredAt")
        appendLine("- **归属项目/专题**：$proj")
        contactFromTitle(title)?.let { appendLine("- **通话对方**：$it") }
        appendLine()
        appendLine("## 一、核心纪要")
        appendLine(summary.ifEmpty { "（暂无摘要）" })
        appendLine()
        appendLine("## 二、行动待办与原文依据（${todos.size} 项）")
        if (todos.isEmpty()) {
            appendLine("- 无待办事项")
        } else {
            for (t in todos) {
                val mark = if (t.optBoolean("done")) "x" else " "
                val due = t.optString("due").takeIf { it.isNotBlank() }?.let { "（截止：$it）" }.orEmpty()
                val cat = when (t.optString("category")) {
                    "work" -> "[公事] "
                    "personal" -> "[私事] "
                    else -> ""
                }
                appendLine("- [$mark] $cat**${t.optString("title")}**$due")
                val ev = t.optString("evidence").trim()
                if (ev.isNotBlank()) appendLine("  - 原文依据：「$ev」")
            }
        }
        appendLine()
        appendLine("## 三、转写正文")
        appendLine(text.ifEmpty { "（无转写文本）" })
        if (includeAttribution) {
            appendLine()
            appendLine("---")
            appendLine("*由录音助手生成（含原文依据）*")
        }
    }.trim()
}

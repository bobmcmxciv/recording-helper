package com.bob.recordinghelper.local

import android.content.Context
import android.util.AtomicFile
import java.io.File
import java.util.UUID

/**
 * Not in LocalStore/sync/StateMirror; only explicit catalog export can share these records.
 * Supports zero-config automatic extraction and alias learning from recordings, summaries, todos, and AI corrections.
 */
object PeopleLibrary {
    private fun file(ctx: Context) = AtomicFile(File(ctx.noBackupFilesDir, "people-v1.json"))
    @Synchronized fun load(ctx: Context): PeopleCatalog {
        val data = try { file(ctx).readFully() } catch (_: java.io.FileNotFoundException) { return PeopleCatalog() }
        return PeopleCatalog.decode(data.toString(Charsets.UTF_8)) // Corruption is visible; never reset to an empty writable library.
    }
    private fun save(ctx: Context, catalog: PeopleCatalog) {
        val target = file(ctx); val output = target.startWrite()
        try { output.write(catalog.encode().toByteArray(Charsets.UTF_8)); target.finishWrite(output) }
        catch (error: Exception) { target.failWrite(output); throw error }
    }
    @Synchronized fun import(ctx: Context, text: String): Int {
        val old = load(ctx); val merged = old.merge(PeopleCatalog.decode(text)); save(ctx, merged)
        return merged.people.size - old.people.size
    }
    @Synchronized fun put(ctx: Context, expected: KnownPerson?, name: String, type: String, notes: String) {
        val old = load(ctx)
        val previous = old.people.firstOrNull { it.id == expected?.id }
        require(previous == expected) { "人物资料已改变，请刷新后编辑" }
        val person = KnownPerson(expected?.id ?: UUID.randomUUID().toString(), name.trim(), type, notes.trim(), previous?.aliases.orEmpty().filter { it.value != name.trim() })
        save(ctx, PeopleCatalog(old.people.filterNot { it.id == person.id } + person))
    }
    @Synchronized fun alias(ctx: Context, personId: String, expectedName: String, value: String, confirmed: Boolean?) {
        val old = load(ctx); val person = old.people.singleOrNull { it.id == personId } ?: error("人物已删除")
        require(person.name == expectedName) { "规范名已改变，请刷新后核对" }
        val name = value.trim(); val aliases = person.aliases.filterNot { it.value == name }.toMutableList()
        if (confirmed != null) aliases.add(PersonAlias(name, confirmed))
        save(ctx, PeopleCatalog(old.people.map { if (it.id == personId) it.copy(aliases = aliases) else it }))
    }
    @Synchronized fun remove(ctx: Context, expected: KnownPerson) {
        val catalog = load(ctx)
        require(catalog.people.singleOrNull { it.id == expected.id } == expected) { "人物资料已改变，请刷新后再删除" }
        save(ctx, PeopleCatalog(catalog.people.filterNot { it.id == expected.id }))
    }

    private val STOP_NAMES = setOf(
        "说话人", "未知", "本人", "自己", "对方", "客户", "领导", "同事", "大家", "我们", "你们", "他们",
        "今天", "明天", "后天", "昨天", "下周", "本周", "上午", "下午", "晚上", "会议", "录音", "电话",
        "项目", "报告", "方案", "问题", "情况", "工作", "事情", "资料", "文件", "系统", "平台", "可以",
        "需要", "安排", "确认", "提交", "准备", "联系", "回复", "修改", "核对", "跟进", "沟通", "完成",
        "处理", "这个", "那个", "什么", "怎么", "因为", "所以", "如果", "但是", "然后", "或者", "以及"
    )
    private val ACTION_PERSON_REGEX = Regex("(?:与|向|给|找|请|让|联系|对接|发给|汇报给|询问|通知|配合|转告|协同)([\\u4e00-\\u9fa5]{2,4}?)(?:确认|说明|对接|汇报|沟通|商量|发|交|提供|核对|处理|安排|讨论|跟进|落实|那边|这里|老师|主任|总|经理|工|哥|姐|博士|[，。；、\\s])")
    private val TITLED_PERSON_REGEX = Regex("([\\u4e00-\\u9fa5]{1,3}(?:主任|老师|经理|局长|处长|科长|院长|博士|工|总))")
    private val SPEAKER_LINE_REGEX = Regex("(?m)^(?:疑似)?([\\u4e00-\\u9fa5]{2,4})\\s*[：:]")

    internal fun isValidPersonName(raw: String): Boolean {
        val s = raw.trim()
        if (s.length !in 2..6 || s in STOP_NAMES) return false
        if (s.any { it.isDigit() || it.isWhitespace() || !it.isLetter() }) return false
        val badPrefixes = listOf("说话人", "未命名", "录音", "通话", "会议", "语音", "待办", "纪要", "今天", "明天", "本周", "下周", "关于", "目前", "后续")
        return badPrefixes.none { s.startsWith(it) }
    }

    /**
     * Automatically extracts contacts, speakers, and colleagues from recordings, todos, and voiceprints,
     * discovers unambiguous homophone aliases in transcripts, and persists them into `PeopleLibrary`.
     */
    @Synchronized fun autoOrganize(ctx: Context): Pair<Int, Int> {
        val old = try { load(ctx) } catch (_: Exception) { return 0 to 0 }
        val byName = old.people.associateByTo(linkedMapOf()) { it.name }
        val initialPeople = byName.size
        val initialAliases = byName.values.sumOf { it.aliases.size }

        fun upsert(rawName: String, note: String, alias: String? = null, confirmed: Boolean = true) {
            val cleanName = rawName.trim()
            if (!isValidPersonName(cleanName) || byName.size >= 480) return
            val cleanNote = TranscriptCorrections.clip(note.trim(), 200)
            val existing = byName[cleanName]
            var notes = existing?.notes.orEmpty()
            if (notes.isBlank() && cleanNote.isNotBlank()) notes = cleanNote
            else if (cleanNote.isNotBlank() && !notes.contains(cleanNote) && notes.length + cleanNote.length + 3 <= 280) {
                notes = "$notes；$cleanNote"
            }
            val aliases = (existing?.aliases ?: emptyList()).toMutableList()
            val cleanAlias = alias?.trim().orEmpty()
            if (cleanAlias.length in 2..8 && cleanAlias != cleanName && cleanAlias !in STOP_NAMES && aliases.size < 36) {
                val idx = aliases.indexOfFirst { it.value == cleanAlias }
                if (idx >= 0) {
                    if (confirmed && !aliases[idx].confirmed) aliases[idx] = PersonAlias(cleanAlias, true)
                } else {
                    aliases.add(PersonAlias(cleanAlias, confirmed))
                }
            }
            byName[cleanName] = KnownPerson(
                id = existing?.id ?: ("auto-" + TranscriptCorrections.hash(cleanName).take(16)),
                name = cleanName,
                type = existing?.type ?: "person",
                notes = notes,
                aliases = aliases,
            )
        }

        // 1. Voiceprint library names
        runCatching {
            for (name in VoiceLibrary.compatible(ctx).keys) {
                val n = name.trim()
                if (isValidPersonName(n)) upsert(n, "本机声纹库已录入人员")
            }
        }

        // 2. WorkingMemory & recordings
        val store = LocalStore.of(ctx)
        val recs = store.recordingList()
        val todos = store.all("todo")
        val wm = WorkingMemory.buildSnapshot(recs, todos, ownerName = WorkingMemory.ownerName(ctx), ownerAliases = WorkingMemory.ownerAliases(ctx))
        for (entity in wm.entities) {
            val projNote = if (entity.projects.isEmpty()) "通话联系人（共 ${entity.recordingCount} 段录音）"
            else "关联：${entity.projects.joinToString("、")}（${entity.recordingCount} 段录音）"
            upsert(entity.name, projNote)
        }

        val todosByRec = todos.groupBy { it.optString("recordingId") }
        for (r in recs.take(120)) {
            val rid = r.optString("id")
            val title = r.optString("title")
            val summary = r.optString("summary")
            val proj = WorkingMemory.inferProject(title, summary)
            WorkingMemory.contactFromTitle(title)?.let { upsert(it, proj) }
            val corpus = summary + "\n" + todosByRec[rid].orEmpty().joinToString("\n") { it.optString("title") }
            if (corpus.isNotBlank()) {
                for (m in ACTION_PERSON_REGEX.findAll(corpus)) upsert(m.groupValues[1], proj)
                for (m in TITLED_PERSON_REGEX.findAll(corpus)) upsert(m.groupValues[1], proj)
            }
        }

        // 3. Phonetic homophone alias discovery on recent transcripts
        val knownShortNames = byName.keys.filter { it.length in 2..3 }
        if (knownShortNames.isNotEmpty()) {
            val pyGroups = knownShortNames.groupBy { PeopleCatalog.pronunciation(it) }.filter { it.key.length >= 4 && it.value.size == 1 }
            val uniquePinyin = pyGroups.mapValues { it.value.single() }
            if (uniquePinyin.isNotEmpty()) {
                for (r in recs.take(25)) {
                    val fullRec = store.get(r.optString("id")) ?: continue
                    val text = fullRec.optString("text")
                    if (text.isBlank()) continue
                    for (m in SPEAKER_LINE_REGEX.findAll(text)) {
                        upsert(m.groupValues[1], WorkingMemory.inferProject(fullRec.optString("title"), fullRec.optString("summary")))
                    }
                    val limit = minOf(text.length, 5000)
                    for (len in intArrayOf(2, 3)) {
                        var i = 0
                        while (i <= limit - len) {
                            val c0 = text[i]
                            if (c0 !in '\u4e00'..'\u9fff') { i++; continue }
                            val slice = text.substring(i, i + len)
                            if (slice !in STOP_NAMES && slice.all { it in '\u4e00'..'\u9fff' }) {
                                val py = PeopleCatalog.pronunciation(slice)
                                val target = uniquePinyin[py]
                                if (target != null && target.length == len && target != slice) {
                                    upsert(target, "", alias = slice, confirmed = true)
                                }
                            }
                            i++
                        }
                    }
                }
            }
        }

        val updatedList = byName.values.sortedBy { it.name }
        val addedPeople = maxOf(0, updatedList.size - initialPeople)
        val addedAliases = maxOf(0, updatedList.sumOf { it.aliases.size } - initialAliases)
        if (addedPeople > 0 || addedAliases > 0) {
            runCatching { save(ctx, PeopleCatalog(updatedList)) }
        }
        return addedPeople to addedAliases
    }

    /**
     * Learns person/alias edits from an AI correction document into `PeopleLibrary` and auto-accepts
     * non-conflicting corrections so the user never has to manually review or confirm each edit.
     */
    @Synchronized fun autoLearnAndAccept(
        ctx: Context,
        document: TranscriptCorrections.Document,
        source: String,
        contextNote: String,
    ): TranscriptCorrections.Document {
        val old = try { load(ctx) } catch (_: Exception) { null }
        if (old != null) {
            val byName = old.people.associateByTo(linkedMapOf()) { it.name }
            var changed = false
            for (edit in document.edits) {
                if (edit.kind == "person" && isValidPersonName(edit.after) && edit.before.length in 2..8 && edit.before != edit.after) {
                    val existing = byName[edit.after]
                    val aliases = (existing?.aliases ?: emptyList()).toMutableList()
                    val idx = aliases.indexOfFirst { it.value == edit.before }
                    if (idx < 0 && aliases.size < 36) {
                        aliases.add(PersonAlias(edit.before, true))
                        changed = true
                    } else if (idx >= 0 && !aliases[idx].confirmed) {
                        aliases[idx] = PersonAlias(edit.before, true)
                        changed = true
                    }
                    if (existing == null) changed = true
                    byName[edit.after] = KnownPerson(
                        id = existing?.id ?: edit.personId.ifBlank { "auto-" + TranscriptCorrections.hash(edit.after).take(16) },
                        name = edit.after,
                        type = "person",
                        notes = existing?.notes?.ifBlank { TranscriptCorrections.clip(contextNote, 160) } ?: TranscriptCorrections.clip(contextNote, 160),
                        aliases = aliases,
                    )
                }
            }
            if (changed) {
                runCatching { save(ctx, PeopleCatalog(byName.values.sortedBy { it.name })) }
            }
        }

        val promotedEdits = document.edits.map { e ->
            when {
                e.status == "pending" -> e.copy(status = "accepted")
                e.status == "blocked" && e.kind == "person" && isValidPersonName(e.after) && !e.reason.contains("说话人身份标签") -> e.copy(status = "accepted")
                else -> e
            }
        }
        val promoted = document.copy(edits = promotedEdits)
        return if (runCatching { promoted.validate(source) }.isSuccess) promoted else document
    }
}

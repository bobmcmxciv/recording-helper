package com.bob.recordinghelper.local

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import com.bob.recordinghelper.Prefs
import com.bob.recordinghelper.ScanLedger
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID

/** Durable local source of truth. Sync never owns or deletes the local transcript. */
class LocalStore private constructor(ctx: Context) : SQLiteOpenHelper(ctx,
    if (com.bob.recordinghelper.BuildConfig.ISOLATED_SELF_TEST) "selftest-local-v2.db" else "local-v2.db", null, 1) {
    private val appCtx = ctx.applicationContext
    private val ownerDevice = LocalSettings.device(ctx)
    private val externalDoneTodoIds = HashSet<String>()

    // Immutable list projections only. Every body write invalidates its entry under this store's lock.
    private val cards = HashMap<String, JSONObject>()
    private var index: List<JSONObject>? = null
    private var lookup: SavedLookup? = null

    private fun invalidateRecording(id: String) {
        cards.remove(id)
        index = null
        lookup = null
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE items(id TEXT PRIMARY KEY, kind TEXT NOT NULL, body TEXT NOT NULL, version INTEGER NOT NULL, rev INTEGER NOT NULL DEFAULT 0, dirty INTEGER NOT NULL DEFAULT 1)")
        db.execSQL("CREATE TABLE conflicts(id INTEGER PRIMARY KEY AUTOINCREMENT, item_id TEXT, body TEXT, created INTEGER)")
    }
    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) = Unit
    override fun onConfigure(db: SQLiteDatabase) { db.setForeignKeyConstraintsEnabled(true) }

    /** Live items only; tombstones (deleted=true) stay in the table so that sync can propagate them. */
    @Synchronized fun all(kind: String): List<JSONObject> = readableDatabase.rawQuery(
        "SELECT body FROM items WHERE kind=? ORDER BY rowid DESC", arrayOf(kind)).use { c ->
        buildList { while (c.moveToNext()) { val o = JSONObject(c.getString(0)); if (!o.optBoolean("deleted")) add(o) } }
    }

    @Synchronized fun hasRecordings(): Boolean = readableDatabase.rawQuery(
        "SELECT body FROM items WHERE kind='recording'", null).use { c ->
        while (c.moveToNext()) if (!JSONObject(c.getString(0)).optBoolean("deleted")) return@use true
        false
    }

    @Synchronized fun recordingList(): List<JSONObject> = recordingIndex().filterNot { it.optBoolean("deleted") }

    /** Search the complete original text, not the bounded list preview; works on API 26 SQLite. */
    @Synchronized fun searchRecordingIds(query: String): Set<String> = readableDatabase.rawQuery(
        "SELECT body FROM items WHERE kind='recording'", null).use { c ->
        buildSet {
            while (c.moveToNext()) {
                val recording = JSONObject(c.getString(0))
                if (!recording.optBoolean("deleted") && RecordingListItems.matches(recording, query)) {
                    add(recording.getString("id"))
                }
            }
        }
    }

    /** Read-only metadata, including tombstones. Never cache transcripts or analysis traces. */
    @Synchronized fun recordingIndex(): List<JSONObject> {
        index?.let { return it }
        val cold = cards.isEmpty()
        val columns = if (cold) "id,body" else "id"
        val result = readableDatabase.rawQuery("SELECT $columns FROM items WHERE kind='recording' ORDER BY rowid DESC", null).use { c ->
            buildList {
                while (c.moveToNext()) {
                    val id = c.getString(0)
                    add(cards.getOrPut(id) {
                        val body = if (cold) JSONObject(c.getString(1)) else requireNotNull(get(id))
                        RecordingListItems.project(body)
                    })
                }
            }
        }
        index = result
        return result
    }

    /** All items of [kind], including tombstoned (`deleted=true`) entries so deleted todos/recordings never resurrect. */
    @Synchronized fun allIncludingDeleted(kind: String): List<JSONObject> = readableDatabase.rawQuery(
        "SELECT body FROM items WHERE kind=? ORDER BY rowid DESC", arrayOf(kind)).use { c ->
        buildList { while (c.moveToNext()) add(JSONObject(c.getString(0))) }
    }

    @Synchronized fun get(id: String): JSONObject? = readableDatabase.rawQuery(
        "SELECT body FROM items WHERE id=?", arrayOf(id)).use { if (it.moveToFirst()) JSONObject(it.getString(0)) else null }

    @Synchronized fun recordingIds(): Set<String> = readableDatabase.rawQuery(
        "SELECT id FROM items WHERE kind='recording'", null).use { c ->
        HashSet<String>(c.count).apply { while (c.moveToNext()) add(c.getString(0)) }
    }

    @Synchronized fun savedLookup(primaryPath: String, currentOwner: String = ownerDevice): SavedLookup {
        lookup?.let { if (it.primaryPath == primaryPath && it.currentOwner == currentOwner) return it }
        return SavedLookup(recordingIndex(), primaryPath, currentOwner).also { lookup = it }
    }

    @Synchronized fun put(kind: String, body: JSONObject) {
        val id = body.getString("id")
        writableDatabase.execSQL("INSERT INTO items(id,kind,body,version) VALUES(?,?,?,1) ON CONFLICT(id) DO UPDATE SET body=excluded.body, version=version+1, dirty=1",
            arrayOf(id, kind, body.toString()))
        if (kind == "recording") invalidateRecording(id)
    }

    @Synchronized fun transcript(
        key: String,
        title: String,
        text: String,
        occurredAt: String?,
        sourceKey: String? = null,
        audioBytes: Long = 0L,
    ): String {
        val id = "rec-" + hash(key)
        val existingById = get(id)
        if (existingById != null) {
            if (!existingById.optBoolean("deleted")) {
                var dirty = false
                if (existingById.optString("text").isBlank() && text.isNotBlank()) {
                    existingById.put("text", text); dirty = true
                }
                if (!sourceKey.isNullOrBlank() && existingById.optString("sourceKey").isBlank()) {
                    existingById.put("sourceKey", sourceKey); dirty = true
                }
                if (audioBytes > 0L && existingById.optLong("audioBytes", 0L) <= 0L) {
                    existingById.put("audioBytes", audioBytes); dirty = true
                }
                if (dirty) {
                    put("recording", existingById)
                    StateMirror.saveStateAsync(appCtx)
                }
            }
            return id
        }
        // Check if the same recording already exists under a different ownerDevice UUID or path alias
        val matched = findExistingRecording(title, sourceKey, audioBytes)
        if (matched != null) {
            val matchedId = matched.getString("id")
            if (!matched.optBoolean("deleted")) {
                var dirty = false
                if (matched.optString("text").isBlank() && text.isNotBlank()) {
                    matched.put("text", text); dirty = true
                }
                if (!sourceKey.isNullOrBlank() && matched.optString("sourceKey").isBlank()) {
                    matched.put("sourceKey", sourceKey); dirty = true
                }
                if (audioBytes > 0L && matched.optLong("audioBytes", 0L) <= 0L) {
                    matched.put("audioBytes", audioBytes); dirty = true
                }
                if (dirty) {
                    put("recording", matched)
                    StateMirror.saveStateAsync(appCtx)
                }
            }
            return matchedId
        }
        val body = JSONObject()
            .put("id", id)
            .put("title", title)
            .put("text", text)
            .put("occurredAt", occurredAt ?: java.time.Instant.now().toString())
            .put("status", "pending")
            .put("ownerDevice", ownerDevice)
            .put("summary", "")
            .put("createdAt", System.currentTimeMillis())
        if (!sourceKey.isNullOrBlank()) body.put("sourceKey", sourceKey)
        if (audioBytes > 0L) body.put("audioBytes", audioBytes)
        put("recording", body)
        StateMirror.saveStateAsync(appCtx)
        return id
    }

    private fun findExistingRecording(title: String, sourceKey: String?, audioBytes: Long): JSONObject? {
        if (title.isBlank() && sourceKey.isNullOrBlank()) return null
        val allRecs = recordingIndex()
        if (!sourceKey.isNullOrBlank()) {
            allRecs.firstOrNull { it.optString("sourceKey") == sourceKey && (it.optBoolean("deleted") || it.optBoolean("hasText")) }
                ?.let { return get(it.getString("id")) }
        }
        if (title.isNotBlank() && audioBytes > 0L) {
            allRecs.firstOrNull {
                it.optString("title") == title && it.optLong("audioBytes", 0L) == audioBytes &&
                    (it.optBoolean("deleted") || it.optBoolean("hasText"))
            }?.let { return get(it.getString("id")) }
        }
        if (title.isNotBlank() && ScanLedger.hasRecordingTime(title)) {
            allRecs.firstOrNull {
                it.optString("title") == title && (it.optBoolean("deleted") || it.optBoolean("hasText"))
            }?.let { return get(it.getString("id")) }
        }
        return null
    }

    @Synchronized fun prepareRetranscribe(id: String) {
        get(id)?.let {
            it.put("text", "").put("polished", "").put("status", "pending").put("error", "").put("ownerDevice", ownerDevice)
            put("recording", it)
            CorrectionStore.remove(appCtx, id)
            StateMirror.saveStateAsync(appCtx)
        }
    }

    @Synchronized fun archivePendingBacklog(excludeIds: Set<String> = emptySet()): Int {
        val candidates = recordingIndex().filter {
            !it.optBoolean("deleted") && it.optBoolean("hasText") &&
                it.optString("status") in listOf("pending", "analyzing") &&
                it.getString("id") !in excludeIds
        }
        if (candidates.isEmpty()) return 0
        var count = 0
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (entry in candidates) {
                val r = get(entry.getString("id")) ?: continue
                if (r.optString("status") in listOf("pending", "analyzing") && r.optString("text").isNotBlank()) {
                    r.put("status", "ready").put("error", "")
                    if (r.optString("summary").isBlank()) {
                        r.put("summary", "（已保留转写原文，点击「一键重写」可随时生成纪要与待办）")
                    }
                    put("recording", r)
                    count++
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        if (count > 0) StateMirror.saveStateAsync(appCtx)
        return count
    }

    @Synchronized fun status(id: String, status: String, error: String = "") {
        get(id)?.let {
            if (status == "pending") it.put("ownerDevice", ownerDevice)
            put("recording", it.put("status", status).put("error", error))
        }
    }

    /** Reset any orphaned 'analyzing' status left behind by a killed or cancelled worker back to 'pending'. */
    @Synchronized fun recoverAnalyzing(excludeId: String? = null) {
        for (entry in recordingIndex()) {
            if (entry.optBoolean("deleted")) continue
            val r = if (entry.optString("status") == "analyzing") get(entry.getString("id")) ?: continue else continue
            val id = r.optString("id")
            val owner = r.optString("ownerDevice")
            if (id != excludeId && r.optString("status") == "analyzing" && (owner.isBlank() || owner == ownerDevice)) {
                put("recording", r.put("status", "pending").put("error", "").put("ownerDevice", ownerDevice))
            }
        }
    }

    /** Re-queues recordings that only have rule-based quick extraction so a newly available LLM can deeply analyze them. */
    @Synchronized fun requeueQuickExtracted(): Int {
        var count = 0
        for (entry in recordingIndex()) {
            if (entry.optBoolean("deleted") || !entry.optBoolean("quickExtracted") || entry.optString("status") != "ready") continue
            val r = get(entry.getString("id")) ?: continue
            if (r.optBoolean("quickExtracted") && r.optString("status") == "ready") {
                put("recording", r.put("status", "pending").put("error", "").put("ownerDevice", ownerDevice))
                count++
            }
        }
        return count
    }

    @Synchronized fun saveCorrection(
        id: String,
        source: String,
        document: TranscriptCorrections.Document,
        expectedRevision: String,
        expectedPolished: String? = null,
        canCommit: () -> Boolean = { true },
    ) {
        val record = get(id) ?: error("录音已删除")
        require(!record.optBoolean("deleted") && record.getString("text") == source) { "原文已改变，校对未保存" }
        require(expectedPolished == null || record.optString("polished").ifBlank { source } == expectedPolished) {
            "另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对"
        }
        if (!canCommit()) throw InterruptedException("校对已取消")
        CorrectionStore.save(appCtx, id, source, document, expectedRevision)
        put("recording", record.put("polished", document.rendered(source)))
        StateMirror.saveStateAsync(appCtx)
    }

    @Synchronized fun analyzed(
        id: String,
        polished: String,
        result: JSONObject,
        expectedCorrectionRevision: String,
        expectedSourceHash: String,
        canCommit: () -> Boolean = { true },
    ) {
        val rec = get(id) ?: return
        val raw = rec.getString("text")
        require(!rec.optBoolean("deleted") && TranscriptCorrections.hash(raw) == expectedSourceHash) {
            "原始转写已改变，本次纪要未覆盖；请重新整理"
        }
        require(CorrectionStore.revision(appCtx, id) == expectedCorrectionRevision) {
            "校对决定已改变，本次纪要未覆盖；请重新整理"
        }
        require(rec.optString("polished").ifBlank { raw } == polished) {
            "另一设备已更新校对稿，本次纪要未覆盖；请重新整理"
        }
        if (!canCommit()) throw InterruptedException("分析已取消")
        val allTodos = allIncludingDeleted("todo")
        val existingForRecByNorm = HashMap<String, JSONObject>()
        for (td in allTodos) {
            val norm = normalizeTodoTitle(td.optString("title"))
            if (norm.isEmpty()) continue
            val tdRecId = td.optString("recordingId")
            if (tdRecId == id) existingForRecByNorm.putIfAbsent(norm, td)
        }
        val db = writableDatabase
        db.beginTransaction()
        try {
            rec.put("polished", polished)
                .put("summary", result.getString("summary"))
                .put("status", "ready")
                .put("error", "")
                .put("analyzedAt", System.currentTimeMillis())
                .put("quickExtracted", result.optBoolean("quickExtracted", false))
            if (result.has("analysisTrace")) rec.put("analysisTrace", result.getString("analysisTrace"))
            if (result.has("analysisModel")) rec.put("analysisModel", result.getString("analysisModel"))
            if (result.has("analysisStats")) rec.put("analysisStats", result.getString("analysisStats"))
            put("recording", rec)
            val keepTids = HashSet<String>()
            val todos = result.getJSONArray("todos")
            for (i in 0 until todos.length()) {
                val t = todos.getJSONObject(i)
                val rawTitle = t.optString("title").trim()
                if (rawTitle.isEmpty()) continue
                val norm = normalizeTodoTitle(rawTitle)
                val tid = "todo-" + hash("$id|$rawTitle")
                val isPreDone = tid in externalDoneTodoIds
                val existing = get(tid) ?: existingForRecByNorm[norm]
                if (existing != null) {
                    val existingId = existing.getString("id")
                    keepTids.add(existingId)
                    if (existing.optBoolean("deleted")) {
                        // Never resurrect a todo the user already deleted/dismissed.
                        continue
                    } else if (isPreDone && !existing.optBoolean("done")) {
                        put("todo", existing.put("done", true).put("reviewed", true))
                    } else if (existing.optBoolean("done") || existing.optBoolean("reviewed")) {
                        // Already processed by user: skip without overwriting status.
                        continue
                    } else {
                        put("todo", existing
                            .put("due", t.optString("due"))
                            .put("category", t.optString("category"))
                            .put("evidence", t.optString("evidence")))
                    }
                } else {
                    keepTids.add(tid)
                    put("todo", JSONObject(t.toString()).put("id", tid).put("recordingId", id)
                        .put("done", isPreDone).put("reviewed", isPreDone).put("deleted", false)
                        .put("createdAt", System.currentTimeMillis()))
                }
            }
            for (old in todosFor(id)) {
                val oldId = old.optString("id")
                if (oldId !in keepTids && !old.optBoolean("reviewed") && !old.optBoolean("done")) {
                    put("todo", old.put("deleted", true))
                }
            }
            db.setTransactionSuccessful()
        } finally { db.endTransaction() }
        StateMirror.saveStateAsync(appCtx)
    }

    @Synchronized fun applyDoneTodoIds(doneIds: Set<String>): Int {
        if (doneIds.isEmpty()) return 0
        externalDoneTodoIds.addAll(doneIds)
        var updated = 0
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (id in doneIds) {
                val existing = get(id) ?: continue
                if (!existing.optBoolean("done") || !existing.optBoolean("reviewed")) {
                    put("todo", existing.put("done", true).put("reviewed", true))
                    updated++
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        if (updated > 0) StateMirror.saveStateAsync(appCtx)
        return updated
    }

    data class ImportSummary(val recordingsImported: Int, val todosImported: Int, val todosSkippedOrDone: Int)

    @Synchronized fun importBackup(rawJson: String, triggerMirror: Boolean = true): ImportSummary {
        val root = JSONObject(rawJson.trim())
        return importRows(root.rows("recordings"), root.rows("todos"), triggerMirror)
    }

    @Synchronized fun restoreMirror(file: java.io.File): ImportSummary =
        importRows(file.mirrorRows("recordings"), file.mirrorRows("todos"), false)

    private fun importRows(recordings: Sequence<JSONObject>, todos: Sequence<JSONObject>, triggerMirror: Boolean): ImportSummary {
        val db = writableDatabase
        val merged: MergeResult
        var written = 0
        val existing = recordingIndex()
        db.beginTransaction()
        try {
            merged = mergeRows(existing, allIncludingDeleted("todo"), recordings, todos, ownerDevice,
                externalDoneTodoIds, loadExisting = { get(it) }, saveRecording = {
                    put("recording", it)
                    written++
                })
            for (todo in merged.todosToWrite) {
                put("todo", todo)
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        if (triggerMirror && (written > 0 || merged.todosToWrite.isNotEmpty())) {
            StateMirror.saveStateAsync(appCtx)
        }
        return ImportSummary(
            recordingsImported = written,
            todosImported = merged.todosToWrite.size,
            todosSkippedOrDone = merged.todosSkippedOrDone,
        )
    }

    @Synchronized fun toggle(id: String) {
        get(id)?.let {
            put("todo", it.put("done", !it.optBoolean("done")).put("reviewed", true))
            StateMirror.saveStateAsync(appCtx)
        }
    }
    @Synchronized fun setDone(id: String, done: Boolean) {
        get(id)?.let {
            put("todo", it.put("done", done).put("reviewed", true))
            StateMirror.saveStateAsync(appCtx)
        }
    }
    @Synchronized fun review(id: String) {
        get(id)?.let {
            if (!it.optBoolean("reviewed")) {
                put("todo", it.put("reviewed", true))
                StateMirror.saveStateAsync(appCtx)
            }
        }
    }
    @Synchronized fun setCategory(id: String, category: String) {
        get(id)?.let {
            put("todo", it.put("category", LocalAnalysis.category(category)).put("reviewed", true))
            StateMirror.saveStateAsync(appCtx)
        }
    }
    @Synchronized fun setDue(id: String, due: String) {
        get(id)?.let {
            put("todo", it.put("due", due.trim()).put("reviewed", true))
            StateMirror.saveStateAsync(appCtx)
        }
    }
    @Synchronized fun updateTodo(id: String, title: String, due: String) {
        get(id)?.let {
            put("todo", it.put("title", title.trim()).put("due", due.trim()).put("reviewed", true))
            StateMirror.saveStateAsync(appCtx)
        }
    }
    fun addTodo(title: String, due: String = ""): String {
        val id = "todo-" + UUID.randomUUID()
        put("todo", JSONObject().put("id", id).put("title", title.trim()).put("due", due.trim())
            .put("done", false).put("reviewed", true).put("createdAt", System.currentTimeMillis()))
        StateMirror.saveStateAsync(appCtx)
        return id
    }
    @Synchronized fun todosFor(recordingId: String): List<JSONObject> = all("todo").filter { it.optString("recordingId") == recordingId }

    /** Tombstone instead of a row delete, so that every synced device learns about it. */
    @Synchronized fun delete(id: String) {
        val item = get(id) ?: return
        val kind = if (id.startsWith("rec-")) "recording" else "todo"
        val sourceKey = item.optString("sourceKey")
        val db = writableDatabase
        db.beginTransaction()
        try {
            put(kind, item.put("deleted", true))
            if (kind == "recording") {
                todosFor(id).forEach { put("todo", it.put("deleted", true)) }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        if (kind == "recording") {
            CorrectionStore.remove(appCtx, id)
            LocalImport.ownedAudio(appCtx, sourceKey)?.delete()
        }
        StateMirror.saveStateAsync(appCtx)
    }

    @Synchronized fun configureSync(baseUrl: String, token: String) {
        val normalizedBase = baseUrl.trim().trimEnd('/')
        val normalizedToken = token.trim()
        val changed = normalizedBase != Prefs.baseUrl(appCtx) || normalizedToken != Prefs.token(appCtx)
        if (changed) {
            resetSync()
            check(LocalSettings.prefs(appCtx).edit().putLong("cursor", 0L).commit()) { "无法重置同步游标" }
        }
        Prefs.save(appCtx, normalizedBase, normalizedToken, Prefs.autoScan(appCtx), Prefs.scanDirs(appCtx).joinToString("\n"), Prefs.scanDays(appCtx).toString())
        check(LocalSettings.prefs(appCtx).edit().putBoolean("sync", true).commit()) { "无法保存同步开关" }
    }

    @Synchronized fun disableSync() {
        check(LocalSettings.prefs(appCtx).edit().putBoolean("sync", false).commit()) { "无法保存同步开关" }
    }

    private fun verifySyncStamp(expectedStamp: String) {
        check(LocalSettings.sync(appCtx)) { "同步已关闭" }
        check(expectedStamp.isNotBlank() && LocalSettings.syncStamp(appCtx) == expectedStamp) { "同步连接已变更" }
    }

    @Synchronized fun pending(): List<JSONObject> = readableDatabase.rawQuery(
        "SELECT id,kind,body,version,rev FROM items WHERE dirty=1 LIMIT 50", null).use { c -> buildList {
        while (c.moveToNext()) add(JSONObject().put("id", c.getString(0)).put("kind", c.getString(1))
            .put("body", SyncPayload.body(c.getString(1), JSONObject(c.getString(2)))).put("localVersion", c.getLong(3)).put("baseRev", c.getLong(4)))
    } }

    @Synchronized fun receive(item: JSONObject, sentVersion: Long? = null, conflict: Boolean = false, expectedStamp: String? = null) {
        if (expectedStamp != null) verifySyncStamp(expectedStamp)
        val db = writableDatabase
        db.beginTransaction()
        try {
            receiveInTransaction(db, item, sentVersion, conflict)
            db.setTransactionSuccessful()
        } finally { db.endTransaction() }
    }

    @Synchronized fun receiveAck(accepted: JSONArray, expectedStamp: String) {
        verifySyncStamp(expectedStamp)
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (i in 0 until accepted.length()) {
                val result = accepted.getJSONObject(i)
                receiveInTransaction(db, result.getJSONObject("item"), result.getLong("localVersion"), result.optBoolean("conflict"))
            }
            db.setTransactionSuccessful()
        } finally { db.endTransaction() }
    }

    @Synchronized fun receivePage(items: JSONArray, nextCursor: Long, expectedStamp: String) {
        verifySyncStamp(expectedStamp)
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (i in 0 until items.length()) {
                receiveInTransaction(db, items.getJSONObject(i), null, false)
            }
            db.setTransactionSuccessful()
        } finally { db.endTransaction() }
        check(LocalSettings.prefs(appCtx).edit().putLong("cursor", nextCursor).commit()) { "无法保存同步游标" }
    }

    private fun receiveInTransaction(db: SQLiteDatabase, item: JSONObject, sentVersion: Long?, conflict: Boolean) {
        val id = item.getString("id")
        val kind = item.getString("kind")
        var version = 0L; var dirty = false; var oldRev = 0L
        db.rawQuery("SELECT version,dirty,rev FROM items WHERE id=?", arrayOf(id)).use {
            if (it.moveToFirst()) { version = it.getLong(0); dirty = it.getInt(1) == 1; oldRev = it.getLong(2) }
        }
        val rev = item.getLong("rev")
        if (rev < oldRev) return
        // Edits made during a network request must not be overwritten by its acknowledgement.
        if (dirty && (sentVersion == null || version != sentVersion)) {
            db.execSQL("UPDATE items SET rev=? WHERE id=?", arrayOf(rev, id))
        } else {
            if (conflict) get(id)?.let { old -> db.insert("conflicts", null, ContentValues().apply {
                put("item_id", id); put("body", old.toString()); put("created", System.currentTimeMillis())
            }) }
            val merged = SyncPayload.received(kind, item.getJSONObject("body"), get(id))
            val parentDeleted = kind == "todo" && merged.optString("recordingId").takeIf { it.isNotBlank() }
                ?.let { get(it)?.optBoolean("deleted") } == true
            if (parentDeleted) merged.put("deleted", true)
            db.insertWithOnConflict("items", null, ContentValues().apply {
                put("id", id); put("kind", kind)
                put("body", merged.toString())
                put("version", version + 1); put("rev", rev); put("dirty", if (parentDeleted) 1 else 0)
            }, SQLiteDatabase.CONFLICT_REPLACE)
            if (kind == "recording") invalidateRecording(id)
            if (kind == "recording" && merged.optBoolean("deleted")) {
                todosFor(id).forEach { put("todo", it.put("deleted", true)) }
            }
        }
    }
    /** Stream the backup so automatic mirroring never materializes the whole library twice. */
    @Synchronized fun writeExport(out: java.io.Writer) {
        out.write("{\"schema\":2")
        for ((kind, name) in listOf("recording" to "recordings", "todo" to "todos")) {
            out.write(",\"$name\":[")
            var separator = ""
            readableDatabase.rawQuery("SELECT body,id FROM items WHERE kind=? ORDER BY rowid DESC", arrayOf(kind)).use { c ->
                while (c.moveToNext()) {
                    val body = c.getString(0)
                    val deleted = if (kind == "recording" && index != null) cards[c.getString(1)]?.optBoolean("deleted") else null
                    if (deleted ?: JSONObject(body).optBoolean("deleted")) continue
                    out.write(separator)
                    out.write(body)
                    separator = ","
                }
            }
            out.write("]")
        }
        out.write(",\"conflicts\":[")
        var separator = ""
        readableDatabase.rawQuery("SELECT item_id,body,created FROM conflicts ORDER BY id", null).use { c ->
            while (c.moveToNext()) {
                out.write(separator)
                out.write(JSONObject().put("id", c.getString(0)).put("body", JSONObject(c.getString(1)))
                    .put("createdAt", c.getLong(2)).toString())
                separator = ","
            }
        }
        out.write("]}")
    }

    @Synchronized fun resetSync() { writableDatabase.execSQL("UPDATE items SET rev=0, dirty=1, version=version+1") }

    /**
     * Device-UUID-independent index of already-transcribed recordings so switching APKs, restoring backups,
     * changing storage paths (`/sdcard/` vs `/storage/emulated/0/` vs SAF), or changing device UUIDs never
     * triggers duplicate re-transcription.
     */
    class SavedLookup(
        recordings: List<JSONObject>,
        internal val primaryPath: String,
        internal val currentOwner: String,
    ) {
        private val byId = HashMap<String, JSONObject>(recordings.size * 2)
        private val byAlias = HashMap<String, JSONObject>(recordings.size * 4)
        private val byTitleBytes = HashMap<String, JSONObject>(recordings.size * 2)
        private val byTitle = HashMap<String, JSONObject>(recordings.size * 2)

        init {
            for (r in recordings) {
                val hasContent = r.optBoolean("deleted") || r.optBoolean("hasText", r.optString("text").isNotBlank()) || r.optString("status") in listOf("ready", "silent")
                if (!hasContent) continue
                val id = r.optString("id")
                if (id.isNotBlank()) byId.putIfAbsent(id, r)
                val title = r.optString("title")
                val bytes = r.optLong("audioBytes", 0L)
                if (title.isNotBlank() && bytes > 0L) {
                    byTitleBytes.putIfAbsent("$title|$bytes", r)
                }
                if (title.isNotBlank() && (ScanLedger.hasRecordingTime(title) || title.contains('.') || title.length >= 8)) {
                    byTitle.putIfAbsent(title, r)
                }
                val sk = r.optString("sourceKey")
                if (sk.isNotBlank()) {
                    byAlias.putIfAbsent(sk, r)
                    val ps = ScanLedger.pathSizeOf(sk)
                    if (ps != null) {
                        val path = ps.substringBeforeLast('|')
                        val b = ps.substringAfterLast('|').toLongOrNull() ?: bytes
                        val mtime = sk.substringAfterLast('|').toLongOrNull() ?: 0L
                        if (b > 0L) {
                            for (a in RecordingSources.allAliases(path, b, mtime, primaryPath)) {
                                byAlias.putIfAbsent(a, r)
                            }
                            val name = path.substringAfterLast('/')
                            if (name.isNotBlank()) byTitleBytes.putIfAbsent("$name|$b", r)
                        }
                    }
                }
            }
        }

        fun find(item: RecordingSource): JSONObject? {
            val path = item.key.removeSuffix("|${item.bytes}|${item.modified}")
            val aliases = RecordingSources.allAliases(path, item.bytes, item.modified, primaryPath)
            for (a in aliases) {
                byId["rec-" + hash("$currentOwner:$a")]?.let { return it }
                byAlias[a]?.let { return it }
            }
            if (item.title.isNotBlank() && item.bytes > 0L) {
                byTitleBytes["${item.title}|${item.bytes}"]?.let { return it }
            }
            if (item.title.isNotBlank() && (ScanLedger.hasRecordingTime(item.title) || item.title.contains('.') || item.title.length >= 8)) {
                byTitle[item.title]?.takeIf {
                    val savedBytes = it.optLong("audioBytes", 0L)
                    savedBytes <= 0L || item.bytes <= 0L || savedBytes == item.bytes
                }?.let { return it }
            }
            return null
        }
    }

    data class MergeResult(
        val recordingsToWrite: List<JSONObject>,
        val todosToWrite: List<JSONObject>,
        val todosSkippedOrDone: Int,
    )

    companion object {
        @Volatile private var instance: LocalStore? = null
        fun of(ctx: Context): LocalStore = instance ?: synchronized(this) {
            instance ?: LocalStore(ctx.applicationContext).also { instance = it }
        }
        fun hash(value: String): String {
            val bytes = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
            val hex = "0123456789abcdef"
            return buildString(bytes.size * 2) {
                for (b in bytes) {
                    append(hex[(b.toInt() ushr 4) and 15])
                    append(hex[b.toInt() and 15])
                }
            }
        }

        fun normalizeTodoTitle(raw: String): String =
            raw.trim().lowercase().replace(Regex("[\\s\\p{Punct}，。！？、；：“”‘’（）()【】\\[\\]《》·—\\-]+"), "")

        private fun statusRank(status: String): Int = when (status) {
            "ready" -> 4
            "silent" -> 3
            "analyzing" -> 2
            "pending" -> 1
            else -> 0
        }

        /** Pure JVM-testable backup & cross-version state merger. */
        fun mergeBackupObjects(
            existingRecordings: List<JSONObject>,
            existingTodos: List<JSONObject>,
            rawJson: String,
            defaultOwner: String,
            doneTodoIds: Set<String> = emptySet(),
        ): MergeResult {
            val root = JSONObject(rawJson.trim())
            return mergeRows(existingRecordings, existingTodos, root.rows("recordings"), root.rows("todos"), defaultOwner, doneTodoIds)
        }

        private fun JSONObject.rows(key: String): Sequence<JSONObject> {
            val rows = optJSONArray(key) ?: return emptySequence()
            return (0 until rows.length()).asSequence().mapNotNull { rows.optJSONObject(it) }
        }

        private fun mergeRows(
            existingRecordings: List<JSONObject>, existingTodos: List<JSONObject>,
            recordings: Sequence<JSONObject>, todos: Sequence<JSONObject>, defaultOwner: String, doneTodoIds: Set<String>,
            loadExisting: ((String) -> JSONObject?)? = null, saveRecording: ((JSONObject) -> Unit)? = null,
        ): MergeResult {
            val recById = HashMap<String, JSONObject>()
            val recByTitle = HashMap<String, JSONObject>()
            for (r in existingRecordings) {
                val id = r.optString("id")
                if (id.isNotBlank()) recById[id] = r
                val title = r.optString("title")
                if (title.isNotBlank()) recByTitle.putIfAbsent(title, r)
            }

            val recordingsToWrite = ArrayList<JSONObject>()
            val idRemap = HashMap<String, String>()
            fun save(record: JSONObject): JSONObject {
                if (saveRecording == null) {
                    recordingsToWrite.add(record)
                    return record
                }
                saveRecording(record)
                return RecordingListItems.index(record)
            }
            for (raw in recordings) {
                val title = raw.optString("title").ifBlank {
                    raw.optString("original_name").ifBlank { raw.optString("filename") }
                }.trim()
                val text = raw.optString("text").ifBlank {
                    raw.optString("transcript").ifBlank { raw.optString("raw_text") }
                }.trim()
                val summary = raw.optString("summary").ifBlank { raw.optString("report_md") }.trim()
                val polished = raw.optString("polished").trim()
                val rawId = raw.optString("id").trim()
                val incomingId = if (rawId.startsWith("rec-")) rawId else "rec-" + hash(rawId.ifBlank { "$title|$text" })
                val rawStatus = raw.optString("status", if (summary.isNotBlank()) "ready" else "pending")
                val incomingStatus = when (rawStatus) {
                    "done", "ready" -> if (summary.isNotBlank()) "ready" else "pending"
                    "silent" -> "silent"
                    else -> "pending"
                }

                val existing = recById[incomingId] ?: (if (title.isNotBlank()) recByTitle[title] else null)
                if (existing != null) {
                    val canonId = existing.getString("id")
                    if (rawId.isNotBlank()) idRemap[rawId] = canonId
                    idRemap[incomingId] = canonId
                    if (existing.optBoolean("deleted")) continue
                    val original = loadExisting?.invoke(canonId) ?: existing
                    val copy = if (loadExisting == null) JSONObject(original.toString()) else original
                    var changed = false
                    if (copy.optString("text").isBlank() && text.isNotBlank()) {
                        copy.put("text", text); changed = true
                    }
                    if (copy.optString("polished").isBlank() && polished.isNotBlank()) {
                        copy.put("polished", polished); changed = true
                    }
                    if (copy.optString("summary").isBlank() && summary.isNotBlank()) {
                        copy.put("summary", summary); changed = true
                    }
                    if (statusRank(incomingStatus) > statusRank(copy.optString("status"))) {
                        copy.put("status", incomingStatus); changed = true
                    }
                    if (raw.optString("sourceKey").isNotBlank() && copy.optString("sourceKey").isBlank()) {
                        copy.put("sourceKey", raw.optString("sourceKey")); changed = true
                    }
                    if (raw.optLong("audioBytes", 0L) > 0L && copy.optLong("audioBytes", 0L) <= 0L) {
                        copy.put("audioBytes", raw.optLong("audioBytes")); changed = true
                    }
                    if (changed) {
                        val saved = save(copy)
                        recById[canonId] = saved
                        if (title.isNotBlank()) recByTitle[title] = saved
                    }
                } else if (text.isNotBlank() || summary.isNotBlank() || raw.optBoolean("deleted")) {
                    val created = JSONObject(raw.toString())
                        .put("id", incomingId)
                        .put("title", title.ifBlank { "录音记录" })
                        .put("text", text)
                        .put("summary", summary)
                        .put("polished", polished)
                        .put("status", incomingStatus)
                        .put("ownerDevice", raw.optString("ownerDevice").ifBlank { defaultOwner })
                        .put("occurredAt", raw.optString("occurredAt").ifBlank {
                            raw.optString("recorded_at").ifBlank { java.time.Instant.now().toString() }
                        })
                        .put("createdAt", raw.optLong("createdAt", System.currentTimeMillis()))
                    val saved = save(created)
                    recById[incomingId] = saved
                    if (title.isNotBlank()) recByTitle.putIfAbsent(title, saved)
                    if (rawId.isNotBlank()) idRemap[rawId] = incomingId
                }
            }

            val todoById = HashMap<String, JSONObject>()
            val todoByRecAndNorm = HashMap<String, JSONObject>()
            val processedNorms = HashSet<String>()
            for (t in existingTodos) {
                val id = t.optString("id")
                if (id.isNotBlank()) todoById[id] = t
                val norm = normalizeTodoTitle(t.optString("title"))
                val recId = t.optString("recordingId")
                if (norm.isNotEmpty()) {
                    todoByRecAndNorm.putIfAbsent("$recId|$norm", t)
                    if (t.optBoolean("done") || t.optBoolean("reviewed") || t.optBoolean("deleted")) {
                        processedNorms.add("$recId|$norm")
                    }
                }
            }

            val todosToWrite = ArrayList<JSONObject>()
            var skippedOrDone = 0
            for (raw in todos) {
                val title = raw.optString("title").ifBlank { raw.optString("content") }.trim()
                if (title.isEmpty()) continue
                val norm = normalizeTodoTitle(title)
                val rawRecId = raw.optString("recordingId").ifBlank { raw.optString("recording_id") }
                val recId = idRemap[rawRecId] ?: rawRecId
                val rawId = raw.optString("id").trim()
                val tid = if (rawId.startsWith("todo-")) rawId else "todo-" + hash("$recId|$title")
                val v1Status = raw.optString("status")
                val inDone = raw.optBoolean("done") || v1Status == "done" || tid in doneTodoIds || rawId in doneTodoIds
                val inDeleted = raw.optBoolean("deleted") || v1Status in listOf("rejected", "dropped")
                val inReviewed = raw.optBoolean("reviewed") || inDone || inDeleted

                val existing = todoById[tid] ?: todoByRecAndNorm["$recId|$norm"]
                if (existing != null) {
                    val exDone = existing.optBoolean("done")
                    val exDeleted = existing.optBoolean("deleted")
                    val exReviewed = existing.optBoolean("reviewed")
                    val mergedDone = exDone || inDone
                    val mergedDeleted = exDeleted || inDeleted
                    val mergedReviewed = exReviewed || inReviewed
                    if (mergedDone || mergedDeleted || mergedReviewed) skippedOrDone++
                    if (mergedDone != exDone || mergedDeleted != exDeleted || mergedReviewed != exReviewed) {
                        val updated = JSONObject(existing.toString())
                            .put("done", mergedDone)
                            .put("deleted", mergedDeleted)
                            .put("reviewed", mergedReviewed)
                        todosToWrite.add(updated)
                        todoById[updated.getString("id")] = updated
                    }
                } else {
                    if (!inDone && !inDeleted && "$recId|$norm" in processedNorms) {
                        skippedOrDone++
                        continue
                    }
                    if (inDone || inDeleted || inReviewed) {
                        skippedOrDone++
                        if (norm.isNotEmpty()) processedNorms.add("$recId|$norm")
                    }
                    val created = JSONObject(raw.toString())
                        .put("id", tid)
                        .put("recordingId", recId)
                        .put("title", title)
                        .put("due", raw.optString("due").ifBlank { raw.optString("deadline") })
                        .put("category", LocalAnalysis.category(raw.optString("category")))
                        .put("done", inDone)
                        .put("reviewed", inReviewed)
                        .put("deleted", inDeleted)
                        .put("createdAt", raw.optLong("createdAt", System.currentTimeMillis()))
                    todosToWrite.add(created)
                    todoById[tid] = created
                    if (norm.isNotEmpty()) todoByRecAndNorm["$recId|$norm"] = created
                }
            }
            return MergeResult(recordingsToWrite, todosToWrite, skippedOrDone)
        }
    }
}

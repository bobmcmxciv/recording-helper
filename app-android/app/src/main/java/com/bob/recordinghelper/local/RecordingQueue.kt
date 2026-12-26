package com.bob.recordinghelper.local

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.os.Environment
import com.bob.recordinghelper.Prefs
import org.json.JSONObject
import java.io.File

/** Only references and metadata are queued; never copy the entire historical audio library. */
class RecordingQueue internal constructor(ctx: Context, name: String =
    if (com.bob.recordinghelper.BuildConfig.ISOLATED_SELF_TEST) "selftest-recording-queue.db" else "recording-queue.db") : SQLiteOpenHelper(ctx, name, null, 1) {
    data class Entry(
        val key: String,
        val source: String,
        val title: String,
        val bytes: Long,
        val modified: Long,
        val automatic: Boolean,
        val state: String,
        val attempts: Int,
        val error: String,
    )

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE queue(key TEXT PRIMARY KEY, source TEXT NOT NULL, title TEXT NOT NULL, bytes INTEGER, modified INTEGER, automatic INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'queued', attempts INTEGER NOT NULL DEFAULT 0, error TEXT NOT NULL DEFAULT '')")
        db.execSQL("CREATE INDEX queue_state ON queue(state, modified)")
    }
    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) = Unit
    @Synchronized fun add(item: RecordingSource, automatic: Boolean = true): Boolean {
        val inserted = writableDatabase.insertWithOnConflict("queue", null, ContentValues().apply {
        put("key", item.key); put("source", item.source); put("title", item.title); put("bytes", item.bytes)
        put("modified", item.modified); put("automatic", if (automatic) 1 else 0)
        }, SQLiteDatabase.CONFLICT_IGNORE) != -1L
        // Re-authorization can change the tree URI without changing the recording identity.
        if (!inserted) writableDatabase.execSQL(
            "UPDATE queue SET source=?,title=?,state=CASE WHEN state='error' AND source!=? THEN 'queued' ELSE state END,error=CASE WHEN state='error' AND source!=? THEN '' ELSE error END WHERE key=?",
            arrayOf(item.source, item.title, item.source, item.source, item.key))
        return inserted
    }
    private fun nextCursor(allowAutomatic: Boolean) = readableDatabase.rawQuery(
        "SELECT source,key,title,bytes,modified,automatic FROM queue WHERE state='queued'" +
            (if (allowAutomatic) "" else " AND automatic=0") + " ORDER BY automatic ASC, modified DESC LIMIT 1", null)
    @Synchronized fun next(allowAutomatic: Boolean): RecordingSource? = nextCursor(allowAutomatic).use { c ->
        if (c.moveToFirst()) RecordingSource(c.getString(0), c.getString(1), c.getString(2), c.getLong(3), c.getLong(4)) else null
    }
    @Synchronized fun addAll(items: List<RecordingSource>): Int {
        val db = writableDatabase; var added = 0
        db.beginTransaction()
        try { items.forEach { if (add(it)) added++ }; db.setTransactionSuccessful() }
        finally { db.endTransaction() }
        return added
    }
    data class Claim(val recording: RecordingSource, val automatic: Boolean)
    @Synchronized fun claim(allowAutomatic: Boolean): Claim? = nextCursor(allowAutomatic).use { c ->
        if (c.moveToFirst()) Claim(RecordingSource(c.getString(0), c.getString(1), c.getString(2), c.getLong(3), c.getLong(4)), c.getInt(5) != 0) else null
    }?.also { state(it.recording.key, "processing") }
    @Synchronized fun recover() { writableDatabase.execSQL("UPDATE queue SET state='queued' WHERE state='processing'") }
    @Synchronized fun state(key: String, state: String, error: String = "") {
        writableDatabase.execSQL("UPDATE queue SET state=?,error=? WHERE key=?", arrayOf(state, error, key))
    }
    @Synchronized fun failure(key: String, error: String) {
        writableDatabase.execSQL("UPDATE queue SET state='error',attempts=attempts+1,error=? WHERE key=?", arrayOf(error, key))
    }
    @Synchronized fun retryErrors() { writableDatabase.execSQL("UPDATE queue SET state='queued',error='' WHERE state='error'") }
    @Synchronized fun retryUnavailable() { writableDatabase.execSQL("UPDATE queue SET state='queued',error='' WHERE state='error' AND error LIKE '%(UNAVAILABLE)%'") }
    @Synchronized fun status(key: String): String? = readableDatabase.rawQuery("SELECT state FROM queue WHERE key=?", arrayOf(key)).use {
        if (it.moveToFirst()) it.getString(0) else null
    }
    @Synchronized fun counts(): JSONObject = JSONObject().also { out ->
        readableDatabase.rawQuery("SELECT state,COUNT(*) FROM queue GROUP BY state", null).use {
            while (it.moveToNext()) out.put(it.getString(0), it.getInt(1))
        }
    }
    @Synchronized fun pending(): Int = readableDatabase.rawQuery("SELECT COUNT(*) FROM queue WHERE state IN ('queued','processing')", null).use {
        it.moveToFirst(); it.getInt(0)
    }

    /** Returns detailed entries in the transcription queue ordered by active processing first, then priority/modified, then errors. */
    @Synchronized fun listEntries(states: Set<String> = setOf("processing", "queued", "error"), limit: Int = 60): List<Entry> {
        if (states.isEmpty()) return emptyList()
        val placeholders = states.joinToString(",") { "?" }
        val sql = "SELECT key,source,title,bytes,modified,automatic,state,attempts,error FROM queue WHERE state IN ($placeholders) " +
            "ORDER BY CASE state WHEN 'processing' THEN 0 WHEN 'queued' THEN 1 WHEN 'error' THEN 2 ELSE 3 END, automatic ASC, modified DESC LIMIT ?"
        val args = (states.toList() + limit.toString()).toTypedArray()
        return readableDatabase.rawQuery(sql, args).use { c ->
            buildList {
                while (c.moveToNext()) {
                    add(
                        Entry(
                            key = c.getString(0),
                            source = c.getString(1),
                            title = c.getString(2),
                            bytes = c.getLong(3),
                            modified = c.getLong(4),
                            automatic = c.getInt(5) != 0,
                            state = c.getString(6),
                            attempts = c.getInt(7),
                            error = c.getString(8),
                        )
                    )
                }
            }
        }
    }

    /** Promotes [key] to the front of the transcription queue as a manual high-priority job. */
    @Synchronized fun prioritize(key: String) {
        val topModified = System.currentTimeMillis() + 86_400_000L
        writableDatabase.execSQL(
            "UPDATE queue SET automatic=0, modified=?, state=CASE WHEN state='processing' THEN 'processing' ELSE 'queued' END, error='' WHERE key=?",
            arrayOf(topModified, key)
        )
    }

    /** Removes a specific entry from the transcription queue and marks it in the scan ledger so auto-scan does not re-add it. */
    @Synchronized fun removeEntry(ctx: Context, key: String) {
        Prefs.ledgerAdd(ctx, key)
        writableDatabase.execSQL("DELETE FROM queue WHERE key=?", arrayOf(key))
    }

    /** Clears all queued/error items from the transcription queue and records their keys in the scan ledger. */
    @Synchronized fun clearQueued(ctx: Context): Int {
        val keys = readableDatabase.rawQuery("SELECT key FROM queue WHERE state IN ('queued','error')", null).use { c ->
            buildList { while (c.moveToNext()) add(c.getString(0)) }
        }
        keys.forEach { Prefs.ledgerAdd(ctx, it) }
        writableDatabase.execSQL("DELETE FROM queue WHERE state IN ('queued','error')")
        return keys.size
    }

    /**
     * Re-queues the original audio file behind [recordingId] at the front of the transcription queue
     * (manual priority, `automatic=0`), clearing existing transcript text so [PhoneAsrBatch] re-transcribes it from scratch.
     */
    @Synchronized fun enqueueRetranscribe(ctx: Context, recordingId: String): Boolean {
        val store = LocalStore.of(ctx)
        val rec = store.get(recordingId) ?: return false
        val title = rec.optString("title").ifBlank { "录音记录" }
        val mic = MicArchive.recordings(ctx).firstOrNull { "rec-" + LocalStore.hash(MicArchive.key(ctx, it.getString("id"))) == recordingId }
        val srcPath = mic?.let { MicArchive.audio(ctx, it.getString("id")).absolutePath } ?: sourceFor(ctx, recordingId) ?: return false
        val file = if (!srcPath.startsWith("content://")) File(srcPath).takeIf { it.isFile && it.length() > 0L } else null
        if (!srcPath.startsWith("content://") && file == null) return false
        val bytes = file?.length() ?: rec.optLong("audioBytes", 0L)
        val modified = file?.lastModified() ?: System.currentTimeMillis()
        val key = rec.optString("sourceKey").ifBlank {
            if (mic != null) MicArchive.key(ctx, mic.getString("id")) else "$srcPath|$bytes|$modified"
        }
        store.prepareRetranscribe(recordingId)
        val priorityTime = System.currentTimeMillis() + 86_400_000L
        writableDatabase.insertWithOnConflict("queue", null, ContentValues().apply {
            put("key", key)
            put("source", srcPath)
            put("title", title)
            put("bytes", bytes)
            put("modified", priorityTime)
            put("automatic", 0)
            put("state", "queued")
            put("attempts", 0)
            put("error", "")
        }, SQLiteDatabase.CONFLICT_REPLACE)
        RecordingQueueWorker.schedule(ctx, 0, append = true)
        return true
    }

    /** The original audio reference (path or content URI) behind a recording id, if it came from the queue. */
    @Synchronized fun sourceFor(ctx: Context, recordingId: String): String? {
        val owner = LocalSettings.device(ctx)
        val primary = Environment.getExternalStorageDirectory().canonicalPath
        val rec = LocalStore.of(ctx).get(recordingId)
        val recSourceKey = rec?.optString("sourceKey").orEmpty()
        val recTitle = rec?.optString("title").orEmpty()
        val recBytes = rec?.optLong("audioBytes", 0L) ?: 0L
        LocalImport.ownedAudio(ctx, recSourceKey)?.takeIf { it.isFile }?.let { return it.absolutePath }
        val rows = mutableListOf<RecordingSource>()
        readableDatabase.rawQuery("SELECT source,key,title,bytes,modified FROM queue", null).use { c ->
            while (c.moveToNext()) {
                val item = RecordingSource(c.getString(0), c.getString(1), c.getString(2), c.getLong(3), c.getLong(4))
                if ("rec-" + LocalStore.hash("$owner:${item.key}") == recordingId ||
                    (recSourceKey.isNotBlank() && item.key == recSourceKey)) {
                    return RecordingSources.resolveLocalFile(item)?.path ?: item.source
                }
                rows.add(item)
            }
        }
        for (item in rows) {
            val path = item.key.removeSuffix("|${item.bytes}|${item.modified}")
            val aliases = RecordingSources.allAliases(path, item.bytes, item.modified, primary)
            if (aliases.any { "rec-" + LocalStore.hash("$owner:$it") == recordingId || (recSourceKey.isNotBlank() && it == recSourceKey) }) {
                return RecordingSources.resolveLocalFile(item)?.path ?: item.source
            }
        }
        if (recTitle.isNotBlank()) {
            rows.firstOrNull { it.title == recTitle && (recBytes <= 0L || it.bytes == recBytes) }?.let {
                return RecordingSources.resolveLocalFile(it)?.path ?: it.source
            }
        }
        return null
    }
    @Synchronized fun removeAutomatic(key: String) {
        writableDatabase.execSQL("DELETE FROM queue WHERE key=? AND automatic=1 AND state IN ('queued','processing','error')", arrayOf(key))
    }
    /** Reconcile automatic queue entries after permission/source-mode changes so orphaned URIs do not fail in batches. */
    @Synchronized fun reconcileAutomatic(ctx: Context, eligible: List<RecordingSource>, inventoryComplete: Boolean) {
        val owner = LocalSettings.device(ctx)
        val primary = Environment.getExternalStorageDirectory().canonicalPath
        val savedLookup = LocalStore.of(ctx).savedLookup(primary, owner)
        val eligibleByKey = eligible.associateBy { it.key }
        val aliasToEligible = HashMap<String, RecordingSource>(eligible.size * 4)
        val identityToEligible = HashMap<String, RecordingSource>(eligible.size)
        for (e in eligible) {
            val path = e.key.removeSuffix("|${e.bytes}|${e.modified}")
            for (a in RecordingSources.allAliases(path, e.bytes, e.modified, primary)) aliasToEligible.putIfAbsent(a, e)
            identityToEligible.putIfAbsent("${e.title}|${e.bytes}", e)
        }
        data class QueueRow(val item: RecordingSource, val state: String, val error: String)
        val rows = readableDatabase.rawQuery("SELECT source,key,title,bytes,modified,state,error FROM queue WHERE automatic=1", null).use { c ->
            buildList(c.count) {
                while (c.moveToNext()) add(QueueRow(
                    RecordingSource(c.getString(0), c.getString(1), c.getString(2), c.getLong(3), c.getLong(4)),
                    c.getString(5), c.getString(6)
                ))
            }
        }
        val doneIdentities = HashSet<String>()
        val doneCanonicalKeys = HashSet<String>()
        for (r in rows) {
            val hasSaved = r.state == "done" || savedLookup.find(r.item) != null
            if (hasSaved) {
                val idKey = "${r.item.title}|${r.item.bytes}"
                doneIdentities.add(idKey)
                aliasToEligible[r.item.key]?.let { doneCanonicalKeys.add(it.key) }
                identityToEligible[idKey]?.let { doneCanonicalKeys.add(it.key) }
            }
        }
        val ledgerToAdd = mutableListOf<String>()
        val db = writableDatabase
        db.beginTransaction()
        try {
            for (r in rows) {
                val key = r.item.key
                val idKey = "${r.item.title}|${r.item.bytes}"
                val fresh = eligibleByKey[key]
                val isDone = r.state == "done" || idKey in doneIdentities || key in doneCanonicalKeys
                if (fresh != null) {
                    if (isDone) {
                        if (r.state != "done" || r.item.source != fresh.source) {
                            db.execSQL("UPDATE queue SET source=?,state='done',error='' WHERE key=?", arrayOf(fresh.source, key))
                        }
                        if (r.state != "done") ledgerToAdd.add(key)
                    } else if (r.state == "error") {
                        if (r.item.source != fresh.source || r.error.contains("授权") ||
                            (r.error.contains("无法读取") && RecordingSources.resolveLocalFile(fresh) != null)) {
                            db.execSQL("UPDATE queue SET source=?,state='queued',error='' WHERE key=?", arrayOf(fresh.source, key))
                        }
                    }
                } else if (r.state != "processing") {
                    val hasReplacement = key in aliasToEligible || idKey in identityToEligible
                    if (hasReplacement) {
                        db.execSQL("DELETE FROM queue WHERE key=?", arrayOf(key))
                    } else if (r.state == "queued" || r.state == "error") {
                        val brokenSource = (r.item.source.startsWith("content://") && RecordingSources.resolveLocalFile(r.item) == null) ||
                            (!r.item.source.startsWith("content://") && !File(r.item.source).isFile)
                        if (inventoryComplete || brokenSource) {
                            db.execSQL("DELETE FROM queue WHERE key=?", arrayOf(key))
                        }
                    }
                }
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
        ledgerToAdd.forEach { Prefs.ledgerAdd(ctx, it) }
    }
    /** Changing scope does not delete recordings; only stale, not-yet-started automatic references are removed. */
    @Synchronized fun resetUnstartedAutomatic() { writableDatabase.execSQL("DELETE FROM queue WHERE automatic=1 AND state IN ('queued','error')") }
    companion object {
        @Volatile private var instance: RecordingQueue? = null
        fun of(ctx: Context): RecordingQueue = instance ?: synchronized(this) {
            instance ?: RecordingQueue(ctx.applicationContext).also { instance = it }
        }
    }
}

package com.bob.recordinghelper.local

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.os.SystemClock
import androidx.work.ExistingWorkPolicy
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.io.File

/** One durable inventory, not one WorkManager graph and OS job per recording. */
internal class VaultQueue private constructor(ctx: Context) : SQLiteOpenHelper(ctx, "vault-queue.db", null, 1) {
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE files(key TEXT PRIMARY KEY, source TEXT, title TEXT, bytes INTEGER, modified INTEGER, done INTEGER DEFAULT 0, attempts INTEGER DEFAULT 0)")
        db.execSQL("CREATE INDEX pending ON files(done,attempts,modified DESC)")
    }
    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) = Unit

    fun add(items: List<RecordingSource>, force: Boolean): Int {
        if (items.isEmpty()) return 0
        val db = writableDatabase
        val now = System.currentTimeMillis()
        var count = 0
        db.beginTransaction()
        try {
            val mode = if (force) "REPLACE" else "IGNORE"
            db.compileStatement("INSERT OR $mode INTO files(key,source,title,bytes,modified) VALUES(?,?,?,?,?)").use { sql ->
                for (item in items) {
                    if (PrivateVaultUpload.isLikelyActiveOrCorrupt(item.title, item.bytes, item.modified, now)) continue
                    sql.bindString(1, item.key)
                    sql.bindString(2, item.source)
                    sql.bindString(3, item.title)
                    sql.bindLong(4, item.bytes)
                    sql.bindLong(5, item.modified)
                    if (sql.executeInsert() != -1L) count++
                    else if (item.source.startsWith("content://")) {
                        db.execSQL("UPDATE files SET source=?,attempts=0 WHERE key=? AND done=0 AND source<>?", arrayOf(item.source, item.key, item.source))
                    }
                }
            }
            db.setTransactionSuccessful()
        } finally { db.endTransaction() }
        return count
    }

    fun hasPending(): Boolean = readableDatabase.rawQuery("SELECT 1 FROM files WHERE done=0 LIMIT 1", null).use { it.moveToFirst() }

    fun batch(): List<RecordingSource> = readableDatabase.rawQuery(
        "SELECT source,key,title,bytes,modified FROM files WHERE done=0 ORDER BY attempts,modified DESC LIMIT 128", null
    ).use { c -> buildList {
        while (c.moveToNext()) add(RecordingSource(c.getString(0), c.getString(1), c.getString(2), c.getLong(3), c.getLong(4)))
    } }

    fun finish(item: RecordingSource, doneState: Int) {
        writableDatabase.execSQL(
            "UPDATE files SET done=?, attempts=attempts+1 WHERE key=? AND source=?",
            arrayOf(doneState, item.key, item.source)
        )
    }

    companion object {
        const val STATE_PENDING = 0
        const val STATE_DONE = 1
        const val STATE_PERMANENT_SKIP = -1

        @Volatile private var instance: VaultQueue? = null
        fun of(ctx: Context): VaultQueue = instance ?: synchronized(this) {
            instance ?: VaultQueue(ctx.applicationContext).also { instance = it }
        }
    }
}

class VaultBatchWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    override fun doWork(): Result {
        val ctx = applicationContext
        if (!PrivateVaultUpload.isEnabled(ctx)) return Result.success()
        val queue = VaultQueue.of(ctx)
        if (!queue.hasPending()) return Result.success()
        val server = PrivateVaultUpload.resolveServer(ctx) ?: return Result.retry()
        val until = SystemClock.elapsedRealtime() + 240_000L
        var transientFailed = false
        while (!isStopped && SystemClock.elapsedRealtime() < until) {
            val rows = queue.batch()
            if (rows.isEmpty()) return Result.success()
            for (item in rows) {
                if (isStopped || SystemClock.elapsedRealtime() >= until) break
                if (!PrivateVaultUpload.isEnabled(ctx)) return Result.success()
                try {
                    val ok = upload(ctx, item, server)
                    if (ok) {
                        queue.finish(item, VaultQueue.STATE_DONE)
                    } else {
                        if (PrivateVaultUpload.resolveServer(ctx) == null) return Result.retry()
                        queue.finish(item, VaultQueue.STATE_PENDING)
                        transientFailed = true
                    }
                } catch (t: Throwable) {
                    if (PrivateVaultUpload.classifyUploadException(t) == PrivateVaultUpload.UploadFailureDisposition.PERMANENT_REJECT) {
                        PrivateVaultUpload.recordPermanentSkip(ctx, item.title, t.message ?: t.javaClass.simpleName)
                        queue.finish(item, VaultQueue.STATE_PERMANENT_SKIP)
                    } else {
                        if (PrivateVaultUpload.resolveServer(ctx) == null) return Result.retry()
                        queue.finish(item, VaultQueue.STATE_PENDING)
                        transientFailed = true
                    }
                }
            }
            if (transientFailed) return Result.retry()
        }
        if (!isStopped && queue.hasPending()) PrivateVaultUpload.scheduleBatch(ctx, ExistingWorkPolicy.APPEND_OR_REPLACE)
        return Result.success()
    }

    private fun upload(ctx: Context, item: RecordingSource, resolvedServer: String): Boolean {
        val file = RecordingSources.resolveLocalFile(item)
        val time = PrivateVaultUpload.parseRecordedAtIso(item.title, item.modified)
        if (file != null) {
            val source = if (file.parentFile == MicArchive.dir(ctx)) "mic-backfill" else "auto-scan"
            return PrivateVaultUpload.uploadFileBlocking(ctx, file, item.title, source, time, baseOverride = resolvedServer)
        }
        if (item.source.startsWith("content://")) {
            return PrivateVaultUpload.uploadUriBlocking(ctx, item.source, item.title, "auto-scan-saf", time, baseOverride = resolvedServer)
        }
        // A moved or replaced local file is rediscovered under its new key.
        val old = File(item.source)
        return !old.exists() || old.length() != item.bytes || old.lastModified() != item.modified
    }
}

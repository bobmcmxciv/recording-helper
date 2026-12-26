package com.bob.recordinghelper.local

import android.content.Context
import android.util.AtomicFile
import java.io.File

/** Edit reasons and people IDs never enter the existing text-sync payload. */
object CorrectionStore {
    private fun file(ctx: Context, id: String): AtomicFile {
        require(id.matches(Regex("rec-[a-zA-Z0-9-]{8,80}"))) { "录音编号无效" }
        return AtomicFile(File(ctx.noBackupFilesDir, "corrections/$id.json"))
    }
    data class Snapshot(val document: TranscriptCorrections.Document?, val revision: String)
    @Synchronized fun snapshot(ctx: Context, id: String, source: String): Snapshot {
        val bytes = try { file(ctx, id).readFully() } catch (_: java.io.FileNotFoundException) { return Snapshot(null, "none") }
        val json = bytes.toString(Charsets.UTF_8)
        return Snapshot(TranscriptCorrections.decode(json, source), TranscriptCorrections.hash(json))
    }
    fun load(ctx: Context, id: String, source: String): TranscriptCorrections.Document? = snapshot(ctx, id, source).document
    @Synchronized fun revision(ctx: Context, id: String): String {
        val bytes = try { file(ctx, id).readFully() } catch (_: java.io.FileNotFoundException) { return "none" }
        return TranscriptCorrections.hash(bytes.toString(Charsets.UTF_8))
    }
    @Synchronized fun remove(ctx: Context, id: String) { file(ctx, id).delete() }
    @Synchronized fun save(ctx: Context, id: String, source: String, document: TranscriptCorrections.Document, expectedRevision: String) {
        document.validate(source)
        require(revision(ctx, id) == expectedRevision) { "校对记录已被修改，请刷新后重试；未覆盖已有核对结果" }
        val target = file(ctx, id); target.baseFile.parentFile!!.mkdirs(); val output = target.startWrite()
        try { output.write(document.encode().toByteArray(Charsets.UTF_8)); target.finishWrite(output) }
        catch (error: Exception) { target.failWrite(output); throw error }
    }
}

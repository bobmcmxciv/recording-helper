package com.bob.recordinghelper.local

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.work.*
import com.bob.recordinghelper.*
import java.io.File
import java.util.UUID

/** Input goes to persistent storage before enqueueing. Cache eviction cannot lose an accepted import. */
object LocalImport {
    fun audio(ctx: Context, uri: Uri) {
        var name = "导入录音.m4a"
        ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) name = it.getString(0) ?: name
        }
        require(name.substringAfterLast('.', "").lowercase() in AutoScanWorker.AUDIO_EXTS) { "请选择音频文件" }
        val dir = File(ctx.filesDir, "imports").apply { mkdirs() }
        val id = UUID.randomUUID().toString()
        val f = File(dir, "$id.audio")
        try {
            ctx.contentResolver.openInputStream(uri)!!.use { input -> f.outputStream().use { input.copyTo(it, 65536) } }
            require(f.length() > 0) { "空文件" }
            File(dir, "$id.json").writeText(org.json.JSONObject().put("title", name).toString())
            runCatching { PrivateVaultUpload.enqueueFile(ctx, f, name, "import") }
        } catch (e: Exception) { f.delete(); throw e }
        ImportWorker.schedule(ctx)
    }
    /** Only app-owned imports are eligible for deletion; never resolve arbitrary sourceKey paths. */
    fun ownedAudio(ctx: Context, sourceKey: String): File? =
        if (sourceKey.matches(Regex("[a-fA-F0-9-]{36}\\.audio"))) File(File(ctx.filesDir, "imports"), sourceKey) else null
    fun text(ctx: Context, title: String, text: String) {
        require(text.isNotBlank())
        val id = LocalStore.of(ctx).transcript(UUID.randomUUID().toString(), title, text, null)
        AnalysisWorker.submitted(ctx, id)
    }
}

class ImportWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    @Volatile private var foregroundFailure: String? = null
    @Volatile private var processingThread: Thread? = null

    override fun getForegroundInfo(): ForegroundInfo = ForegroundInfo(230,
        Progress.ongoing(applicationContext, "离线转写", "正在处理导入录音", 0, 0, true),
        KeepAwake.processingType())

    override fun onStopped() { KeepAwake.workerStopped(processingThread) }
    override fun doWork(): Result {
        val ctx = applicationContext
        if (MicState.busy || VoiceRelationState.busy) return Result.success()
        val dir = File(ctx.filesDir, "imports")
        val inputs = dir.listFiles { f -> f.extension == "audio" && File(dir, f.nameWithoutExtension + ".json").exists() } ?: emptyArray()
        if (inputs.isEmpty()) return Result.success()
        if (!LocalAsr.modelReady(ctx)) {
            LocalSettings.prefs(ctx).edit().putString("importStatus", "录音已保存在本机，等待安装语音模型").apply()
            return Result.success()
        }
        var failed = false
        val submittedIds = LinkedHashSet<String>()
        processingThread = Thread.currentThread()
        try {
        KeepAwake.holdWorker(ctx, "离线导入录音", 230,
            foreground = { setForegroundAsync(getForegroundInfo()).get(15, java.util.concurrent.TimeUnit.SECONDS) },
            onUnavailable = { foregroundFailure = it }) { ModelGate.hold {
            if (MicState.busy || VoiceRelationState.busy) return@hold
            PhoneAsrBatch(ctx).use { batch ->
            for (f in inputs) {
                if (isStopped || foregroundFailure != null || MicState.busy || VoiceRelationState.busy) break
                val meta = File(dir, f.nameWithoutExtension + ".json")
                if (!meta.exists()) continue
                val title = org.json.JSONObject(meta.readText()).getString("title")
                LocalSettings.prefs(ctx).edit().putString("importStatus", "正在离线转写：$title").apply()
                Progress.notifyOngoing(ctx, "离线转写", title, 0, 0, force = true)
                var lastNotify = 0L
                val outcome = batch.process(f, f.name, title, null) {
                    KeepAwake.checkAvailable()
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (now - lastNotify >= 1000L) {
                        lastNotify = now
                        Progress.notifyOngoing(ctx, "离线转写", "$title · $it", 0, 0)
                    }
                }
                KeepAwake.checkAvailable()
                if (isStopped || foregroundFailure != null) throw InterruptedException("导入未完成，原音和进度已保留")
                when (outcome) {
                    PhoneAsrBatch.Outcome.SENT, PhoneAsrBatch.Outcome.SILENT -> {
                        val queue = RecordingQueue.of(ctx)
                        val source = RecordingSource(f.absolutePath, f.name, title, f.length(), f.lastModified())
                        queue.add(source, automatic = false)
                        queue.state(f.name, "done")
                        RecordingSources.savedRecording(ctx, source)?.let { submittedIds.add(it.getString("id")) }
                        meta.delete() // Retain the private audio until the recording is explicitly deleted.
                    }
                    else -> failed = true
                }
            }
        } } }
        } catch (e: InterruptedException) {
            if (foregroundFailure == null) throw e
        } finally {
            processingThread = null
        }
        for (id in submittedIds) AnalysisWorker.submitted(ctx, id)
        if (foregroundFailure != null) {
            LocalSettings.prefs(ctx).edit().putString("importStatus", foregroundFailure).apply()
            return Result.retry()
        }
        LocalSettings.prefs(ctx).edit().putString("importStatus", if (failed) "有文件转写失败，原始导入副本保留，点击立即整理可重试" else "导入处理完成").apply()
        return if (failed && runAttemptCount < 2) Result.retry() else Result.success()
    }
    companion object {
        fun schedule(ctx: Context) = WorkManager.getInstance(ctx).enqueueUniqueWork("local-import", ExistingWorkPolicy.APPEND_OR_REPLACE,
            OneTimeWorkRequestBuilder<ImportWorker>().build())
    }
}

package com.bob.recordinghelper.local

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import androidx.work.*
import com.bob.recordinghelper.LocalAsr
import com.bob.recordinghelper.Progress
import java.io.File
import java.util.UUID

/** Downloads/imports the three ASR assets as one transaction, never publishing mixed versions. */
class ModelBundleWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    override fun doWork(): Result {
        val ctx = applicationContext
        val job = inputData.getString("job") ?: return Result.failure()
        if (!job.matches(Regex("[a-f0-9-]+"))) return Result.failure()
        val description = File(ctx.filesDir, "model-jobs/$job.json")
        val activated = mutableListOf<String>()
        try {
            val notice = Progress.ongoing(ctx, "整套模型安装", "下载与校验配套资源，完成前保留原模型", 0, 0, true)
            setForegroundAsync(if (android.os.Build.VERSION.SDK_INT >= 29) ForegroundInfo(240, notice, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC) else ForegroundInfo(240, notice)).get()
            val folder = inputData.getString("folder")?.let(Uri::parse)
            val entries: List<ModelSource.Entry>
            val children = if (folder != null) children(ctx, folder) else emptyMap()
            entries = if (folder != null) inspectFolder(ctx, folder) else ModelSource.parse(description.readText())
            require(entries.isNotEmpty())
            val core = entries.filter { it.slot in ModelSets.coreSlots }
            require(core.isEmpty() || core.map { it.slot }.toSet() == ModelSets.coreSlots) { "语音模型包必须同时包含模型、词表与归一化文件" }
            val groups = listOf(core, entries.filter { it.slot == "spk.tflite" }, entries.filter { it.slot == "model.gguf" }).filter { it.isNotEmpty() }
            val transfer = File(ctx.getExternalFilesDir(null), "model-transfer/$job").apply { mkdirs() }
            for (group in groups) {
                val changed = linkedMapOf<String, File>()
                for (entry in group) {
                    check(!isStopped) { "安装已取消，原模型保留" }
                    require(android.os.Build.VERSION.SDK_INT >= entry.minSdk) { "模型要求 Android API ${entry.minSdk} 或更新版本" }
                    val part = File(transfer, entry.slot)
                    val complete = part.isFile && part.length() == entry.size && ModelFiles.sha256(part) == entry.sha256
                    if (!complete) {
                        if (folder != null) {
                            val source = children[entry.slot] ?: error("模型包缺少 ${entry.slot}")
                            ctx.contentResolver.openInputStream(source)!!.use { input ->
                                part.outputStream().use { output ->
                                    val buffer = ByteArray(65536); var total = 0L
                                    while (true) {
                                        check(!isStopped) { "安装已取消，原模型保留" }
                                        val n = input.read(buffer); if (n < 0) break
                                        total += n; require(total <= entry.size) { "模型文件超出清单大小" }
                                        output.write(buffer, 0, n)
                                    }
                                    output.fd.sync()
                                }
                            }
                        } else {
                            val urls = ModelSource.orderedUrls(entry)
                            ModelFiles.downloadHttpsWithResume(entry.slot, part, File(transfer, entry.slot + ".sha256"), entry.sha256,
                                listOf(urls.first, urls.second), isStopped = { isStopped }, onProgress = { bytes, total, resumed ->
                                    setProgressAsync(workDataOf("slot" to entry.slot, "bytes" to bytes, "total" to total, "resumed" to resumed))
                                })
                        }
                    }
                    require(part.length() == entry.size && ModelFiles.sha256(part) == entry.sha256) { "${entry.slot} 大小或 SHA-256 校验失败，原模型保留" }
                    ModelFiles.validate(part, entry.slot)
                    changed[entry.slot] = part
                }
                ModelSets.activate(ctx, changed) { isStopped }
                activated.add(if (group.any { it.slot in ModelSets.coreSlots }) "语音转写" else if (group.any { it.slot == "model.gguf" }) "离线纪要" else "声纹")
                // Active files may be hard linked; release transfer names so a future transfer cannot mutate them.
                changed.values.forEach { it.delete() }
            }
            LocalSettings.prefs(ctx).edit().putString("modelStatus", "完整模型包已校验并启用；旧版本保留。未自动切换整理方式。").apply()
            RecordingQueue.of(ctx).retryUnavailable()
            if (LocalAsr.modelReady(ctx)) {
                ImportWorker.schedule(ctx)
                AutoImportSettings.requestScan(ctx)
                RecordingQueueWorker.schedule(ctx)
            }
            description.delete()
            return Result.success()
        } catch (e: Exception) {
            LocalSettings.prefs(ctx).edit().putString("modelStatus", "安装未全部完成：${e.message}；本轮已启用：${activated.joinToString().ifBlank { "无" }}。未完成模块保留原版本，可继续安装。").apply()
            return Result.failure(workDataOf("error" to (e.message ?: "安装失败")))
        }
    }

    companion object {
        private fun children(ctx: Context, tree: Uri): Map<String, Uri> {
            val id = DocumentsContract.getTreeDocumentId(tree)
            val query = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
            val result = linkedMapOf<String, Uri>()
            ctx.contentResolver.query(query, arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { cursor ->
                while (cursor.moveToNext()) {
                    val name = cursor.getString(1)
                    if (name == "manifest.json" || name in ModelFiles.slots) result[name] = DocumentsContract.buildDocumentUriUsingTree(tree, cursor.getString(0))
                }
            }
            return result
        }
        fun inspectFolder(ctx: Context, folder: Uri): List<ModelSource.Entry> {
            val manifest = children(ctx, folder)["manifest.json"] ?: error("模型包中缺少 manifest.json")
            val body = ctx.contentResolver.openInputStream(manifest)!!.use { ModelSource.readManifest(it) }
            return ModelSource.parse(body)
        }
        fun enqueue(ctx: Context, entries: List<ModelSource.Entry>) {
            // Content-derived job id makes cancelled transfers reusable across repeated selections.
            val body = ModelSource.encode(entries)
            val job = java.security.MessageDigest.getInstance("SHA-256").digest(body.toByteArray()).joinToString("") { "%02x".format(it) }
            val file = File(ctx.filesDir, "model-jobs/$job.json"); file.parentFile!!.mkdirs(); file.writeText(body)
            request(ctx, workDataOf("job" to job))
        }
        fun enqueueFolder(ctx: Context, folder: Uri) {
            val job = UUID.nameUUIDFromBytes(folder.toString().toByteArray()).toString()
            request(ctx, workDataOf("job" to job, "folder" to folder.toString()))
        }
        private fun request(ctx: Context, data: Data) {
            val work = OneTimeWorkRequestBuilder<ModelBundleWorker>().setInputData(data).addTag("model-bundle").build()
            WorkManager.getInstance(ctx).enqueueUniqueWork("model-install", ExistingWorkPolicy.APPEND_OR_REPLACE, work)
        }
    }
}

package com.bob.recordinghelper

import android.content.Context
import java.io.File
import java.security.MessageDigest

/**
 * 本地转写模式下处理一批录音：在手机上转成文字，只上传文字，录音本身不出手机。
 * 一批共用一个已加载的模型（加载要 5–8 秒；手机上第一次要先为 NPU 编译，几分钟）。
 * 文字没传上去时把转写结果存在本地，下次直接上传，不再重新转写。
 */
class PhoneAsrBatch(private val ctx: Context) : java.io.Closeable {

    enum class Outcome {
        SENT,         // 文字已上传
        SILENT,       // 没识别出字（静音或空录音），没有可上传的
        NOT_SENT,     // 转写好了但文字没传上去（网络或服务器），结果已存在手机上，下次再传
        FAILED,       // 这个文件转写失败
        UNAVAILABLE,  // 转写引擎起不来，这一批都转不了（原因见 [unavailableReason]）
    }

    var unavailableReason: String? = null
        private set
    private var session: LocalAsr.Session? = null

    /**
     * [key] 标识这个文件（用来找存下的转写结果），[title] 是服务器看到的文件名（通话对方、时间从里面解析），
     * [occurredAt] 录音时间（ISO-8601，不知道就 null）。[status] 收进度文字。
     */
    fun process(
        f: File, key: String, title: String, occurredAt: String?,
        fileNo: Int = 1, files: Int = 1, status: (String) -> Unit,
    ): Outcome {
        val local = com.bob.recordinghelper.local.LocalStore.of(ctx)
        val owner = com.bob.recordinghelper.local.LocalSettings.device(ctx)
        val primary = android.os.Environment.getExternalStorageDirectory().canonicalPath
        val localKey = "$owner:$key"
        val bytes = f.length()
        val modified = f.lastModified()
        val sourceItem = com.bob.recordinghelper.local.RecordingSource(f.path, key, title, bytes, modified)
        val existing = local.get("rec-" + com.bob.recordinghelper.local.LocalStore.hash(localKey))
            ?: local.savedLookup(primary, owner).find(sourceItem)
        if (existing != null) {
            if (existing.optString("status") == "pending" &&
                (Prefs.autoScan(ctx) && com.bob.recordinghelper.local.RecordingQueue.of(ctx).pending() <= 1)) {
                com.bob.recordinghelper.local.AnalysisWorker.schedule(ctx)
            }
            return Outcome.SENT
        }
        val saved = findSavedText(key, title, bytes, modified, primary)
        if (saved != null && saved.exists()) {
            status("恢复已有文字稿并保存到本机")
            val text = saved.readText()
            KeepAwake.checkAvailable()
            local.transcript(localKey, title, text, occurredAt, sourceKey = key, audioBytes = bytes)
            saved.delete()
            if (Prefs.autoScan(ctx) && com.bob.recordinghelper.local.RecordingQueue.of(ctx).pending() <= 1) {
                com.bob.recordinghelper.local.AnalysisWorker.schedule(ctx)
            }
            return Outcome.SENT
        }
        val checkpoint = partialCheckpoint(title, bytes, key)
        val restoredPieces = checkpoint.load().size
        if (unavailableReason != null) return Outcome.UNAVAILABLE
        val t0 = System.currentTimeMillis()
        val s = session ?: try {
            status("准备中（首次使用要为 NPU 编译模型，可能需要几分钟）")
            LiveAsr.begin(title, fileNo, files, "", false, 0)
            LiveAsr.phase("准备引擎（首次使用要为 NPU 编译模型，可能需要几分钟）")
            LocalAsr.open(ctx).also { session = it }
        } catch (e: InterruptedException) {
            throw e
        } catch (t: Throwable) {
            unavailableReason = t.message?.take(80) ?: t.toString()
            Prefs.setLastAsr(ctx, "引擎不可用：$unavailableReason")
            LiveAsr.finish("引擎不可用：$unavailableReason")
            return Outcome.UNAVAILABLE
        }
        LiveAsr.begin(title, fileNo, files, s.engine.name, s.speakersOn, s.libraryNames)
        if (restoredPieces > 0) {
            val resumeMsg = "已恢复前 $restoredPieces 段已转写文字稿，继续转写剩余片段…"
            status(resumeMsg)
            LiveAsr.phase(resumeMsg)
        }
        val out = try {
            s.transcribe(f, { seg -> status("已转 ${seg.end.toInt()} 秒") }, LiveAsr::on, checkpoint)
        } catch (e: InterruptedException) {
            LiveAsr.finish("已暂停：${f.name}（已保存分段进度，下次继续）")
            throw e
        } catch (t: Throwable) {
            if (t is InterruptedException || t.cause is InterruptedException) {
                LiveAsr.finish("已暂停：${f.name}（已保存分段进度，下次继续）")
                throw InterruptedException(t.message)
            }
            Prefs.setLastAsr(ctx, "转写失败（${f.name}）：${t.message?.take(80)}")
            LiveAsr.finish("转写失败：${t.message?.take(80)}")
            return Outcome.FAILED
        }
        val r = out.result
        KeepAwake.checkAvailable()
        val secs = (System.currentTimeMillis() - t0) / 1000.0
        val spk = when {
            !s.speakersOn -> ""
            r.speakerError != null -> "；说话人区分出错（${r.speakerError.take(60)}），只传纯文字"
            else -> "；说话人 %d 人（声纹在 %s %.1f 秒，与模型并行；最后多等 %.1f 秒）".format(
                r.speakerCount, s.speakerDevice, r.speakerMs / 1000.0, r.speakerWaitMs / 1000.0)
        }
        val line = ("%s，%.0f 秒录音用时 %.1f 秒（准备引擎 %.1f 秒；与解码并行的特征 %.1f 秒；模型 %.1f 秒；" +
            "跳过静音段 %d 个），%d 字").format(out.engineLabel, r.audioSeconds, secs, out.initMs / 1000.0,
            r.featureMs / 1000.0, r.modelMs / 1000.0, r.silentSegments, r.text.length) + spk
        Prefs.setLastAsr(ctx, line + "\n音频：" + com.bob.recordinghelper.asr.AudioDecoder.lastStats)
        LiveAsr.finish(line)
        if (r.text.isBlank()) {
            val id = local.transcript(localKey, title, "（未识别到语音）", occurredAt, sourceKey = key, audioBytes = bytes)
            local.status(id, "silent")
            checkpoint.clear()
            return Outcome.SILENT
        }
        // phone-asr：服务器把它当录音分析（文件名里的通话对方、通话/会议分类）；分出两人以上时是"名字：文字"逐行
        val upload = r.uploadText
        KeepAwake.checkAvailable()
        local.transcript(localKey, title, upload, occurredAt, sourceKey = key, audioBytes = bytes)
        checkpoint.clear()
        if (Prefs.autoScan(ctx) && com.bob.recordinghelper.local.RecordingQueue.of(ctx).pending() <= 1) {
            com.bob.recordinghelper.local.AnalysisWorker.schedule(ctx)
        }
        return Outcome.SENT
    }

    override fun close() {
        session?.close()
        session = null
    }

    private fun sha1Hex(value: String): String =
        MessageDigest.getInstance("SHA-1").digest(value.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun savedText(key: String): File = File(ctx.filesDir, "asr-unsent/${sha1Hex(key)}.txt")

    private fun findSavedText(key: String, title: String, bytes: Long, modified: Long, primary: String): File? {
        val path = key.removeSuffix("|$bytes|$modified")
        val candidates = buildList {
            add(key)
            addAll(com.bob.recordinghelper.local.RecordingSources.allAliases(path, bytes, modified, primary))
            if (title.isNotBlank() && bytes > 0L) add("$title|$bytes")
        }.distinct()
        return candidates.map { savedText(it) }.firstOrNull { it.isFile && it.length() > 0L }
    }

    private fun partialCheckpoint(title: String, bytes: Long, key: String): com.bob.recordinghelper.asr.AsrCheckpoint {
        val idKey = if (title.isNotBlank() && bytes > 0L) "$title|$bytes" else key
        val fileName = "${sha1Hex(idKey)}.jsonl"
        val localFile = File(ctx.filesDir, "asr-partial/$fileName")
        val mirrorFile = com.bob.recordinghelper.local.StateMirror.partialFile(ctx, fileName)
        val sharedRoot = File(android.os.Environment.getExternalStorageDirectory(), "Recordings").absolutePath + File.separator
        val shared = mirrorFile?.absolutePath?.startsWith(sharedRoot) == true
        return com.bob.recordinghelper.asr.AsrCheckpoint(localFile, mirrorFile) {
            !shared || com.bob.recordinghelper.local.LocalSettings.sharedBackup(ctx)
        }
    }
}

package com.bob.recordinghelper.local

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import com.bob.recordinghelper.LocalAsr
import com.bob.recordinghelper.asr.AudioDecoder
import java.io.File
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CancellationException

object VoiceRelationRunner {
    const val MAX_SECONDS = 600
    private class LimitReached : RuntimeException()
    data class Decoded(val id: String, val seconds: Double, val limited: Boolean, val windows: List<VoiceRelations.Window>)
    fun decode(file: File, engine: VoiceEngine, alive: () -> Boolean, progress: (Int) -> Unit = {}): Decoded {
        val hash = MessageDigest.getInstance("SHA-256")
        val hashBuffer = ByteArray(16384)
        val windows = arrayListOf<VoiceRelations.Window>()
        val chunk = FloatArray(12 * 16000); var used = 0; var total = 0; var limited = false
        fun check() { if (!alive()) throw CancellationException() }
        fun process() {
            check()
            val base = total - used
            // At least two-thirds of each window must be audible. Pause-dominated windows are not
            // independent speaker evidence; do not lower identity/cluster thresholds to absorb them.
            val sample = engine.extract(if (used == chunk.size) chunk else chunk.copyOf(used), minAudibleFrames = 100)
            windows.addAll(sample.frames.map { VoiceRelations.Window(base.toLong() + it.offset, it.vector) })
            used = 0; progress(total / 16000); check()
        }
        try {
            AudioDecoder.decode(file) { x, n ->
                check()
                val count = minOf(n, MAX_SECONDS * 16000 - total)
                // Fingerprint decoded PCM, not filename/URI/container headers. Same audio does not add a vote.
                updateDigest(hash, x, count, hashBuffer)
                var off = 0
                while (off < count) {
                    val take = minOf(chunk.size - used, count - off)
                    System.arraycopy(x, off, chunk, used, take); used += take; off += take; total += take
                    if (used == chunk.size) process()
                }
                if (total == MAX_SECONDS * 16000) { limited = true; throw LimitReached() }
            }
        } catch (_: LimitReached) { /* bounded prefix only, decoder closes in its finally */ }
        if (used > 0) process()
        return Decoded(hash.digest().joinToString("") { "%02x".format(it) }, total / 16000.0, limited, windows)
    }

    private fun updateDigest(hash: MessageDigest, samples: FloatArray, count: Int, buffer: ByteArray) {
        var offset = 0
        while (offset < count) {
            val take = minOf(buffer.size / 2, count - offset)
            for (i in 0 until take) {
                require(samples[offset + i].isFinite()) { "音频含无效采样" }
                val value = samples[offset + i].toInt().coerceIn(-32768, 32767)
                buffer[2 * i] = value.toByte()
                buffer[2 * i + 1] = (value shr 8).toByte()
            }
            hash.update(buffer, 0, take * 2)
            offset += take
        }
    }

    /** Recheck the decoded evidence prefix without rerunning the speaker model. */
    fun verifySource(ctx: Context, entry: VoiceRelationStore.Entry, alive: () -> Boolean) {
        val uri = Uri.parse(entry.uri)
        require(uri.scheme == "content" || uri.scheme == "file") { "试听来源无效" }
        val temp = File(ctx.cacheDir, "voice-confirm-input").apply { mkdirs() }
        val file = File(temp, "${UUID.randomUUID()}.audio")
        try {
            val input = if (uri.scheme == "file") {
                val target = File(requireNotNull(uri.path)).canonicalFile
                require(target.parentFile == MicArchive.dir(ctx).canonicalFile && target.extension.lowercase() == "wav") { "原音不在已授权录音目录" }
                target.inputStream()
            } else ctx.contentResolver.openInputStream(uri) ?: error("原音授权已失效")
            input.use { stream -> file.outputStream().use { output ->
                val buffer = ByteArray(65536); var total = 0L
                while (true) {
                    if (!alive()) throw CancellationException()
                    val n = stream.read(buffer); if (n < 0) break
                    total += n
                    require(total <= 256L * 1024 * 1024 && temp.usableSpace > 32L * 1024 * 1024) { "原音过大或空间不足" }
                    output.write(buffer, 0, n)
                }
            } }
            val hash = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(16384); var samples = 0
            try {
                AudioDecoder.decode(file) { pcm, n ->
                    if (!alive()) throw CancellationException()
                    val take = minOf(n, MAX_SECONDS * 16000 - samples)
                    updateDigest(hash, pcm, take, buffer); samples += take
                    if (samples == MAX_SECONDS * 16000) throw LimitReached()
                }
            } catch (_: LimitReached) { }
            val actual = hash.digest().joinToString("") { "%02x".format(it) }
            require(actual == entry.id) { "原录音内容已改变，请重新分析并试听；未保存声纹" }
        } finally { file.delete() }
    }
    fun run(ctx: Context, uris: List<Uri>, alive: () -> Boolean, progress: (String) -> Unit): VoiceRelationStore.Report {
        require(uris.size in 1..8) { "每次请选择 1 到 8 段录音" }
        val self = VoiceRelationStore.currentSelf(ctx); val anchor = VoiceRelationStore.anchor(self)
        val store = VoiceRelationStore.of(ctx); val old = store.read()
        val entries = linkedMapOf<String, VoiceRelationStore.Entry>()
        if (old?.model == self.model && old.anchor == anchor) old.entries.forEach { entries[it.id] = it }
        val known = VoiceLibrary.of(ctx).all().filter { !it.self && it.model == self.model }.associate { it.id to it.vectors }
        val temp = File(ctx.cacheDir, "voice-relation-input").apply { mkdirs() }
        // Only abandoned copies in this feature-owned temporary directory; never original recordings.
        temp.listFiles()?.filter { it.name.matches(Regex("[0-9a-f-]{36}\\.audio")) }?.forEach { it.delete() }
        VoiceEngine(File(LocalAsr.modelDir(ctx), "spk.tflite")).use { engine ->
            val micDir = MicArchive.dir(ctx).canonicalFile
            for ((index, uri) in uris.withIndex()) {
                if (!alive()) throw CancellationException()
                val isMicFile = uri.scheme == "file"
                require(uri.scheme == "content" || isMicFile) { "请通过系统文件选择器或本应用现场录音列表选择录音" }
                var title = "所选录音 ${index + 1}"
                val micTarget = if (isMicFile) {
                    val f = File(requireNotNull(uri.path)).canonicalFile
                    require(f.parentFile == micDir && f.extension.lowercase() == "wav" && f.isFile) {
                        "仅支持系统文件选择器或本应用私有现场录音 WAV"
                    }
                    title = runCatching { MicArchive.get(ctx, f.nameWithoutExtension).optString("title") }
                        .getOrNull()?.takeIf { it.isNotBlank() } ?: f.name
                    f
                } else {
                    runCatching { ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                        if (it.moveToFirst()) title = it.getString(0)?.take(120) ?: title
                    } }
                    null
                }
                val file = File(temp, "${UUID.randomUUID()}.audio")
                val entry = try {
                    progress("第 ${index + 1}/${uris.size} 段 · 正在读取所选录音")
                    val inStream = if (micTarget != null) micTarget.inputStream() else ctx.contentResolver.openInputStream(uri)!!
                    inStream.use { input -> file.outputStream().use { out ->
                        val bytes = ByteArray(65536); var copied = 0L
                        while (true) {
                            if (!alive()) throw CancellationException()
                            val n = input.read(bytes); if (n < 0) break
                            copied += n; require(copied <= 256L * 1024 * 1024 && temp.usableSpace > 32L * 1024 * 1024) { "文件超过 256 MB 或空间不足" }
                            out.write(bytes, 0, n)
                        }
                    } }
                    val d = decode(file, engine, alive) { progress("第 ${index + 1}/${uris.size} 段 · 已分析前 $it 秒（每段最多 10 分钟）") }
                    val r = VoiceRelations.analyze(d.id, d.windows, self.vectors, known)
                    VoiceRelationStore.Entry(d.id, title, uri.toString(), d.seconds, d.limited, r.reason, r.evidence)
                } catch (e: CancellationException) { throw e }
                catch (_: Exception) {
                    VoiceRelationStore.Entry("failed-" + VoiceRelationStore.digest(uri.toString().toByteArray()), title, uri.toString(), 0.0, false,
                        "无法读取或分析，请检查文件权限、格式及空间后重新选择", null)
                } finally { file.delete() }
                val merged = VoiceRelationStore.mergeEntries(entries.values.toList(), entry)
                entries.clear(); merged.forEach { entries[it.id] = it }
            }
        }
        if (!alive()) throw CancellationException()
        require(VoiceRelationStore.anchor(VoiceRelationStore.currentSelf(ctx)) == anchor) { "本人声纹或模型已变更，本次结果未保存，请重新分析" }
        return VoiceRelationStore.Report(self.model, anchor, entries.values.toList())
    }

    /**
     * Extracts CAM++ vectors from a user-confirmed solo speech segment `[startSec, startSec + durationSec]`
     * of a call and appends its centroid as a supplementary self-anchor in [VoiceLibrary].
     */
    fun enrollSelfCallSegment(ctx: Context, uri: Uri, startSec: Double, durationSec: Double, alive: () -> Boolean): VoiceLibrary.Profile {
        require(startSec in 0.0..(MAX_SECONDS - 8.0) && durationSec in 8.0..45.0 && startSec + durationSec <= MAX_SECONDS) {
            "请选择前 10 分钟内开始时间 ≥ 0 秒、时长 8–45 秒的本人独白片段"
        }
        fun checkAlive() { if (!alive()) throw CancellationException() }
        checkAlive()
        val anchor = VoiceRelationStore.anchor(VoiceRelationStore.currentSelf(ctx))
        val modelHash = VoiceLibrary.modelHash(ctx)
        val micDir = MicArchive.dir(ctx).canonicalFile
        val temp = File(ctx.cacheDir, "voice-relation-input").apply { mkdirs() }
        val file = File(temp, "${UUID.randomUUID()}.audio")
        try {
            val inStream = if (uri.scheme == "file") {
                val f = File(requireNotNull(uri.path)).canonicalFile
                require(f.parentFile == micDir && f.isFile) { "仅支持已授权录音或本应用现场录音" }
                f.inputStream()
            } else {
                ctx.contentResolver.openInputStream(uri) ?: error("无法读取原录音文件，请重新选择")
            }
            inStream.use { input -> file.outputStream().use { out ->
                val bytes = ByteArray(65536); var copied = 0L
                while (true) {
                    checkAlive()
                    val n = input.read(bytes); if (n < 0) break
                    copied += n
                    require(copied <= 256L * 1024 * 1024 && temp.usableSpace > 32L * 1024 * 1024) { "文件过大或空间不足" }
                    out.write(bytes, 0, n)
                }
            } }
            val startSample = (startSec * 16000.0).toInt()
            val targetSamples = (durationSec * 16000.0).toInt()
            val slice = FloatArray(targetSamples)
            var seen = 0
            var written = 0
            try {
                AudioDecoder.decode(file) { x, n ->
                    checkAlive()
                    val segStart = seen
                    val segEnd = seen + n
                    seen = segEnd
                    val copyFrom = maxOf(startSample, segStart)
                    val copyTo = minOf(startSample + targetSamples, segEnd)
                    if (copyTo > copyFrom) {
                        val count = copyTo - copyFrom
                        System.arraycopy(x, copyFrom - segStart, slice, written, count)
                        written += count
                    }
                    if (written >= targetSamples) throw LimitReached()
                }
            } catch (_: LimitReached) { }
            require(written >= 8 * 16000) { "所选时间段超出录音长度或不足 8 秒" }
            val actualPcm = if (written == slice.size) slice else slice.copyOf(written)
            val sample = VoiceEngine(File(LocalAsr.modelDir(ctx), "spk.tflite")).use { engine ->
                engine.extract(actualPcm, minAudibleFrames = 80)
            }
            checkAlive()
            require(VoiceLibrary.modelHash(ctx) == modelHash &&
                VoiceRelationStore.anchor(VoiceRelationStore.currentSelf(ctx)) == anchor) { "本人声纹或模型已改变，未保存，请重新核对" }
            return VoiceLibrary.of(ctx).appendSelfAnchor(modelHash, sample.vectors)
        } finally {
            file.delete()
        }
    }
}

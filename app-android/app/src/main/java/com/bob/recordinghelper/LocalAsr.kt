package com.bob.recordinghelper

import android.content.Context
import com.bob.recordinghelper.asr.Frontend
import com.bob.recordinghelper.asr.SenseVoice
import com.bob.recordinghelper.asr.SpeakerEmbedder
import com.bob.recordinghelper.asr.SpeakerTracker
import com.bob.recordinghelper.asr.Transcriber
import java.io.File

/**
 * 手机本地转写。模型通过 ModelSets 的完整版本目录启用；旧安装在第一次成功升级前保持原路径。
 * 引擎按芯片排序：高通先试 QNN（Hexagon NPU，需要 snapdragon 版安装包里的 QNN 库），联发科先试 NeuroPilot，
 * 然后系统 NNAPI，最后 CPU。厂商库崩溃会直接带走进程、Java 层接不住，
 * 所以用引擎期间一直留着标记文件，用完再删；下次启动发现标记还在，就查退出原因决定要不要停用该引擎。
 * 一批录音共用一个 [Session]，并在进程内保活缓存：模型只加载一次，后续转写立即可用（0 ms 启动）。
 * 可选 CAM++ 在 CPU 上区分说话人；只使用本机明确授权录入且模型指纹兼容的声纹库。
 */
object LocalAsr {
    private val MODEL_FILES = listOf("sv.tflite", "tokens.json", "am.mvn")
    private val cacheLock = Any()
    @Volatile private var cachedSession: Session? = null
    @Volatile private var cachedKey: String = ""

    /** [initMs]: loading the model and preparing the engine (NPU compile, or its cache); 0 for later files of a session. */
    data class Outcome(val result: Transcriber.Result, val engine: SenseVoice.Engine, val initMs: Long) {
        val engineLabel: String get() = if (result.cpuFallbackSegments == 0) engine.name
            else "${engine.name} + CPU 数值复核 ${result.cpuFallbackSegments} 段"
    }

    /** A loaded model on one engine, for transcribing a batch of recordings. Not thread-safe; close when done. */
    class Session internal constructor(
        private val frontend: Frontend,
        private val model: SenseVoice,
        private val marker: File,
        private val embedder: SpeakerEmbedder? = null,
        private var library: Map<String, List<FloatArray>> = emptyMap(),
        private val extraWorkers: List<SenseVoice> = emptyList(),
        private var speakerIssue: String? = null,
        private val pooled: Boolean = false,
    ) : java.io.Closeable {
        val engine: SenseVoice.Engine get() = model.engine
        val concurrency: Int get() = 1 + extraWorkers.size
        private var initPending = model.initMs + extraWorkers.sumOf { it.initMs }
        @Volatile internal var closedUnderlying = false
            private set

        /** Speaker separation available (spk.tflite loaded). */
        val speakersOn: Boolean get() = embedder != null

        /** Where the speaker model runs ("QNN" / "CPU"), "" when off. */
        val speakerDevice: String get() = embedder?.device ?: ""
        val libraryNames: Int get() = library.size

        internal fun reactivate(newLibrary: Map<String, List<FloatArray>>, newSpeakerIssue: String?) {
            marker.writeText(System.currentTimeMillis().toString())
            library = newLibrary
            speakerIssue = newSpeakerIssue
        }

        /** Fixed-window preview for the microphone recorder, using the same frontend as file transcription. */
        fun transcribePcm(pcm: FloatArray): String {
            require(pcm.size <= com.bob.recordinghelper.asr.Segmenter.MAX_SAMPLES)
            if (pcm.size < 3200 || Transcriber.isSilent(pcm, pcm.size)) return ""
            val padded = com.bob.recordinghelper.asr.Segmenter.padded(pcm, pcm.size)
            return model.runFlat(frontend.featuresFlat(padded)).trim()
        }

        fun transcribe(
            audio: File,
            onSegment: (Transcriber.Segment) -> Unit = {},
            onLive: (Transcriber.Live) -> Unit = {},
            checkpoint: com.bob.recordinghelper.asr.AsrCheckpoint? = null,
        ): Outcome {
            val tracker = embedder?.let { SpeakerTracker(it) }
            val r = Transcriber(frontend, model, tracker, library, onLive, checkpoint, extraWorkers).transcribe(audio, onSegment)
            return Outcome(if (speakerIssue == null) r else r.copy(speakerError = speakerIssue), model.engine, initPending).also { initPending = 0 }
        }

        override fun close() {
            // Always clear the active crash marker when a transcription session ends so idle process kills never poison the engine.
            marker.delete()
            if (pooled) return
            destroyUnderlying()
        }

        internal fun destroyUnderlying() {
            if (closedUnderlying) return
            closedUnderlying = true
            extraWorkers.forEach { runCatching { it.close() } }
            runCatching { model.close() }
            runCatching { embedder?.close() }
            marker.delete()
        }
    }

    fun modelDir(ctx: Context): File = com.bob.recordinghelper.local.ModelSets.directory(ctx, "asr")

    /** Local LLM for polishing transcripts: one *.gguf here (Qwen3.5-4B on phones, 9B on the 24 GB tablet). */
    fun llmDir(ctx: Context): File = com.bob.recordinghelper.local.ModelSets.directory(ctx, "llm")

    fun modelReady(ctx: Context): Boolean = MODEL_FILES.all { File(modelDir(ctx), it).length() > 0 }

    /** Frees the warm cached ASR session (e.g. before loading a 2.4 GB local LLM or switching models). */
    fun evictCached() = synchronized(cacheLock) {
        cachedSession?.destroyUnderlying()
        cachedSession = null
        cachedKey = ""
    }

    /** Loads the model on the first engine that comes up (see [usableEngines]), reusing the warm cached session when compatible. */
    fun open(ctx: Context, cpuOnly: Boolean = false, loadSpeakers: Boolean = true): Session = synchronized(cacheLock) {
        val dir = modelDir(ctx)
        val engines = if (cpuOnly) listOf(SenseVoice.Engine.CPU) else usableEngines(ctx)
        val requestedConcurrency = if (cpuOnly) 1 else com.bob.recordinghelper.local.LocalSettings.asrConcurrency(ctx)
        val spkFile = File(dir, "spk.tflite")
        val key = "${dir.absolutePath}|${File(dir, "sv.tflite").lastModified()}|${spkFile.lastModified()}|${engines.firstOrNull()}|$cpuOnly|$loadSpeakers|$requestedConcurrency"
        val existing = cachedSession
        if (existing != null && !existing.closedUnderlying && cachedKey == key) {
            var speakerIssue: String? = null
            val lib = if (existing.speakersOn && loadSpeakers) {
                try { com.bob.recordinghelper.local.VoiceLibrary.compatible(ctx).mapKeys { "疑似${it.key}" } }
                catch (e: Exception) { speakerIssue = "声纹库不可用：${e.message}；未标注人物身份"; emptyMap() }
            } else emptyMap()
            existing.reactivate(lib, speakerIssue)
            return existing
        }
        existing?.destroyUnderlying()
        cachedSession = null
        cachedKey = ""
        // Free any warm 2.4 GB local LLM before allocating ASR/NPU buffers.
        com.bob.recordinghelper.llm.LlmEngine.evictCached()

        val frontend = Frontend.load(File(dir, "am.mvn"))
        var initError: Throwable? = null
        for (engine in engines) {
            val marker = File(ctx.filesDir, "asr-trying-${engine.name}")
            marker.writeText(System.currentTimeMillis().toString())
            try {
                val model = SenseVoice(File(dir, "sv.tflite"), File(dir, "tokens.json"), engine,
                    File(ctx.filesDir, "npucache"), ctx.applicationInfo.nativeLibraryDir)
                val extraWorkers = ArrayList<SenseVoice>()
                if (requestedConcurrency > 1 && hasEnoughMemoryForExtraWorkers(ctx, requestedConcurrency)) {
                    for (w in 1 until requestedConcurrency) {
                        val worker = runCatching { model.createWorker() }.getOrNull() ?: break
                        extraWorkers.add(worker)
                    }
                }
                var speakerIssue: String? = null
                val spk = spkFile.takeIf { loadSpeakers && it.length() > 0 }?.let {
                    // CPU only: CAM++ on the Qualcomm HTP next to SenseVoice failed at run time (graph execute 1003 /
                    // 1007 on the Mi Pad 8 Pro, even with the two invokes serialised) and took SenseVoice down with it
                    try { SpeakerEmbedder(it) } catch (e: Exception) {
                        speakerIssue = "声纹模型不可用：${e.message}；继续纯文字转写"
                        null
                    }
                }
                val lib = if (spk != null) {
                    try { com.bob.recordinghelper.local.VoiceLibrary.compatible(ctx).mapKeys { "疑似${it.key}" } }
                    catch (e: Exception) { speakerIssue = "声纹库不可用：${e.message}；未标注人物身份"; emptyMap() }
                } else emptyMap()
                if (loadSpeakers) com.bob.recordinghelper.local.LocalSettings.prefs(ctx).edit().apply {
                    if (speakerIssue == null) remove("speakerModelError") else putString("speakerModelError", speakerIssue)
                }.apply()
                val session = Session(frontend, model, marker, spk, lib, extraWorkers, speakerIssue, pooled = true)
                cachedSession = session
                cachedKey = "${dir.absolutePath}|${File(dir, "sv.tflite").lastModified()}|${spkFile.lastModified()}|$engine|$cpuOnly|$loadSpeakers|$requestedConcurrency"
                return session
            } catch (t: Throwable) {
                marker.delete()
                initError = t
            }
        }
        throw IllegalStateException("没有可用的转写引擎：${initError?.message}", initError)
    }

    /** One file with its own session (probe / one-off use). */
    fun transcribe(ctx: Context, audio: File, onSegment: (Transcriber.Segment) -> Unit = {}): Outcome =
        open(ctx).use { it.transcribe(audio, onSegment) }

    /** Acceleration requires an explicit choice; a cache proves compilation, not recognition quality. */
    fun isAccelerated(ctx: Context): Boolean =
        com.bob.recordinghelper.local.LocalSettings.prefs(ctx).getBoolean("asrAcceleration", false)

    /** Requires at least 1.5 GiB available system memory before allocating extra SenseVoice worker sessions. */
    private fun hasEnoughMemoryForExtraWorkers(ctx: Context, requested: Int): Boolean = runCatching {
        val am = ctx.getSystemService(android.app.ActivityManager::class.java) ?: return false
        val info = android.app.ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        val minAvailBytes = (1536L + (requested - 1) * 256L) * 1024L * 1024L
        !info.lowMemory && info.availMem >= minAvailBytes
    }.getOrDefault(false)

    /**
     * 按芯片排好序的引擎，去掉曾把进程搞崩的。残留的 trying 标记只说明进程死在了引擎里；
     * 被强行停止、被杀后台、低内存回收也会留下它，所以要查系统记录的退出原因，只有崩溃才停用。
     * 停用记的是当时的安装时间，App 一更新就自动重试。
     */
    fun usableEngines(ctx: Context): List<SenseVoice.Engine> {
        val installed = installTime(ctx)
        val accelerated = isAccelerated(ctx)
        return (if (accelerated) engineOrder() else listOf(SenseVoice.Engine.CPU)).filter { e ->
            val trying = File(ctx.filesDir, "asr-trying-${e.name}")
            val bad = File(ctx.filesDir, "asr-bad-${e.name}")
            if (trying.exists()) {
                // A previous APK's marker must not poison the new install. An unrelated Java
                // foreground-service crash must not blacklist a healthy speech engine either.
                if (trying.lastModified() >= installed && diedOfCrash(ctx, trying.lastModified())) bad.writeText(installed.toString())
                trying.delete()
            }
            !(bad.exists() && bad.readText().trim() == installed.toString())
        }
    }

    private fun installTime(ctx: Context): Long =
        ctx.packageManager.getPackageInfo(ctx.packageName, 0).lastUpdateTime

    /** 标记之后的第一次进程退出是不是崩溃。Android 11 以下查不到原因，按崩溃处理（宁可退回 CPU）。 */
    private fun diedOfCrash(ctx: Context, since: Long): Boolean {
        if (android.os.Build.VERSION.SDK_INT < 30) return true
        val am = ctx.getSystemService(android.app.ActivityManager::class.java)
        val exit = am.getHistoricalProcessExitReasons(ctx.packageName, 0, 10)
            .filter { it.timestamp >= since }
            .minByOrNull { it.timestamp } ?: return false
        return exit.reason == android.app.ApplicationExitInfo.REASON_CRASH_NATIVE
    }

    /** Build.SOC_MANUFACTURER（Android 12+）：高通报 "QTI"，联发科报 "Mediatek"；更老的系统看 Build.HARDWARE。 */
    private fun engineOrder(): List<SenseVoice.Engine> {
        val soc = (if (android.os.Build.VERSION.SDK_INT >= 31) android.os.Build.SOC_MANUFACTURER else android.os.Build.HARDWARE)
            .orEmpty().lowercase()
        val npu = when {
            "qti" in soc || "qualcomm" in soc || soc.startsWith("qcom") -> listOf(SenseVoice.Engine.QNN)
            "mediatek" in soc || soc.startsWith("mt") -> listOf(SenseVoice.Engine.NEURON)
            else -> emptyList()
        }
        return npu + SenseVoice.Engine.NNAPI + SenseVoice.Engine.CPU
    }

    fun status(ctx: Context): String = buildString {
        // 这里不碰 NpuBridge：加载厂商库可能崩，只在有崩溃标记保护的 transcribe() 里加载
        append(if (modelReady(ctx)) "语音资源：已安装，处理时验证运行时" else "语音资源：未完整安装或启用记录损坏，请到模型中心检查")
        val dir = modelDir(ctx)
        if (File(dir, "spk.tflite").length() > 0) {
            append("\n声纹资源：已安装，兼容性在加载时检查")
            com.bob.recordinghelper.local.LocalSettings.prefs(ctx).getString("speakerModelError", null)?.let { append("\n").append(it) }
        }
        append(if (Prefs.autoCorrection(ctx)) "\n转写后逐处校对：已开启，使用所选整理模型；在线需另行授权" else "\n转写后逐处校对：已关闭")
        append("\nSenseVoice 不支持姓名热词提示；错名通过转写后的上下文校对提出，原文保留")
        if (!KeepAwake.unrestricted(ctx)) append("\n⚠ 未关闭电池优化：熄屏后可能停止转写/润色")
        val installed = installTime(ctx).toString()
        val bad = SenseVoice.Engine.entries.filter {
            val f = File(ctx.filesDir, "asr-bad-${it.name}")
            f.exists() && f.readText().trim() == installed
        }
        if (bad.isNotEmpty()) append("\n已停用（曾崩溃，更新 App 后重试）：").append(bad.joinToString { it.name })
        Prefs.lastAsr(ctx)?.let { append("\n上次：").append(it) }
    }
}

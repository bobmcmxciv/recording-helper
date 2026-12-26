package com.bob.recordinghelper

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import kotlin.concurrent.thread

/**
 * 试转：在手机上把一个录音完整转写一遍（含说话人区分），过程显示在转写过程页，结果写到
 * files/trial/<文件名>.result.json，不上传任何东西。录音只能来自 App 自己的 files/trial/ 目录
 * （页面上选的文件会先复制进去；测试时也可以用 adb 放进去，再用 trial 参数打开转写过程页）。
 */
object TrialAsr {
    private const val TAG = "RhTrial"

    @Volatile var running = false
        private set
    @Volatile private var foregroundFailure: String? = null
    @Volatile private var activeModel: com.bob.recordinghelper.llm.TextModel? = null
    @Volatile private var activePolisher: com.bob.recordinghelper.llm.Polisher? = null

    fun dir(ctx: Context): File = File(ctx.getExternalFilesDir(null), "trial").apply { mkdirs() }

    /** [name] is a bare file name inside [dir]; anything else is refused. Returns false when it cannot start. */
    fun start(ctx: Context, name: String): Boolean {
        if (running || name.isEmpty() || '/' in name || '\\' in name || name.startsWith(".")) return false
        val f = File(dir(ctx), name)
        if (!f.isFile || !LocalAsr.modelReady(ctx)) return false
        running = true
        foregroundFailure = null
        val app = ctx.applicationContext
        thread(name = "asr-trial") {
            val t0 = System.currentTimeMillis()
            var trialResult: JSONObject? = null
            try {
                KeepAwake.acquire(app, "试转：$name") {
                    foregroundFailure = it
                    activePolisher?.cancel()
                    activeModel?.cancel()
                }
                LiveAsr.begin("试转（不上传）：$name", 1, 1, "", false, 0)
                LiveAsr.phase("读取本地声纹库")
                val vp = "本地声纹库（不联网）"
                LiveAsr.phase("准备引擎（首次使用要为 NPU 编译模型，可能需要几分钟）")
                var polishSrc = ""
                var result: JSONObject? = null
                ModelGate.hold { LocalAsr.open(app).use { s ->
                    KeepAwake.checkAvailable()
                    LiveAsr.begin("试转（不上传）：$name", 1, 1, s.engine.name, s.speakersOn, s.libraryNames)
                    val out = s.transcribe(f, { KeepAwake.checkAvailable() }, LiveAsr::on)
                    val r = out.result
                    KeepAwake.checkAvailable()
                    val secs = (System.currentTimeMillis() - t0) / 1000.0
                    val o = JSONObject()
                        .put("file", name).put("engine", out.engine.name).put("audio_s", r.audioSeconds)
                        .put("effective_backend", out.engineLabel).put("cpu_fallback_segments", r.cpuFallbackSegments)
                        .put("wall_s", secs).put("init_ms", out.initMs).put("model_ms", r.modelMs)
                        .put("feature_ms", r.featureMs).put("total_ms", r.totalMs).put("silent", r.silentSegments)
                        .put("speakers", r.speakerCount).put("speaker_ms", r.speakerMs)
                        .put("speaker_wait_ms", r.speakerWaitMs).put("speaker_error", r.speakerError ?: JSONObject.NULL)
                        .put("text", r.text).put("voiceprints", vp)
                    trialResult = o
                    o.put("segments", JSONArray().apply {
                        r.speakerSegments.forEach { put(JSONObject().put("start", it.start).put("end", it.end).put("speaker", it.speaker).put("text", it.text)) }
                    })
                    polishSrc = r.uploadText
                    result = o
                    File(dir(app), "$name.result.json").apply { writeText(o.toString(1)); setReadable(true, false) }
                    val line = ("试转完成：%s，%.0f 秒录音用时 %.1f 秒（准备引擎 %.1f 秒，模型 %.1f 秒，声纹（%s）%.1f 秒，" +
                        "最后等声纹 %.1f 秒），说话人 %d 人，%d 段").format(out.engineLabel, r.audioSeconds, secs,
                        out.initMs / 1000.0, r.modelMs / 1000.0, s.speakerDevice, r.speakerMs / 1000.0, r.speakerWaitMs / 1000.0,
                        r.speakerCount, r.speakerSegments.size) +
                        (r.speakerError?.let { "；说话人区分出错：${it.take(160)}" } ?: "") + "；声纹库：$vp；未上传"
                    android.util.Log.i(TAG, line)
                    LiveAsr.finish(line)
                } }
                // with a local LLM: polish the result right away, after the ASR models are closed (HyperOS kills
                // an app above ~6 GB PSS, and a large LLM next to SenseVoice and CAM++ goes over it)
                val o = result
                if (o != null && Prefs.autoCorrection(app) && com.bob.recordinghelper.llm.LlmSettings.mode(app) == com.bob.recordinghelper.llm.LlmSettings.MODE_LOCAL) com.bob.recordinghelper.llm.LlmEngine.modelIn(LocalAsr.llmDir(app))?.let { mf ->
                    if (polishSrc.isNotBlank()) {
                        val trialId = "trial:$name"
                        val trialTitle = "试转：$name"
                        val localLabel = "本地大模型 ${mf.nameWithoutExtension}"
                        try {
                            val loadMsg = "正在加载 $localLabel（${Progress.human(mf.length())} · CPU 4 核准备中）…"
                            com.bob.recordinghelper.local.AnalysisState.onPhase(trialId, loadMsg, title = trialTitle, model = localLabel)
                            LiveAsr.polishBegin(trialTitle, localLabel)
                            ModelGate.hold { com.bob.recordinghelper.llm.LlmEngine.load(mf).use { eng ->
                                activeModel = eng
                                KeepAwake.checkAvailable()
                                val modelLabel = "本地大模型 ${eng.name}"
                                LiveAsr.polishBegin(trialTitle, modelLabel)
                                val ledgerId = "rec-trial-" + com.bob.recordinghelper.local.TranscriptCorrections.hash(name).take(32)
                                val ledgerRevision = com.bob.recordinghelper.local.CorrectionStore.revision(app, ledgerId)
                                val polisher = com.bob.recordinghelper.llm.Polisher(eng, com.bob.recordinghelper.local.PeopleLibrary.load(app), trialTitle, modelLabel, { true })
                                activePolisher = polisher
                                val p = polisher.polish(polishSrc) {
                                    KeepAwake.checkAvailable()
                                    val polishPhase = if (it.partial.isEmpty()) {
                                        "正在预填充第 ${it.chunk + 1}/${it.chunks} 段原文（CPU 4 核计算中）…"
                                    } else {
                                        "正在流式润色第 ${it.chunk + 1}/${it.chunks} 段（已生成 ${it.partial.length} 字）…"
                                    }
                                    LiveAsr.polishProgress(it.chunk, it.chunks, it.partial, polishPhase)
                                    com.bob.recordinghelper.local.AnalysisState.onPhase(trialId, polishPhase, title = trialTitle, model = modelLabel)
                                    if (it.partial.isNotEmpty()) com.bob.recordinghelper.local.AnalysisState.onStreamReplace(trialId, it.partial)
                                }
                                KeepAwake.checkAvailable()
                                com.bob.recordinghelper.local.CorrectionStore.save(app, ledgerId, polishSrc, p.document, ledgerRevision)
                                LiveAsr.polishDone("试转校对完成（${p.chunks} 段；${p.document.reviewSummary()}${p.conflictNote}）", p.text)
                                o.put("polished", p.text).put("polish_model", eng.name).put("polish_ms", p.ms)
                                    .put("polish_chunks", p.chunks).put("correction_count", p.document.edits.size)
                                    .put("correction_pending", p.document.edits.count { it.status == "pending" })
                                    .put("correction_blocked", p.document.edits.count { it.status == "blocked" })
                                    .put("polish_source", polishSrc)
                            } }
                        } catch (t: Throwable) {
                            if (t is InterruptedException || foregroundFailure != null) throw t
                            o.put("polish_error", t.toString())
                            LiveAsr.polishDone("试转润色失败：${t.message?.take(80)}")
                        } finally {
                            activePolisher = null
                            activeModel = null
                            com.bob.recordinghelper.local.AnalysisState.onJobFinished(trialId)
                        }
                    }
                    File(dir(app), "$name.result.json").apply { writeText(o.toString(1)); setReadable(true, false) }
                }
            } catch (t: Throwable) {
                android.util.Log.e(TAG, "trial failed: $name", t)
                File(dir(app), "$name.result.json").apply {
                    val partial = trialResult ?: JSONObject().put("file", name)
                    writeText(partial.put("error", foregroundFailure ?: t.toString()).put("incomplete", true).toString())
                    setReadable(true, false)
                }
                LiveAsr.finish(foregroundFailure ?: "试转失败：${t.message?.take(120)}")
            } finally {
                activePolisher = null
                activeModel = null
                running = false
                KeepAwake.release(app)
            }
        }
        return true
    }
}

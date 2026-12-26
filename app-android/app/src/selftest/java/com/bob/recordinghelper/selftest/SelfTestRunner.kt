package com.bob.recordinghelper.selftest

import android.content.Context
import android.os.Process
import android.os.SystemClock
import androidx.work.WorkManager
import com.bob.recordinghelper.*
import com.bob.recordinghelper.asr.Transcriber
import com.bob.recordinghelper.llm.LlmEngine
import com.bob.recordinghelper.llm.Polisher
import com.bob.recordinghelper.local.*
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.file.Files
import java.util.UUID

/** App-context-owned work survives Activity recreation; no production-package context or shared paths. */
internal object SelfTestRunner {
    data class Request(val action: String, val fixture: String, val runId: String, val text: String,
        val accelerated: Boolean, val speakers: Boolean, val concurrency: Int, val timeoutSeconds: Int,
        val maxTokens: Int = 64, val cancelAfterFirstToken: Boolean = false)
    @Volatile var summary = "选择一个动作后开始。不会自动运行测试套件。"
        private set
    @Volatile var running = false
        private set
    @Volatile private var cancelled = false
    @Volatile private var thread: Thread? = null
    @Volatile private var model: LlmEngine? = null
    @Volatile private var polisher: Polisher? = null
    @Volatile private var queueContext: Context? = null
    private val safeName = Regex("[A-Za-z0-9][A-Za-z0-9._-]{0,95}")

    /** Reject all links, even links that happen to point inside the sandbox today. */
    private fun child(base: File, name: String): File {
        require(safeName.matches(name) && name != "." && name != "..") { "非法文件名/runId" }
        require(base.absoluteFile == base.canonicalFile && !Files.isSymbolicLink(base.toPath())) { "拒绝链接目录" }
        val file = File(base, name)
        require(!Files.isSymbolicLink(file.toPath()) && file.absoluteFile == file.canonicalFile && file.canonicalFile.parentFile == base) { "拒绝链接或越界路径" }
        return file
    }
    private fun dir(base: File, name: String): File = child(base, name).also {
        require(it.isDirectory || it.mkdir()) { "无法创建目录 $name" }
    }
    private fun input(base: File, name: String): File = child(base, name).also {
        require(it.isFile && it.length() > 0) { "请明确提供本应用的文件：${it.path}" }
    }
    @Synchronized fun start(ctx: Context, supplied: Request) {
        check(BuildConfig.ISOLATED_SELF_TEST && ctx.packageName.endsWith(".selftest"))
        check(!running) { "已有自检运行；请先取消或等待结束" }
        require(supplied.action in setOf("asr", "queue", "polish", "analyze", "local", "regression", "generate")) { "未知动作" }
        require(supplied.concurrency in 1..4 && supplied.timeoutSeconds in 1..21600 && supplied.maxTokens in 1..2048)
        require(supplied.text.length <= 24000) { "合成文本过长" }
        if (supplied.action in setOf("polish", "analyze", "local", "generate")) require(supplied.text.isNotBlank()) { "必须明确提供合成文本" }
        val request = supplied.copy(runId = supplied.runId.ifBlank { "${System.currentTimeMillis()}-${UUID.randomUUID()}" })
        val base = requireNotNull(ctx.getExternalFilesDir(null)) { "本应用外部目录不可用" }.canonicalFile
        val results = dir(base, "results")
        val output = child(results, request.runId)
        require(!output.exists() && output.mkdir()) { "runId 已存在；结果不会覆盖" }
        cancelled = false
        running = true
        summary = "${request.action} · ${request.runId} · 正在启动\n$output"
        thread = Thread({ execute(ctx.applicationContext, base, output, request) }, "rh-isolated-selftest").also { it.start() }
    }
    @Synchronized fun cancel() {
        if (!running) return
        cancelled = true
        polisher?.cancel()
        model?.cancel()
        queueContext?.let { RecordingQueueWorker.cancelActive(it) }
        thread?.interrupt()
    }
    private fun checkRunning(deadline: Long) {
        if (cancelled || Thread.currentThread().isInterrupted) throw InterruptedException("自检已取消")
        check(SystemClock.elapsedRealtime() < deadline) { "自检超时，未宣称完成" }
        KeepAwake.checkAvailable()
    }
    private fun execute(ctx: Context, base: File, output: File, request: Request) {
        val started = SystemClock.elapsedRealtime()
        val deadline = started + request.timeoutSeconds * 1000L
        val report = JSONObject().put("schema", 1).put("action", request.action).put("runId", request.runId)
            .put("package", ctx.packageName).put("uid", Process.myUid()).put("state", "running")
            .put("database", ctx.getDatabasePath("selftest-local-v2.db").path)
            .put("outputDir", output.path).put("requestedAcceleration", request.accelerated)
            .put("requestedSpeakers", request.speakers).put("requestedConcurrency", request.concurrency)
        fun event(type: String, data: JSONObject) {
            if (type == "queueTerminal") report.put("result", data)
            data.put("event", type).put("elapsedMs", SystemClock.elapsedRealtime() - started)
            child(output, "events.jsonl").appendText(data.toString() + "\n")
            summary = "${request.action} · ${request.runId}\n${data.toString(2)}\n$output"
        }
        fun save() { child(output, "result.json").writeText(report.toString(2)) }
        try {
            save()
            // Configure only preferences belonging to this distinct UID. No scan, sync or online fallback.
            LocalSettings.prefs(ctx).edit().putBoolean("initialized", true).putBoolean("sync", false)
                .putBoolean("sharedBackupConsent", false).putBoolean("asrAcceleration", request.accelerated).commit()
            LocalSettings.setAsrConcurrency(ctx, request.concurrency)
            Prefs.disableAutoScan(ctx)
            AnalysisWorker.setPaused(ctx, true)
            check(StateMirror.mirrorDirs(ctx).all { it.canonicalPath.startsWith(base.path + File.separator) })
            if (request.action == "queue") {
                val terminal = queue(ctx, base, output, request, deadline, ::event)
                report.put("result", terminal)
                check(terminal.getString("state") == "done") { "生产队列失败：${terminal.optString("error")}" }
            } else {
                val result = KeepAwake.hold(ctx, "隔离自检：${request.action}", { cancel() }) {
                    event("foreground", JSONObject().put("active", KeepAwake.active()).put("text", KeepAwake.text))
                    ModelGate.hold {
                        checkRunning(deadline)
                        when (request.action) {
                            "asr" -> asr(ctx, base, request, deadline, ::event)
                            "regression" -> regression(ctx, request)
                            "generate" -> generate(base, request, deadline, ::event)
                            else -> local(ctx, base, request, deadline, ::event)
                        }
                    }
                }
                report.put("result", result)
            }
            checkRunning(deadline)
            report.put("state", "completed")
        } catch (e: Throwable) {
            report.put("state", if (cancelled || e is InterruptedException) "cancelled" else "failed")
                .put("error", e.message ?: e.javaClass.name).put("errorType", e.javaClass.name)
            when (e) {
                is LlmEngine.GenerationException -> report.put("partialOutput", e.partialOutput)
                is LlmEngine.GenerationCancelledException -> report.put("partialOutput", e.partialOutput)
            }
            model?.let { engine -> runCatching { report.put("lastLlmStats", stats(engine)) } }
        } finally {
            // Only the processing thread frees native state, after native invocation/callbacks return.
            // Queue worker owns its model lease and wake lock; do not evict underneath it.
            if (request.action != "queue") synchronized(this) {
                runCatching { model?.close() }
                model = null; polisher = null
                runCatching { LocalAsr.evictCached() }
                runCatching { LlmEngine.evictCached() }
            }
            queueContext = null
            Thread.interrupted()
            report.put("elapsedMs", SystemClock.elapsedRealtime() - started)
                .put("foregroundActiveAtExit", KeepAwake.active())
            val writeError = runCatching { save() }.exceptionOrNull()
            summary = report.toString(2) + (writeError?.let { "\n结果写入失败：${it.message}" } ?: "")
            synchronized(this) { thread = null; running = false }
        }
    }
    private fun fixture(base: File, request: Request): File {
        require(request.fixture.endsWith(".wav", ignoreCase = true)) { "只接受明确选择的公开 WAV fixture" }
        return input(dir(base, "fixtures"), request.fixture)
    }
    private fun asrModels(ctx: Context, base: File, speakers: Boolean) {
        val asr = dir(base, "asr")
        listOf("sv.tflite", "tokens.json", "am.mvn").forEach { input(asr, it) }
        if (speakers || File(asr, "spk.tflite").exists()) input(asr, "spk.tflite")
        require(LocalAsr.modelDir(ctx).canonicalFile == asr.canonicalFile) { "只接受本应用 asr/ 显式模型，不接受活动指针或其他目录" }
    }
    private fun segment(s: Transcriber.Segment) = JSONObject().put("start", s.start).put("end", s.end).put("text", s.text).put("speaker", s.speaker)
    private fun asr(ctx: Context, base: File, request: Request, deadline: Long, event: (String, JSONObject) -> Unit): JSONObject {
        asrModels(ctx, base, request.speakers)
        val audio = fixture(base, request)
        LocalAsr.open(ctx, cpuOnly = !request.accelerated, loadSpeakers = request.speakers).use { session ->
            event("engine", JSONObject().put("engine", session.engine.name).put("speakersOn", session.speakersOn)
                .put("speakerDevice", session.speakerDevice).put("libraryNames", session.libraryNames).put("concurrency", session.concurrency))
            val outcome = session.transcribe(audio, onSegment = { s -> checkRunning(deadline); event("segment", segment(s)) }, onLive = { live ->
                checkRunning(deadline)
                if (live is Transcriber.Live.Piece) event("piece", JSONObject().put("index", live.index).put("start", live.start)
                    .put("end", live.end).put("text", live.text).put("modelMs", live.modelMs))
            })
            val r = outcome.result
            return JSONObject().put("engine", outcome.engineLabel).put("primaryEngine", outcome.engine.name).put("initMs", outcome.initMs).put("fixture", audio.name)
                .put("text", r.text).put("uploadText", r.uploadText).put("audioSeconds", r.audioSeconds)
                .put("modelMs", r.modelMs).put("featureMs", r.featureMs).put("totalMs", r.totalMs)
                .put("silentSegments", r.silentSegments).put("copyMs", r.copyMs).put("invokeMs", r.invokeMs).put("decodeMs", r.decodeMs)
                .put("speakerCount", r.speakerCount).put("speakerMs", r.speakerMs).put("speakerWaitMs", r.speakerWaitMs)
                .put("speakerCandidateCount", r.speakerCandidateCount)
                .put("speakerError", r.speakerError ?: JSONObject.NULL).put("concurrency", r.concurrency)
                .put("cpuFallbackSegments", r.cpuFallbackSegments)
                .put("segments", JSONArray(r.segments.map(::segment))).put("speakerSegments", JSONArray(r.speakerSegments.map(::segment)))
        }
    }
    private fun progress(ctx: Context): JSONObject {
        val live = LiveAsr.snapshot()
        return JSONObject().put("foregroundActive", KeepAwake.active()).put("foregroundText", KeepAwake.text)
            .put("backgroundWorkStatus", LocalSettings.prefs(ctx).getString("backgroundWorkStatus", ""))
            .put("queueStatus", LocalSettings.prefs(ctx).getString("autoImportStatus", ""))
            .put("active", live.active).put("engine", live.engine).put("phase", live.phase).put("pieces", live.pieces)
            .put("audioDone", live.audioDone).put("speakerCount", live.speakerCount).put("summary", live.summary)
    }
    private fun queue(ctx: Context, base: File, output: File, request: Request, deadline: Long, event: (String, JSONObject) -> Unit): JSONObject {
        asrModels(ctx, base, request.speakers)
        val queue = RecordingQueue.of(ctx)
        require(queue.pending() == 0) { "存在未完成的隔离队列；先取消/完成旧任务，不隐式处理其他 fixture" }
        // A unique owned copy prevents historical deduplication from pretending that a new ASR run happened.
        val selected = fixture(base, request)
        val audio = child(output, "input.wav")
        selected.inputStream().use { source -> audio.outputStream().use { source.copyTo(it) } }
        val item = RecordingSource(audio.path, "selftest:${request.runId}", "selftest-${request.runId}.wav", audio.length(), audio.lastModified())
        checkRunning(deadline)
        require(queue.add(item, automatic = false)) { "重复隔离队列键" }
        queueContext = ctx
        var last = ""
        try {
            RecordingQueueWorker.schedule(ctx, 0, append = true)
            while (true) {
                checkRunning(deadline)
                val state = queue.status(item.key)
                val work = WorkManager.getInstance(ctx).getWorkInfosForUniqueWork("recording-queue").get(30, java.util.concurrent.TimeUnit.SECONDS)
                val snapshot = progress(ctx).put("queueKey", item.key).put("state", state)
                    .put("work", JSONArray(work.map { JSONObject().put("id", it.id.toString()).put("state", it.state.name) }))
                val encoded = snapshot.toString()
                if (last != encoded) { event("queue", snapshot); last = encoded }
                if (state in setOf("done", "error") && work.all { it.state.isFinished }) {
                    val recording = RecordingSources.savedRecording(ctx, item)
                    val entries = queue.listEntries(setOf("done", "error"), 1000)
                    val error = entries.firstOrNull { it.key == item.key }?.error.orEmpty()
                    val result = JSONObject().put("queueKey", item.key).put("state", state).put("error", error)
                        .put("recording", recording ?: JSONObject.NULL).put("progress", snapshot)
                    event("queueTerminal", result)
                    return result
                }
                Thread.sleep(500)
            }
        } finally {
            if (queue.status(item.key) !in setOf("done", "error")) {
                RecordingQueueWorker.cancelActive(ctx)
                event("queueTerminal", JSONObject().put("queueKey", item.key).put("state", queue.status(item.key))
                    .put("cancelled", cancelled).put("progress", progress(ctx))
                    .put("recording", RecordingSources.savedRecording(ctx, item) ?: JSONObject.NULL))
                // Drop only this explicit diagnostic claim so a later selected fixture can run.
                queue.removeEntry(ctx, item.key)
            }
        }
    }
    private fun stats(engine: LlmEngine): JSONObject {
        val s = engine.lastStats()
        return JSONObject().put("promptTokens", s.promptTokens).put("generatedTokens", s.generatedTokens)
            .put("prefillMs", s.prefillMs).put("generateMs", s.generateMs)
            .put("forwardSteps", s.forwardSteps).put("speculativeAcceptedTokens", s.speculativeAcceptedTokens)
            .put("speculativeDraftedTokens", s.speculativeDraftedTokens)
            .put("stopReason", s.stopReason.name).put("stopReasonCode", s.stopReason.code)
    }
    private fun generate(base: File, request: Request, deadline: Long, event: (String, JSONObject) -> Unit): JSONObject {
        val engine = LlmEngine.load(input(dir(base, "llm"), "model.gguf"))
        model = engine
        checkRunning(deadline)
        val text = engine.chat("按用户要求简洁回答，不输出思考过程。", request.text, request.maxTokens) { token ->
            checkRunning(deadline)
            event("token", JSONObject().put("text", token))
            if (request.cancelAfterFirstToken) engine.cancel()
        }
        return JSONObject().put("text", text).put("stats", stats(engine))
    }

    private fun local(ctx: Context, base: File, request: Request, deadline: Long, event: (String, JSONObject) -> Unit): JSONObject {
        val file = input(dir(base, "llm"), "model.gguf")
        require(LocalAsr.llmDir(ctx).canonicalFile == file.parentFile!!.canonicalFile) { "只接受本应用 llm/model.gguf" }
        val engine = LlmEngine.load(file)
        model = engine
        checkRunning(deadline)
        val store = LocalStore.of(ctx)
        val date = "2026-11-08T12:00:00+08:00"
        val id = store.transcript("selftest:${request.runId}", "synthetic-${request.runId}", request.text, date)
        val result = JSONObject().put("recordingId", id).put("model", engine.name).put("online", false)
        var document: TranscriptCorrections.Document? = null
        if (request.action != "analyze") {
            val p = Polisher(engine, PeopleCatalog(), "synthetic-${request.runId}", engine.name) { true }
            polisher = p
            var lastChunk = -1
            var emitted = 0
            val polished = p.polish(request.text) { update ->
                checkRunning(deadline)
                if (lastChunk != update.chunk || update.partial.length < emitted) { lastChunk = update.chunk; emitted = 0 }
                val delta = update.partial.substring(emitted)
                emitted = update.partial.length
                event("polish", JSONObject().put("chunk", update.chunk).put("chunks", update.chunks).put("text", delta))
            }
            store.saveCorrection(id, request.text, polished.document, CorrectionStore.revision(ctx, id), request.text) { !cancelled }
            document = polished.document
            result.put("polish", JSONObject().put("text", polished.text).put("document", JSONObject(polished.document.encode()))
                .put("ms", polished.ms).put("chunks", polished.chunks).put("conflictNote", polished.conflictNote).put("stats", stats(engine)))
        }
        if (request.action != "polish") {
            val analysis = LocalAnalysis.analyze(engine, request.text, date, corrections = document,
                onProgress = { n, total -> checkRunning(deadline); event("analysisProgress", JSONObject().put("part", n).put("parts", total)) },
                onToken = { token -> checkRunning(deadline); event("analysisToken", JSONObject().put("text", token)) },
                stopped = { cancelled || Thread.currentThread().isInterrupted || SystemClock.elapsedRealtime() >= deadline })
            store.analyzed(id, document?.rendered(request.text) ?: request.text, analysis,
                CorrectionStore.revision(ctx, id), TranscriptCorrections.hash(request.text)) { !cancelled }
            result.put("analysis", analysis).put("analysisStats", stats(engine))
        }
        return result.put("recording", store.get(id)).put("savedCorrection", CorrectionStore.snapshot(ctx, id, request.text).document?.let { JSONObject(it.encode()) } ?: JSONObject.NULL)
    }
    private fun regression(ctx: Context, request: Request): JSONObject {
        // This deliberately uses Android's platform org.json, not a JVM replacement or a fake model.
        val source = "我们第三三次讨论接口的的设计方案。"
        val segments = TranscriptCorrections.segments(source)
        val raw = """```json
{"edits":[{"segment":${segments.first().id},"before":"第三三次","after":"第三次","kind":"word","personId":null,"reason":"重复字"},{"segment":${segments.first().id},"before":"接口的的设计方案","after":"接口的设计方案","kind":"word","personId":null,"reason":"重复助词"}]}
```"""
        val parsed = JSONObject(LocalAnalysis.extractJson(raw)).getJSONArray("edits")
        check(parsed.getJSONObject(0).isNull("personId") && parsed.getJSONObject(1).isNull("personId"))
        val catalog = PeopleCatalog()
        val edits = TranscriptCorrections.proposals(raw, segments, source, "synthetic-null-regression", catalog, emptyList())
        check(edits.size == 2 && edits.all { it.personId.isEmpty() && it.status != "blocked" }) { "Android personId:null 仍被误判为人物 ID" }
        check(edits.first { it.before == "第三三次" }.status == "pending") { "数量保护必须保留人工核对" }
        check(edits.first { it.before == "接口的的设计方案" }.status == "automatic") { "重复助词应自动修正" }
        val document = TranscriptCorrections.finalized(source, "platform-json-regression", edits, catalog)
        val store = LocalStore.of(ctx)
        val id = store.transcript("selftest:${request.runId}", "null-${request.runId}", source, null)
        store.saveCorrection(id, source, document, CorrectionStore.revision(ctx, id), source)
        val reloaded = requireNotNull(store.get(id))
        val saved = requireNotNull(CorrectionStore.snapshot(ctx, id, source).document)
        check(reloaded.getString("text") == source && reloaded.getString("polished") == document.rendered(source))
        check(saved.encode() == document.encode()) { "校对保存/重读不一致" }
        return JSONObject().put("platformJsonNull", true).put("raw", raw).put("edits", JSONArray(edits.map { it.json() }))
            .put("recording", reloaded).put("reloadedDocument", JSONObject(saved.encode())).put("databaseRoundTrip", true)
    }
}

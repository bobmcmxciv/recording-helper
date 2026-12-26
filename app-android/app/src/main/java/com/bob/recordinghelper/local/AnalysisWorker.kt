package com.bob.recordinghelper.local

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.work.*
import com.bob.recordinghelper.*
import com.bob.recordinghelper.llm.*
import java.util.concurrent.CopyOnWriteArrayList

/** Live state of local/remote note & todo extraction so UI screens can show progress, auto-refresh, and cancel. */
object AnalysisState {
    data class Snapshot(
        val running: Boolean,
        val activeId: String?,
        val phase: String,
        val startedAt: Long,
        val queuedIds: List<String>,
        val urgent: Boolean,
        val activeTitle: String = "",
        val modelLabel: String = "",
        val streamText: String = "",
    )

    private val lock = Any()
    private val queued = LinkedHashSet<String>()
    private val forcePolish = HashSet<String>()
    private val activeIds = LinkedHashSet<String>()
    private val skippedIds = HashSet<String>()
    @Volatile private var activeId: String? = null
    @Volatile private var activeTitle: String = ""
    @Volatile private var modelLabel: String = ""
    @Volatile private var phase: String = ""
    @Volatile private var startedAt: Long = 0L
    @Volatile private var running: Boolean = false
    @Volatile private var urgent: Boolean = false
    @Volatile private var currentChunk: Int = 1
    @Volatile private var totalChunks: Int = 1
    @Volatile private var generatedChars: Int = 0
    private val streamBuf = StringBuilder()
    private val streamPosted = java.util.concurrent.atomic.AtomicBoolean()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private val streamDelivery = Runnable {
        streamPosted.set(false)
        listeners.forEach { it() }
    }

    fun snapshot(): Snapshot = synchronized(lock) {
        Snapshot(
            running = running || activeId != null,
            activeId = activeId,
            phase = if (activeIds.size > 1) "${activeIds.size} 条并行 · $phase" else phase,
            startedAt = startedAt,
            queuedIds = queued.toList(),
            urgent = urgent,
            activeTitle = activeTitle,
            modelLabel = modelLabel,
            streamText = streamBuf.toString(),
        )
    }

    fun isQueued(id: String): Boolean = synchronized(lock) { id in queued }
    fun isActive(id: String): Boolean = synchronized(lock) { id in activeIds }
    fun isQueuedOrActive(id: String): Boolean = isActive(id) || isQueued(id)
    fun isUrgent(): Boolean = urgent
    fun isSkipped(id: String): Boolean = synchronized(lock) { id in skippedIds }
    fun hasActiveJobs(): Boolean = synchronized(lock) { activeIds.isNotEmpty() }
    internal fun isFocused(id: String): Boolean = synchronized(lock) { activeId == null || activeId == id }
    // Only dispatch claims a recording. Progress/focus must leave preparing work retryable.
    internal fun onJobStarted(id: String) {
        synchronized(lock) { activeIds.add(id); queued.remove(id) }
    }

    fun enqueuePriority(targetId: String?, forcePolishTarget: Boolean = false) {
        synchronized(lock) {
            urgent = true
            if (startedAt == 0L) startedAt = System.currentTimeMillis()
            if (targetId != null && targetId.isNotBlank()) {
                skippedIds.remove(targetId)
                if (forcePolishTarget) forcePolish.add(targetId) else forcePolish.remove(targetId)
                if (targetId !in activeIds) {
                    val reordered = LinkedHashSet<String>()
                    reordered.add(targetId)
                    reordered.addAll(queued)
                    queued.clear()
                    queued.addAll(reordered)
                }
            }
            if (!running && activeId == null) {
                phase = "已加入优先队列，正在准备整理模型…"
            }
        }
        notifyListeners()
    }

    fun moveToFront(id: String) {
        synchronized(lock) {
            if (id.isNotBlank() && id !in activeIds) {
                val reordered = LinkedHashSet<String>()
                reordered.add(id)
                reordered.addAll(queued)
                queued.clear()
                queued.addAll(reordered)
                urgent = true
            }
        }
        notifyListeners()
    }

    fun forcePolishRequested(id: String): Boolean = synchronized(lock) { id in forcePolish }
    fun clearForcePolish(id: String) { synchronized(lock) { forcePolish.remove(id) } }

    fun removePriority(id: String): Boolean {
        val removed = synchronized(lock) {
            skippedIds.add(id)
            forcePolish.remove(id)
            val r = queued.remove(id)
            if (queued.isEmpty() && activeIds.isEmpty()) {
                urgent = false
                running = false
                phase = ""
                activeTitle = ""
                streamBuf.setLength(0)
                startedAt = 0L
            }
            r
        }
        if (removed) notifyListeners()
        return removed
    }

    /** Orders explicitly queued recording IDs first (in queue order), followed by remaining candidates. */
    fun pollOrder(candidates: List<org.json.JSONObject>, onlyRequested: Boolean = false): List<org.json.JSONObject> = synchronized(lock) {
        if (queued.isEmpty() && (!onlyRequested || activeId == null)) return if (onlyRequested) emptyList() else candidates
        val byId = candidates.associateBy { it.optString("id") }
        val result = ArrayList<org.json.JSONObject>(candidates.size)
        val seen = HashSet<String>()
        if (onlyRequested) activeId?.let { id -> byId[id]?.let { result.add(it); seen.add(id) } }
        for (id in queued) {
            val match = byId[id]
            if (match != null && seen.add(id)) result.add(match)
        }
        if (onlyRequested) return result
        for (c in candidates) {
            val id = c.optString("id")
            if (seen.add(id)) result.add(c)
        }
        result
    }

    internal fun onWorkerStarted(now: Boolean) {
        synchronized(lock) {
            running = true
            if (now) urgent = true
            if (startedAt == 0L) startedAt = System.currentTimeMillis()
            if (phase.isBlank()) phase = "正在准备整理…"
        }
        notifyListeners()
    }

    internal fun onPhase(id: String?, text: String, title: String = "", model: String = "") {
        synchronized(lock) {
            if (id != null) {
                if (activeId != null && activeId != id) return
            }
            running = true
            if (id != null && id != activeId) {
                activeId = id
                streamBuf.setLength(0)
                generatedChars = 0
                currentChunk = 1
                totalChunks = 1
                startedAt = System.currentTimeMillis()
            } else if (startedAt == 0L) {
                startedAt = System.currentTimeMillis()
            }
            if (title.isNotBlank()) activeTitle = title
            if (model.isNotBlank()) modelLabel = model
            phase = text
        }
        notifyListenersThrottled()
    }

    internal fun onPrefill(id: String?, chunk: Int, chunks: Int, text: String, title: String = "", model: String = "") {
        synchronized(lock) {
            if (id != null) {
                if (activeId != null && activeId != id) return
            }
            running = true
            if (id != null && id != activeId) {
                activeId = id
                startedAt = System.currentTimeMillis()
            } else if (startedAt == 0L) {
                startedAt = System.currentTimeMillis()
            }
            currentChunk = chunk
            totalChunks = maxOf(chunks, 1)
            generatedChars = 0
            if (title.isNotBlank()) activeTitle = title
            if (model.isNotBlank()) modelLabel = model
            phase = text
        }
        notifyListenersThrottled()
    }

    internal fun onToken(id: String?, piece: String, updatePhase: Boolean = true) {
        if (piece.isEmpty()) return
        synchronized(lock) {
            if (id != null && activeId != null && id != activeId) return
            running = true
            if (id != null && activeId == null) activeId = id
            streamBuf.append(piece)
            if (streamBuf.length > 4000) streamBuf.delete(0, streamBuf.length - 3200)
            if (updatePhase) {
                generatedChars += piece.length
                val s = streamBuf.toString()
                val thinking = s.lastIndexOf("<think>") > s.lastIndexOf("</think>")
                val stage = if (thinking) "正在深度思考推理" else "正在流式生成纪要与待办"
                phase = if (totalChunks > 1) {
                    "$stage（第 $currentChunk/$totalChunks 段 · 已生成 $generatedChars 字）…"
                } else {
                    "$stage（已生成 $generatedChars 字）…"
                }
            }
        }
        notifyListenersThrottled()
    }

    internal fun onStreamReplace(id: String?, text: String) {
        synchronized(lock) {
            if (id != null && activeId != null && id != activeId) return
            if (id != null && activeId == null) activeId = id
            streamBuf.setLength(0)
            streamBuf.append(text.takeLast(3200))
        }
        notifyListenersThrottled()
    }

    internal fun onJobFinished(id: String) {
        synchronized(lock) {
            queued.remove(id)
            activeIds.remove(id)
            if (activeId == id) {
                activeId = activeIds.firstOrNull()
                activeTitle = ""
                streamBuf.setLength(0)
            }
            if (queued.isEmpty() && activeIds.isEmpty()) urgent = false
        }
        notifyListeners()
    }

    internal fun onWorkerFinished() {
        synchronized(lock) {
            running = false
            activeIds.clear()
            activeId = null
            activeTitle = ""
            streamBuf.setLength(0)
            if (queued.isEmpty()) {
                urgent = false
                phase = ""
                startedAt = 0L
            }
        }
        notifyListeners()
    }

    fun clearAll() {
        synchronized(lock) {
            queued.clear()
            forcePolish.clear()
            activeIds.clear()
            activeId = null
            activeTitle = ""
            streamBuf.setLength(0)
            running = false
            urgent = false
            phase = ""
            startedAt = 0L
        }
        notifyListeners()
    }

    fun statusLine(): String? {
        val s = snapshot()
        return when {
            s.activeId != null || s.running -> s.phase.ifBlank { "本机模型正在整理纪要与待办…" }
            s.queuedIds.isNotEmpty() -> "已优先排队 ${s.queuedIds.size} 条记录，等待整理模型…"
            else -> null
        }
    }

    fun addListener(l: () -> Unit) { listeners.add(l) }
    fun removeListener(l: () -> Unit) { listeners.remove(l) }

    private fun notifyListeners() {
        runCatching {
            val mainLooper = Looper.getMainLooper()
            if (mainLooper == null || Looper.myLooper() == mainLooper) {
                listeners.forEach { it() }
            } else {
                Handler(mainLooper).post { listeners.forEach { it() } }
            }
        }
    }

    private fun notifyListenersThrottled() {
        runCatching {
            val mainLooper = Looper.getMainLooper()
            if (mainLooper == null) {
                listeners.forEach { it() }
            } else if (streamPosted.compareAndSet(false, true)) {
                val posted = runCatching { mainHandler.postDelayed(streamDelivery, 180) }.getOrDefault(false)
                if (!posted) streamPosted.set(false)
            }
        }
    }
}

/** Turns pending transcripts into notes and todos, with the local model or, after explicit consent, an online one. */
class AnalysisWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    @Volatile private var active: TextModel? = null
    @Volatile private var polisher: Polisher? = null
    @Volatile private var cancelledByUser = false
    @Volatile var isNow: Boolean = false
        private set
    @Volatile private var scopedRequests = false
    @Volatile private var foregroundFailure: String? = null
    @Volatile private var processingThread: Thread? = null

    override fun getForegroundInfo(): ForegroundInfo = ForegroundInfo(220,
        Progress.ongoing(applicationContext, "AI 整理", "正在整理录音，可在应用内暂停", 0, 0, true),
        KeepAwake.processingType())
    private val activeJobs = java.util.concurrent.ConcurrentHashMap<String, AnalysisJob>()
    private val activePolishers = java.util.concurrent.ConcurrentHashMap<String, Polisher>()

    private fun cancelRecord(id: String): Boolean {
        val job = activeJobs[id] ?: return false
        job.cancel()
        return true
    }

    override fun doWork(): Result {
        val ctx = applicationContext
        StateMirror.hydrateIfNeeded(ctx)
        val now = inputData.getBoolean("now", false) || AnalysisState.isUrgent()
        isNow = now
        val db = LocalStore.of(ctx)
        val requestedId = inputData.getString("targetId")
        if (requestedId != null && db.get(requestedId)?.optString("status") in listOf("pending", "analyzing")) {
            AnalysisState.enqueuePriority(requestedId, inputData.getBoolean("forcePolish", false))
        }
        scopedRequests = inputData.getBoolean("onlyRequested", false)
        if (!AnalysisState.hasActiveJobs()) db.recoverAnalyzing()
        if (shouldYieldBackground(ctx, now)) return Result.success()
        val remote = LlmSettings.remoteModel(ctx)
        val hasLocalLlm = LlmEngine.modelIn(LocalAsr.llmDir(ctx)) != null
        val selectedMode = LlmSettings.mode(ctx)
        val unavailable = when {
            selectedMode == LlmSettings.MODE_REMOTE && remote == null -> "所选在线模型的配置或授权不完整；未改用本机模型"
            selectedMode == LlmSettings.MODE_LOCAL && !hasLocalLlm -> "尚未安装所选离线纪要模型；请安装模型，或明确选择规则快筛"
            selectedMode !in setOf(LlmSettings.MODE_REMOTE, LlmSettings.MODE_LOCAL, LlmSettings.MODE_RULES) -> "整理方式无效，请重新选择"
            else -> null
        }
        if (unavailable != null) {
            pendingCandidates(ctx, db).forEach { db.status(it.getString("id"), "error", unavailable) }
            AnalysisState.clearAll()
            return Result.failure(workDataOf("error" to unavailable))
        }
        if (selectedMode == LlmSettings.MODE_RULES) {
            if (!shouldYieldBackground(ctx, now)) {
                val candidates = pendingCandidates(ctx, db)
                for (candidate in candidates) {
                    if (shouldYieldBackground(ctx, now) || stoppedOrCancelled()) break
                    val job = db.get(candidate.getString("id")) ?: continue
                    val id = job.getString("id")
                    val text = job.optString("text")
                    try {
                        check(!AnalysisState.forcePolishRequested(id)) { "规则快筛不能执行 AI 校对，请先选择明确的模型" }
                        if (text.isNotBlank()) {
                            val snapshot = CorrectionStore.snapshot(ctx, id, text)
                            val document = snapshot.document
                            if (document != null) check(document.rendered(text) == job.optString("polished").ifBlank { text }) {
                                "另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对"
                            }
                            check(document != null || job.optString("polished").let { it.isBlank() || it == text }) {
                                "旧润色稿缺少原文映射，请先运行一次逐处校对；未用旧错字静默重新整理"
                            }
                            db.analyzed(id, document?.rendered(text) ?: text, LocalAnalysis.quickExtract(text, document),
                                snapshot.revision, TranscriptCorrections.hash(text))
                        }
                    } catch (e: Exception) {
                        db.status(id, "error", e.message ?: "规则快筛失败；原文未更改")
                    }
                    AnalysisState.onJobFinished(id)
                }
                if (candidates.isNotEmpty()) SyncWorker.schedule(ctx)
            }
            AnalysisState.clearAll()
            return Result.success()
        }
        if (shouldYieldBackground(ctx, now)) {
            if (!now) AnalysisState.onWorkerFinished()
            return Result.success()
        }
        val candidates = pendingCandidates(ctx, db)
        if (candidates.isEmpty()) {
            AnalysisState.clearAll()
            return Result.success()
        }
        val firstJob = candidates.first()
        val firstId = firstJob.getString("id")
        val firstTitle = firstJob.optString("title").ifBlank { "录音记录" }
        currentWorker = this
        processingThread = Thread.currentThread()
        AnalysisState.onWorkerStarted(now)
        try {
            if (remote != null) {
                if (LlmSettings.wifiOnly(ctx) && !LlmSettings.onUnmeteredNetwork(ctx)) return Result.retry()
                val remoteLabel = "在线模型 ${LlmSettings.model(ctx)}"
                val connMsg = "正在连接 $remoteLabel…"
                AnalysisState.onPhase(firstId, connMsg, title = firstTitle, model = remoteLabel)
                LiveAsr.llmBegin(firstTitle, remoteLabel, "提炼纪要与待办")
                LiveAsr.llmChunk(1, 1, connMsg)
                KeepAwake.holdWorker(ctx, "在线 AI 整理", 220,
                    foreground = { foreground(ctx, "在线 AI 整理", "$firstTitle · $connMsg") },
                    onUnavailable = { foregroundFailure = it; stopImmediately() }) {
                    runJobs(ctx, db, remote, polish = Prefs.autoCorrection(ctx) && LlmSettings.correctionAllowed(ctx) && LlmSettings.peopleAllowed(ctx), title = "在线 AI 整理") {
                        !LlmSettings.remoteEnabled(ctx) || shouldYieldBackground(ctx, isNow)
                    }
                }
            } else {
                val file = LlmEngine.modelIn(LocalAsr.llmDir(ctx)) ?: return Result.success()
                val localLabel = "本地大模型 ${file.nameWithoutExtension}"
                val sizeStr = Progress.human(file.length())
                val warm = LlmEngine.isWarm(file)
                val waitMsg = if (warm) "本地模型已常驻就绪（$localLabel）…" else "正在等待模型空闲（准备使用 $localLabel）…"
                AnalysisState.onPhase(firstId, waitMsg, title = firstTitle, model = localLabel)
                LiveAsr.llmBegin(firstTitle, localLabel, "准备本地整理模型")
                LiveAsr.llmChunk(1, 1, waitMsg)
                KeepAwake.holdWorker(ctx, "本地 AI 整理", 220,
                    foreground = { foreground(ctx, "本地 AI 整理", "$firstTitle · $waitMsg") },
                    onUnavailable = { foregroundFailure = it; stopImmediately() }) { ModelGate.hold {
                    if (stoppedOrCancelled() || LlmSettings.remoteEnabled(ctx) || shouldYieldBackground(ctx, isNow)) return@hold
                    try {
                        if (!LlmEngine.isWarm(file)) {
                            val loadMsg = "正在加载 $localLabel（$sizeStr · 首次加载后常驻免重复读取）…"
                            AnalysisState.onPhase(firstId, loadMsg, title = firstTitle, model = localLabel)
                            LiveAsr.llmChunk(1, 1, loadMsg)
                            Progress.notifyOngoing(ctx, "本地 AI 整理", "$firstTitle · $loadMsg", 0, 0, force = true)
                        }
                        LlmEngine.load(file).use { model ->
                            if (stoppedOrCancelled() || LlmSettings.remoteEnabled(ctx)) return@use
                            runJobs(ctx, db, model, polish = Prefs.autoCorrection(ctx), title = "本地 AI 整理") {
                                LlmSettings.remoteEnabled(ctx) || shouldYieldBackground(ctx, isNow)
                            }
                        }
                    } catch (e: Exception) {
                        if (!stoppedOrCancelled()) {
                            LiveAsr.llmFinish("模型加载失败：${e.message ?: "未知错误"}")
                            pendingCandidates(ctx, db).forEach { db.status(it.getString("id"), "error", e.message ?: "模型加载失败") }
                        }
                    }
                } }
            }
            if (foregroundFailure != null) return Result.retry()
            SyncWorker.schedule(ctx)
            return Result.success()
        } catch (e: BackgroundWorkUnavailable) {
            foregroundFailure = e.message
            return Result.retry()
        } finally {
            val ownsState = currentWorker === this
            if (ownsState) currentWorker = null
            processingThread = null
            val aborted = stoppedOrCancelled()
            if (aborted && !AnalysisState.hasActiveJobs()) db.recoverAnalyzing()
            if (ownsState) {
                val live = LiveAsr.snapshot()
                if (live.llmActive && live.llmTitle == firstTitle) {
                    val reason = foregroundFailure?.let { "后台处理未开始：$it" }
                        ?: if (aborted) "已取消整理" else "本次整理未完成；原文和已有进度已保留"
                    LiveAsr.llmFinish(reason)
                }
                AnalysisState.onWorkerFinished()
            }
            if (!aborted && !isPaused(ctx)) {
                if (RecordingQueue.of(ctx).next(Prefs.autoScan(ctx)) != null && !AnalysisState.isUrgent()) {
                    RecordingQueueWorker.schedule(ctx)
                } else if (pendingCandidates(ctx, db).isNotEmpty()) {
                    val nextUrgent = AnalysisState.isUrgent()
                    if (nextUrgent || !shouldYieldBackground(ctx, false)) {
                        enqueue(ctx, now = nextUrgent, policy = ExistingWorkPolicy.APPEND_OR_REPLACE, onlyRequested = scopedRequests)
                    }
                }
            }
            scopedRequests = false
        }
    }

    private fun stoppedOrCancelled(): Boolean = isStopped || cancelledByUser || foregroundFailure != null

    private fun pendingCandidates(ctx: Context, db: LocalStore): List<org.json.JSONObject> {
        val owner = LocalSettings.device(ctx)
        val syncOn = LocalSettings.sync(ctx)
        val raw = db.recordingIndex().filter {
            !it.optBoolean("deleted") && it.optBoolean("hasText") && it.optString("status") in listOf("pending", "analyzing") &&
                !AnalysisState.isActive(it.getString("id")) && !AnalysisState.isSkipped(it.getString("id")) &&
                (!syncOn || it.optString("ownerDevice").isBlank() || it.optString("ownerDevice") == owner)
        }
        return AnalysisState.pollOrder(raw, onlyRequested = scopedRequests)
    }

    private fun runJobs(ctx: Context, db: LocalStore, sourceModel: TextModel, polish: Boolean, title: String, yield: () -> Boolean) {
        active = sourceModel
        val modelLabel = when (sourceModel) {
            is LlmEngine -> "本地大模型 ${sourceModel.name}"
            is RemoteTextModel -> "在线模型 ${LlmSettings.model(ctx)}"
            else -> "AI 模型"
        }
        val connectionStamp = if (sourceModel is RemoteTextModel) LlmSettings.connectionStamp(ctx) else ""
        fun remoteAuthorized(correction: Boolean): Boolean = sourceModel !is RemoteTextModel ||
            (LlmSettings.remoteEnabled(ctx) && LlmSettings.connectionStamp(ctx) == connectionStamp &&
                (!correction || LlmSettings.correctionAllowed(ctx) && LlmSettings.peopleAllowed(ctx)))
        val maxBatch = if (isNow) 50 else 12
        val processed = java.util.concurrent.atomic.AtomicInteger(0)
        val concurrency = sourceModel.maxConcurrency().coerceIn(1, 256)

        fun processOneJob(id: String) {
            val job = db.get(id) ?: return
            if (stoppedOrCancelled() || AnalysisState.isSkipped(id) || !remoteAuthorized(false)) return
            val model = if (sourceModel is RemoteTextModel) LlmSettings.remoteModel(ctx) ?: return else sourceModel
            val owned = AnalysisJob(model)
            if (activeJobs.putIfAbsent(id, owned) != null) return
            AnalysisState.onJobStarted(id)
            val recTitle = job.optString("title").ifBlank { "录音记录" }
            if (job.optString("status") !in listOf("pending", "analyzing")) {
                AnalysisState.onJobFinished(id)
                activeJobs.remove(id, owned)
                return
            }
            if (stoppedOrCancelled() || AnalysisState.isSkipped(id)) owned.cancel()
            try {
                    owned.commit { db.status(id, "analyzing") }
                    val text = job.getString("text")
                    val forcedPolish = AnalysisState.forcePolishRequested(id)
                    val snapshot = if (forcedPolish) null else CorrectionStore.snapshot(ctx, id, text)
                    val shouldPolish = forcedPolish || (polish && snapshot?.document == null)
                    var correctionRevision = snapshot?.revision ?: CorrectionStore.revision(ctx, id)
                    var corrections = snapshot?.document
                    var conflictNote = ""
                    if (corrections != null) check(corrections.rendered(text) == job.optString("polished").ifBlank { text }) {
                        "另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对"
                    }
                    check(shouldPolish || corrections != null || job.optString("polished").isBlank() || job.optString("polished") == text) {
                        "旧润色稿缺少原文映射，请先运行一次逐处校对；未用旧错字静默重新整理"
                    }
                    val polished = if (shouldPolish) {
                        check(remoteAuthorized(true)) {
                            "请在设置的模型与校对中授权当前连接逐处校对文字；此操作增加在线请求与费用"
                        }
                        val initPolishMsg = "正在逐处校对（$modelLabel）：$recTitle"
                        AnalysisState.onPhase(id, initPolishMsg, title = recTitle, model = modelLabel)
                        if (AnalysisState.isFocused(id)) {
                            LiveAsr.polishBegin(recTitle, modelLabel)
                            Progress.notifyOngoing(ctx, title, "$recTitle · 正在逐处校对", 0, 0, force = true)
                        }
                        val catalog = PeopleLibrary.load(ctx)
                        val catalogSnapshot = catalog.encode()
                        val out = Polisher(model, catalog, recTitle, modelLabel) {
                            !stoppedOrCancelled() && !owned.cancelled && remoteAuthorized(true)
                        }.also { polisher = it; activePolishers[id] = it }.polish(text) { p ->
                            val polishPhase = if (p.partial.isEmpty()) {
                                "正在逐处校对（第 ${p.chunk + 1}/${p.chunks} 段 · $modelLabel 正在处理原文）…"
                            } else {
                                "正在逐处校对（第 ${p.chunk + 1}/${p.chunks} 段 · 已生成 ${p.partial.length} 字）…"
                            }
                            AnalysisState.onPhase(id, polishPhase, title = recTitle, model = modelLabel)
                            if (model.maxConcurrency() <= 1 && AnalysisState.isFocused(id)) {
                                LiveAsr.polishProgress(p.chunk, p.chunks, p.partial, polishPhase)
                                if (p.partial.isNotEmpty()) AnalysisState.onStreamReplace(id, p.partial)
                                Progress.notifyOngoing(ctx, title, "$recTitle · $polishPhase", p.chunks, p.chunk + 1)
                            }
                        }
                        check(PeopleLibrary.load(ctx).encode() == catalogSnapshot) { "人物资料已改变，请重新校对；原文未更改" }
                        if (stoppedOrCancelled() || owned.cancelled) throw InterruptedException("校对已取消")
                        corrections = out.document
                        conflictNote = out.conflictNote
                        owned.commit {
                            db.saveCorrection(id, text, out.document, correctionRevision, job.optString("polished").ifBlank { text }) {
                                !stoppedOrCancelled() && !owned.cancelled && remoteAuthorized(true)
                            }
                        }
                        AnalysisState.clearForcePolish(id)
                        correctionRevision = TranscriptCorrections.hash(out.document.encode())
                        if (AnalysisState.isFocused(id)) LiveAsr.polishDone("校对完成；${out.document.reviewSummary()}$conflictNote", out.text)
                        out.text
                    } else corrections?.rendered(text) ?: job.optString("polished").ifBlank { text }
                    activePolishers.remove(id)
                    polisher = activePolishers.values.firstOrNull()
                    if (stoppedOrCancelled() || owned.cancelled) throw InterruptedException("分析已取消")
                    if (AnalysisState.isFocused(id)) LiveAsr.llmBegin(recTitle, modelLabel, "提炼纪要与待办")
                    var headerPending = false
                    val result = LocalAnalysis.analyze(
                        model = model,
                        text = text,
                        date = job.optString("occurredAt"),
                        corrections = corrections,
                        onProgress = { idx, total ->
                            headerPending = true
                            val phaseText = if (total > 1) "正在准备提炼纪要与待办（第 $idx / $total 段）…" else "正在准备提炼纪要与待办…"
                            AnalysisState.onPhase(id, phaseText, title = recTitle, model = modelLabel)
                            if (AnalysisState.isFocused(id)) {
                                LiveAsr.llmChunk(idx, total, phaseText)
                                Progress.notifyOngoing(ctx, title, "$recTitle · $phaseText", total, idx - 1, force = true)
                            }
                        },
                        onPrefill = { idx, total, promptTokens ->
                            headerPending = false
                            val prefillText = if (model is LlmEngine) {
                                if (total > 1) "正在预填充阅读第 $idx/$total 段原文（约 $promptTokens tokens · CPU 计算中）…"
                                else "正在预填充阅读原文（约 $promptTokens tokens · CPU 计算中）…"
                            } else {
                                if (total > 1) "正在发送第 $idx/$total 段并等待云端首包（约 $promptTokens tokens）…"
                                else "正在发送请求并等待云端首包（约 $promptTokens tokens）…"
                            }
                            AnalysisState.onPrefill(id, idx, total, prefillText, title = recTitle, model = modelLabel)
                            if (AnalysisState.isFocused(id)) {
                                LiveAsr.llmPrefill(idx, total, prefillText)
                                Progress.notifyOngoing(ctx, title, "$recTitle · $prefillText", total, idx - 1, force = true)
                            }
                        },
                        onToken = { piece ->
                            val isHeader = headerPending
                            AnalysisState.onToken(id, piece, updatePhase = !isHeader)
                            if (AnalysisState.isFocused(id)) {
                                LiveAsr.llmToken(piece)
                                if (!isHeader) {
                                    Progress.notifyOngoing(ctx, title, "$recTitle · ${AnalysisState.snapshot().phase}", 0, 0)
                                }
                            }
                        },
                        stopped = { stoppedOrCancelled() || owned.cancelled || !remoteAuthorized(false) }
                    )
                    if (stoppedOrCancelled() || owned.cancelled) throw InterruptedException("分析已取消")
                    val statsText = describeStats(ctx, model)
                    val correctionNotice = corrections?.let { "【逐处校对：${it.reviewSummary()}$conflictNote】\n" }
                        ?: if (model is RemoteTextModel && Prefs.autoCorrection(ctx) && !polish)
                            "【未执行在线自动校对：当前连接的校对或人物资料授权尚未完成；本次仅整理原文】\n" else ""
                    result.put("analysisTrace", correctionNotice + result.optString("rawTrace"))
                        .put("analysisModel", modelLabel)
                        .put("analysisStats", statsText)
                    owned.commit {
                        db.analyzed(id, polished, result, correctionRevision, TranscriptCorrections.hash(text)) {
                            !stoppedOrCancelled() && !owned.cancelled && remoteAuthorized(false)
                        }
                    }
                    if (AnalysisState.isFocused(id)) LiveAsr.llmFinish(statsText, result.optString("summary"))
                } catch (_: InterruptedException) {
                    activePolishers.remove(id)
                    if (AnalysisState.isFocused(id)) LiveAsr.llmFinish("已取消整理")
                    db.status(id, "pending")
                } catch (e: Exception) {
                    activePolishers.remove(id)
                    if (stoppedOrCancelled() || owned.cancelled) {
                        if (AnalysisState.isFocused(id)) LiveAsr.llmFinish("已取消整理")
                        db.status(id, "pending")
                    } else {
                        val msg = e.message ?: "分析失败"
                        if (AnalysisState.isFocused(id)) LiveAsr.llmFinish("整理未完成：$msg")
                        db.status(id, "error", msg)
                    }
                } finally {
                    activePolishers.remove(id)
                    activeJobs.remove(id, owned)
                    AnalysisState.onJobFinished(id)
                    processed.incrementAndGet()
                }
        }

        try {
            while (!stoppedOrCancelled() && remoteAuthorized(false) && !yield() && processed.get() < maxBatch) {
                val waveSize = if (concurrency <= 1) 1 else minOf(concurrency, 16, maxBatch - processed.get())
                val wave = pendingCandidates(ctx, db).map { it.getString("id") }.distinct().take(waveSize)
                if (wave.isEmpty()) break
                if (wave.size == 1) {
                    processOneJob(wave[0])
                } else {
                    val pool = java.util.concurrent.Executors.newFixedThreadPool(wave.size)
                    try {
                        val futures = wave.map { id -> pool.submit { processOneJob(id) } }
                        futures.forEach { it.get() }
                    } finally {
                        if (stoppedOrCancelled()) activeJobs.values.forEach { it.cancel() }
                        pool.shutdownNow()
                        var interrupted = false
                        while (!pool.isTerminated) {
                            try { pool.awaitTermination(1, java.util.concurrent.TimeUnit.SECONDS) }
                            catch (_: InterruptedException) {
                                interrupted = true
                                activeJobs.values.forEach { it.cancel() }
                            }
                        }
                        if (interrupted) Thread.currentThread().interrupt()
                    }
                }
            }
        } finally {
            activePolishers.values.forEach { it.cancel() }
            activePolishers.clear()
            polisher = null
            active = null
        }
    }

    private fun describeStats(ctx: Context, model: TextModel): String = when (model) {
        is LlmEngine -> {
            val st = runCatching { model.lastStats() }.getOrNull()
            if (st != null && st.generatedTokens > 0) {
                val tokPerSec = if (st.generateMs > 0) st.generatedTokens * 1000.0 / st.generateMs else 0.0
                "已完成 · 输入 ${st.promptTokens} / 输出 ${st.generatedTokens} tokens · %.1f tok/s".format(tokPerSec)
            } else "已完成"
        }
        else -> {
            val u = LlmSettings.lastUsage(ctx)
            if (u.isNotBlank()) "已完成 · $u" else "已完成"
        }
    }

    private fun foreground(ctx: Context, title: String, text: String) {
        val n = Progress.ongoing(ctx, title, text, 0, 0, true)
        setForegroundAsync(ForegroundInfo(220, n, KeepAwake.processingType())).get(15, java.util.concurrent.TimeUnit.SECONDS)
    }

    internal fun stopImmediately() {
        cancelledByUser = true
        KeepAwake.workerStopped(processingThread)
        activeJobs.values.forEach { it.cancel() }
        polisher?.cancel()
        active?.cancel()
    }

    override fun onStopped() {
        stopImmediately()
    }

    companion object {
        private const val WORK_NAME = "local-analysis"
        private const val LEGACY_NOW_WORK = "local-analysis-now"
        @Volatile private var currentWorker: AnalysisWorker? = null

        fun isPaused(ctx: Context): Boolean {
            val prefs = LocalSettings.prefs(ctx)
            if (!prefs.getBoolean("analysisPauseIndependent", false)) {
                // Older builds derived analysisPaused solely from the automatic-folder switch.
                prefs.edit().putBoolean("analysisPauseIndependent", true).remove("analysisPaused").commit()
            }
            return prefs.getBoolean("analysisPaused", false)
        }

        fun setPaused(ctx: Context, paused: Boolean) {
            LocalSettings.prefs(ctx).edit().putBoolean("analysisPauseIndependent", true).putBoolean("analysisPaused", paused).commit()
        }

        fun canAnalyze(ctx: Context): Boolean = when (LlmSettings.mode(ctx)) {
            LlmSettings.MODE_RULES -> true
            LlmSettings.MODE_REMOTE -> LlmSettings.remoteEnabled(ctx)
            LlmSettings.MODE_LOCAL -> LlmEngine.modelIn(LocalAsr.llmDir(ctx)) != null
            else -> false
        }

        fun canPolishNow(ctx: Context): Boolean = when (LlmSettings.mode(ctx)) {
            LlmSettings.MODE_LOCAL -> LlmEngine.modelIn(LocalAsr.llmDir(ctx)) != null
            LlmSettings.MODE_REMOTE -> LlmSettings.remoteEnabled(ctx) && LlmSettings.correctionAllowed(ctx) && LlmSettings.peopleAllowed(ctx)
            else -> false
        }

        fun isDownloadingLlm(ctx: Context): Boolean = runCatching {
            WorkManager.getInstance(ctx).getWorkInfosForUniqueWork("model-install").get()
                .any { !it.state.isFinished && (it.tags.contains("slot:model.gguf") || it.progress.getString("slot") == "model.gguf") }
        }.getOrDefault(false)

        /** Pure predicate testable without WorkManager: background analysis must yield when autoScan is paused or transcription queue is non-empty. */
        internal fun shouldYieldBackground(
            busy: Boolean,
            analysisPaused: Boolean,
            now: Boolean,
            urgent: Boolean,
            autoScan: Boolean,
            pendingTranscriptions: Int,
        ): Boolean {
            if (busy || analysisPaused) return true
            if (now || urgent) return false
            return !autoScan || pendingTranscriptions > 0
        }

        private fun shouldYieldBackground(ctx: Context, now: Boolean): Boolean = shouldYieldBackground(
            busy = MicState.busy || VoiceRelationState.busy,
            analysisPaused = isPaused(ctx),
            now = now,
            urgent = AnalysisState.isUrgent(),
            autoScan = Prefs.autoScan(ctx),
            pendingTranscriptions = RecordingQueue.of(ctx).pending(),
        )

        /** User-submitted audio/text is independent of folder scanning; an explicit analysis pause still wins. */
        fun submitted(ctx: Context, targetId: String, forcePolish: Boolean = false) {
            val app = ctx.applicationContext
            if (isPaused(app) || LocalStore.of(app).get(targetId)?.optString("status") != "pending") return
            AnalysisState.enqueuePriority(targetId, forcePolishTarget = forcePolish)
            val running = currentWorker
            if (running != null && !running.stoppedOrCancelled()) {
                running.isNow = true; running.scopedRequests = true
            } else enqueue(app, now = true, policy = ExistingWorkPolicy.REPLACE, targetId = targetId, forcePolish = forcePolish)
        }

        /** Unified one-click rewrite for a single recording: supports re-transcribing from audio + polish + summary, or polish + summary. */
        fun rewriteNow(ctx: Context, targetId: String, fromAudio: Boolean = false, includePolish: Boolean = true): Boolean {
            val app = ctx.applicationContext
            val wantPolish = includePolish && canPolishNow(app)
            if (fromAudio) {
                val queuedAudio = RecordingQueue.of(app).enqueueRetranscribe(app, targetId)
                if (queuedAudio) {
                    setPaused(app, false)
                    AnalysisState.enqueuePriority(targetId, forcePolishTarget = wantPolish)
                    return true
                }
            }
            requestBatch(app, listOf(targetId), forcePolish = wantPolish)
            return true
        }

        /** An explicit all-pending action snapshots concrete IDs; it never means arbitrary history. */
        fun requestNow(ctx: Context, targetId: String? = null, forcePolish: Boolean = false) {
            val ids = if (targetId != null) listOf(targetId) else LocalStore.of(ctx).recordingIndex()
                .filter { !it.optBoolean("deleted") && it.optString("status") in listOf("pending", "analyzing") }.map { it.getString("id") }
            requestBatch(ctx, ids, forcePolish)
        }

        fun requestBatch(ctx: Context, targetIds: List<String>, forcePolish: Boolean = false) {
            val app = ctx.applicationContext
            check(!forcePolish || LlmSettings.mode(app) != LlmSettings.MODE_RULES) { "规则快筛不能执行 AI 校对，请先在设置中选择明确的模型" }
            val ids = targetIds.distinct().filter {
                LocalStore.of(app).get(it)?.optBoolean("deleted") == false && !AnalysisState.isActive(it)
            }
            if (ids.isEmpty()) return
            setPaused(app, false)
            ids.forEach { LocalStore.of(app).status(it, "pending") }
            ids.asReversed().forEach { AnalysisState.enqueuePriority(it, forcePolish) }
            val running = currentWorker
            if (running != null && !running.stoppedOrCancelled()) {
                running.isNow = true
                running.scopedRequests = true
            } else enqueue(app, now = true, policy = ExistingWorkPolicy.REPLACE, targetId = ids.first(), forcePolish = forcePolish)
        }

        fun pauseAutomatic(ctx: Context) {
            val running = currentWorker
            if (running != null && !running.isNow && !AnalysisState.isUrgent()) running.stopImmediately()
        }

        fun cancelRemoteWork(ctx: Context, correctionOnly: Boolean = false) {
            val running = currentWorker ?: return
            if (running.active !is RemoteTextModel || correctionOnly && running.polisher == null) return
            cancelActive(ctx)
        }

        /** Cancels either a specific recording's analysis/queue entry or all active/queued analysis work. */
        fun cancelActive(ctx: Context, targetId: String? = null, pauseBackground: Boolean = false) {
            val app = ctx.applicationContext
            if (pauseBackground) setPaused(app, true)
            if (targetId != null) {
                val queued = AnalysisState.removePriority(targetId)
                val cancelled = currentWorker?.cancelRecord(targetId) == true
                if (queued || cancelled) {
                    LocalStore.of(app).get(targetId)?.takeUnless { it.optBoolean("deleted") }?.let {
                        LocalStore.of(app).status(targetId, "pending")
                    }
                }
                return
            }
            AnalysisState.clearAll()
            val liveSnap = LiveAsr.snapshot()
            if (liveSnap.llmActive) LiveAsr.llmFinish("已取消整理")
            if (liveSnap.polishActive) LiveAsr.polishDone("已取消润色")
            currentWorker?.stopImmediately()
            currentWorker = null
            val wm = WorkManager.getInstance(app)
            wm.cancelUniqueWork(WORK_NAME)
            wm.cancelUniqueWork(LEGACY_NOW_WORK)
            LocalStore.of(app).recoverAnalyzing()
        }

        fun schedule(ctx: Context, now: Boolean = false) {
            val app = ctx.applicationContext
            if (now) {
                requestNow(app, null)
                return
            }
            if (shouldYieldBackground(app, false)) return
            val urgent = AnalysisState.isUrgent()
            enqueue(app, now = urgent, policy = ExistingWorkPolicy.KEEP, onlyRequested = urgent)
        }

        private fun enqueue(ctx: Context, now: Boolean, policy: ExistingWorkPolicy, targetId: String? = null, forcePolish: Boolean = false, onlyRequested: Boolean = targetId != null) {
            val remote = LlmSettings.remoteEnabled(ctx)
            val hasLocalLlm = LlmSettings.mode(ctx) == LlmSettings.MODE_LOCAL && LlmEngine.modelIn(LocalAsr.llmDir(ctx)) != null
            val constraints = Constraints.Builder().apply {
                if (remote) setRequiredNetworkType(if (LlmSettings.wifiOnly(ctx)) NetworkType.UNMETERED else NetworkType.CONNECTED)
                else if (!now && hasLocalLlm) setRequiresCharging(true)
            }.build()
            val builder = OneTimeWorkRequestBuilder<AnalysisWorker>()
                .setInputData(workDataOf("now" to now, "targetId" to targetId, "forcePolish" to forcePolish, "onlyRequested" to onlyRequested))
                .setConstraints(constraints)
            if (now) builder.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            val wm = WorkManager.getInstance(ctx)
            wm.cancelUniqueWork(LEGACY_NOW_WORK)
            wm.enqueueUniqueWork(WORK_NAME, policy, builder.build())
        }
    }
}

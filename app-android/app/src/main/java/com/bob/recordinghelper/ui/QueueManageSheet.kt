package com.bob.recordinghelper.ui

import android.content.Intent
import android.content.res.ColorStateList
import android.graphics.Typeface
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.ContextCompat
import androidx.core.os.bundleOf
import androidx.core.widget.NestedScrollView
import androidx.lifecycle.lifecycleScope
import com.bob.recordinghelper.LiveAsr
import com.bob.recordinghelper.Prefs
import com.bob.recordinghelper.R
import com.bob.recordinghelper.TranscribeLiveActivity
import com.bob.recordinghelper.local.*
import com.google.android.material.bottomsheet.BottomSheetBehavior
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.bottomsheet.BottomSheetDialogFragment
import com.google.android.material.button.MaterialButton
import com.google.android.material.card.MaterialCardView
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

/**
 * Refined Queue Management & One-Click Rewrite BottomSheet.
 * Provides item-level visibility and control over both the ASR Transcription Queue ([RecordingQueue])
 * and the LLM Rewrite/Analysis Queue ([AnalysisState]), plus one-click batch rewrite actions.
 */
class QueueManageSheet : BottomSheetDialogFragment() {

    private data class QueueSnapshot(
        val allRecordings: List<JSONObject>,
        val byId: Map<String, JSONObject>,
        val priorityItems: List<JSONObject>,
        val failedRecordings: List<JSONObject>,
        val backlogPendingCount: Int,
        val backlogSample: List<JSONObject>,
        val asrEntries: List<RecordingQueue.Entry>,
        val asrCounts: JSONObject,
        val autoScan: Boolean,
        val analysisPaused: Boolean,
        val canAnalyze: Boolean,
    )

    private var snap: QueueSnapshot? = null
    private var contentLayout: LinearLayout? = null
    private val handler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            if (!isAdded) return
            val s = LiveAsr.snapshot()
            val a = AnalysisState.snapshot()
            if (s.active || s.llmActive || s.polishActive || a.running) {
                render()
                handler.postDelayed(this, 1000)
            }
        }
    }
    private val listener: () -> Unit = { reload() }

    override fun onStart() {
        super.onStart()
        (dialog as? BottomSheetDialog)?.behavior?.apply {
            skipCollapsed = true
            state = BottomSheetBehavior.STATE_EXPANDED
        }
        LiveAsr.addListener(listener)
        AnalysisState.addListener(listener)
    }

    override fun onStop() {
        handler.removeCallbacks(ticker)
        LiveAsr.removeListener(listener)
        AnalysisState.removeListener(listener)
        super.onStop()
    }

    override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, savedInstanceState: Bundle?): View {
        val ctx = requireContext()
        val scroll = NestedScrollView(ctx).apply {
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            isFillViewport = true
        }
        val root = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            val padH = dp(20)
            setPadding(padH, dp(14), padH, dp(28))
        }
        contentLayout = root
        scroll.addView(root)
        return scroll
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        reload()
    }

    override fun onDestroyView() {
        contentLayout = null
        super.onDestroyView()
    }

    private fun reload() {
        if (!isAdded) return
        val app = requireContext().applicationContext
        lifecycleScope.launch {
            val loaded = withContext(Dispatchers.IO) {
                val store = LocalStore.of(app)
                val queue = RecordingQueue.of(app)
                val recs = store.recordingList().sortedByDescending { it.optString("occurredAt") }
                val byId = recs.associateBy { it.optString("id") }
                val aSnap = AnalysisState.snapshot()
                val priorityIds = aSnap.queuedIds
                val prioritySet = priorityIds.toSet()
                val priorityItems = priorityIds.mapNotNull { byId[it] }
                val failed = recs.filter {
                    it.optBoolean("hasText") && (it.optString("status") == "error" || it.optString("error").isNotBlank())
                }
                val backlog = recs.filter {
                    it.optBoolean("hasText") && it.optString("status") in listOf("pending", "analyzing") &&
                        it.optString("id") !in prioritySet && it.optString("id") != aSnap.activeId
                }
                QueueSnapshot(
                    allRecordings = recs,
                    byId = byId,
                    priorityItems = priorityItems,
                    failedRecordings = failed,
                    backlogPendingCount = backlog.size,
                    backlogSample = backlog.take(15),
                    asrEntries = queue.listEntries(limit = 30),
                    asrCounts = queue.counts(),
                    autoScan = Prefs.autoScan(app),
                    analysisPaused = AnalysisWorker.isPaused(app),
                    canAnalyze = AnalysisWorker.canAnalyze(app),
                )
            }
            snap = loaded
            render()
            val s = LiveAsr.snapshot()
            val a = AnalysisState.snapshot()
            if (s.active || s.llmActive || s.polishActive || a.running) {
                handler.removeCallbacks(ticker)
                handler.postDelayed(ticker, 1000)
            }
        }
    }

    private fun notifyChanged() {
        runCatching { parentFragmentManager.setFragmentResult("changed", bundleOf()) }
        reload()
    }

    private fun render() {
        val root = contentLayout ?: return
        val data = snap ?: return
        val ctx = requireContext()
        val app = ctx.applicationContext
        root.removeAllViews()

        val live = LiveAsr.snapshot()
        val analysis = AnalysisState.snapshot()

        // 1. Title
        root.addView(TextView(ctx).apply {
            text = "队列细化管理与一键重写"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            setTypeface(typeface, Typeface.BOLD)
            setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
        })
        val q = data.asrCounts
        val asrQueued = q.optInt("queued") + q.optInt("processing")
        val asrErr = q.optInt("error")
        root.addView(TextView(ctx).apply {
            text = "优先重写队列 ${data.priorityItems.size} · 待转写 $asrQueued · 后台待整理 ${data.backlogPendingCount}" +
                if (data.failedRecordings.isNotEmpty() || asrErr > 0) " · 异常 ${data.failedRecordings.size + asrErr}" else ""
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface_variant))
            setPadding(0, dp(4), 0, dp(12))
        })

        // 2. Active execution status card
        root.addView(buildActiveStatusCard(live, analysis, data))

        // 3. One-click rewrite & batch actions
        root.addView(sectionHeader("一键重写与批量调度"))
        val actionsCard = card(ctx)
        val actionsCol = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        val textRecs = data.allRecordings.filter { it.optBoolean("hasText") && it.optString("status") != "silent" }
        val latest = textRecs.firstOrNull()
        if (latest != null) {
            val latestId = latest.getString("id")
            val latestTitle = latest.optString("title").ifBlank { "最近录音" }
            actionsCol.addView(actionButton("✨ 一键重写最近一条（${latestTitle.take(16)}）", primary = true) {
                lifecycleScope.launch {
                    withContext(Dispatchers.IO) { AnalysisWorker.rewriteNow(app, latestId, fromAudio = false, includePolish = true) }
                    Ui.toast(ctx, "已开始一键重写「$latestTitle」")
                    notifyChanged()
                }
            })
        }
        val recent5 = textRecs.take(5)
        if (recent5.size > 1) {
            actionsCol.addView(actionButton("🔄 一键重写近期 ${recent5.size} 条（含逐处校对 + 纪要）") {
                lifecycleScope.launch {
                    val wantPolish = AnalysisWorker.canPolishNow(app)
                    withContext(Dispatchers.IO) { AnalysisWorker.requestBatch(app, recent5.map { it.getString("id") }, forcePolish = wantPolish) }
                    Ui.toast(ctx, "已将近期 ${recent5.size} 条加入优先重写队列")
                    notifyChanged()
                }
            })
            actionsCol.addView(actionButton("⚡ 仅重写近期 ${recent5.size} 条纪要与待办（免校对更快）") {
                lifecycleScope.launch {
                    withContext(Dispatchers.IO) { AnalysisWorker.requestBatch(app, recent5.map { it.getString("id") }, forcePolish = false) }
                    Ui.toast(ctx, "已将近期 ${recent5.size} 条加入优先纪要队列")
                    notifyChanged()
                }
            })
        }
        if (data.failedRecordings.isNotEmpty() || asrErr > 0) {
            val failTotal = data.failedRecordings.size + asrErr
            actionsCol.addView(actionButton("🛠️ 一键重写全部异常/截断记录（共 $failTotal 条）") {
                lifecycleScope.launch {
                    withContext(Dispatchers.IO) {
                        if (asrErr > 0) {
                            RecordingQueue.of(app).retryErrors()
                            RecordingQueueWorker.schedule(app)
                        }
                        if (data.failedRecordings.isNotEmpty()) {
                            val ids = data.failedRecordings.take(30).map { it.getString("id") }
                            AnalysisWorker.requestBatch(app, ids, forcePolish = false)
                        }
                    }
                    Ui.toast(ctx, "已优先重新排队处理异常记录")
                    notifyChanged()
                }
            })
        }
        if (data.backlogPendingCount > 0) {
            actionsCol.addView(actionButton("🧹 一键归档历史待整理积压（${data.backlogPendingCount} 条，保留原文）") {
                lifecycleScope.launch {
                    val keep = (analysis.queuedIds + listOfNotNull(analysis.activeId)).toSet()
                    val count = withContext(Dispatchers.IO) { LocalStore.of(app).archivePendingBacklog(keep) }
                    Ui.toast(ctx, "已归档 $count 条历史待整理记录（原始转写完整保留）")
                    notifyChanged()
                }
            })
        }
        actionsCard.addView(actionsCol)
        root.addView(actionsCard)

        // 4. Priority Rewrite/Analysis Queue
        if (data.priorityItems.isNotEmpty()) {
            val hdr = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, dp(16), 0, dp(6))
            }
            hdr.addView(TextView(ctx).apply {
                text = "优先重写/整理队列 (${data.priorityItems.size})"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            })
            hdr.addView(smallTextButton("清空优先队列") {
                lifecycleScope.launch {
                    withContext(Dispatchers.IO) {
                        val ids = AnalysisState.snapshot().queuedIds
                        ids.forEach { AnalysisState.removePriority(it) }
                    }
                    Ui.toast(ctx, "已清空优先队列")
                    notifyChanged()
                }
            })
            root.addView(hdr)

            val listCard = card(ctx)
            val listCol = LinearLayout(ctx).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(12), dp(8), dp(12), dp(8))
            }
            for ((idx, item) in data.priorityItems.take(25).withIndex()) {
                val rid = item.getString("id")
                val rTitle = item.optString("title").ifBlank { "未命名录音" }
                val modeTag = if (AnalysisState.forcePolishRequested(rid)) "一键重写（校对+纪要）" else "整理纪要与待办"
                val row = LinearLayout(ctx).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(0, dp(6), 0, dp(6))
                }
                row.addView(TextView(ctx).apply {
                    text = "#${idx + 1}"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                    setTypeface(typeface, Typeface.BOLD)
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_primary))
                    setPadding(0, 0, dp(10), 0)
                })
                val metaCol = LinearLayout(ctx).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    setOnClickListener {
                        startActivity(RecordingDetailActivity.intent(ctx, rid))
                    }
                }
                metaCol.addView(TextView(ctx).apply {
                    text = rTitle
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
                })
                metaCol.addView(TextView(ctx).apply {
                    text = modeTag
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface_variant))
                })
                row.addView(metaCol)
                if (idx > 0) {
                    row.addView(smallTextButton("置顶") {
                        AnalysisState.moveToFront(rid)
                        Ui.toast(ctx, "已置顶：$rTitle")
                        notifyChanged()
                    })
                }
                row.addView(smallTextButton("移出") {
                    AnalysisState.removePriority(rid)
                    Ui.toast(ctx, "已移出优先队列")
                    notifyChanged()
                })
                listCol.addView(row)
            }
            listCard.addView(listCol)
            root.addView(listCard)
        }

        // 5. ASR Transcription Queue
        if (data.asrEntries.isNotEmpty()) {
            val hdr = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, dp(16), 0, dp(6))
            }
            hdr.addView(TextView(ctx).apply {
                text = "语音转写队列 (${data.asrEntries.size})"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            })
            hdr.addView(smallTextButton("清空待转写") {
                lifecycleScope.launch {
                    val n = withContext(Dispatchers.IO) { RecordingQueue.of(app).clearQueued(app) }
                    Ui.toast(ctx, "已跳过并清空 $n 条待转写项")
                    notifyChanged()
                }
            })
            root.addView(hdr)

            val asrCard = card(ctx)
            val asrCol = LinearLayout(ctx).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(12), dp(8), dp(12), dp(8))
            }
            for ((idx, entry) in data.asrEntries.take(20).withIndex()) {
                val row = LinearLayout(ctx).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(0, dp(6), 0, dp(6))
                }
                val metaCol = LinearLayout(ctx).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                }
                metaCol.addView(TextView(ctx).apply {
                    text = entry.title.ifBlank { "音频文件" }
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
                })
                val sub = when (entry.state) {
                    "processing" -> "正在转写中…"
                    "error" -> "转写失败：${entry.error.ifBlank { "可点击重试" }}"
                    else -> if (!entry.automatic) "优先待转写" else "自动扫描待转写"
                }
                metaCol.addView(TextView(ctx).apply {
                    text = sub
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    setTextColor(ContextCompat.getColor(ctx, if (entry.state == "error") R.color.due_overdue else R.color.md_on_surface_variant))
                })
                row.addView(metaCol)
                if (entry.state != "processing" && (idx > 0 || entry.automatic || entry.state == "error")) {
                    row.addView(smallTextButton(if (entry.state == "error") "重试" else "置顶") {
                        lifecycleScope.launch {
                            withContext(Dispatchers.IO) {
                                RecordingQueue.of(app).prioritize(entry.key)
                                RecordingQueueWorker.schedule(app, 0, append = true)
                            }
                            Ui.toast(ctx, "已置顶优先转写：${entry.title}")
                            notifyChanged()
                        }
                    })
                }
                if (entry.state != "processing") {
                    row.addView(smallTextButton("跳过") {
                        lifecycleScope.launch {
                            withContext(Dispatchers.IO) { RecordingQueue.of(app).removeEntry(app, entry.key) }
                            Ui.toast(ctx, "已从转写队列移除")
                            notifyChanged()
                        }
                    })
                }
                asrCol.addView(row)
            }
            asrCard.addView(asrCol)
            root.addView(asrCard)
        }

        // 6. Failed / Truncated Recordings List
        if (data.failedRecordings.isNotEmpty()) {
            root.addView(sectionHeader("异常与被截断记录 (${data.failedRecordings.size})"))
            val failCard = card(ctx)
            val failCol = LinearLayout(ctx).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(12), dp(8), dp(12), dp(8))
            }
            for (r in data.failedRecordings.take(15)) {
                val rid = r.getString("id")
                val rTitle = r.optString("title").ifBlank { "录音记录" }
                val err = r.optString("error").ifBlank { "上次整理未完成" }
                val row = LinearLayout(ctx).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(0, dp(6), 0, dp(6))
                }
                val metaCol = LinearLayout(ctx).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    setOnClickListener { startActivity(RecordingDetailActivity.intent(ctx, rid)) }
                }
                metaCol.addView(TextView(ctx).apply {
                    text = rTitle
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
                })
                metaCol.addView(TextView(ctx).apply {
                    text = err
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    maxLines = 2
                    ellipsize = TextUtils.TruncateAt.END
                    setTextColor(ContextCompat.getColor(ctx, R.color.due_overdue))
                })
                row.addView(metaCol)
                row.addView(smallTextButton("一键重写") {
                    lifecycleScope.launch {
                        withContext(Dispatchers.IO) { AnalysisWorker.rewriteNow(app, rid, fromAudio = false, includePolish = true) }
                        Ui.toast(ctx, "已优先开始重写：$rTitle")
                        notifyChanged()
                    }
                })
                failCol.addView(row)
            }
            failCard.addView(failCol)
            root.addView(failCard)
        }

        // 7. Sample of Background Pending Items
        if (data.backlogSample.isNotEmpty()) {
            root.addView(sectionHeader("后台待整理列表 (${data.backlogPendingCount})"))
            val bgCard = card(ctx)
            val bgCol = LinearLayout(ctx).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(12), dp(8), dp(12), dp(8))
            }
            for (r in data.backlogSample.take(10)) {
                val rid = r.getString("id")
                val rTitle = r.optString("title").ifBlank { "录音记录" }
                val row = LinearLayout(ctx).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    setPadding(0, dp(6), 0, dp(6))
                }
                val metaCol = LinearLayout(ctx).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    setOnClickListener { startActivity(RecordingDetailActivity.intent(ctx, rid)) }
                }
                metaCol.addView(TextView(ctx).apply {
                    text = rTitle
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
                })
                metaCol.addView(TextView(ctx).apply {
                    text = "${r.optInt("textLength")} 字 · 等待空闲整理"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface_variant))
                })
                row.addView(metaCol)
                row.addView(smallTextButton("优先重写") {
                    lifecycleScope.launch {
                        withContext(Dispatchers.IO) { AnalysisWorker.rewriteNow(app, rid, fromAudio = false, includePolish = true) }
                        Ui.toast(ctx, "已加入优先队列第 1 位：$rTitle")
                        notifyChanged()
                    }
                })
                row.addView(smallTextButton("归档") {
                    lifecycleScope.launch {
                        withContext(Dispatchers.IO) { LocalStore.of(app).status(rid, "ready") }
                        Ui.toast(ctx, "已保留原文并移出待整理队列")
                        notifyChanged()
                    }
                })
                bgCol.addView(row)
            }
            bgCard.addView(bgCol)
            root.addView(bgCard)
        }
    }

    private fun buildActiveStatusCard(live: LiveAsr.Snapshot, analysis: AnalysisState.Snapshot, data: QueueSnapshot): View {
        val ctx = requireContext()
        val app = ctx.applicationContext
        val c = card(ctx)
        val col = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        val activeAsr = live.active
        val activeLlm = live.llmActive || live.polishActive || analysis.running
        if (activeAsr || activeLlm) {
            val title = if (activeAsr) {
                "正在转写：${live.title}"
            } else {
                val model = analysis.modelLabel.ifBlank { live.llmModel.ifBlank { live.polishModel.ifBlank { "AI 模型" } } }
                val recTitle = analysis.activeTitle.ifBlank { live.llmTitle.ifBlank { live.polishTitle.ifBlank { "当前记录" } } }
                "$model · $recTitle"
            }
            val phase = if (activeAsr) {
                live.rows.lastOrNull { it.text.isNotBlank() }?.text ?: live.phase
            } else {
                val st = AnalysisState.statusLine() ?: live.llmStatus.ifBlank { live.polishStatus }
                val stream = analysis.streamText.ifBlank { live.llmText.ifBlank { live.polishText } }.trim().takeLast(160)
                if (stream.isNotBlank()) "$st\n$stream" else st
            }
            col.addView(TextView(ctx).apply {
                text = title
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_primary))
            })
            col.addView(TextView(ctx).apply {
                text = phase
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface_variant))
                setPadding(0, dp(4), 0, dp(8))
            })
            val btnRow = LinearLayout(ctx).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.END
            }
            btnRow.addView(smallTextButton("查看实时过程") {
                startActivity(Intent(ctx, TranscribeLiveActivity::class.java).apply {
                    analysis.activeId?.let { putExtra("recordingId", it) }
                })
            })
            if (activeLlm && analysis.activeId != null) {
                btnRow.addView(smallTextButton("跳过当前条") {
                    val target = analysis.activeId
                    lifecycleScope.launch {
                        withContext(Dispatchers.IO) { AnalysisWorker.cancelActive(app, targetId = target, pauseBackground = false) }
                        Ui.toast(ctx, "已跳过当前条")
                        notifyChanged()
                    }
                })
            }
            btnRow.addView(smallTextButton("暂停队列") {
                lifecycleScope.launch {
                    withContext(Dispatchers.IO) {
                        if (activeAsr) RecordingQueueWorker.cancelActive(app)
                        AnalysisWorker.cancelActive(app, pauseBackground = true)
                    }
                    Ui.toast(ctx, "已暂停后台队列")
                    notifyChanged()
                }
            })
            col.addView(btnRow)
        } else {
            val paused = !data.autoScan || data.analysisPaused
            col.addView(TextView(ctx).apply {
                text = if (paused) "队列已暂停" else "当前无正在运行的转写或重写任务"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface))
            })
            col.addView(TextView(ctx).apply {
                text = "可在下方一键重写任意记录，或精细调整优先队列与待转写列表。"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_on_surface_variant))
                setPadding(0, dp(4), 0, dp(6))
            })
            if (paused || data.priorityItems.isNotEmpty() || data.asrEntries.isNotEmpty()) {
                col.addView(smallTextButton("继续运行队列") {
                    lifecycleScope.launch {
                        withContext(Dispatchers.IO) {
                            AnalysisWorker.setPaused(app, false)
                            if (Prefs.scanScope(app) in ImportScope.ranges && !Prefs.autoScan(app)) {
                                runCatching { AutoImportSettings.pause(app, false) }
                            }
                            if (RecordingQueue.of(app).pending() > 0) RecordingQueueWorker.schedule(app)
                            if (data.priorityItems.isNotEmpty()) {
                                AnalysisWorker.requestBatch(app, data.priorityItems.map { it.getString("id") })
                            } else {
                                AnalysisWorker.schedule(app)
                            }
                        }
                        Ui.toast(ctx, "已启动队列处理")
                        notifyChanged()
                    }
                })
            }
        }
        c.addView(col)
        return c
    }

    private fun sectionHeader(title: String): TextView = TextView(requireContext()).apply {
        text = title
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
        setTypeface(typeface, Typeface.BOLD)
        setTextColor(ContextCompat.getColor(requireContext(), R.color.md_on_surface))
        setPadding(0, dp(16), 0, dp(6))
    }

    private fun card(ctx: android.content.Context): MaterialCardView = MaterialCardView(ctx).apply {
        radius = dp(16).toFloat()
        cardElevation = 0f
        strokeWidth = dp(1)
        strokeColor = ContextCompat.getColor(ctx, R.color.md_outline_variant)
        setCardBackgroundColor(ContextCompat.getColor(ctx, R.color.md_surface_container_low))
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
    }

    private fun actionButton(label: String, primary: Boolean = false, onClick: () -> Unit): MaterialButton {
        val ctx = requireContext()
        val style = if (primary) com.google.android.material.R.attr.materialButtonStyle
        else com.google.android.material.R.attr.materialButtonOutlinedStyle
        return MaterialButton(ctx, null, style).apply {
            text = label
            isAllCaps = false
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = dp(6)
            }
            setOnClickListener { onClick() }
        }
    }

    private fun smallTextButton(label: String, onClick: () -> Unit): MaterialButton {
        val ctx = requireContext()
        return MaterialButton(ctx, null, com.google.android.material.R.attr.borderlessButtonStyle).apply {
            text = label
            isAllCaps = false
            minWidth = 0
            minimumWidth = 0
            minHeight = dp(32)
            minimumHeight = dp(32)
            setPadding(dp(8), dp(2), dp(8), dp(2))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTextColor(ContextCompat.getColor(ctx, R.color.md_primary))
            setOnClickListener { onClick() }
        }
    }

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()
}

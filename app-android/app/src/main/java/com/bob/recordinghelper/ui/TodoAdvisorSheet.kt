package com.bob.recordinghelper.ui

import android.content.res.ColorStateList
import android.graphics.Typeface
import android.os.Bundle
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
import com.bob.recordinghelper.LocalAsr
import com.bob.recordinghelper.ModelGate
import com.bob.recordinghelper.R
import com.bob.recordinghelper.llm.LlmEngine
import com.bob.recordinghelper.llm.LlmSettings
import com.bob.recordinghelper.local.LocalStore
import com.bob.recordinghelper.local.SyncWorker
import com.bob.recordinghelper.local.TodoAdvisor
import com.google.android.material.bottomsheet.BottomSheetBehavior
import com.google.android.material.bottomsheet.BottomSheetDialog
import com.google.android.material.bottomsheet.BottomSheetDialogFragment
import com.google.android.material.button.MaterialButton
import com.google.android.material.card.MaterialCardView
import com.google.android.material.chip.Chip
import com.google.android.material.chip.ChipGroup
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Interactive portfolio diagnosis & cleanup sheet (aligned 1:1 with iOS `TodoAdvisorSheet`).
 * Lets the user adjust the stale-days threshold (1/2/7/14/30 days), run AI deep triage,
 * bulk-clean stale/declined items, bulk-complete likely-done items, and browse todos by theme.
 */
class TodoAdvisorSheet : BottomSheetDialogFragment() {

    private var staleDays: Int = 2
    private var report: TodoAdvisor.Report? = null
    private var memorySnapshot: com.bob.recordinghelper.local.WorkingMemory.Snapshot? = null
    private var refining: Boolean = false
    private var streamPreview: String = ""
    private var errorText: String = ""
    private var contentLayout: LinearLayout? = null

    override fun onStart() {
        super.onStart()
        (dialog as? BottomSheetDialog)?.behavior?.apply {
            skipCollapsed = true
            state = BottomSheetBehavior.STATE_EXPANDED
        }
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
            setPadding(padH, dp(12), padH, dp(28))
        }
        contentLayout = root
        scroll.addView(root)
        return scroll
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        reloadReport()
    }

    override fun onDestroyView() {
        contentLayout = null
        super.onDestroyView()
    }

    private fun reloadReport(preserveAi: Boolean = false) {
        val ctx = requireContext().applicationContext
        lifecycleScope.launch {
            val (fresh, mem) = withContext(Dispatchers.IO) {
                val store = LocalStore.of(ctx)
                val todos = store.all("todo")
                val recsList = store.recordingList()
                val recs = recsList.associateBy { it.optString("id") }
                val adv = TodoAdvisor.buildInstantReport(todos, recs, staleThresholdDays = staleDays)
                val wm = com.bob.recordinghelper.local.WorkingMemory.buildSnapshot(
                    recordings = recsList,
                    todos = todos,
                    ownerName = com.bob.recordinghelper.local.WorkingMemory.ownerName(ctx),
                    ownerAliases = com.bob.recordinghelper.local.WorkingMemory.ownerAliases(ctx),
                )
                adv to wm
            }
            if (!preserveAi || report == null) {
                report = fresh
            }
            memorySnapshot = mem
            render()
        }
    }

    private fun runAiRefinement() {
        if (refining) return
        val base = report ?: return
        val ctx = requireContext().applicationContext
        refining = true
        streamPreview = ""
        errorText = ""
        render()

        lifecycleScope.launch {
            val res = withContext(Dispatchers.IO) {
                runCatching {
                    val remote = LlmSettings.remoteModel(ctx)
                    check(LlmSettings.mode(ctx) != LlmSettings.MODE_RULES) { "当前选择规则快筛，已保留规则诊断；如需 AI 复核，请先明确选择模型" }
                    check(LlmSettings.mode(ctx) != LlmSettings.MODE_REMOTE || remote != null) { "所选在线模型的配置或授权不完整，未改用本机模型" }
                    if (remote != null) {
                        val label = "在线模型 · ${LlmSettings.model(ctx)}"
                        TodoAdvisor.refineWithAi(remote, label, base) { piece ->
                            streamPreview = (streamPreview + piece).takeLast(320)
                            lifecycleScope.launch(Dispatchers.Main) { if (isAdded) render() }
                        }
                    } else {
                        val file = LlmEngine.modelIn(LocalAsr.llmDir(ctx))
                            ?: error("尚未配置在线 AI 或安装本地整理模型，已使用本机智能规则完成分类与过期诊断")
                        ModelGate.hold {
                            LlmEngine.load(file).use { local ->
                                TodoAdvisor.refineWithAi(local, "本机模型 · ${file.nameWithoutExtension}", base) { piece ->
                                    streamPreview = (streamPreview + piece).takeLast(320)
                                    lifecycleScope.launch(Dispatchers.Main) { if (isAdded) render() }
                                }
                            }
                        }
                    }
                }
            }
            refining = false
            res.onSuccess { refined ->
                report = refined
                errorText = ""
            }.onFailure { err ->
                errorText = err.message ?: "AI 深度复核未完成"
            }
            render()
        }
    }

    private fun bulkCleanStale(items: List<TodoAdvisor.ItemAdvice>, confirmed: Boolean = false) {
        if (items.isEmpty()) return
        if (!confirmed) {
            MaterialAlertDialogBuilder(requireContext()).setTitle("删除这 ${items.size} 项待办？")
                .setMessage("久远或无关是模型候选判断，不代表事项已经失效。请先核对；删除会同步到同一工作空间，当前页面没有一键撤销。")
                .setPositiveButton("确认删除") { _, _ -> bulkCleanStale(items, confirmed = true) }
                .setNegativeButton("取消", null).show()
            return
        }
        val ctx = requireContext().applicationContext
        lifecycleScope.launch {
            withContext(Dispatchers.IO) {
                val store = LocalStore.of(ctx)
                items.forEach { store.delete(it.todoId) }
                SyncWorker.schedule(ctx)
            }
            if (!isAdded || contentLayout == null) return@launch
            Ui.toast(requireContext(), "已清理 ${items.size} 项久远或无关待办")
            parentFragmentManager.setFragmentResult("changed", bundleOf())
            reloadReport()
        }
    }

    private fun bulkMarkDone(items: List<TodoAdvisor.ItemAdvice>) {
        if (items.isEmpty()) return
        val ctx = requireContext().applicationContext
        lifecycleScope.launch {
            withContext(Dispatchers.IO) {
                val store = LocalStore.of(ctx)
                items.forEach { store.setDone(it.todoId, true) }
                SyncWorker.schedule(ctx)
            }
            if (!isAdded || contentLayout == null) return@launch
            Ui.toast(requireContext(), "已将 ${items.size} 项标记为完成")
            parentFragmentManager.setFragmentResult("changed", bundleOf())
            reloadReport()
        }
    }

    private fun singleDelete(id: String, confirmed: Boolean = false) {
        if (!confirmed) {
            MaterialAlertDialogBuilder(requireContext()).setTitle("删除这项待办？")
                .setMessage("模型建议仅供参考。删除会同步到同一工作空间，当前页面没有一键撤销。")
                .setPositiveButton("确认删除") { _, _ -> singleDelete(id, confirmed = true) }
                .setNegativeButton("取消", null).show()
            return
        }
        val ctx = requireContext().applicationContext
        lifecycleScope.launch {
            withContext(Dispatchers.IO) {
                LocalStore.of(ctx).delete(id)
                SyncWorker.schedule(ctx)
            }
            if (!isAdded || contentLayout == null) return@launch
            parentFragmentManager.setFragmentResult("changed", bundleOf())
            reloadReport()
        }
    }

    private fun singleDone(id: String) {
        val ctx = requireContext().applicationContext
        lifecycleScope.launch {
            withContext(Dispatchers.IO) {
                LocalStore.of(ctx).setDone(id, true)
                SyncWorker.schedule(ctx)
            }
            if (!isAdded || contentLayout == null) return@launch
            parentFragmentManager.setFragmentResult("changed", bundleOf())
            reloadReport()
        }
    }

    private fun render() {
        val root = contentLayout ?: return
        val ctx = requireContext()
        root.removeAllViews()
        val r = report ?: return

        // Header row
        val headerRow = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val titleTv = TextView(ctx).apply {
            text = "✨ AI 待办智能梳理与过期清理"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 19f)
            setTypeface(typeface, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        val closeBtn = MaterialButton(ctx, null, com.google.android.material.R.attr.borderlessButtonStyle).apply {
            text = "完成"
            setOnClickListener { dismiss() }
        }
        headerRow.addView(titleTv)
        headerRow.addView(closeBtn)
        root.addView(headerRow)

        // 1. Summary Card
        val summaryCard = makeCard().apply {
            val inner = makeCardInner()
            val badge = TextView(ctx).apply {
                text = if (r.usedAI) "AI 深度复核总结 · ${r.aiModelLabel}" else "本机智能分类与时效诊断"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setTypeface(typeface, Typeface.BOLD)
                setTextColor(ContextCompat.getColor(ctx, R.color.md_primary))
            }
            inner.addView(badge)

            val summaryTv = TextView(ctx).apply {
                text = r.executiveSummary
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                setPadding(0, dp(6), 0, dp(6))
            }
            inner.addView(summaryTv)

            if (refining && streamPreview.isNotBlank()) {
                val streamTv = TextView(ctx).apply {
                    text = "实时推理：$streamPreview"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    setTextColor(ContextCompat.getColor(ctx, R.color.status_neutral_fg))
                    setPadding(0, 0, 0, dp(6))
                }
                inner.addView(streamTv)
            }
            if (errorText.isNotBlank()) {
                val errTv = TextView(ctx).apply {
                    text = errorText
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                    setTextColor(ContextCompat.getColor(ctx, R.color.due_overdue))
                    setPadding(0, 0, 0, dp(6))
                }
                inner.addView(errTv)
            }

            if (r.totalOpen > 0) {
                val aiBtn = MaterialButton(ctx).apply {
                    text = when {
                        refining -> "正在调用 AI 模型深度复核…"
                        r.usedAI -> "重新运行 AI 深度复核"
                        else -> "✨ 使用 AI 大模型深度复核"
                    }
                    isEnabled = !refining
                    setOnClickListener { runAiRefinement() }
                }
                inner.addView(aiBtn)
            }
            addView(inner)
        }
        root.addView(summaryCard)

        // 2. Stale threshold + Stale Cleanup Card
        val staleCard = makeCard().apply {
            val inner = makeCardInner()
            val secTitle = TextView(ctx).apply {
                text = "⏳ 久远事项清理（做不做已无所谓 · ${r.staleItems.size} 项）"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                setTypeface(typeface, Typeface.BOLD)
            }
            inner.addView(secTitle)

            val subLabel = TextView(ctx).apply {
                text = "判定为“久远”的天数阈值："
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setPadding(0, dp(6), 0, dp(4))
            }
            inner.addView(subLabel)

            val chips = ChipGroup(ctx).apply {
                isSingleSelection = true
                isSelectionRequired = true
            }
            for (d in listOf(1, 2, 7, 14, 30)) {
                val chip = Chip(ctx).apply {
                    text = "${d}天前"
                    isCheckable = true
                    isChecked = (staleDays == d)
                    setOnClickListener {
                        if (staleDays != d) {
                            staleDays = d
                            reloadReport()
                        }
                    }
                }
                chips.addView(chip)
            }
            inner.addView(chips)

            if (r.staleItems.isEmpty()) {
                val emptyTv = TextView(ctx).apply {
                    text = "没有超过 $staleDays 天的久远事项，也没有已婉拒的推销事项。"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                    setPadding(0, dp(8), 0, dp(4))
                }
                inner.addView(emptyTv)
            } else {
                val cleanBtn = MaterialButton(ctx).apply {
                    text = "一键清理全部久远/无关事项 (${r.staleItems.size})"
                    backgroundTintList = ColorStateList.valueOf(ContextCompat.getColor(ctx, R.color.due_overdue))
                    setOnClickListener { bulkCleanStale(r.staleItems) }
                }
                inner.addView(cleanBtn)

                for (item in r.staleItems.take(25)) {
                    inner.addView(makeAdviceRow(item, actionLabel = "清理", isDestructive = true) {
                        singleDelete(item.todoId)
                    })
                }
            }
            addView(inner)
        }
        root.addView(staleCard)

        // 3. Likely Done Card
        if (r.likelyDoneItems.isNotEmpty()) {
            val doneCard = makeCard().apply {
                val inner = makeCardInner()
                val secTitle = TextView(ctx).apply {
                    text = "✅ 疑似已完成（即时/顺手事项 · ${r.likelyDoneItems.size} 项）"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                    setTypeface(typeface, Typeface.BOLD)
                }
                inner.addView(secTitle)

                val doneBtn = MaterialButton(ctx).apply {
                    text = "一键全部标为已完成 (${r.likelyDoneItems.size})"
                    setOnClickListener { bulkMarkDone(r.likelyDoneItems) }
                }
                inner.addView(doneBtn)

                for (item in r.likelyDoneItems.take(25)) {
                    inner.addView(makeAdviceRow(item, actionLabel = "已完成", isDestructive = false) {
                        singleDone(item.todoId)
                    })
                }
                addView(inner)
            }
            root.addView(doneCard)
        }

        // 4. Theme Breakdown Card
        if (r.groups.isNotEmpty()) {
            val themeCard = makeCard().apply {
                val inner = makeCardInner()
                val secTitle = TextView(ctx).apply {
                    text = "🗂️ 按主题分类总览（共 ${r.groups.size} 类）"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                    setTypeface(typeface, Typeface.BOLD)
                    setPadding(0, 0, 0, dp(6))
                }
                inner.addView(secTitle)

                for (g in r.groups) {
                    val gHeader = TextView(ctx).apply {
                        text = "${g.name}（${g.items.size} 项）"
                        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
                        setTypeface(typeface, Typeface.BOLD)
                        setPadding(0, dp(8), 0, dp(4))
                    }
                    inner.addView(gHeader)
                    for (item in g.items.take(10)) {
                        val row = TextView(ctx).apply {
                            text = "• ${item.title}  [${item.verdict.label}]"
                            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                            setPadding(dp(8), dp(4), 0, dp(4))
                            setOnClickListener {
                                TodoEditSheet.newInstance(item.todoId).show(parentFragmentManager, "todo")
                            }
                        }
                        inner.addView(row)
                    }
                }
                addView(inner)
            }
            root.addView(themeCard)
        }

        memorySnapshot?.let { wm ->
            val memCard = makeCard().apply {
                val inner = makeCardInner()
                val mTitle = TextView(ctx).apply {
                    text = "跨录音工作记忆（${wm.events.size} 个项目/事件 · ${wm.entities.size} 位联系人）"
                    setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
                    setTypeface(typeface, Typeface.BOLD)
                }
                inner.addView(mTitle)
                for (ev in wm.events.take(6)) {
                    val evRow = TextView(ctx).apply {
                        val sup = if (ev.supersededCount > 0) " · 含 ${ev.supersededCount} 条旧口径覆盖" else ""
                        val who = if (ev.entities.isNotEmpty()) "（${ev.entities.joinToString("、")}）" else ""
                        text = "• ${ev.title}$who：待推进 ${ev.openCommitments.size} 项$sup\n  最新口径：${ev.latestInstruction.take(80)}"
                        setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
                        setPadding(0, dp(6), 0, dp(4))
                    }
                    inner.addView(evRow)
                }
                val exportBtn = MaterialButton(ctx, null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
                    text = "导出跨录音项目周报 (Markdown)"
                    setOnClickListener {
                        val md = com.bob.recordinghelper.local.WorkingMemory.exportPortfolioMarkdown(wm)
                        val intent = android.content.Intent(android.content.Intent.ACTION_SEND)
                            .setType("text/markdown")
                            .putExtra(android.content.Intent.EXTRA_SUBJECT, "跨录音工作记忆与项目周报")
                            .putExtra(android.content.Intent.EXTRA_TEXT, md)
                        startActivity(android.content.Intent.createChooser(intent, "导出周报"))
                    }
                }
                inner.addView(exportBtn)
                addView(inner)
            }
            root.addView(memCard)
        }
    }

    private fun makeCard(): MaterialCardView {
        val ctx = requireContext()
        return MaterialCardView(ctx).apply {
            radius = dp(18).toFloat()
            cardElevation = 0f
            strokeWidth = dp(1)
            strokeColor = ContextCompat.getColor(ctx, R.color.status_neutral_bg)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                topMargin = dp(12)
            }
        }
    }

    private fun makeCardInner(): LinearLayout {
        val ctx = requireContext()
        return LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            val p = dp(16)
            setPadding(p, p, p, p)
        }
    }

    private fun makeAdviceRow(
        item: TodoAdvisor.ItemAdvice,
        actionLabel: String,
        isDestructive: Boolean,
        onAction: () -> Unit,
    ): View {
        val ctx = requireContext()
        val row = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(8), 0, dp(8))
        }
        val left = LinearLayout(ctx).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener {
                TodoEditSheet.newInstance(item.todoId).show(parentFragmentManager, "todo")
            }
        }
        val titleTv = TextView(ctx).apply {
            text = item.title
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTypeface(typeface, Typeface.BOLD)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
        }
        val reasonTv = TextView(ctx).apply {
            val src = item.sourceTitle?.let { " · 来源：$it" }.orEmpty()
            text = "${item.reason}$src"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setTextColor(ContextCompat.getColor(ctx, R.color.status_neutral_fg))
        }
        left.addView(titleTv)
        left.addView(reasonTv)

        val btn = MaterialButton(ctx, null, com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
            text = actionLabel
            if (isDestructive) {
                setTextColor(ContextCompat.getColor(ctx, R.color.due_overdue))
            }
            setOnClickListener { onAction() }
        }
        row.addView(left)
        row.addView(btn)
        return row
    }

    private fun dp(v: Int): Int = TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_DIP,
        v.toFloat(),
        resources.displayMetrics
    ).toInt()

    companion object {
        fun newInstance() = TodoAdvisorSheet()
    }
}

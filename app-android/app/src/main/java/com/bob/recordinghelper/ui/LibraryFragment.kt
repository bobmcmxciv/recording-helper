package com.bob.recordinghelper.ui

import android.os.Bundle
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.widget.doAfterTextChanged
import androidx.lifecycle.lifecycleScope
import androidx.recyclerview.widget.DiffUtil
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.ListAdapter
import androidx.recyclerview.widget.RecyclerView
import com.bob.recordinghelper.R
import com.bob.recordinghelper.databinding.FragmentLibraryBinding
import com.bob.recordinghelper.databinding.ItemRecordingBinding
import com.bob.recordinghelper.local.AnalysisState
import com.bob.recordinghelper.local.AnalysisWorker
import com.bob.recordinghelper.local.LocalStore
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

class LibraryFragment : TabFragment() {
    private var _b: FragmentLibraryBinding? = null
    private val b get() = _b!!
    private var rows: List<JSONObject> = emptyList()
    private var todoCounts: Map<String, Int> = emptyMap()
    private var searchIds: Set<String>? = null
    private var lastAnalysisKey = ""
    private val adapter = RecordingAdapter(
        onOpen = { id -> startActivity(RecordingDetailActivity.intent(requireContext(), id)) },
        onLongPress = { rec -> showQuickActions(rec) },
    )

    private val importAudio = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isNotEmpty()) {
            val ctx = requireContext().applicationContext
            lifecycleScope.launch { val message = withContext(Dispatchers.IO) { Imports.audio(ctx, uris) }; toast(message); refresh() }
        }
    }

    override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, savedInstanceState: Bundle?): View {
        _b = FragmentLibraryBinding.inflate(inflater, container, false)
        return b.root
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        val columns = if (Ui.sidePane(b.root)) 1 else Ui.gridColumns(requireContext())
        b.list.layoutManager = if (columns > 1) androidx.recyclerview.widget.GridLayoutManager(requireContext(), columns) else LinearLayoutManager(requireContext())
        Ui.column(b.root, if (Ui.sidePane(b.root)) 1440 else Ui.gridMaxDp(requireContext()))
        b.list.adapter = adapter
        b.list.itemAnimator = null
        b.swipe.setOnRefreshListener { refresh() }
        b.fab.setOnClickListener { importAudio.launch(Imports.AUDIO_TYPES) }
        b.search.doAfterTextChanged { refresh() }
        b.filters.setOnCheckedStateChangeListener { _, _ -> apply() }
        b.list.addOnScrollListener(object : RecyclerView.OnScrollListener() {
            override fun onScrolled(rv: RecyclerView, dx: Int, dy: Int) { if (dy > 8) b.fab.shrink() else if (dy < -8) b.fab.extend() }
        })
        childFragmentManager.setFragmentResultListener("changed", viewLifecycleOwner) { _, _ -> refresh() }
    }

    private fun showQuickActions(rec: JSONObject) {
        val ctx = requireContext()
        val app = ctx.applicationContext
        val rid = rec.getString("id")
        val title = rec.optString("title").ifBlank { "录音记录" }
        val queued = AnalysisState.isQueued(rid)
        val options = ArrayList<Pair<String, () -> Unit>>()
        options.add("✨ 一键重写（重新校对 + 提炼纪要与待办）" to {
            lifecycleScope.launch {
                withContext(Dispatchers.IO) { AnalysisWorker.rewriteNow(app, rid, fromAudio = false, includePolish = true) }
                toast("已开始一键重写「$title」")
                refresh()
            }
        })
        options.add("🔄 仅重写纪要与待办（保留当前文稿）" to {
            lifecycleScope.launch {
                withContext(Dispatchers.IO) { AnalysisWorker.rewriteNow(app, rid, fromAudio = false, includePolish = false) }
                toast("已开始重写「$title」纪要与待办")
                refresh()
            }
        })
        options.add("🎙️ 从原音重新转写并重写" to {
            lifecycleScope.launch {
                val ok = withContext(Dispatchers.IO) { AnalysisWorker.rewriteNow(app, rid, fromAudio = true, includePolish = true) }
                toast(if (ok) "已加入转写优先队列第 1 位：$title" else "未找到原音文件，已改为重写文字稿")
                refresh()
            }
        })
        if (queued) {
            options.add("⏫ 置顶优先处理" to {
                AnalysisState.moveToFront(rid)
                toast("已置顶「$title」")
                refresh()
            })
            options.add("✕ 移出优先队列" to {
                AnalysisState.removePriority(rid)
                toast("已移出优先队列")
                refresh()
            })
        }
        options.add("📋 打开队列细化管理" to {
            QueueManageSheet().show(childFragmentManager, "queue-manage")
        })
        MaterialAlertDialogBuilder(ctx)
            .setTitle(title)
            .setItems(options.map { it.first }.toTypedArray()) { _, which -> options[which].second.invoke() }
            .setNegativeButton("取消", null)
            .show()
    }

    private val handler = android.os.Handler(android.os.Looper.getMainLooper())
    private val liveTicker = object : Runnable {
        override fun run() {
            if (_b != null && AnalysisState.snapshot().running) {
                adapter.refreshActive()
                handler.postDelayed(this, 1000)
            }
        }
    }
    private val analysisListener = {
        val state = AnalysisState.snapshot()
        val key = "${state.running}|${state.activeId}|${state.queuedIds.size}"
        if (key != lastAnalysisKey) {
            lastAnalysisKey = key
            refresh()
        } else adapter.refreshActive()
        if (state.running) {
            handler.removeCallbacks(liveTicker)
            handler.postDelayed(liveTicker, 1000)
        }
    }
    override fun onResume() {
        super.onResume()
        AnalysisState.addListener(analysisListener)
        if (AnalysisState.snapshot().running) {
            handler.removeCallbacks(liveTicker)
            handler.postDelayed(liveTicker, 1000)
        }
    }
    override fun onPause() {
        handler.removeCallbacks(liveTicker)
        AnalysisState.removeListener(analysisListener)
        super.onPause()
    }
    override fun onDestroyView() { _b = null; super.onDestroyView() }

    override fun refresh() {
        if (_b == null) return
        val ctx = requireContext().applicationContext
        val query = b.search.text?.toString()?.trim().orEmpty()
        load({
            val store = LocalStore.of(ctx)
            val recordings = store.recordingList().sortedByDescending { it.optString("occurredAt") }
            Triple(recordings, store.all("todo").groupingBy { it.optString("recordingId") }.eachCount(),
                query.takeIf { it.isNotEmpty() }?.let(store::searchRecordingIds))
        }) { (recordings, counts, matches) ->
            if (b.search.text?.toString()?.trim().orEmpty() != query) return@load
            rows = recordings; todoCounts = counts; searchIds = matches
            b.swipe.isRefreshing = false
            apply()
        }
    }

    private fun apply() {
        if (_b == null) return
        val status = when (b.filters.checkedChipId) {
            R.id.filterPending -> setOf("pending", "analyzing")
            R.id.filterReady -> setOf("ready")
            R.id.filterError -> setOf("error")
            R.id.filterSilent -> setOf("silent")
            else -> null
        }
        val filtered = rows.filter { r ->
            status == null || r.optString("status") in status ||
                (status == setOf("error") && r.optString("error").isNotBlank())
        }.filter { r -> searchIds?.contains(r.getString("id")) != false }
        val state = AnalysisState.snapshot()
        val queued = HashMap<String, Int>(state.queuedIds.size)
        state.queuedIds.forEachIndexed { index, id -> queued[id] = index + 1 }
        adapter.submitList(filtered.map {
            val id = it.getString("id")
            RecordingAdapter.Row(id, it, todoCounts[id] ?: 0, state.activeId == id, queued[id] ?: 0)
        })
        b.tvCount.text = if (filtered.size == rows.size) "${rows.size} 份记录" else "${filtered.size} / ${rows.size} 份"
        val empty = filtered.isEmpty()
        b.empty.root.visibility = if (empty) View.VISIBLE else View.GONE
        if (empty) {
            val searching = b.search.text?.isNotBlank() == true || status != null
            b.empty.tvTitle.text = if (searching) "没有匹配的录音" else getString(R.string.empty_recordings_title)
            b.empty.tvBody.text = if (searching) "换个关键词或筛选条件试试。" else getString(R.string.empty_recordings_body)
        }
    }
}

class RecordingAdapter(
    private val onOpen: (String) -> Unit,
    private val onLongPress: ((JSONObject) -> Unit)? = null,
) : ListAdapter<RecordingAdapter.Row, RecordingAdapter.VH>(DIFF) {
    // A row owns metadata and scalar state only, never a copied queue/stream or serialized body.
    class Row(val id: String, val json: JSONObject, val todoCount: Int, val active: Boolean, val queuePosition: Int)
    private var previousActive: String? = null
    fun refreshActive() {
        val active = AnalysisState.snapshot().activeId
        for (id in setOfNotNull(previousActive, active)) {
            val index = currentList.indexOfFirst { it.id == id }
            if (index >= 0) notifyItemChanged(index)
        }
        previousActive = active
    }
    class VH(val b: ItemRecordingBinding) : RecyclerView.ViewHolder(b.root)
    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int) = VH(ItemRecordingBinding.inflate(LayoutInflater.from(parent.context), parent, false))
    override fun onBindViewHolder(holder: VH, position: Int) {
        val row = getItem(position)
        Binders.recording(
            holder.b,
            row.json,
            row.todoCount,
            onClick = { onOpen(row.id) },
            onLongClick = onLongPress?.let { cb -> { cb(row.json) } },
        )
    }
    companion object {
        private val fields = arrayOf("title", "occurredAt", "status", "error", "summary", "textPreview", "hasText", "textLength", "speakerCount")
        val DIFF = object : DiffUtil.ItemCallback<Row>() {
            override fun areItemsTheSame(a: Row, b: Row) = a.id == b.id
            override fun areContentsTheSame(a: Row, b: Row) =
                a.todoCount == b.todoCount && a.active == b.active && a.queuePosition == b.queuePosition &&
                    fields.all { a.json.opt(it) == b.json.opt(it) }
        }
    }
}

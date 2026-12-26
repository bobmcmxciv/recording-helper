package com.bob.recordinghelper.ui

import android.media.MediaPlayer
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.SeekBar
import androidx.core.os.bundleOf
import androidx.lifecycle.lifecycleScope
import com.bob.recordinghelper.R
import com.bob.recordinghelper.databinding.SheetTodoEditBinding
import com.bob.recordinghelper.local.LocalStore
import com.bob.recordinghelper.local.MicArchive
import com.bob.recordinghelper.local.RecordingQueue
import com.bob.recordinghelper.local.SyncWorker
import com.google.android.material.bottomsheet.BottomSheetDialogFragment
import com.google.android.material.datepicker.MaterialDatePicker
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.time.ZoneOffset

/** Create or edit one todo. Reports "changed" to the parent fragment manager when something was saved. */
class TodoEditSheet : BottomSheetDialogFragment() {
    /** Landscape tablets and unfolded foldables otherwise open the sheet half-collapsed with the buttons below the fold. */
    override fun onStart() {
        super.onStart()
        (dialog as? com.google.android.material.bottomsheet.BottomSheetDialog)?.behavior?.apply {
            skipCollapsed = true
            state = com.google.android.material.bottomsheet.BottomSheetBehavior.STATE_EXPANDED
        }
    }

    private var _b: SheetTodoEditBinding? = null
    private val b get() = _b!!
    private val id: String? get() = arguments?.getString("id")
    private var recordingId = ""
    private var audioSource: String? = null
    private var player: MediaPlayer? = null
    private var userSeeking = false
    private val handler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            tickPlayer()
            handler.postDelayed(this, 400)
        }
    }

    override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, savedInstanceState: Bundle?): View {
        _b = SheetTodoEditBinding.inflate(inflater, container, false)
        return b.root
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        val ctx = requireContext().applicationContext
        val editing = id != null
        b.tvHeading.text = if (editing) "编辑待办" else "新建待办"
        b.btnDelete.visibility = if (editing) View.VISIBLE else View.GONE
        b.btnSource.visibility = View.GONE
        b.cardSource.visibility = View.GONE
        if (editing) lifecycleScope.launch {
            val loaded = withContext(Dispatchers.IO) {
                val store = LocalStore.of(ctx)
                val t = store.get(id!!) ?: return@withContext null
                val rid = t.optString("recordingId")
                val rec = if (rid.isNotBlank()) store.get(rid) else null
                val mic = if (rid.isNotBlank()) {
                    MicArchive.recordings(ctx).firstOrNull { "rec-" + LocalStore.hash(MicArchive.key(ctx, it.getString("id"))) == rid }
                        ?.let { MicArchive.audio(ctx, it.getString("id")).absolutePath }
                } else null
                val audio = if (rid.isNotBlank()) (mic ?: RecordingQueue.of(ctx).sourceFor(ctx, rid)) else null
                Triple(t, rec, audio)
            } ?: return@launch
            if (savedInstanceState == null) {
                fill(loaded.first)
            } else {
                recordingId = loaded.first.optString("recordingId")
                b.btnSource.visibility = if (recordingId.isBlank()) View.GONE else View.VISIBLE
            }
            bindSourceRecording(loaded.second, loaded.third)
        }
        b.btnSourcePlay.setOnClickListener { togglePlay() }
        b.sourceSeek.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                if (fromUser && player != null) {
                    val dur = player?.duration ?: 0
                    b.tvSourceTime.text = "${Ui.duration(progress / 1000L)} / ${Ui.duration(dur / 1000L)}"
                }
            }
            override fun onStartTrackingTouch(seekBar: SeekBar?) { userSeeking = true }
            override fun onStopTrackingTouch(seekBar: SeekBar?) {
                userSeeking = false
                val pos = seekBar?.progress ?: return
                runCatching { player?.seekTo(pos) }
            }
        })
        b.dueLayout.setEndIconOnClickListener {
            MaterialDatePicker.Builder.datePicker().setTitleText("选择期限").build().apply {
                addOnPositiveButtonClickListener { ms -> b.due.setText(Instant.ofEpochMilli(ms).atZone(ZoneOffset.UTC).toLocalDate().toString()) }
            }.show(parentFragmentManager, "due-date")
        }
        b.btnSave.setOnClickListener {
            val title = b.title.text?.toString()?.trim().orEmpty()
            if (title.isEmpty()) { b.title.error = "请输入内容"; return@setOnClickListener }
            val due = b.due.text?.toString()?.trim().orEmpty()
            lifecycleScope.launch {
                val cat = when (b.categoryGroup.checkedChipId) { b.catWork.id -> "work"; b.catPersonal.id -> "personal"; else -> "" }
                withContext(Dispatchers.IO) {
                    val store = LocalStore.of(ctx)
                    val tid = if (id == null) store.addTodo(title, due) else { store.updateTodo(id!!, title, due); id!! }
                    store.setCategory(tid, cat)
                    SyncWorker.schedule(ctx)
                }
                done()
            }
        }
        b.btnDelete.setOnClickListener {
            MaterialAlertDialogBuilder(requireContext()).setTitle("删除这条待办？").setMessage("同步工作空间中的副本也会被标记为删除。")
                .setPositiveButton("删除") { _, _ ->
                    lifecycleScope.launch { withContext(Dispatchers.IO) { LocalStore.of(ctx).delete(id!!); SyncWorker.schedule(ctx) }; done() }
                }.setNegativeButton("取消", null).show()
        }
        b.btnSource.setOnClickListener {
            stopPlayer()
            if (recordingId.isNotBlank()) startActivity(RecordingDetailActivity.intent(requireContext(), recordingId))
            dismiss()
        }
    }

    override fun onPause() {
        stopPlayer()
        super.onPause()
    }

    private var category = ""
    private fun fill(t: JSONObject) {
        category = com.bob.recordinghelper.local.LocalAnalysis.category(t.optString("category"))
        b.categoryGroup.check(when (category) { "work" -> b.catWork.id; "personal" -> b.catPersonal.id; else -> b.catNone.id })
        b.title.setText(t.optString("title"))
        b.due.setText(t.optString("due"))
        val evidence = t.optString("evidence").trim()
        b.tvEvidence.visibility = if (evidence.isBlank()) View.GONE else View.VISIBLE
        b.tvEvidence.text = "依据：$evidence"
        recordingId = t.optString("recordingId")
        b.btnSource.visibility = if (recordingId.isBlank()) View.GONE else View.VISIBLE
    }

    private fun bindSourceRecording(rec: JSONObject?, audio: String?) {
        if (_b == null || rec == null) return
        b.cardSource.visibility = View.VISIBLE
        b.tvSourceTitle.text = "来源录音：${rec.optString("title").ifBlank { "未命名录音" }}"
        val dateStr = Ui.friendly(rec.optString("occurredAt")).ifBlank { Ui.date(rec.optString("occurredAt")) }
        b.tvSourceMeta.text = if (dateStr.isNotBlank()) "录音时间：$dateStr" else "关联录音"
        val playable = audio?.let { it.startsWith("content://") || File(it).isFile } == true
        audioSource = if (playable) audio else null
        b.layoutSourcePlayer.visibility = if (playable) View.VISIBLE else View.GONE
    }

    private fun togglePlay() {
        val src = audioSource ?: return
        val p = player
        if (p != null) {
            if (p.isPlaying) {
                p.pause()
                b.btnSourcePlay.setIconResource(R.drawable.ic_play)
            } else {
                p.start()
                b.btnSourcePlay.setIconResource(R.drawable.ic_pause)
                handler.post(ticker)
            }
            return
        }
        try {
            val media = MediaPlayer()
            val ctx = requireContext()
            if (src.startsWith("content://")) media.setDataSource(ctx, Uri.parse(src)) else media.setDataSource(src)
            media.setOnCompletionListener {
                _b?.btnSourcePlay?.setIconResource(R.drawable.ic_play)
                _b?.sourceSeek?.progress = 0
            }
            media.setOnErrorListener { _, _, _ ->
                stopPlayer()
                if (isAdded) Ui.toast(requireContext(), "无法播放原录音")
                true
            }
            media.prepare()
            media.start()
            player = media
            b.sourceSeek.max = maxOf(media.duration, 1)
            b.btnSourcePlay.setIconResource(R.drawable.ic_pause)
            handler.post(ticker)
        } catch (_: Exception) {
            stopPlayer()
            if (isAdded) Ui.toast(requireContext(), "无法播放：原文件可能已移动或授权失效")
        }
    }

    private fun tickPlayer() {
        val p = player ?: return
        val binding = _b ?: return
        runCatching {
            if (!userSeeking) {
                binding.sourceSeek.progress = p.currentPosition
            }
            binding.tvSourceTime.text = "${Ui.duration(p.currentPosition / 1000L)} / ${Ui.duration(p.duration / 1000L)}"
        }
    }

    private fun stopPlayer() {
        handler.removeCallbacks(ticker)
        runCatching { player?.release() }
        player = null
        _b?.btnSourcePlay?.setIconResource(R.drawable.ic_play)
    }

    private fun done() {
        stopPlayer()
        parentFragmentManager.setFragmentResult("changed", bundleOf())
        dismissAllowingStateLoss()
    }

    override fun onDestroyView() {
        stopPlayer()
        _b = null
        super.onDestroyView()
    }

    companion object {
        fun newInstance(id: String?) = TodoEditSheet().apply { arguments = bundleOf("id" to id) }
    }
}

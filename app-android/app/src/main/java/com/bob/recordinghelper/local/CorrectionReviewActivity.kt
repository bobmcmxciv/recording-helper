package com.bob.recordinghelper.local

import android.content.Intent
import android.os.Bundle
import android.widget.TextView
import androidx.activity.enableEdgeToEdge
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import com.bob.recordinghelper.databinding.ActivityKnowledgeBinding
import com.bob.recordinghelper.ui.Ui
import com.google.android.material.button.MaterialButton
import com.google.android.material.checkbox.MaterialCheckBox
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class CorrectionReviewActivity : AppCompatActivity() {
    private lateinit var b: ActivityKnowledgeBinding
    private val id by lazy { intent.getStringExtra("id").orEmpty() }
    private var source = ""
    private var document: TranscriptCorrections.Document? = null
    private var revision = "none"
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState); enableEdgeToEdge()
        b = ActivityKnowledgeBinding.inflate(layoutInflater); setContentView(b.root)
        Ui.insets(b.root, top = b.appbar, bottom = b.scroll); Ui.column(b.scroll, 720)
        b.toolbar.title = "逐处校对与原文依据"; b.toolbar.setNavigationOnClickListener { finish() }
    }
    override fun onResume() { super.onResume(); refresh() }
    private fun text(value: String) { b.body.addView(TextView(this).apply { text = value; textSize = 15f; setPadding(0, 14, 0, 10); setTextIsSelectable(true) }) }
    private fun button(label: String, action: () -> Unit) { b.body.addView(MaterialButton(this).apply { text = label; setOnClickListener { action() } }) }
    private fun refresh() = lifecycleScope.launch {
        b.body.removeAllViews()
        button("返回录音详情核对原音") { finish() }
        button("管理人物与已确认别名") { startActivity(Intent(this@CorrectionReviewActivity, PeopleActivity::class.java)) }
        try {
            val state = withContext(Dispatchers.IO) {
                val record = LocalStore.of(this@CorrectionReviewActivity).get(id) ?: error("录音不存在")
                require(!record.optBoolean("deleted")) { "录音已删除" }
                val raw = record.getString("text")
                val snapshot = CorrectionStore.snapshot(this@CorrectionReviewActivity, id, raw)
                snapshot.document?.let { check(it.rendered(raw) == record.optString("polished").ifBlank { raw }) {
                    "另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对"
                } }
                Triple(raw, snapshot.document, snapshot.revision)
            }
            source = state.first; document = state.second; revision = state.third
            val current = document
            text("原始转写保留。片段编号定位原文，不是音频时间戳；日期、金额、否定或身份疑点请先回详情试听。采用本次修改不会自动确认全局别名。")
            if (current == null) { text("尚无逐处校对记录；旧润色稿不会被当作已核验结果。请回详情运行一次 AI 校对。"); return@launch }
            text("${current.model}\n${current.reviewSummary()}")
            val segments = TranscriptCorrections.segments(source).associateBy { it.id }
            current.edits.forEach { edit ->
                val stateLabel = when (edit.status) { "automatic" -> "自动应用"; "accepted" -> "已人工采用"; "rejected" -> "已撤销／拒绝"; "blocked" -> "禁止应用"; else -> "待核对" }
                text("片段 #${edit.segment} · $stateLabel\n原文：${segments[edit.segment]?.raw}\n修改：${edit.before} → ${edit.after.ifEmpty { "（删除）" }}\n依据：${edit.reason}")
                if (edit.status != "blocked") button(if (edit.applied) "撤销这处修改并重新整理" else "核对并采用这处修改") {
                    if (edit.applied) commit(edit, false) else confirm(edit)
                }
                if (edit.kind == "person" && edit.applied) button("另行确认「${edit.before}」为此人的别名") { remember(edit) }
            }
            button("使用当前校对结果重新整理") {
                lifecycleScope.launch {
                    try {
                        check(!AnalysisState.isQueuedOrActive(id)) { "本条录音正在处理，请先结束" }
                        withContext(Dispatchers.IO) { AnalysisWorker.requestNow(applicationContext, id, forcePolish = false) }
                        Ui.toast(this@CorrectionReviewActivity, "已排队；引用仍回填原始转写")
                    } catch (error: Exception) { Ui.toast(this@CorrectionReviewActivity, error.message ?: "无法排队") }
                }
            }
        } catch (error: Exception) { text("校对记录不可应用：${error.message}。原文保留，请回详情重新校对。"); document = null }
    }
    private fun confirm(edit: TranscriptCorrections.Edit) {
        val check = MaterialCheckBox(this).apply { text = "我已核对原文及必要的原音，确认此处不是模型猜测"; setPadding(28, 12, 28, 12) }
        val dialog = MaterialAlertDialogBuilder(this).setTitle("${edit.before} → ${edit.after}").setMessage(edit.reason)
            .setView(check).setPositiveButton("采用并重新整理", null).setNegativeButton("取消", null).create()
        dialog.show(); val button = dialog.getButton(android.content.DialogInterface.BUTTON_POSITIVE); button.isEnabled = false
        check.setOnCheckedChangeListener { _, value -> button.isEnabled = value }
        button.setOnClickListener { if (check.isChecked) { dialog.dismiss(); commit(edit, true) } }
    }
    private fun commit(edit: TranscriptCorrections.Edit, accept: Boolean) {
        val current = document ?: return; val raw = source; val expected = revision
        lifecycleScope.launch {
            try {
                check(!AnalysisState.isQueuedOrActive(id)) { "本条录音正在处理，请先结束" }
                withContext(Dispatchers.IO) {
                    LocalStore.of(applicationContext).saveCorrection(id, raw, current.review(edit.id, accept), expected, expectedPolished = current.rendered(raw))
                }
                refresh()
            } catch (error: Exception) {
                Ui.toast(this@CorrectionReviewActivity, error.message ?: "修改未保存")
                return@launch
            }
            try {
                withContext(Dispatchers.IO) { AnalysisWorker.requestNow(applicationContext, id, forcePolish = false) }
                Ui.toast(this@CorrectionReviewActivity, "决定已保存，正在重新整理；原文未覆盖")
            } catch (error: Exception) {
                Ui.toast(this@CorrectionReviewActivity, "决定已保存，但重新整理未排队：${error.message}")
            }
        }
    }
    private fun remember(edit: TranscriptCorrections.Edit) {
        MaterialAlertDialogBuilder(this).setTitle("确认可用于后续录音的别名？")
            .setMessage("你已核实「${edit.before}」与「${edit.after}」属于同一人，不仅是这一次读音相近。确认后会用于本机后续校对；不改变声纹身份。")
            .setPositiveButton("确认并记住") { _, _ -> lifecycleScope.launch {
                try {
                    withContext(Dispatchers.IO) {
                        PeopleLibrary.alias(applicationContext, edit.personId, edit.after, edit.before, true)
                    }
                    Ui.toast(this@CorrectionReviewActivity, "已保存为确认别名")
                } catch (error: Exception) { Ui.toast(this@CorrectionReviewActivity, error.message ?: "别名未保存") }
            } }.setNegativeButton("取消", null).show()
    }
}

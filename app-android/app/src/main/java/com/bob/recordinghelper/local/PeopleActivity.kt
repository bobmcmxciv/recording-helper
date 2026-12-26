package com.bob.recordinghelper.local

import android.os.Bundle
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import com.bob.recordinghelper.databinding.ActivityKnowledgeBinding
import com.bob.recordinghelper.llm.LlmSettings
import com.bob.recordinghelper.ui.Ui
import com.google.android.material.button.MaterialButton
import com.google.android.material.checkbox.MaterialCheckBox
import com.google.android.material.dialog.MaterialAlertDialogBuilder
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class PeopleActivity : AppCompatActivity() {
    private lateinit var b: ActivityKnowledgeBinding
    private val choose = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) lifecycleScope.launch {
            val result = withContext(Dispatchers.IO) { runCatching {
                val text = contentResolver.openInputStream(uri)!!.use { input ->
                    val bytes = input.readNBytes(1_048_577)
                    require(bytes.size <= 1_048_576) { "人物清单超过 1 MiB" }
                    bytes.toString(Charsets.UTF_8)
                }
                text to PeopleCatalog.decode(text).people.size
            } }
            result.onSuccess { (text, count) ->
                MaterialAlertDialogBuilder(this@PeopleActivity).setTitle("导入 $count 条人物／术语？")
                    .setMessage("相同编号冲突时拒绝覆盖。请确认文件来源可信。")
                    .setPositiveButton("确认导入") { _, _ -> operate { "已新增 ${PeopleLibrary.import(this@PeopleActivity, text)} 条，旧资料保留" } }
                    .setNegativeButton("取消", null).show()
            }.onFailure { Ui.toast(this@PeopleActivity, it.message ?: "人物清单无法读取") }
        }
    }
    private val export = registerForActivityResult(ActivityResultContracts.CreateDocument("application/json")) { uri ->
        if (uri != null) operate {
            val encoded = PeopleLibrary.load(this).encode()
            contentResolver.openOutputStream(uri)!!.bufferedWriter().use { it.write(encoded) }
            "已导出人物资料"
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState); enableEdgeToEdge()
        b = ActivityKnowledgeBinding.inflate(layoutInflater); setContentView(b.root)
        Ui.insets(b.root, top = b.appbar, bottom = b.scroll); Ui.column(b.scroll, 720)
        b.toolbar.title = "人物、别名与术语"; b.toolbar.setNavigationOnClickListener { finish() }
    }
    override fun onResume() { super.onResume(); refresh(autoExtract = true) }
    private fun text(value: String) { b.body.addView(TextView(this).apply { text = value; textSize = 15f; setPadding(0, 16, 0, 12); setTextIsSelectable(true) }) }
    private fun button(label: String, action: () -> Unit) { b.body.addView(MaterialButton(this).apply { text = label; setOnClickListener { action() } }) }
    private fun refresh(autoExtract: Boolean = false): kotlinx.coroutines.Job = lifecycleScope.launch {
        b.body.removeAllViews()
        try {
            val catalog = withContext(Dispatchers.IO) {
                if (autoExtract) PeopleLibrary.autoOrganize(this@PeopleActivity)
                PeopleLibrary.load(this@PeopleActivity)
            }
            text("✨ 已开启自动人物与同音别名整理：系统自动从通话标题、声纹库、说话人标签、纪要待办与 AI 校对结果中提取人物、项目备注及同音错字别名，并在校对时自动应用，无需逐条手动录入或勾选。")
            button("✨ 立即从全部录音自动提取并整理人物") {
                operate {
                    val (addedP, addedA) = PeopleLibrary.autoOrganize(this@PeopleActivity)
                    val total = PeopleLibrary.load(this@PeopleActivity).people.size
                    "自动整理完成：共 $total 位人物/术语（本次新增 $addedP 人、$addedA 个同音别名）"
                }
            }
            button("手动新增人物／术语") { edit(null) }
            button("导入人物 JSON（兼容旧版 entities）") { choose.launch(arrayOf("application/json", "text/plain")) }
            button("显式导出人物 JSON") { export.launch("recording-helper-people.json") }
            val consent = MaterialCheckBox(this@PeopleActivity).apply {
                text = "允许在线校对携带相关人员与别名（开启在线 AI 后默认自动启用）"
                isChecked = LlmSettings.peopleAllowed(this@PeopleActivity)
                setOnCheckedChangeListener { _, checked ->
                    LlmSettings.allowPeople(this@PeopleActivity, checked)
                }
            }
            b.body.addView(consent)
            text("${catalog.people.size} 条本机人物与术语")
            catalog.people.forEach { person ->
                val aliasStr = if (person.aliases.isEmpty()) "" else " · 同音别名：${person.aliases.joinToString("、") { it.value }}"
                val noteStr = if (person.notes.isBlank()) "" else "（${person.notes.take(24)}）"
                button("${person.name}$noteStr$aliasStr") { details(person) }
            }
        } catch (error: Exception) { text("资料无法读取，已停止修改以保护原文件：${error.message}") }
    }
    private fun operate(action: () -> String): kotlinx.coroutines.Job = lifecycleScope.launch {
        try { val message = withContext(Dispatchers.IO) { action() }; Ui.toast(this@PeopleActivity, message); refresh() }
        catch (error: Exception) { Ui.toast(this@PeopleActivity, error.message ?: "操作失败，原资料保留") }
    }
    private fun field(box: LinearLayout, label: String, value: String): TextInputEditText {
        val layout = TextInputLayout(this).apply { hint = label }
        val input = TextInputEditText(this).apply { setText(value) }
        layout.addView(input); box.addView(layout); return input
    }
    private fun edit(person: KnownPerson?) {
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(32, 12, 32, 12) }
        val name = field(box, "规范名称（必填）", person?.name.orEmpty())
        val type = field(box, "类型：person / org / term", person?.type ?: "person")
        val notes = field(box, "单位、角色或项目；不要填写密钥等秘密", person?.notes.orEmpty())
        MaterialAlertDialogBuilder(this).setTitle(if (person == null) "新增资料" else "编辑资料").setView(box)
            .setPositiveButton("保存") { _, _ -> operate { PeopleLibrary.put(this, person, name.text.toString(), type.text.toString().trim(), notes.text.toString()); "已保存" } }
            .setNegativeButton("取消", null).show()
    }
    private fun details(person: KnownPerson) {
        val labels = arrayOf("编辑规范名／备注", "新增同音别名", "删除这条资料") + person.aliases.map { "${if (it.confirmed) "已生效" else "待确认"}：${it.value}" }
        MaterialAlertDialogBuilder(this).setTitle(person.name).setItems(labels) { _, index ->
            when (index) {
                0 -> edit(person)
                1 -> aliasDialog(person)
                2 -> MaterialAlertDialogBuilder(this).setTitle("删除 ${person.name}？").setMessage("只删除本机人物资料，不改录音、历史纠错或声纹。")
                    .setPositiveButton("删除") { _, _ -> operate { PeopleLibrary.remove(this, person); "已删除" } }.setNegativeButton("取消", null).show()
                else -> {
                    val alias = person.aliases[index - 3]
                    MaterialAlertDialogBuilder(this).setTitle("${alias.value} → ${person.name}")
                        .setMessage("后续录音校对遇到「${alias.value}」时将自动修正为「${person.name}」。")
                        .setPositiveButton(if (alias.confirmed) "改为待确认" else "设为自动生效") { _, _ -> operate { PeopleLibrary.alias(this, person.id, person.name, alias.value, !alias.confirmed); "别名状态已保存" } }
                        .setNeutralButton("移除此别名") { _, _ -> operate { PeopleLibrary.alias(this, person.id, person.name, alias.value, null); "已移除" } }.setNegativeButton("取消", null).show()
                }
            }
        }.show()
    }
    private fun aliasDialog(person: KnownPerson) {
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(32, 12, 32, 12) }
        val value = field(box, "同音别名或常见误写", "")
        MaterialAlertDialogBuilder(this).setTitle("添加到 ${person.name}").setView(box)
            .setPositiveButton("保存") { _, _ ->
                val alias = value.text.toString()
                operate { PeopleLibrary.alias(this, person.id, person.name, alias, true); "已保存别名" }
            }
            .setNegativeButton("取消", null).show()
    }
}

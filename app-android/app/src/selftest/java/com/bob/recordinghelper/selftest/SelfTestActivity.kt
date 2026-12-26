package com.bob.recordinghelper.selftest

import androidx.activity.ComponentActivity
import androidx.activity.enableEdgeToEdge
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.*
import com.bob.recordinghelper.BuildConfig

/** Exists only in the separately installed selftest APK, never in production release. */
class SelfTestActivity : ComponentActivity() {
    private val handler = Handler(Looper.getMainLooper())
    private lateinit var action: Spinner
    private lateinit var fixture: EditText
    private lateinit var runId: EditText
    private lateinit var text: EditText
    private lateinit var accelerated: CheckBox
    private lateinit var speakers: CheckBox
    private lateinit var summary: TextView
    private lateinit var start: Button
    private val refresh = object : Runnable {
        override fun run() {
            summary.text = SelfTestRunner.summary
            start.isEnabled = !SelfTestRunner.running
            handler.postDelayed(this, 500)
        }
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        check(BuildConfig.ISOLATED_SELF_TEST && packageName.endsWith(".selftest"))
        // Activity-scoped only; HOME/power-key lifecycle tests still turn the screen off normally.
        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(24, 24, 24, 24) }
        val root = ScrollView(this).apply { addView(column) }
        setContentView(root)
        com.bob.recordinghelper.ui.Ui.insets(root, root, root)
        column.addView(TextView(this).apply {
            text = "隔离自检：不联网、不扫描、不读取个人包。仅处理明确放入本应用 files/fixtures 的公开 WAV。结果保留在 files/results。"
        })
        action = Spinner(this).apply {
            adapter = ArrayAdapter(this@SelfTestActivity, android.R.layout.simple_spinner_dropdown_item, ACTIONS)
        }
        column.addView(action)
        fun input(hint: String) = EditText(this).apply { this.hint = hint; column.addView(this) }
        fixture = input("fixture 文件名，例如 public.wav")
        runId = input("唯一 runId（留空自动生成）")
        text = input("明确提供的合成文本（polish / analyze / local / generate）").apply {
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE
            minLines = 3
            maxLines = 6
            isVerticalScrollBarEnabled = true
        }
        accelerated = CheckBox(this).apply { this.text = "请求硬件加速（结果记录实际引擎，允许生产回退）"; column.addView(this) }
        speakers = CheckBox(this).apply { this.text = "启用说话人分离（需要本应用 asr/spk.tflite）"; column.addView(this) }
        start = Button(this).apply {
            this.text = "开始选定动作"
            setOnClickListener { launch(null) }
            column.addView(this)
        }
        column.addView(Button(this).apply { this.text = "取消当前动作"; setOnClickListener { SelfTestRunner.cancel() } })
        summary = TextView(this).apply { setTextIsSelectable(true); column.addView(this) }
        accept(intent)
    }

    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent); accept(intent) }
    private fun accept(intent: Intent) {
        if (intent.getStringExtra("action") == "cancel") { SelfTestRunner.cancel(); return }
        intent.getStringExtra("action")?.let { val index = ACTIONS.indexOf(it); if (index >= 0) action.setSelection(index) }
        intent.getStringExtra("fixture")?.let { fixture.setText(it) }
        intent.getStringExtra("runId")?.let { runId.setText(it) }
        intent.getStringExtra("text")?.let { text.setText(it) }
        accelerated.isChecked = intent.getBooleanExtra("accelerated", accelerated.isChecked)
        speakers.isChecked = intent.getBooleanExtra("speakers", speakers.isChecked)
        if (intent.getBooleanExtra("start", false)) launch(intent)
    }
    private fun launch(intent: Intent?) {
        try {
            SelfTestRunner.start(applicationContext, SelfTestRunner.Request(
                action = intent?.getStringExtra("action") ?: action.selectedItem.toString(),
                fixture = fixture.text.toString(), runId = runId.text.toString(), text = text.text.toString(),
                accelerated = accelerated.isChecked, speakers = speakers.isChecked,
                concurrency = intent?.getIntExtra("concurrency", 1) ?: 1,
                timeoutSeconds = intent?.getIntExtra("timeoutSeconds", 1800) ?: 1800,
                maxTokens = intent?.getIntExtra("maxTokens", 64) ?: 64,
                cancelAfterFirstToken = intent?.getBooleanExtra("cancelAfterFirstToken", false) ?: false,
            ))
        } catch (e: Exception) { summary.text = e.message; Toast.makeText(this, e.message, Toast.LENGTH_LONG).show() }
    }
    override fun onStart() { super.onStart(); handler.post(refresh) }
    override fun onStop() { handler.removeCallbacks(refresh); super.onStop() }
    companion object { private val ACTIONS = arrayOf("asr", "queue", "polish", "analyze", "local", "regression", "generate") }
}

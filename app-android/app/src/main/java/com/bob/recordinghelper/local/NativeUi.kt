package com.bob.recordinghelper.local

import android.app.Activity
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.view.View
import android.widget.*
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat

class NativeUi(val activity: Activity) {
    val dark = activity.resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK == android.content.res.Configuration.UI_MODE_NIGHT_YES
    val bg = Color.parseColor(if (dark) "#101D23" else "#F4F6F5")
    val surface = Color.parseColor(if (dark) "#1D2D34" else "#FFFFFF")
    val ink = Color.parseColor(if (dark) "#EBF4F1" else "#142D35")
    val muted = Color.parseColor(if (dark) "#A4B7B5" else "#647A7B")
    val accent = Color.parseColor(if (dark) "#77D8BC" else "#137A64")
    val root = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(bg) }
    fun dp(n: Int) = (n * activity.resources.displayMetrics.density).toInt()
    fun mount() {
        activity.setContentView(root)
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, i ->
            val s = i.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.ime())
            v.setPadding(s.left, s.top, s.right, s.bottom); i
        }
        ViewCompat.requestApplyInsets(root)
        androidx.core.view.WindowCompat.getInsetsController(activity.window, root).isAppearanceLightStatusBars = !dark
    }
    fun text(value: String, size: Float = 15f, color: Int = ink, bold: Boolean = false) = TextView(activity).apply {
        text = value; textSize = size; setTextColor(color); setLineSpacing(dp(3).toFloat(), 1f)
        if (bold) setTypeface(typeface, Typeface.BOLD)
        setPadding(0, dp(5), 0, dp(5))
    }
    fun stack() = LinearLayout(activity).apply { orientation = LinearLayout.VERTICAL }
    fun round(color: Int, radius: Int = 20) = GradientDrawable().apply { setColor(color); cornerRadius = dp(radius).toFloat() }
    fun card(parent: LinearLayout, color: Int = surface): LinearLayout = stack().apply {
        background = round(color); setPadding(dp(20), dp(16), dp(20), dp(18))
        parent.addView(this, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(14) })
    }
    fun button(label: String, primary: Boolean = false, action: () -> Unit) = Button(activity).apply {
        text = label; isAllCaps = false; textSize = 15f; minHeight = dp(52)
        setTextColor(if (primary) Color.WHITE else accent)
        background = round(if (primary) Color.parseColor("#137A64") else surface, 14)
        setPadding(dp(14), dp(6), dp(14), dp(6)); setOnClickListener { action() }
        layoutParams = LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(8); bottomMargin = dp(4) }
    }
    fun content(): LinearLayout {
        val body = stack().apply { setPadding(dp(20), dp(16), dp(20), dp(24)) }
        root.addView(ScrollView(activity).apply { isFillViewport = true; addView(body) }, LinearLayout.LayoutParams(-1, 0, 1f))
        return body
    }
    fun header(kicker: String, title: String, subtitle: String, parent: LinearLayout) {
        parent.addView(text(kicker, 12f, accent, true)); parent.addView(text(title, 30f, ink, true))
        parent.addView(text(subtitle, 14f, muted)); parent.addView(View(activity), LinearLayout.LayoutParams(1, dp(16)))
    }
    fun field(hint: String, value: String = "", secret: Boolean = false) = EditText(activity).apply {
        this.hint = hint; setText(value); setTextColor(ink); setHintTextColor(muted); textSize = 15f
        minHeight = dp(54); setPadding(dp(12), dp(10), dp(12), dp(10)); background = round(surface, 12)
        if (secret) inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD
        layoutParams = LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(10) }
    }
}

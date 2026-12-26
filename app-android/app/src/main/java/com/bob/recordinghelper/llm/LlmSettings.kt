package com.bob.recordinghelper.llm

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities

/**
 * Which model turns transcripts into notes and todos. Local is the default; the online path only becomes active
 * after the user has read the data-sharing notice and confirmed it (recorded as [consentAt]).
 * Switching back to local or rules mode ALWAYS preserves the saved API key(s), baseUrl, model, and consent.
 */
object LlmSettings {
    const val MODE_LOCAL = "local"
    const val MODE_REMOTE = "remote"
    const val MODE_RULES = "rules"
    const val MAX_REMOTE_CONCURRENCY = 256
    val REMOTE_CONCURRENCY_OPTIONS: List<Int> = listOf(1, 2, 4, 8, 16, 32, 64, 128, 256)
    fun clampRemoteConcurrency(value: Int): Int = value.coerceIn(1, MAX_REMOTE_CONCURRENCY)
    fun applyConcurrencyLimit(ctx: Context) = RemoteTextModel.configureConcurrency(remoteConcurrency(ctx))

    private fun p(ctx: Context) = ctx.getSharedPreferences("llm-settings", Context.MODE_PRIVATE)

    fun mode(ctx: Context): String = p(ctx).getString("mode", MODE_LOCAL) ?: MODE_LOCAL
    fun providerId(ctx: Context): String = p(ctx).getString("provider", "") ?: ""
    fun baseUrl(ctx: Context): String = p(ctx).getString("baseUrl", "") ?: ""
    fun apiKey(ctx: Context): String = p(ctx).getString("apiKey", "") ?: ""
    fun model(ctx: Context): String {
        val raw = p(ctx).getString("model", "") ?: ""
        if (providerId(ctx) == "deepseek" && raw == "deepseek-chat") return "deepseek-flash"
        return raw
    }
    fun wifiOnly(ctx: Context): Boolean = p(ctx).getBoolean("wifiOnly", true)
    fun consentAt(ctx: Context): Long = p(ctx).getLong("consentAt", 0L)
    fun remoteConcurrency(ctx: Context): Int {
        val prefs = p(ctx)
        val pid = providerId(ctx)
        val fallback = LlmProviders.byId(pid)?.defaultConcurrency ?: MAX_REMOTE_CONCURRENCY
        val raw = when {
            pid.isNotBlank() && prefs.contains("remoteConcurrency:$pid") -> prefs.getInt("remoteConcurrency:$pid", fallback)
            prefs.contains("remoteConcurrency") -> prefs.getInt("remoteConcurrency", fallback)
            else -> fallback
        }
        return clampRemoteConcurrency(raw)
    }
    fun setRemoteConcurrency(ctx: Context, concurrency: Int) {
        val clamped = clampRemoteConcurrency(concurrency)
        val pid = providerId(ctx)
        val editor = p(ctx).edit().putInt("remoteConcurrency", clamped)
        if (pid.isNotBlank()) editor.putInt("remoteConcurrency:$pid", clamped)
        editor.apply()
        applyConcurrencyLimit(ctx)
    }
    fun savedConcurrencyFor(ctx: Context, providerId: String): Int {
        val prefs = p(ctx)
        val fallback = LlmProviders.byId(providerId)?.defaultConcurrency ?: MAX_REMOTE_CONCURRENCY
        if (prefs.contains("remoteConcurrency:$providerId")) {
            return clampRemoteConcurrency(prefs.getInt("remoteConcurrency:$providerId", fallback))
        }
        return if (providerId == providerId(ctx)) remoteConcurrency(ctx) else clampRemoteConcurrency(fallback)
    }

    fun savedApiKeyFor(ctx: Context, providerId: String): String {
        val perProvider = p(ctx).getString("apiKey:$providerId", "") ?: ""
        if (perProvider.isNotBlank()) return perProvider
        return if (providerId == providerId(ctx)) apiKey(ctx) else ""
    }

    fun savedBaseUrlFor(ctx: Context, providerId: String): String {
        val perProvider = p(ctx).getString("baseUrl:$providerId", "") ?: ""
        if (perProvider.isNotBlank()) return perProvider
        return if (providerId == providerId(ctx)) baseUrl(ctx) else ""
    }

    fun savedModelFor(ctx: Context, providerId: String): String {
        val perProvider = p(ctx).getString("model:$providerId", "") ?: ""
        if (perProvider.isNotBlank()) {
            return if (providerId == "deepseek" && perProvider == "deepseek-chat") "deepseek-flash" else perProvider
        }
        return if (providerId == providerId(ctx)) model(ctx) else ""
    }

    fun hasSavedRemoteConfig(ctx: Context): Boolean =
        baseUrl(ctx).startsWith("https://") && apiKey(ctx).isNotBlank() && model(ctx).isNotBlank()

    fun connectionStamp(ctx: Context): String =
        com.bob.recordinghelper.local.TranscriptCorrections.hash(
            listOf(providerId(ctx), baseUrl(ctx).trim().trimEnd('/'), model(ctx).trim(), apiKey(ctx).trim()).joinToString("\u0000")
        )

    /**
     * Once online AI is enabled and consented, both people context and transcript correction
     * are allowed by default unless the user explicitly turned them off.
     */
    fun peopleAllowed(ctx: Context): Boolean {
        if (!remoteEnabled(ctx)) return false
        if (p(ctx).getBoolean("peopleExplicitlyOff", false)) return false
        return true
    }

    fun allowPeople(ctx: Context, allowed: Boolean) {
        p(ctx).edit()
            .putBoolean("peopleExplicitlyOff", !allowed)
            .putString("peopleConsentStamp", if (allowed) connectionStamp(ctx) else "")
            .remove("peopleAllowed")
            .apply()
    }

    fun correctionAllowed(ctx: Context): Boolean {
        if (!remoteEnabled(ctx)) return false
        if (p(ctx).getBoolean("correctionExplicitlyOff", false)) return false
        return true
    }

    fun allowCorrection(ctx: Context, allowed: Boolean) {
        p(ctx).edit()
            .putBoolean("correctionExplicitlyOff", !allowed)
            .putString("correctionConsentStamp", if (allowed) connectionStamp(ctx) else "")
            .apply()
    }

    fun autoCorrection(ctx: Context): Boolean = p(ctx).getBoolean("autoCorrection", true)
    fun setAutoCorrection(ctx: Context, enabled: Boolean) { p(ctx).edit().putBoolean("autoCorrection", enabled).apply() }
    fun lastUsage(ctx: Context): String = p(ctx).getString("lastUsage", "") ?: ""
    fun lastCallAt(ctx: Context): Long = p(ctx).getLong("lastCallAt", 0L)
    fun totalCalls(ctx: Context): Int = p(ctx).getInt("totalCalls", 0)

    fun remoteEnabled(ctx: Context): Boolean =
        mode(ctx) == MODE_REMOTE && consentAt(ctx) > 0L && hasSavedRemoteConfig(ctx)

    /**
     * Switches to the local model while preserving all saved online API keys, URLs, models, and consent.
     */
    fun useLocal(ctx: Context) {
        p(ctx).edit().putString("mode", MODE_LOCAL).apply()
    }

    /**
     * Switches to rules-only mode while preserving all saved online API keys, URLs, models, and consent.
     */
    fun useRules(ctx: Context) {
        p(ctx).edit().putString("mode", MODE_RULES).apply()
    }

    /**
     * Re-activates online mode using the already-saved API key and configuration without requiring re-entry.
     */
    fun resumeRemote(ctx: Context): Boolean {
        if (!hasSavedRemoteConfig(ctx)) return false
        val now = System.currentTimeMillis()
        val consent = if (consentAt(ctx) > 0L) consentAt(ctx) else now
        p(ctx).edit()
            .putString("mode", MODE_REMOTE)
            .putLong("consentAt", consent)
            .apply()
        applyConcurrencyLimit(ctx)
        return true
    }

    fun useRemote(ctx: Context, providerId: String, baseUrl: String, apiKey: String, model: String, wifiOnly: Boolean, concurrency: Int = remoteConcurrency(ctx)) {
        val cleanUrl = baseUrl.trim().trimEnd('/')
        val cleanKey = apiKey.trim()
        val cleanModel = model.trim()
        require(cleanUrl.startsWith("https://")) { "接口地址必须使用 https://" }
        require(cleanKey.isNotBlank()) { "请填写 API Key" }
        require(cleanModel.isNotBlank()) { "请填写模型名称" }
        val pid = providerId.ifBlank { "openai-compatible" }
        val cleanConcurrency = clampRemoteConcurrency(concurrency)
        val stamp = com.bob.recordinghelper.local.TranscriptCorrections.hash(
            listOf(pid, cleanUrl, cleanModel, cleanKey).joinToString("\u0000")
        )
        p(ctx).edit()
            .putString("mode", MODE_REMOTE)
            .putString("provider", pid)
            .putString("baseUrl", cleanUrl)
            .putString("apiKey", cleanKey)
            .putString("model", cleanModel)
            .putString("baseUrl:$pid", cleanUrl)
            .putString("apiKey:$pid", cleanKey)
            .putString("model:$pid", cleanModel)
            .putBoolean("wifiOnly", wifiOnly)
            .putInt("remoteConcurrency", cleanConcurrency)
            .putInt("remoteConcurrency:$pid", cleanConcurrency)
            .putLong("consentAt", System.currentTimeMillis())
            .putBoolean("peopleExplicitlyOff", false)
            .putBoolean("correctionExplicitlyOff", false)
            .putString("peopleConsentStamp", stamp)
            .putString("correctionConsentStamp", stamp)
            .remove("peopleAllowed")
            .apply()
        applyConcurrencyLimit(ctx)
    }

    fun forget(ctx: Context) {
        p(ctx).edit().clear().putString("mode", MODE_LOCAL).apply()
    }

    @Synchronized fun recordCall(ctx: Context, usage: String) {
        val prefs = p(ctx)
        prefs.edit()
            .putString("lastUsage", usage)
            .putLong("lastCallAt", System.currentTimeMillis())
            .putInt("totalCalls", prefs.getInt("totalCalls", 0) + 1)
            .apply()
    }

    fun remoteModel(ctx: Context): TextModel? {
        if (!remoteEnabled(ctx)) return null
        val provider = LlmProviders.byId(providerId(ctx)) ?: return null
        applyConcurrencyLimit(ctx)
        return RemoteTextModel(provider.api, baseUrl(ctx), apiKey(ctx), model(ctx), remoteConcurrency(ctx)) { usage -> recordCall(ctx, usage) }
    }

    fun activeModel(ctx: Context): TextModel? = remoteModel(ctx)

    fun onUnmeteredNetwork(ctx: Context): Boolean {
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return false
        val net = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(net) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
    }

    fun networkAllowed(ctx: Context): Boolean {
        val cm = ctx.getSystemService(ConnectivityManager::class.java) ?: return true
        val caps = cm.getNetworkCapabilities(cm.activeNetwork ?: return false) ?: return false
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return false
        if (!wifiOnly(ctx)) return true
        return onUnmeteredNetwork(ctx)
    }

    fun statusSummary(ctx: Context): String {
        if (mode(ctx) == MODE_RULES) return "规则快筛（不加载大模型）"
        if (!remoteEnabled(ctx)) {
            return if (hasSavedRemoteConfig(ctx)) "手机本地模型（已保留在线 Key）" else "手机本地模型（完全离线）"
        }
        val pName = LlmProviders.byId(providerId(ctx))?.name ?: "自定义接口"
        val net = if (wifiOnly(ctx)) "仅 Wi-Fi" else "Wi-Fi / 移动网络"
        return "在线 · $pName · ${model(ctx)}（${remoteConcurrency(ctx)} 路并发 · $net）"
    }

    const val NOTICE = "开启后，录音转写出的文字会发送到你选择的在线 AI 服务商的服务器，用于自动校对、生成纪要、待办和时段总结。\n\n" +
        "这些文字可能包含通话内容、人名、电话号码、地址和其他隐私信息。服务商会按它自己的隐私政策处理这些数据，可能保存在境外，也可能产生费用。\n\n" +
        "音频文件和声纹永远不会发送。你随时可以切回本地模型并保留 API Key，但已经发送的内容无法撤回。"

    const val CORRECTION_NOTICE = "开启逐处校对后，每条录音的原始转写片段会按块发送到当前选择的在线 AI 服务商，由模型结合上下文与人物库自动生成修正建议。\n\n" +
        "原始转写始终保留，不会被覆盖。你可以随时关闭逐处校对或切回本地模型。"
}

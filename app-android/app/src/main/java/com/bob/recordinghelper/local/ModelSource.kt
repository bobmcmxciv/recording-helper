package com.bob.recordinghelper.local

import android.content.Context
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * A published list of model files the wizard can download: `{"schema":1,"files":[{slot,name,url,mirror,sha256,size,required,note}]}`.
 * The app verifies every download against the listed SHA-256; the manifest URL itself is user-configurable.
 */
object ModelSource {
    const val DEFAULT_MANIFEST = "https://github.com/bobmcmxciv/recording-helper/releases/download/models-v1/models.json"

    data class Entry(val slot: String, val name: String, val url: String, val mirror: String, val sha256: String,
                     val size: Long, val required: Boolean, val note: String,
                     val version: String = "", val license: String = "", val minSdk: Int = 26)

    fun manifestUrl(ctx: Context): String = LocalSettings.prefs(ctx).getString("modelManifest", DEFAULT_MANIFEST) ?: DEFAULT_MANIFEST
    fun setManifestUrl(ctx: Context, url: String) { LocalSettings.prefs(ctx).edit().putString("modelManifest", url.trim().ifBlank { DEFAULT_MANIFEST }).apply() }

    fun fetch(url: String): List<Entry> {
        require(url.startsWith("https://")) { "清单地址必须是 HTTPS" }
        var current = URL(url)
        var body = ""
        for (hop in 0..5) {
            val conn = (current.openConnection() as HttpURLConnection).apply { connectTimeout = 15_000; readTimeout = 30_000; instanceFollowRedirects = false }
            try {
                val code = conn.responseCode
                if (code in listOf(301, 302, 303, 307, 308)) {
                    current = URL(current, conn.getHeaderField("Location") ?: error("清单跳转缺少地址"))
                    require(current.protocol == "https") { "清单只允许 HTTPS" }
                    continue
                }
                require(code == 200) { "读取清单失败 HTTP $code" }
                body = conn.inputStream.use { readManifest(it) }
                break
            } finally { conn.disconnect() }
        }
        require(body.isNotBlank()) { "清单为空" }
        return parse(body)
    }

    fun parse(body: String): List<Entry> {
        val o = JSONObject(body)
        require(o.optInt("schema", -1) == 1) { "不支持的模型清单版本" }
        val files = o.getJSONArray("files")
        require(files.length() in 1..ModelFiles.slots.size) { "模型清单文件数量无效" }
        val seen = hashSetOf<String>()
        return (0 until files.length()).map { i ->
            val f = files.getJSONObject(i)
            val slot = f.getString("slot")
            require(slot in ModelFiles.slots) { "清单包含未知文件：$slot" }
            require(seen.add(slot)) { "清单重复声明文件：$slot" }
            val url = f.getString("url")
            require(url.startsWith("https://")) { "清单里的下载地址必须是 HTTPS" }
            val sha = f.getString("sha256").lowercase()
            require(Regex("[a-f0-9]{64}").matches(sha)) { "清单里的 SHA-256 无效：$slot" }
            val size = f.optLong("size", 0)
            require(size in 1..(12L * 1024 * 1024 * 1024)) { "清单缺少有效的文件大小：$slot" }
            val mirror = f.optString("mirror")
            require(mirror.isBlank() || mirror.startsWith("https://")) { "镜像地址必须是 HTTPS" }
            val minSdk = f.optInt("minSdk", 26)
            require(minSdk >= 26) { "模型最低系统版本无效" }
            Entry(slot, f.optString("name", slot), url, mirror, sha, size,
                f.optBoolean("required", slot in ModelSets.coreSlots), f.optString("note"),
                f.optString("version", o.optString("updated")), f.optString("license"), minSdk)
        }
    }

    internal fun readManifest(input: java.io.InputStream): String {
        val output = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            require(output.size() + n <= 1024 * 1024) { "模型清单过大" }
            output.write(buffer, 0, n)
        }
        return output.toString("UTF-8")
    }

    fun encode(entries: List<Entry>): String = JSONObject().put("schema", 1).put("files", org.json.JSONArray(entries.map { entry ->
        JSONObject().put("slot", entry.slot).put("name", entry.name).put("url", entry.url).put("mirror", entry.mirror)
            .put("sha256", entry.sha256).put("size", entry.size).put("required", entry.required).put("note", entry.note)
            .put("version", entry.version).put("license", entry.license).put("minSdk", entry.minSdk)
    })).toString()

    /** Orders slots so core speech recognition (tokens -> am.mvn -> sv.tflite) becomes ready before optional speaker or 2.4 GB LLM files. */
    fun slotPriority(slot: String): Int = when (slot) {
        "tokens.json" -> 0
        "am.mvn" -> 1
        "sv.tflite" -> 2
        "spk.tflite" -> 3
        "model.gguf" -> 4
        else -> 5
    }

    fun isDomesticLocale(
        tzId: String = java.util.TimeZone.getDefault().id.orEmpty(),
        country: String = java.util.Locale.getDefault().country.orEmpty(),
    ): Boolean = country.equals("CN", ignoreCase = true) ||
        tzId in setOf("Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin", "Asia/Urumqi", "GMT+08:00")

    /**
     * Resolves primary + fallback HTTPS URLs for an entry.
     * Automatically synthesizes hf-mirror <-> huggingface.co fallback when mirror is omitted,
     * and prioritizes domestic mirrors (e.g. hf-mirror.com) when [preferDomestic] is true.
     */
    fun orderedUrls(entry: Entry, preferDomestic: Boolean = isDomesticLocale(), forceMirrorFirst: Boolean = false): Pair<String, String> {
        val rawMirror = entry.mirror.ifBlank {
            when {
                entry.url.startsWith("https://huggingface.co/") -> entry.url.replaceFirst("https://huggingface.co/", "https://hf-mirror.com/")
                entry.url.startsWith("https://hf-mirror.com/") -> entry.url.replaceFirst("https://hf-mirror.com/", "https://huggingface.co/")
                else -> ""
            }
        }
        val candidates = listOf(entry.url, rawMirror).filter { it.startsWith("https://") }.distinct()
        if (candidates.size <= 1) return candidates.firstOrNull().orEmpty() to ""
        if (forceMirrorFirst) return candidates[1] to candidates[0]
        val sorted = if (preferDomestic) {
            candidates.sortedBy { url ->
                when {
                    url.startsWith("https://hf-mirror.com/") -> 0
                    !url.startsWith("https://huggingface.co/") && !url.startsWith("https://github.com/") -> 1
                    else -> 2
                }
            }
        } else candidates
        return sorted[0] to sorted.getOrElse(1) { "" }
    }

    /** Queues the downloads one after another (the installer is a single unique work chain). */
    fun enqueue(ctx: Context, entries: List<Entry>, useMirror: Boolean = false, unmeteredLlm: Boolean = false) {
        require(entries.all { android.os.Build.VERSION.SDK_INT >= it.minSdk }) { "所选模型不支持当前 Android 系统版本" }
        val core = entries.filter { it.slot in ModelSets.coreSlots }
        if (core.isNotEmpty()) {
            require(core.map { it.slot }.toSet() == ModelSets.coreSlots) { "请使用完整的 SenseVoice 三件套清单" }
            ModelBundleWorker.enqueue(ctx, core)
        }
        for (e in entries.filter { it.slot !in ModelSets.coreSlots }.sortedBy { slotPriority(it.slot) }) {
            val (primary, fallback) = orderedUrls(e, forceMirrorFirst = useMirror && e.mirror.isNotBlank())
            ModelInstallWorker.enqueue(ctx, e.slot, primary, e.sha256, fallback, unmeteredOnly = unmeteredLlm && e.slot == "model.gguf")
        }
    }

    /** Returns entries that are not yet installed on disk, ordered so speech ASR models install before the larger LLM. */
    fun missingEntries(ctx: Context, entries: List<Entry>, includeLlm: Boolean = false): List<Entry> {
        val missing = entries
            .filter { includeLlm || it.slot != "model.gguf" }
            .filter { e ->
                if (e.slot == "model.gguf") {
                    com.bob.recordinghelper.llm.LlmEngine.modelIn(com.bob.recordinghelper.LocalAsr.llmDir(ctx)) == null
                } else {
                    val f = ModelFiles.target(ctx, e.slot)
                    !f.isFile || f.length() <= 0L
                }
            }
            .sortedBy { slotPriority(it.slot) }
        val selected = if (missing.any { it.slot in ModelSets.coreSlots }) {
            (entries.filter { it.slot in ModelSets.coreSlots } + missing.filter { it.slot !in ModelSets.coreSlots })
        } else missing
        return selected.sortedBy { slotPriority(it.slot) }
    }
}

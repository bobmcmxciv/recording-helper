package com.bob.recordinghelper.llm

import org.json.JSONArray
import org.json.JSONObject
import java.io.EOFException
import java.io.IOException
import java.net.HttpURLConnection
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.URL
import javax.net.ssl.SSLException

/**
 * A [TextModel] backed by an online chat API: OpenAI-style `/chat/completions` or Anthropic-style `/v1/messages`.
 * Streams Server-Sent Events (`stream: true`) token-by-token in real time, with automatic fallback to single-JSON response.
 * Automatically retries transient socket aborts (`Software caused connection abort` / `Connection reset` when Android
 * resets pooled keep-alive sockets across multi-chunk long transcripts or during screen state transitions).
 */
class RemoteTextModel(
    private val api: LlmApi,
    baseUrl: String,
    private val apiKey: String,
    private val model: String,
    private val concurrencyLimit: Int = LlmSettings.MAX_REMOTE_CONCURRENCY,
    private val onUsage: (String) -> Unit = {},
) : TextModel {
    private val base = baseUrl.trimEnd('/')
    @Volatile private var cancelled = false
    private val activeConnections = java.util.concurrent.ConcurrentHashMap.newKeySet<HttpURLConnection>()
    /** Characters are a safe upper bound for every tokenizer we care about. */
    override fun countTokens(text: String): Int = text.length
    override fun maxConcurrency(): Int = minOf(concurrencyLimit.coerceIn(1, LlmSettings.MAX_REMOTE_CONCURRENCY), OnlineExecution.gate.limit())

    override fun cancel() {
        cancelled = true
        OnlineExecution.gate.wakeWaiters()
        activeConnections.toList().forEach { runCatching { it.disconnect() } }
        activeConnections.clear()
    }

    override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String? = chat("", prompt, maxTokens, onText)

    override fun chat(system: String, user: String, maxTokens: Int, onText: (String) -> Unit): String? {
        if (cancelled) throw InterruptedException("已取消")
        require(base.startsWith("https://")) { "接口地址必须是 HTTPS" }
        val primaryBudget = maxOf(maxTokens * 8, 6144).coerceAtMost(16384)
        return try {
            requestChatWithRetry(system, user, primaryBudget, onText)
        } catch (e: IOException) {
            if (cancelled) throw InterruptedException("已取消")
            val msg = e.message.orEmpty()
            if (msg.contains("推理占满了输出预算") || msg.contains("输出被截断")) {
                val conciseSystem = if (system.isBlank()) "请勿输出长篇思考过程，直接输出最终结果。"
                else "$system\n【重要约束：请跳过长篇思考推理，思考不超过100字，立即直接输出最终JSON结果】"
                val conciseUser = "$user\n\n（请勿展开思考过程，直接输出最终JSON）"
                requestChatWithRetry(conciseSystem, conciseUser, 8192, onText)
            } else if (msg.contains("HTTP 400") && primaryBudget > 4096 && msg.lowercase().contains("max_tokens")) {
                requestChatWithRetry(system, user, 4096, onText)
            } else {
                throw e
            }
        }
    }

    private fun isTransientSocketError(e: IOException): Boolean {
        if (e is SocketException || e is SocketTimeoutException || e is EOFException || e is SSLException) return true
        val msg = e.message?.lowercase().orEmpty()
        return msg.contains("connection abort") || msg.contains("connection reset") ||
            msg.contains("broken pipe") || msg.contains("unexpected end of stream") ||
            msg.contains("timeout")
    }

    private fun requestChatWithRetry(system: String, user: String, budget: Int, onText: (String) -> Unit): String? {
        val backoffs = longArrayOf(1500L, 3000L, 5000L)
        var lastErr: IOException? = null
        for (attempt in 0..backoffs.size) {
            if (cancelled) throw InterruptedException("已取消")
            try {
                return requestChat(system, user, budget, closeSocket = attempt > 0, onText = onText)
            } catch (e: IOException) {
                if (cancelled) throw InterruptedException("已取消")
                lastErr = e
                if (attempt < backoffs.size && isTransientSocketError(e)) {
                    try { Thread.sleep(backoffs[attempt]) } catch (_: InterruptedException) { throw InterruptedException("已取消") }
                    continue
                }
                throw e
            }
        }
        throw lastErr ?: IOException("网络连接中断")
    }

    private fun requestChat(system: String, user: String, budget: Int, closeSocket: Boolean = false, onText: (String) -> Unit): String? {
        val (url, body, headers) = when (api) {
            LlmApi.OPENAI -> Triple("$base/chat/completions",
                JSONObject().put("model", model).put("temperature", 0.2).put("max_tokens", budget).put("stream", true).put("messages", JSONArray().apply {
                    if (system.isNotBlank()) put(JSONObject().put("role", "system").put("content", system))
                    put(JSONObject().put("role", "user").put("content", user))
                }),
                mapOf("Authorization" to "Bearer $apiKey"))
            LlmApi.ANTHROPIC -> Triple("$base/v1/messages",
                JSONObject().put("model", model).put("max_tokens", budget).put("stream", true).put("system", system)
                    .put("messages", JSONArray().put(JSONObject().put("role", "user").put("content", user))),
                mapOf("x-api-key" to apiKey, "anthropic-version" to "2023-06-01"))
        }
        return OnlineExecution.gate.withPermit(maxConcurrency(), { cancelled }) {
            if (cancelled) throw InterruptedException("已取消")
            val conn = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"; connectTimeout = 20_000; readTimeout = 120_000; doOutput = true
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
                setRequestProperty("Accept", "text/event-stream, application/json")
                if (closeSocket) setRequestProperty("Connection", "close")
                headers.forEach { (k, v) -> setRequestProperty(k, v) }
            }
            activeConnections.add(conn)
            if (cancelled) {
                activeConnections.remove(conn)
                runCatching { conn.disconnect() }
                throw InterruptedException("已取消")
            }
            try {
                conn.outputStream.use { it.write(body.toString().toByteArray(Charsets.UTF_8)) }
                val code = conn.responseCode
                if (code !in 200..299) {
                    val errText = conn.errorStream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
                    if (cancelled) throw InterruptedException("已取消")
                    throw IOException("HTTP $code ${describeError(errText)}")
                }
                val contentType = conn.contentType?.lowercase().orEmpty()
                conn.inputStream.bufferedReader(Charsets.UTF_8).use { reader ->
                    val firstLine = reader.readLine() ?: ""
                    if (cancelled) throw InterruptedException("已取消")
                    if (contentType.contains("event-stream") || firstLine.startsWith("data:") || firstLine.startsWith("event:")) {
                        readSseStream(firstLine, reader, onText)
                    } else {
                        val rest = reader.readText()
                        val text = if (rest.isEmpty()) firstLine else "$firstLine\n$rest"
                        if (cancelled) throw InterruptedException("已取消")
                        parseJsonResponse(text, onText)
                    }
                }
            } finally {
                activeConnections.remove(conn)
                runCatching { conn.disconnect() }
            }
        }
    }

    internal fun readSseStream(firstLine: String, reader: java.io.BufferedReader, onText: (String) -> Unit): String {
        val full = StringBuilder()
        var inThink = false
        var finishReason = ""
        var inputTokens = 0
        var outputTokens = 0

        fun handleLine(rawLine: String) {
            if (cancelled) throw InterruptedException("已取消")
            val line = rawLine.trim()
            if (!line.startsWith("data:")) return
            val payload = line.removePrefix("data:").trim()
            if (payload.isEmpty() || payload == "[DONE]") return
            val o = runCatching { JSONObject(payload) }.getOrNull() ?: return
            o.optJSONObject("usage")?.let { u ->
                inputTokens = u.optInt("prompt_tokens", u.optInt("input_tokens", inputTokens))
                outputTokens = u.optInt("completion_tokens", u.optInt("output_tokens", outputTokens))
            }
            when (api) {
                LlmApi.OPENAI -> {
                    val choices = o.optJSONArray("choices") ?: return
                    if (choices.length() == 0) return
                    val c = choices.getJSONObject(0)
                    c.optString("finish_reason").takeIf { it.isNotBlank() && it != "null" }?.let { finishReason = it }
                    val delta = c.optJSONObject("delta") ?: c.optJSONObject("message") ?: return
                    val reasoning = delta.optString("reasoning_content")
                    if (reasoning.isNotEmpty() && reasoning != "null") {
                        if (!inThink) {
                            inThink = true
                            val openTag = "<think>\n"
                            full.append(openTag)
                            onText(openTag)
                        }
                        full.append(reasoning)
                        onText(reasoning)
                    }
                    val content = delta.optString("content")
                    if (content.isNotEmpty() && content != "null") {
                        if (inThink) {
                            inThink = false
                            val closeTag = "\n</think>\n"
                            full.append(closeTag)
                            onText(closeTag)
                        }
                        full.append(content)
                        onText(content)
                    }
                }
                LlmApi.ANTHROPIC -> {
                    when (o.optString("type")) {
                        "message_start" -> o.optJSONObject("message")?.optJSONObject("usage")?.let { u ->
                            inputTokens = u.optInt("input_tokens", inputTokens)
                        }
                        "message_delta" -> {
                            o.optJSONObject("delta")?.optString("stop_reason")?.takeIf { it.isNotBlank() && it != "null" }?.let {
                                if (it == "max_tokens") finishReason = "length" else finishReason = it
                            }
                            o.optJSONObject("usage")?.let { u ->
                                outputTokens = u.optInt("output_tokens", outputTokens)
                            }
                        }
                        "content_block_delta" -> {
                            val delta = o.optJSONObject("delta") ?: return
                            when (delta.optString("type")) {
                                "thinking_delta" -> {
                                    val t = delta.optString("thinking")
                                    if (t.isNotEmpty()) {
                                        if (!inThink) {
                                            inThink = true
                                            val openTag = "<think>\n"
                                            full.append(openTag)
                                            onText(openTag)
                                        }
                                        full.append(t)
                                        onText(t)
                                    }
                                }
                                "text_delta" -> {
                                    val t = delta.optString("text")
                                    if (t.isNotEmpty()) {
                                        if (inThink) {
                                            inThink = false
                                            val closeTag = "\n</think>\n"
                                            full.append(closeTag)
                                            onText(closeTag)
                                        }
                                        full.append(t)
                                        onText(t)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        handleLine(firstLine)
        try {
            while (true) {
                val next = reader.readLine() ?: break
                handleLine(next)
            }
        } catch (e: IOException) {
            if (cancelled) throw InterruptedException("已取消")
            // If the SSE stream already delivered a complete JSON object before the server/OS closed the socket, keep it!
            val partial = full.toString().substringAfterLast("</think>").trim()
            if (partial.startsWith("{") && partial.endsWith("}")) {
                return full.toString()
            }
            throw e
        }
        if (inThink) {
            val closeTag = "\n</think>\n"
            full.append(closeTag)
            onText(closeTag)
        }
        val out = full.toString()
        val afterThink = out.substringAfterLast("</think>").trim()
        if (afterThink.isBlank() && finishReason == "length") {
            throw IOException("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
        }
        if (inputTokens > 0 || outputTokens > 0) {
            onUsage("$model · 输入 $inputTokens · 输出 $outputTokens tokens")
        } else if (out.isNotEmpty()) {
            onUsage("$model · 流式输出 ${out.length} 字")
        }
        return out
    }

    internal fun parseJsonResponse(text: String, onText: (String) -> Unit): String {
        val o = JSONObject(text)
        val out = when (api) {
            LlmApi.OPENAI -> o.getJSONArray("choices").getJSONObject(0).let { c ->
                val msg = c.getJSONObject("message")
                val reasoning = msg.optString("reasoning_content").trim()
                val content = msg.optString("content")
                if (content.isBlank() && c.optString("finish_reason") == "length") throw IOException("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
                if (reasoning.isNotBlank() && !content.contains("<think>")) "<think>\n$reasoning\n</think>\n$content" else content
            }
            LlmApi.ANTHROPIC -> o.getJSONArray("content").let { arr ->
                val sb = StringBuilder()
                for (i in 0 until arr.length()) {
                    val block = arr.getJSONObject(i)
                    when (block.optString("type")) {
                        "thinking" -> {
                            val t = block.optString("thinking").trim()
                            if (t.isNotBlank()) sb.append("<think>\n").append(t).append("\n</think>\n")
                        }
                        "text" -> sb.append(block.optString("text"))
                    }
                }
                val res = sb.toString()
                val afterThink = res.substringAfterLast("</think>").trim()
                if (afterThink.isBlank() && o.optString("stop_reason") == "max_tokens") {
                    throw IOException("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
                }
                res
            }
        }
        o.optJSONObject("usage")?.let { u ->
            val input = u.optInt("prompt_tokens", u.optInt("input_tokens"))
            val output = u.optInt("completion_tokens", u.optInt("output_tokens"))
            onUsage("$model · 输入 $input · 输出 $output tokens")
        }
        onText(out)
        return out
    }

    private fun describeError(body: String): String = try {
        val o = JSONObject(body)
        (o.optJSONObject("error")?.optString("message") ?: o.optString("message")).take(200)
    } catch (_: Exception) { body.take(200) }

    companion object {
        internal fun configureConcurrency(limit: Int) = OnlineExecution.gate.configure(limit)

        internal fun <T> withConcurrencyGate(limit: Int, block: () -> T): T =
            OnlineExecution.gate.withPermit(limit, block = block)

        /** A tiny round trip used by the settings screen. */
        fun test(api: LlmApi, baseUrl: String, apiKey: String, model: String): Result<String> = runCatching {
            val reply = RemoteTextModel(api, baseUrl, apiKey, model).chat("你是连接测试助手。", "请只回复两个字：收到", 20) ?: ""
            reply.trim().take(40).ifBlank { "（空回复）" }
        }
    }
}

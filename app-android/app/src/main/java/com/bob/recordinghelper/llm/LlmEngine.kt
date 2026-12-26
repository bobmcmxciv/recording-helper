package com.bob.recordinghelper.llm

import java.io.Closeable
import java.io.File

/**
 * Local LLM on the CPU through llama.cpp (libllmjni.so). One model per instance; not thread-safe except [cancel].
 * Qwen3.5 GGUF (4B on 16 GB phones, 9B on the 24 GB tablet), 4-6 threads: measured with llama-bench, 4B on the X9
 * prefill 58 / generate 11.4 tok/s, 9B on the Mi Pad 8 Pro 40 / 9.2 tok/s.
 *
 * Supports warm resident caching via [acquireShared] so consecutive recordings, rewrites, period digests, and
 * TodoAdvisor runs reuse the already-loaded 2.4 GB weights in <1 ms instead of reloading from disk each time.
 */
class LlmEngine private constructor(
    private var handle: Long,
    val model: File,
    val contextTokens: Int = 4096,
    private val sharedLease: Boolean = false,
) : TextModel, Closeable {

    /** Wire values must match native/llm/generation_stop.h; EOG includes EOS/end-of-turn tokens. */
    enum class StopReason(val code: Long) {
        NOT_STARTED(0), EOG(1), MAX_TOKENS(2), CANCELLED(3), ERROR(4), CONTEXT_LIMIT(5)
    }

    data class Stats(
        val promptTokens: Long, val generatedTokens: Long, val prefillMs: Long, val generateMs: Long,
        val forwardSteps: Long, val speculativeAcceptedTokens: Long, val speculativeDraftedTokens: Long,
        val stopReason: StopReason,
    ) {
        companion object {
            internal fun fromNative(values: LongArray): Stats {
                check(values.size == 8) { "LLM JNI stats contract mismatch; rebuild libllmjni.so" }
                val reason = StopReason.entries.singleOrNull { it.code == values[7] }
                    ?: error("Unknown LLM native stop reason: ${values[7]}")
                return Stats(values[0], values[1], values[2], values[3], values[4], values[5], values[6], reason)
            }
        }

        /** Partial output stays available to the caller/stream, but is never accepted as a completed answer. */
        internal fun completedText(output: String?): String = when (stopReason) {
            StopReason.EOG -> output ?: throw GenerationException(this, "", "本地模型自然结束但未返回内容")
            StopReason.CANCELLED -> throw GenerationCancelledException(this, output.orEmpty())
            StopReason.MAX_TOKENS -> throw GenerationException(this, output.orEmpty(), "本地模型输出达到上限，被截断（max_tokens）")
            StopReason.CONTEXT_LIMIT -> throw GenerationException(this, output.orEmpty(), "输入与输出预算超出模型上下文")
            StopReason.ERROR -> throw GenerationException(this, output.orEmpty(), "本地模型分词或解码失败，部分输出未采用")
            StopReason.NOT_STARTED -> throw GenerationException(this, output.orEmpty(), "本地模型未报告生成终止原因")
        }
    }

    class GenerationException(val stats: Stats, val partialOutput: String, message: String) : IllegalStateException(message)
    class GenerationCancelledException(val stats: Stats, val partialOutput: String) : InterruptedException("本地模型生成已取消")

    /** Output as it is produced (whole UTF-8 characters). Called on the generating thread. */
    fun interface Sink {
        fun onToken(bytes: ByteArray)
    }

    val name: String get() = model.name.removeSuffix(".gguf")
    val isAlive: Boolean get() = handle != 0L

    /** Only a sampled natural EOG completes. Other stops throw with stats and diagnostic partial output. */
    override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String? {
        check(handle != 0L) { "closed" }
        require(maxTokens > 0) { "maxTokens must be positive" }
        val promptBytes = prompt.toByteArray(Charsets.UTF_8)
        val promptTokens = nativeCountTokens(handle, promptBytes)
        val available = (contextTokens - promptTokens - 16).coerceAtLeast(64)
        val effectiveMaxTokens = minOf(maxTokens, available)
        val out = nativeGenerate(handle, promptBytes, effectiveMaxTokens,
            Sink { onText(String(it, Charsets.UTF_8)) })
        return lastStats().completedText(out?.let { String(it, Charsets.UTF_8) })
    }

    override fun countTokens(text: String): Int = nativeCountTokens(handle, text.toByteArray(Charsets.UTF_8))

    /** Last invocation, including early failures; NOT_STARTED until the first native generation. */
    fun lastStats(): Stats {
        check(handle != 0L) { "closed" }
        return Stats.fromNative(nativeLastStats(handle))
    }

    override fun cancel() {
        if (handle != 0L) nativeCancel(handle)
    }

    override fun close() {
        if (sharedLease) return
        destroyNative()
    }

    internal fun destroyNative() {
        if (handle != 0L) nativeFree(handle)
        handle = 0
    }

    companion object {
        val loadError: Throwable? = try {
            System.loadLibrary("llmjni"); null
        } catch (t: Throwable) {
            t
        }

        private val cacheLock = Any()
        @Volatile private var cachedEngine: LlmEngine? = null
        @Volatile private var cachedStamp: String = ""

        private fun defaultThreads(): Int =
            Runtime.getRuntime().availableProcessors().coerceIn(4, 6)

        /** One explicitly installed GGUF; ambiguous legacy directories are not silently resolved. */
        fun modelIn(dir: File): File? = dir.listFiles { f -> f.isFile && f.name.endsWith(".gguf") && f.length() > 0 }?.singleOrNull()

        private val cpuFeatures: String by lazy { runCatching { File("/proc/cpuinfo").readText().lowercase() }.getOrDefault("") }
        fun runtimeIssue(): String? {
            loadError?.let { return "本机 LLM 运行库不可用：${it.message}" }
            return if (Regex("\\bi8mm\\b").containsMatchIn(cpuFeatures) && Regex("\\basimddp\\b").containsMatchIn(cpuFeatures)) null
            else "当前 LLM 库需要 ARM dotprod/i8mm；此设备未确认支持。请使用兼容构建，或明确选择规则快筛/在线文字模型。"
        }

        private fun stampOf(file: File, threads: Int, contextTokens: Int): String =
            "${file.absolutePath}|${file.length()}|${file.lastModified()}|$threads|$contextTokens"

        /**
         * Returns a warm cached [LlmEngine] if the same GGUF file is already resident in memory,
         * or loads it once and keeps it warm for subsequent callers.
         * Calling [close] on the returned instance is a no-op; use [evictCached] when switching models or freeing RAM for ASR.
         */
        fun acquireShared(file: File, threads: Int = defaultThreads(), contextTokens: Int = 4096): LlmEngine = synchronized(cacheLock) {
            runtimeIssue()?.let { throw IllegalStateException(it) }
            val stamp = stampOf(file, threads, contextTokens)
            val existing = cachedEngine
            if (existing != null && existing.isAlive && cachedStamp == stamp) {
                return existing
            }
            existing?.destroyNative()
            cachedEngine = null
            cachedStamp = ""
            com.bob.recordinghelper.LocalAsr.evictCached()
            val h = nativeLoad(file.absolutePath.toByteArray(Charsets.UTF_8), threads, contextTokens)
            check(h != 0L) { "could not load ${file.name}" }
            return LlmEngine(h, file, contextTokens, sharedLease = true).also {
                cachedEngine = it
                cachedStamp = stamp
            }
        }

        /** Returns true when [file] is already loaded in the warm cache. */
        fun isWarm(file: File): Boolean = synchronized(cacheLock) {
            val existing = cachedEngine
            existing != null && existing.isAlive && existing.model.absolutePath == file.absolutePath &&
                existing.model.length() == file.length()
        }

        /** Evicts and frees the warm cached LLM instance (e.g. before loading large ASR models on low-memory devices). */
        fun evictCached() = synchronized(cacheLock) {
            cachedEngine?.destroyNative()
            cachedEngine = null
            cachedStamp = ""
        }

        fun load(file: File, threads: Int = defaultThreads(), contextTokens: Int = 4096): LlmEngine =
            acquireShared(file, threads, contextTokens)

        @JvmStatic private external fun nativeLoad(path: ByteArray, threads: Int, nCtx: Int): Long
        @JvmStatic private external fun nativeFree(h: Long)
        @JvmStatic private external fun nativeCancel(h: Long)
        @JvmStatic private external fun nativeCountTokens(h: Long, text: ByteArray): Int
        @JvmStatic private external fun nativeGenerate(h: Long, prompt: ByteArray, maxTokens: Int, sink: Sink): ByteArray?
        @JvmStatic private external fun nativeLastStats(h: Long): LongArray
    }
}

/** What [Polisher] needs from a model (a fake one in the JVM tests). */
interface TextModel {
    /** [prompt] is complete (chat template applied). Failures may throw; local incomplete answers are never returned as success. */
    fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String?
    fun countTokens(text: String): Int
    fun cancel() {}
    /** Maximum concurrent requests supported by this model instance (1 for local models; 1..256 for online models). */
    fun maxConcurrency(): Int = 1
    /** One system + user turn. The default wraps both in the Qwen ChatML template with thinking switched off. */
    fun chat(system: String, user: String, maxTokens: Int, onText: (String) -> Unit = {}): String? =
        generate("<|im_start|>system\n$system<|im_end|>\n<|im_start|>user\n$user<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n", maxTokens, onText)
}

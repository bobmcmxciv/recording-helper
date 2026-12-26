package com.bob.recordinghelper.llm

import java.io.BufferedReader
import java.io.Closeable
import java.io.File
import java.io.InputStreamReader
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * MediaTek Neuron NPU runner bridge for Qwen3.5-4B (`fused_runner_v3` / `Q35FUSED1` & `Q35FUSED16`).
 *
 * Subscribes to `RH_STREAM_TOKEN` lines emitted by the native NPU runner to drive real-time UI token streaming,
 * enforces the 1 GiB available memory / 43°C thermal / 300 s deadline guards, and automatically uses the
 * 16-real-token batched prefill package (`Q35FUSED16`) when all 9 fused groups are present and verified.
 */
class QwenNpuRunner(
    private val runnerBin: File,
    private val decodeModelDir: File,
    private val batch16ModelDir: File? = null,
    private val timeoutSeconds: Long = 300L,
) : TextModel, Closeable {

    data class NpuMetrics(
        val initSeconds: Double = 0.0,
        val prefillSeconds: Double = 0.0,
        val decodeSeconds: Double = 0.0,
        val stageSwitchSeconds: Double = 0.0,
        val npuCalls: Int = 0,
        val cpuGdnCalls: Int = 0,
        val chunks16: Int = 0,
        val singleSteps: Int = 0,
        val naturalEos: Boolean = false,
    )

    @Volatile
    var lastMetrics: NpuMetrics = NpuMetrics()
        private set

    private val cancelled = AtomicBoolean(false)
    @Volatile
    private var activeProcess: Process? = null

    val usesBatchedPrefill16: Boolean
        get() = batch16ModelDir != null && isCompleteBatch16Package(batch16ModelDir)

    override fun countTokens(text: String): Int {
        if (text.isEmpty()) return 0
        var cjk = 0
        var other = 0
        for (ch in text) {
            if (ch.code in 0x4E00..0x9FFF || ch.code in 0x3000..0x303F) cjk++ else other++
        }
        return maxOf(1, (cjk * 7 + 9) / 10 + (other + 3) / 4)
    }

    override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String? {
        cancelled.set(false)
        checkResourceGuards()
        val promptFile = File.createTempFile("rh-qwen35-prompt-", ".txt")
        try {
            promptFile.writeText(prompt, Charsets.UTF_8)
            val cmd = buildCommand(promptFile, maxTokens.coerceIn(1, 512))
            val pb = ProcessBuilder(cmd).redirectErrorStream(true)
            pb.environment()["LD_LIBRARY_PATH"] =
                "${runnerBin.parentFile?.absolutePath.orEmpty()}:/system/lib64:/vendor/lib64"
            val proc = pb.start()
            activeProcess = proc

            val sb = StringBuilder()
            var initSec = 0.0
            var prefillSec = 0.0
            var decodeSec = 0.0
            var stageSec = 0.0
            var npuCalls = 0
            var cpuGdnCalls = 0
            var chunks16 = 0
            var singles = 0
            var naturalEos = false

            val readerThread = Thread({
                runCatching {
                    BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).use { reader ->
                        while (true) {
                            val line = reader.readLine() ?: break
                            val tokenPiece = parseStreamTokenLine(line)
                            if (tokenPiece != null) {
                                sb.append(tokenPiece)
                                onText(tokenPiece)
                                continue
                            }
                            parseMetricLine(line)?.let { (k, v) ->
                                when (k) {
                                    "init_s" -> initSec = v.toDoubleOrNull() ?: initSec
                                    "prefill_s" -> prefillSec = v.toDoubleOrNull() ?: prefillSec
                                    "decode_s" -> decodeSec = v.toDoubleOrNull() ?: decodeSec
                                    "stage_s" -> stageSec = v.toDoubleOrNull() ?: stageSec
                                    "npu_calls" -> npuCalls = v.toIntOrNull() ?: npuCalls
                                    "cpu_gdn_calls" -> cpuGdnCalls = v.toIntOrNull() ?: cpuGdnCalls
                                    "chunks16" -> chunks16 = v.toIntOrNull() ?: chunks16
                                    "singles" -> singles = v.toIntOrNull() ?: singles
                                    "natural_eos" -> naturalEos = v == "1" || v.equals("true", ignoreCase = true)
                                }
                            }
                        }
                    }
                }
            }, "qwen-npu-stream").apply { isDaemon = true; start() }

            val exited = proc.waitFor(timeoutSeconds, TimeUnit.SECONDS)
            if (!exited) {
                proc.destroyForcibly()
                readerThread.join(500)
                return null
            }
            readerThread.join(1000)
            lastMetrics = NpuMetrics(
                initSeconds = initSec,
                prefillSeconds = prefillSec,
                decodeSeconds = decodeSec,
                stageSwitchSeconds = stageSec,
                npuCalls = npuCalls,
                cpuGdnCalls = cpuGdnCalls,
                chunks16 = chunks16,
                singleSteps = singles,
                naturalEos = naturalEos,
            )
            if (cancelled.get() || proc.exitValue() != 0) return null
            return sb.toString().takeIf { it.isNotEmpty() }
        } finally {
            activeProcess = null
            promptFile.delete()
        }
    }

    override fun cancel() {
        cancelled.set(true)
        runCatching { activeProcess?.destroyForcibly() }
    }

    override fun close() {
        cancel()
    }

    private fun buildCommand(promptFile: File, maxTokens: Int): List<String> {
        val cmd = ArrayList<String>()
        cmd.add(runnerBin.absolutePath)
        cmd.add("--decode-model")
        cmd.add(decodeModelDir.absolutePath)
        if (usesBatchedPrefill16 && batch16ModelDir != null) {
            cmd.add("--prefill16-model")
            cmd.add(batch16ModelDir.absolutePath)
        }
        cmd.add("--prompt-file")
        cmd.add(promptFile.absolutePath)
        cmd.add("--max-new-tokens")
        cmd.add(maxTokens.toString())
        return cmd
    }

    companion object {
        const val MIN_AVAILABLE_KIB = 1048576L // 1 GiB hard floor
        const val MAX_BATTERY_TEMP_TENTHS_C = 430 // 43.0°C hard cap

        /** Checks whether all 9 fused 16-token prefill groups and manifest exist in [dir]. */
        fun isCompleteBatch16Package(dir: File): Boolean {
            val manifest = File(dir, "fused-manifest.txt")
            if (!manifest.isFile || manifest.length() == 0L) return false
            val head = runCatching { manifest.bufferedReader().use { it.readLine().orEmpty() } }.getOrDefault("")
            if (!head.startsWith("Q35FUSED16 ")) return false
            return (0 until 9).all { idx ->
                val f = File(dir, "group-%02d.dla".format(idx))
                f.isFile && f.length() > 0L
            }
        }

        /** Checks whether all 9 fused single-token decode groups and 11 projection heads exist in [dir]. */
        fun isCompleteDecodePackage(dir: File): Boolean {
            val manifest = File(dir, "fused-manifest.txt")
            if (!manifest.isFile || manifest.length() == 0L) return false
            val groupsOk = (0 until 9).all { idx -> File(dir, "group-%02d.dla".format(idx)).length() > 0L }
            val headsOk = (0 until 11).all { idx -> File(dir, "head-%02d.dla".format(idx)).length() > 0L }
            return groupsOk && headsOk && File(dir, "embedding-bf16.bin").length() > 0L
        }

        /**
         * Parses a single `RH_STREAM_TOKEN` line from the native NPU runner.
         * Supports both hex-encoded UTF-8 (`RH_STREAM_TOKEN_HEX <id> <hex>`) and escaped text (`RH_STREAM_TOKEN <id> <text>`).
         */
        fun parseStreamTokenLine(line: String): String? {
            if (line.startsWith("RH_STREAM_TOKEN_HEX ")) {
                val parts = line.split(' ', limit = 3)
                if (parts.size < 3) return null
                val hex = parts[2].trim()
                if (hex.isEmpty() || hex.length % 2 != 0) return null
                return runCatching {
                    val bytes = ByteArray(hex.length / 2) { i ->
                        hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
                    }
                    String(bytes, Charsets.UTF_8)
                }.getOrNull()
            }
            if (line.startsWith("RH_STREAM_TOKEN ")) {
                val parts = line.split(' ', limit = 3)
                if (parts.size < 3) return null
                return parts[2]
                    .replace("\\n", "\n")
                    .replace("\\r", "\r")
                    .replace("\\t", "\t")
                    .replace("\\\\", "\\")
            }
            return null
        }

        fun parseMetricLine(line: String): Pair<String, String>? {
            if (line.startsWith("RH_FUSED_DECODE_STAGE_SECONDS ")) {
                val sec = line.removePrefix("RH_FUSED_DECODE_STAGE_SECONDS ").trim().substringBefore(' ')
                return "stage_s" to sec
            }
            if (line.startsWith("RH_FUSED_SUMMARY ")) {
                val map = line.removePrefix("RH_FUSED_SUMMARY ").split(' ')
                    .mapNotNull { kv ->
                        val idx = kv.indexOf('=')
                        if (idx > 0) kv.substring(0, idx) to kv.substring(idx + 1) else null
                    }.toMap()
                map["npu_calls"]?.let { return "npu_calls" to it }
            }
            return null
        }

        fun checkResourceGuards(
            meminfoFile: File = File("/proc/meminfo"),
            tempFile: File = File("/sys/class/power_supply/battery/temp"),
        ) {
            if (meminfoFile.isFile) {
                val availKiB = runCatching {
                    meminfoFile.useLines { lines ->
                        lines.firstOrNull { it.startsWith("MemAvailable:") }
                            ?.trim()
                            ?.split(Regex("\\s+"))
                            ?.getOrNull(1)
                            ?.toLongOrNull()
                    }
                }.getOrNull()
                if (availKiB != null) {
                    check(availKiB >= MIN_AVAILABLE_KIB) {
                        "系统可用内存不足 1 GiB（当前 ${availKiB / 1024} MiB），已触发 NPU 安全保护"
                    }
                }
            }
            if (tempFile.isFile) {
                val tenthsC = runCatching { tempFile.readText().trim().toIntOrNull() }.getOrNull()
                if (tenthsC != null) {
                    check(tenthsC <= MAX_BATTERY_TEMP_TENTHS_C) {
                        "电池温度过高（%.1f°C > 43.0°C），已暂停 NPU 推理保护设备".format(tenthsC / 10.0)
                    }
                }
            }
        }
    }
}

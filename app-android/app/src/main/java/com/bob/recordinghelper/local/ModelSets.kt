package com.bob.recordinghelper.local

import android.content.Context
import android.util.AtomicFile
import com.bob.recordinghelper.ModelGate
import com.bob.recordinghelper.asr.Frontend
import com.bob.recordinghelper.asr.SpeakerEmbedder
import com.bob.recordinghelper.llm.LlmEngine
import org.json.JSONArray
import org.json.JSONObject
import org.tensorflow.lite.Interpreter
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest

/** Immutable model generations. Only a complete validated set changes the active pointer. */
object ModelSets {
    val coreSlots = setOf("sv.tflite", "tokens.json", "am.mvn")
    private fun root(ctx: Context) = File(ctx.getExternalFilesDir(null), "model-sets")
    private fun pointer(ctx: Context, kind: String) = AtomicFile(File(ctx.filesDir, "model-$kind-active"))

    fun directory(ctx: Context, kind: String): File {
        val record = pointer(ctx, kind)
        if (!record.baseFile.exists() && !File(record.baseFile.path + ".bak").exists()) {
            return File(ctx.getExternalFilesDir(null), kind) // Existing installations remain intact until first activation.
        }
        val id = runCatching { record.openRead().bufferedReader().use { it.readText().trim() } }.getOrDefault("")
        // A damaged pointer must never select an older model silently.
        return if (id.matches(Regex("[a-f0-9]{64}(-[a-f0-9-]{36})?"))) File(root(ctx), "$kind/$id") else File(root(ctx), "$kind/invalid-selection")
    }

    fun pending(ctx: Context, slot: String): File = File(root(ctx), "incoming/$slot")

    /** Returns false while individual core imports still lack companion resources. */
    fun installSingle(ctx: Context, slot: String, file: File, stopped: () -> Boolean): Boolean {
        require(slot in ModelFiles.slots)
        if (slot in coreSlots) {
            val attempt = File(root(ctx), "incoming/activation-attempt")
            // Never combine a new file with companions from an interrupted validation.
            if (attempt.exists()) {
                coreSlots.forEach { val pending = pending(ctx, it); check(!pending.exists() || pending.delete()) { "无法清理上次模型安装，请重试" } }
                check(attempt.delete()) { "无法清理上次模型安装，请重试" }
            }
            val target = pending(ctx, slot)
            target.parentFile!!.mkdirs()
            Files.move(file.toPath(), target.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            if (!coreSlots.all { pending(ctx, it).isFile }) return false
            attempt.writeText("validating")
            try { activate(ctx, coreSlots.associateWith { pending(ctx, it) }, stopped) }
            finally {
                coreSlots.forEach { val pending = pending(ctx, it); check(!pending.exists() || pending.delete()) { "无法清理暂存资源，请重试" } }
                check(attempt.delete()) { "无法清理暂存安装标记，请重试" }
            }
        } else activate(ctx, mapOf(slot to file), stopped)
        return true
    }

    fun activate(ctx: Context, changed: Map<String, File>, stopped: () -> Boolean) {
        require(changed.isNotEmpty() && changed.keys.all { it in ModelFiles.slots })
        val llm = changed.keys == setOf("model.gguf")
        require(llm || "model.gguf" !in changed) { "语音与纪要模型须分别启用" }
        if (changed.keys.any { it in coreSlots }) require(changed.keys.containsAll(coreSlots)) { "更新语音模型必须同时提供模型、词表和归一化文件" }
        val kind = if (llm) "llm" else "asr"
        ModelGate.hold {
            check(!stopped()) { "安装已取消，原模型保留" }
            val current = directory(ctx, kind)
            val inputs = linkedMapOf<String, File>()
            if (!llm) for (slot in ModelFiles.slots.filter { it != "model.gguf" }) {
                File(current, slot).takeIf { it.isFile }?.let { inputs[slot] = it }
            }
            inputs.putAll(changed)
            if (!llm && changed.keys.any { it in coreSlots }) require(inputs.keys.containsAll(coreSlots)) { "语音模型配套文件不完整" }
            val receipts = inputs.mapValues { (slot, input) ->
                ModelFiles.validate(input, slot)
                JSONObject().put("sha256", ModelFiles.sha256(input)).put("bytes", input.length())
            }
            val identity = inputs.keys.sorted().joinToString("\n") { "$it:${receipts.getValue(it).getString("sha256")}" }
            val hash = MessageDigest.getInstance("SHA-256").digest(identity.toByteArray()).joinToString("") { "%02x".format(it) }
            val stage = File(root(ctx), "$kind/staging-$hash").apply { mkdirs() }
            for ((slot, input) in inputs) {
                check(!stopped()) { "安装已取消，原模型保留" }
                val target = File(stage, slot)
                if (!target.isFile || ModelFiles.sha256(target) != receipts.getValue(slot).getString("sha256")) {
                    if (target.exists()) check(target.delete()) { "无法替换暂存文件" }
                    // Mutable transfer/import names must not share an inode with an active model.
                    if (slot in changed) input.copyTo(target)
                    else runCatching { Files.createLink(target.toPath(), input.toPath()) }.getOrElse { input.copyTo(target) }
                }
            }
            validateRuntime(stage, inputs.keys, llm)
            check(!stopped()) { "安装已取消，原模型保留" }
            File(stage, "installed.json").writeText(JSONObject().put("schema", 1).put("files", JSONObject(receipts)).toString())
            val generation = "$hash-${java.util.UUID.randomUUID()}"
            val destination = File(root(ctx), "$kind/$generation")
            Files.move(stage.toPath(), destination.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            val pointer = pointer(ctx, kind)
            val output = pointer.startWrite()
            try {
                output.write(generation.toByteArray()); pointer.finishWrite(output)
            } catch (e: Exception) { pointer.failWrite(output); throw e }
        }
    }

    private fun validateRuntime(directory: File, slots: Set<String>, llm: Boolean) {
        if (llm) {
            LlmEngine.load(File(directory, "model.gguf")).use { /* Load actual runtime before publishing. */ }
            return
        }
        if (slots.containsAll(coreSlots)) {
            Frontend.load(File(directory, "am.mvn"))
            val tokens = JSONArray(File(directory, "tokens.json").readText())
            require(tokens.length() == 25055) { "SenseVoice 词表应为 25055 项" }
            for (i in 0 until tokens.length()) require(tokens.get(i) is String) { "词表包含非文字条目" }
            Interpreter(File(directory, "sv.tflite"), Interpreter.Options().setNumThreads(1)).use { model ->
                require(model.getInputTensor(0).shape().contentEquals(intArrayOf(1, 167, 560))) { "SenseVoice 输入形状不兼容" }
                require(model.getOutputTensor(0).shape().contentEquals(intArrayOf(1, 171, 25055))) { "SenseVoice 输出形状不兼容" }
            }
        }
        if ("spk.tflite" in slots) SpeakerEmbedder(File(directory, "spk.tflite")).use { }
    }
}

package com.bob.recordinghelper.local

import android.content.Context
import java.io.File
import java.nio.file.Files
import java.util.UUID

/** Unconfirmed biometric data stays in memory; the short preview is private cache, never a library entry. */
object VoiceEnrollmentDraft {
    data class Draft(val id: String, val name: String, val self: Boolean, val model: String,
                     val vectors: List<FloatArray>, val audio: File)
    private var foreground = false
    private var draft: Draft? = null
    private var heard = false
    private fun audio(ctx: Context) = File(ctx.cacheDir, "voice-enrollment-preview.wav")

    @Synchronized fun visible(ctx: Context, value: Boolean) {
        foreground = value
        if (!value || draft == null) discard(ctx)
    }
    @Synchronized fun current(): Draft? = draft
    @Synchronized fun wasHeard(id: String): Boolean = draft?.id == id && heard
    @Synchronized fun markHeard(id: String) { if (draft?.id == id) heard = true }

    @Synchronized fun stage(ctx: Context, name: String, self: Boolean, model: String, vectors: List<FloatArray>, source: File): Boolean {
        if (!foreground) return false
        require(VoiceMatcher.coherent(vectors)) { "声纹样本不一致，未暂存" }
        discard(ctx)
        val target = audio(ctx)
        Files.move(source.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
        draft = Draft(UUID.randomUUID().toString(), name, self, model, vectors, target)
        heard = false
        return true
    }

    @Synchronized fun save(ctx: Context, id: String, consent: Boolean): VoiceLibrary.Profile {
        val value = draft ?: error("采样已取消，请重新采样")
        require(foreground && value.id == id && heard && consent) { "请先试听并确认声音与授权" }
        require(VoiceLibrary.modelHash(ctx) == value.model) { "声纹模型已改变，请重新采样" }
        val result = VoiceLibrary.of(ctx).put(value.name, value.self, value.model, value.vectors)
        discard(ctx)
        return result
    }

    @Synchronized fun discard(ctx: Context) {
        draft = null; heard = false
        audio(ctx).delete()
    }
}

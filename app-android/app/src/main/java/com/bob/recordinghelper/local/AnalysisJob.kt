package com.bob.recordinghelper.local

import com.bob.recordinghelper.llm.TextModel

/** Cancellation and final mutations have one ordering per recording, never a shared model across records. */
internal class AnalysisJob(val model: TextModel) {
    private val lock = Any()
    @Volatile var cancelled: Boolean = false
        private set

    fun cancel() {
        synchronized(lock) { cancelled = true }
        model.cancel()
    }

    fun <T> commit(action: () -> T): T = synchronized(lock) {
        if (cancelled || Thread.currentThread().isInterrupted) throw InterruptedException("本条录音已取消")
        action()
    }
}

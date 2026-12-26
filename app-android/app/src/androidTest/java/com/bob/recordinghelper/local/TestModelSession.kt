package com.bob.recordinghelper.local

import android.app.Activity
import android.app.KeyguardManager
import android.os.ParcelFileDescriptor
import android.view.WindowManager
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import com.bob.recordinghelper.KeepAwake
import com.bob.recordinghelper.ModelGate
import org.junit.Assume
import java.util.concurrent.CancellationException

/** Test-only interactive priority: no microphone, preference changes or cancellation of active files. */
object TestModelSession {
    fun run(block: () -> Unit) {
        val ins = InstrumentationRegistry.getInstrumentation()
        val ctx = ins.targetContext
        Assume.assumeFalse("Leave the owner's active task alone", MicState.busy || VoiceRelationState.busy)
        Assume.assumeFalse("Unlock manually; never bypass keyguard", ctx.getSystemService(KeyguardManager::class.java).isDeviceLocked)
        val before = VoiceRelationState.snapshot
        val windows = arrayListOf<Pair<Activity, Boolean>>()
        // Let an already-running file finish, but do not start the next background file first.
        VoiceRelationState.set(true, "合成音频验收中 · 不开启麦克风，不修改个人声纹")
        try {
            ins.uiAutomation.executeShellCommand("am start -W -n ${ctx.packageName}/.MainActivity").use { fd ->
                ParcelFileDescriptor.AutoCloseInputStream(fd).use { it.readBytes() }
            }
            ins.runOnMainSync {
                for (activity in ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(Stage.RESUMED)) {
                    val set = activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0
                    windows.add(activity to set)
                    activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }
            val start = System.currentTimeMillis()
            KeepAwake.hold(ctx, "合成音频验收，不开启麦克风") {
                var ran = false
                ModelGate.interactive({ !MicState.busy && !Thread.currentThread().isInterrupted }) {
                    ran = true
                    ins.sendStatus(0, android.os.Bundle().apply { putLong("synthetic_model_wait_ms", System.currentTimeMillis() - start) })
                    block()
                }
                if (!ran) throw CancellationException("Yielded to user's microphone")
            }
        } finally {
            ins.runOnMainSync {
                for ((activity, wasSet) in windows) if (!wasSet && !activity.isDestroyed)
                    activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
            VoiceRelationState.set(before.busy, before.message)
            ImportWorker.schedule(ctx); RecordingQueueWorker.schedule(ctx); AnalysisWorker.schedule(ctx)
        }
    }
}

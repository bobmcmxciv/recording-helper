package com.bob.recordinghelper

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import com.bob.recordinghelper.local.LocalSettings
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit

class BackgroundWorkUnavailable(message: String) : InterruptedException(message)

/** A processing operation has exactly one foreground owner: WorkManager OR BusyService. */
object KeepAwake {
    private class Holder(val thread: Thread, val cancel: (String) -> Unit, val serviceOwned: Boolean) {
        @Volatile var failure: String? = null
    }
    private val holders = ArrayList<Holder>()
    private var wakeLock: PowerManager.WakeLock? = null
    private val main = Handler(Looper.getMainLooper())
    private var expiry: Runnable? = null
    @Volatile var text = ""
        private set

    /** mediaProcessing is available only on API 35; dataSync remains valid on older releases. */
    fun processingType(): Int = when {
        Build.VERSION.SDK_INT >= 35 -> ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
        Build.VERSION.SDK_INT >= 29 -> ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        else -> 0
    }

    fun <T> hold(ctx: Context, what: String, onUnavailable: (String) -> Unit = {}, block: () -> T): T {
        acquire(ctx, what, onUnavailable)
        try { return Progress.withForeground(BusyService.BUSY_ID, block) } finally { release(ctx) }
    }

    /** WorkManager owns its service/notification and stops the worker when its FGS quota expires. */
    fun <T> holdWorker(ctx: Context, what: String, notificationId: Int, foreground: () -> Unit,
                       onUnavailable: (String) -> Unit = {}, block: () -> T): T {
        acquireOwned(ctx, what, onUnavailable, serviceOwned = false, foreground = foreground)
        try { return Progress.withForeground(notificationId, block) } finally { release(ctx) }
    }

    fun acquire(ctx: Context, what: String, onUnavailable: (String) -> Unit = {}) {
        acquireOwned(ctx, what, onUnavailable, serviceOwned = true) {
            val admission = BusyService.ensureForeground(ctx.applicationContext)
            try { admission.get(15, TimeUnit.SECONDS) } catch (e: Exception) {
                admission.cancel(false)
                throw e
            }
        }
    }

    private fun acquireOwned(ctx: Context, what: String, onUnavailable: (String) -> Unit,
                             serviceOwned: Boolean, foreground: () -> Unit) {
        check(Looper.myLooper() != Looper.getMainLooper()) { "后台任务准入不能阻塞主线程" }
        val app = ctx.applicationContext
        val holder = Holder(Thread.currentThread(), onUnavailable, serviceOwned)
        synchronized(this) {
            text = what
            holders.add(holder)
        }
        try {
            foreground()
            synchronized(this) {
                checkAvailable()
                if (wakeLock == null) {
                    wakeLock = app.getSystemService(PowerManager::class.java)
                        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "${app.packageName}:processing").apply {
                            setReferenceCounted(false)
                            acquire(MAX_HOLD_MS)
                        }
                    // The lock must never silently expire while a task still claims protection.
                    val timeout = Runnable {
                        fail(app, "本次后台处理已到时限；原录音和已有进度已保留，请回到应用后重试", serviceOnly = false)
                    }
                    expiry = timeout
                    main.postDelayed(timeout, MAX_HOLD_MS - 5_000L)
                }
            }
        } catch (e: Exception) {
            val cause = if (e is ExecutionException) e.cause ?: e else e
            val reason = holder.failure ?: cause.message ?: "系统未允许后台处理"
            android.util.Log.e("RhBusy", "后台任务准入失败: $what", cause)
            LocalSettings.prefs(app).edit().putString("backgroundWorkStatus", reason).apply()
            try { onUnavailable(reason) } finally { release(app) }
            throw BackgroundWorkUnavailable(reason)
        }
    }

    @Synchronized fun release(ctx: Context) {
        val index = holders.indexOfLast { it.thread === Thread.currentThread() }
        if (index < 0) return
        val removed = holders.removeAt(index)
        if (removed.failure != null) Thread.interrupted()
        releaseIfUnprotected()
        BusyService.reconcile(ctx.applicationContext)
    }

    private fun releaseIfUnprotected() {
        if (holders.any { it.failure == null }) return
        expiry?.let { main.removeCallbacks(it) }
        expiry = null
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    /** WorkManager may remove its FGS before an in-flight native invocation returns. */
    fun workerStopped(thread: Thread?) {
        if (thread == null) return
        synchronized(this) {
            holders.filter { !it.serviceOwned && it.thread === thread }.forEach {
                it.failure = it.failure ?: "后台任务已停止；原录音和已有进度已保留"
            }
            releaseIfUnprotected()
        }
        thread.interrupt()
    }

    fun checkAvailable() {
        synchronized(this) {
            holders.lastOrNull { it.thread === Thread.currentThread() && it.failure != null }?.failure?.let {
                throw BackgroundWorkUnavailable(it)
            }
        }
        if (Thread.currentThread().isInterrupted) throw InterruptedException("后台处理已中断")
    }

    internal fun foregroundLost(ctx: Context, reason: String = "前台处理已停止，原录音和已有进度已保留，请回到应用后重试") {
        fail(ctx, reason, serviceOnly = true)
    }

    private fun fail(ctx: Context, reason: String, serviceOnly: Boolean) {
        val active = synchronized(this) {
            holders.filter { it.failure == null && (!serviceOnly || it.serviceOwned) }.also { affected ->
                affected.forEach { it.failure = reason }
                releaseIfUnprotected()
            }
        }
        // Stop foreground promptly even if a native/network cancellation callback takes time.
        active.forEach { it.thread.interrupt() }
        if (active.isNotEmpty()) Thread({
            for (holder in active) {
                runCatching { holder.cancel(reason) }.onFailure { android.util.Log.e("RhBusy", "取消后台任务失败", it) }
            }
        }, "processing-cancel").start()
        LocalSettings.prefs(ctx).edit().putString("backgroundWorkStatus", reason).apply()
        BusyService.reconcile(ctx)
    }

    @Synchronized fun active(): Boolean = holders.isNotEmpty()
    @Synchronized internal fun serviceActive(): Boolean = holders.any { it.serviceOwned && it.failure == null }
    fun unrestricted(ctx: Context): Boolean =
        ctx.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(ctx.packageName)

    private const val MAX_HOLD_MS = 6 * 3600_000L
}

/** Used only by direct Activity work; WorkManager processing never starts this service. */
class BusyService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startRequested = false
        if (promote()) {
            current = this
            completeAdmission(null)
            stopIfIdle()
        }
        return START_NOT_STICKY
    }

    private fun promote(): Boolean {
        try {
            val n: Notification = buildNotification()
            if (Build.VERSION.SDK_INT >= 29) startForeground(BUSY_ID, n, KeepAwake.processingType())
            else startForeground(BUSY_ID, n)
        } catch (e: RuntimeException) {
            android.util.Log.e("RhBusy", "系统拒绝前台处理服务", e)
            loseForeground("系统拒绝前台处理：${e.javaClass.simpleName}：${e.message.orEmpty().take(240)}")
            return false
        }
        LocalSettings.prefs(this).edit().remove("backgroundWorkStatus").apply()
        return true
    }

    private fun buildNotification(): Notification = androidx.core.app.NotificationCompat.Builder(this, App.CHANNEL)
        .setSmallIcon(android.R.drawable.stat_sys_download)
        .setContentTitle("录音助手")
        .setContentText(KeepAwake.text.ifEmpty { "后台处理中" })
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .setContentIntent(PendingIntent.getActivity(this, 1, Intent(this, TranscribeLiveActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        .build()

    private fun loseForeground(reason: String) {
        if (current === this) current = null
        startRequested = false
        completeAdmission(BackgroundWorkUnavailable(reason))
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        KeepAwake.foregroundLost(this, reason)
    }

    private fun stopIfIdle() {
        if (KeepAwake.serviceActive()) return
        if (current === this) current = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (current === this) {
            current = null
            startRequested = false
            completeAdmission(BackgroundWorkUnavailable("后台服务已停止；原录音和进度已保留"))
            if (KeepAwake.serviceActive()) KeepAwake.foregroundLost(this)
        }
        super.onDestroy()
    }

    override fun onTimeout(startId: Int, fgsType: Int) { loseForeground("系统前台处理时限已到；原录音和已有进度已保留，请回到应用后重试") }

    companion object {
        const val BUSY_ID = 4203
        private val main = Handler(Looper.getMainLooper())
        private var current: BusyService? = null
        private var startRequested = false
        private val waiting = ArrayList<CompletableFuture<Unit>>()

        private fun completeAdmission(error: Throwable?) {
            val requests = waiting.toList()
            waiting.clear()
            for (request in requests) {
                if (error == null) request.complete(Unit) else request.completeExceptionally(error)
            }
        }

        fun ensureForeground(ctx: Context): CompletableFuture<Unit> {
            val request = CompletableFuture<Unit>()
            main.post {
                if (request.isDone || !KeepAwake.serviceActive()) {
                    request.completeExceptionally(BackgroundWorkUnavailable("后台任务已结束，未启动服务"))
                    return@post
                }
                waiting.add(request)
                val service = current
                if (service != null) {
                    if (service.promote()) completeAdmission(null)
                } else if (!startRequested) {
                    try {
                        ctx.startForegroundService(Intent(ctx, BusyService::class.java))
                        startRequested = true
                    } catch (e: RuntimeException) {
                        android.util.Log.e("RhBusy", "无法启动前台处理服务", e)
                        startRequested = false
                        completeAdmission(e)
                        KeepAwake.foregroundLost(ctx, "系统拒绝启动前台处理：${e.javaClass.simpleName}：${e.message.orEmpty().take(240)}；请解锁后在应用内重试")
                    }
                }
            }
            return request
        }

        fun reconcile(ctx: Context) { main.post { current?.stopIfIdle() } }
    }
}

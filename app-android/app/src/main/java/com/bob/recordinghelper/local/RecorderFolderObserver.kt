package com.bob.recordinghelper.local

import android.content.Context
import android.os.Build
import android.os.Environment
import android.os.FileObserver
import android.os.Handler
import android.os.Looper
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import com.bob.recordinghelper.AutoScanWorker
import com.bob.recordinghelper.Prefs
import java.io.File
import java.util.Locale

/**
 * Kernel inotify watcher for MIUI/OEM recorder folders that contain `.nomedia`
 * (where MediaStore audio TriggerContentUri never fires).
 * Holds strong references to FileObserver instances so GC never finalizes active watches.
 */
object RecorderFolderObserver {
    private const val DEBOUNCE_MS = 9_500L // Exceeds PrivateVaultUpload's 8s active-write guard.
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private val observers = mutableListOf<FileObserver>()
    private var watchedPaths = emptySet<String>()
    @Volatile private var appContext: Context? = null

    private val triggerRunnable = Runnable {
        val ctx = appContext ?: return@Runnable
        if (!Prefs.autoScan(ctx) && !PrivateVaultUpload.isEnabled(ctx)) return@Runnable
        WorkManager.getInstance(ctx).enqueueUniqueWork(
            "folder-change-scan",
            ExistingWorkPolicy.REPLACE,
            OneTimeWorkRequestBuilder<AutoScanWorker>().build()
        )
    }

    internal fun shouldTriggerOnFsEvent(relativeName: String?): Boolean {
        val name = relativeName?.trim().orEmpty()
        if (name.isEmpty() || name.startsWith(".")) return false
        val ext = name.substringAfterLast('.', "").lowercase(Locale.US)
        return ext in AutoScanWorker.AUDIO_EXTS
    }

    @Synchronized
    fun sync(ctx: Context) {
        val app = ctx.applicationContext
        appContext = app
        val wantWatch = (Prefs.autoScan(app) || PrivateVaultUpload.isEnabled(app)) &&
            AutoImportSettings.hasAccess(app)
        if (!wantWatch) {
            stopAllLocked()
            return
        }
        val dirs = discoverReadableDirs(app)
        val canonical = dirs.map { it.absolutePath }.toSet()
        if (canonical == watchedPaths && observers.isNotEmpty()) return

        stopAllLocked()
        for (dir in dirs) {
            val obs = createObserver(dir)
            runCatching {
                obs.startWatching()
                observers.add(obs)
            }
        }
        watchedPaths = canonical
    }

    @Synchronized
    private fun stopAllLocked() {
        mainHandler.removeCallbacks(triggerRunnable)
        observers.forEach { runCatching { it.stopWatching() } }
        observers.clear()
        watchedPaths = emptySet()
    }

    private fun discoverReadableDirs(ctx: Context): List<File> {
        val root = runCatching { Environment.getExternalStorageDirectory() }.getOrNull() ?: return emptyList()
        val result = LinkedHashSet<File>()
        val candidates = LinkedHashSet<String>().apply {
            addAll(Prefs.scanDirs(ctx))
            add("MIUI/sound_recorder")
            add("MIUI/sound_recorder/call_rec")
            add("MIUI/sound_recorder/app_rec")
            add("Recordings")
            add("Music/Recordings")
        }
        for (rel in candidates) {
            val trimmed = rel.trim()
            if (trimmed.isEmpty()) continue
            val dir = if (trimmed.startsWith("/")) File(trimmed) else File(root, trimmed)
            if (dir.isDirectory && dir.canRead()) {
                result.add(dir)
                dir.listFiles()?.forEach { sub ->
                    if (sub.isDirectory && !sub.name.startsWith(".") && sub.canRead()) {
                        result.add(sub)
                    }
                }
            }
        }
        return result.toList()
    }

    private fun createObserver(dir: File): FileObserver {
        val mask = FileObserver.CLOSE_WRITE or FileObserver.MOVED_TO
        return if (Build.VERSION.SDK_INT >= 29) {
            object : FileObserver(dir, mask) {
                override fun onEvent(event: Int, path: String?) = handleEvent(path)
            }
        } else {
            @Suppress("DEPRECATION")
            object : FileObserver(dir.absolutePath, mask) {
                override fun onEvent(event: Int, path: String?) = handleEvent(path)
            }
        }
    }

    private fun handleEvent(path: String?) {
        if (!shouldTriggerOnFsEvent(path)) return
        mainHandler.removeCallbacks(triggerRunnable)
        mainHandler.postDelayed(triggerRunnable, DEBOUNCE_MS)
    }
}

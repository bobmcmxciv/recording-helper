package com.bob.recordinghelper

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.provider.MediaStore
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.workDataOf
import java.util.concurrent.TimeUnit

class App : Application() {
    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL, "本地处理与同步", NotificationManager.IMPORTANCE_LOW)
        )
        if (BuildConfig.ISOLATED_SELF_TEST) {
            check(packageName.endsWith(".selftest")) { "Selftest requires its own application ID and UID" }
            return // No import, sync, recovery or directory-scanning jobs in the diagnostic app.
        }
        com.bob.recordinghelper.llm.LlmSettings.applyConcurrencyLimit(this)
        val localPrefs = com.bob.recordinghelper.local.LocalSettings.prefs(this)
        if (!localPrefs.getBoolean("initialized", false)) {
            // Upgrading does not silently reprocess the user's entire historical archive.
            Prefs.save(this, Prefs.baseUrl(this), Prefs.token(this), false, Prefs.scanDirs(this).joinToString("\n"), Prefs.scanDays(this).toString())
            localPrefs.edit().putBoolean("initialized", true).apply()
        }
        val installed = packageManager.getPackageInfo(packageName, 0).lastUpdateTime
        if (localPrefs.getLong("asrRecoveryInstall", 0) != installed) {
            // Retry engine-unavailable references once after an APK upgrade, not on every launch.
            com.bob.recordinghelper.local.RecordingQueue.of(this).retryUnavailable()
            localPrefs.edit().putLong("asrRecoveryInstall", installed).commit()
        }
        syncPeriodicScan(this)
        // 1.x network jobs must not wake up after an offline-first upgrade.
        WorkManager.getInstance(this).cancelUniqueWork("polish")
        WorkManager.getInstance(this).cancelUniqueWork("local-analysis-now")
        if (Prefs.autoScan(this)) com.bob.recordinghelper.local.AnalysisWorker.schedule(this)
        com.bob.recordinghelper.local.ImportWorker.schedule(this)
        if (Prefs.autoScan(this)) com.bob.recordinghelper.local.RecordingQueueWorker.schedule(this)
        if (com.bob.recordinghelper.local.PrivateVaultUpload.isEnabled(this)) {
            com.bob.recordinghelper.local.PrivateVaultUpload.requestBackfill(this)
        }
        com.bob.recordinghelper.local.SyncWorker.schedule(this)
    }

    companion object {
        const val CHANNEL = "upload"

        fun syncPeriodicScan(ctx: Context, rearmMediaWatch: Boolean = false) {
            val appCtx = ctx.applicationContext
            val wantScan = Prefs.autoScan(appCtx) || com.bob.recordinghelper.local.PrivateVaultUpload.isEnabled(appCtx)
            val wm = WorkManager.getInstance(appCtx)
            if (wantScan) {
                wm.enqueueUniquePeriodicWork(
                    "auto-scan",
                    ExistingPeriodicWorkPolicy.KEEP,
                    PeriodicWorkRequestBuilder<AutoScanWorker>(15, TimeUnit.MINUTES).build()
                )
                val watchConstraints = Constraints.Builder()
                    .addContentUriTrigger(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, true)
                    .setTriggerContentUpdateDelay(10, TimeUnit.SECONDS)
                    .setTriggerContentMaxDelay(30, TimeUnit.SECONDS)
                    .build()
                val watchReq = OneTimeWorkRequestBuilder<AutoScanWorker>()
                    .setConstraints(watchConstraints)
                    .setInputData(workDataOf("mediaTrigger" to true))
                    .build()
                wm.enqueueUniqueWork(
                    "media-uri-watch",
                    if (rearmMediaWatch) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP,
                    watchReq
                )
            } else {
                wm.cancelUniqueWork("auto-scan")
                wm.cancelUniqueWork("media-uri-watch")
            }
            com.bob.recordinghelper.local.RecorderFolderObserver.sync(appCtx)
        }

        fun scheduleScan(app: Application) = syncPeriodicScan(app)

        fun cancelScan(app: Application) = syncPeriodicScan(app)
    }
}

package com.bob.recordinghelper.local

import android.content.Context
import androidx.work.*
import com.bob.recordinghelper.Prefs
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/** Explicit opt-in. Only text/todos, never audio, paths, models or voiceprints. */
class SyncWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    override fun doWork(): Result {
        val ctx = applicationContext
        if (!LocalSettings.sync(ctx)) return Result.success()
        val baseUrl = Prefs.baseUrl(ctx)
        val token = Prefs.token(ctx).trim()
        val stamp = LocalSettings.syncStamp(baseUrl, token)
        val db = LocalStore.of(ctx)
        try {
            require(stamp.isNotBlank()) { "请填写同步服务器与密钥" }
            check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
            val reply = call("POST", SyncPayload.batch(LocalSettings.device(ctx), db.pending()), baseUrl = baseUrl, token = token, stamp = stamp)
            check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
            db.receiveAck(reply.getJSONArray("results"), stamp)
            var cursor = LocalSettings.prefs(ctx).getLong("cursor", 0)
            do {
                if (!LocalSettings.sync(ctx) || isStopped || LocalSettings.syncStamp(ctx) != stamp) return Result.success()
                val page = call("GET", null, cursor, baseUrl = baseUrl, token = token, stamp = stamp)
                check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
                cursor = page.getLong("cursor")
                db.receivePage(page.getJSONArray("items"), cursor, stamp)
            } while (page.getBoolean("more"))
            check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
            LocalSettings.prefs(ctx).edit().putString("syncStatus", "同步成功 · " + java.time.LocalTime.now().withNano(0)).apply()
            return if (db.pending().isNotEmpty()) Result.retry() else Result.success()
        } catch (e: Exception) {
            if (LocalSettings.syncStamp(ctx) == stamp) {
                LocalSettings.prefs(ctx).edit().putString("syncStatus", "同步失败，本地数据不受影响：${e.message}").apply()
            }
            return Result.retry()
        }
    }
    private fun call(method: String, body: ByteArray?, cursor: Long = 0, baseUrl: String, token: String, stamp: String): JSONObject {
        val ctx = applicationContext
        check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
        val url = URL("$baseUrl/api/v2/sync?cursor=$cursor")
        require(url.protocol == "https" && url.userInfo == null) { "同步服务器必须使用 HTTPS" }
        require(token.isNotBlank()) { "请填写同步密钥" }
        val conn = (url.openConnection() as HttpURLConnection).apply {
            requestMethod = method; connectTimeout = 15000; readTimeout = 30000; instanceFollowRedirects = false
            setRequestProperty("X-Auth-Token", token)
        }
        try {
            if (body != null) {
                val bytes = body
                conn.doOutput = true; conn.setFixedLengthStreamingMode(bytes.size)
                conn.setRequestProperty("Content-Type", "application/json")
                check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
                conn.outputStream.use { it.write(bytes) }
            }
            check(conn.responseCode == 200) { "HTTP ${conn.responseCode}" }
            val response = JSONObject(conn.inputStream.bufferedReader().use { it.readText() })
            check(LocalSettings.sync(ctx) && !isStopped && LocalSettings.syncStamp(ctx) == stamp) { "同步连接已变更或已关闭" }
            return response
        } finally { conn.disconnect() }
    }
    companion object {
        fun schedule(ctx: Context) {
            if (!LocalSettings.sync(ctx)) return
            WorkManager.getInstance(ctx).enqueueUniqueWork("local-sync", ExistingWorkPolicy.APPEND_OR_REPLACE,
                OneTimeWorkRequestBuilder<SyncWorker>().setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build())
        }
    }
}

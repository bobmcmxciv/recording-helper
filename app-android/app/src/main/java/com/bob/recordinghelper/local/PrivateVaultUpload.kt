package com.bob.recordinghelper.local

import android.content.Context
import android.net.Uri
import android.os.Build
import androidx.work.*
import com.bob.recordinghelper.App
import com.bob.recordinghelper.BuildConfig
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URL
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.*
import java.util.concurrent.TimeUnit

internal class VaultHttpException(val code: Int, message: String) : IOException(message)

/**
 * Private personal NAS audio auto-archive uploader.
 * Strictly disabled in store/standard builds (BuildConfig.ENABLE_PRIVATE_VAULT == false).
 */
object PrivateVaultUpload {
    private const val PREFS = "private_vault_prefs"
    private const val KEY_ENABLED = "enabled"
    private const val KEY_WIFI_ONLY = "wifi_only"
    private const val KEY_OFFLOAD_LOCAL = "offload_local_asr"
    private const val KEY_LAN_URL = "lan_url"
    private const val KEY_TS_URL = "ts_url"
    private const val KEY_TOKEN = "token"
    private const val KEY_LAST_CHANNEL = "last_channel"
    private const val KEY_LAST_SERVER = "last_server"
    private const val KEY_LAST_SYNC_AT = "last_sync_at"
    private const val KEY_LAST_ERROR = "last_error"
    private const val CHUNK_SIZE = 8 * 1024 * 1024 // 8 MB
    private const val KEY_WORKBENCH_URL = "workbench_url"

    internal enum class UploadFailureDisposition {
        TRANSIENT_RETRY,
        PERMANENT_REJECT,
    }

    data class StatusSnapshot(
        val enabled: Boolean,
        val wifiOnly: Boolean,
        val offloadLocalAsr: Boolean,
        val uploadedCount: Int,
        val lastChannel: String,
        val lastServer: String,
        val lastSyncAt: String,
        val lastError: String,
    )

    fun isAvailable(): Boolean = BuildConfig.ENABLE_PRIVATE_VAULT

    private fun prefs(ctx: Context) = ctx.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isEnabled(ctx: Context): Boolean {
        if (!isAvailable()) return false
        return prefs(ctx).getBoolean(KEY_ENABLED, true)
    }

    fun setEnabled(ctx: Context, enabled: Boolean) {
        if (!isAvailable()) return
        prefs(ctx).edit().putBoolean(KEY_ENABLED, enabled).apply()
        App.syncPeriodicScan(ctx)
        if (enabled) requestBackfill(ctx)
    }

    fun isWifiOnly(ctx: Context): Boolean {
        if (!isAvailable()) return true
        return prefs(ctx).getBoolean(KEY_WIFI_ONLY, true)
    }

    fun setWifiOnly(ctx: Context, wifiOnly: Boolean) {
        if (!isAvailable()) return
        prefs(ctx).edit().putBoolean(KEY_WIFI_ONLY, wifiOnly).apply()
        if (isEnabled(ctx)) wakePendingBatch(ctx)
    }

    fun isOffloadLocalAsr(ctx: Context): Boolean {
        if (!isAvailable()) return false
        return prefs(ctx).getBoolean(KEY_OFFLOAD_LOCAL, false)
    }

    fun setOffloadLocalAsr(ctx: Context, offload: Boolean) {
        if (!isAvailable()) return
        prefs(ctx).edit().putBoolean(KEY_OFFLOAD_LOCAL, offload).apply()
    }

    fun shouldOffloadLocalAsr(ctx: Context): Boolean =
        isAvailable() && isEnabled(ctx) && isOffloadLocalAsr(ctx) && token(ctx).isNotEmpty()

    fun lanUrl(ctx: Context): String =
        prefs(ctx).getString(KEY_LAN_URL, null)?.takeIf { it.isNotBlank() }
            ?: BuildConfig.PRIVATE_VAULT_LAN_URL.trim().trimEnd('/')

    fun tsUrl(ctx: Context): String =
        prefs(ctx).getString(KEY_TS_URL, null)?.takeIf { it.isNotBlank() }
            ?: BuildConfig.PRIVATE_VAULT_TS_URL.trim().trimEnd('/')

    fun token(ctx: Context): String =
        prefs(ctx).getString(KEY_TOKEN, null)?.takeIf { it.isNotBlank() }
            ?: BuildConfig.PRIVATE_VAULT_TOKEN.trim()

    fun configure(ctx: Context, lanUrl: String, tsUrl: String, token: String, enabled: Boolean) {
        if (!isAvailable()) return
        prefs(ctx).edit()
            .putString(KEY_LAN_URL, lanUrl.trim().trimEnd('/'))
            .putString(KEY_TS_URL, tsUrl.trim().trimEnd('/'))
            .putString(KEY_TOKEN, token.trim())
            .putBoolean(KEY_ENABLED, enabled)
            .apply()
        App.syncPeriodicScan(ctx)
        if (enabled) requestBackfill(ctx)
    }

    fun statusSnapshot(ctx: Context): StatusSnapshot {
        val p = prefs(ctx)
        return StatusSnapshot(
            enabled = isEnabled(ctx),
            wifiOnly = isWifiOnly(ctx),
            offloadLocalAsr = isOffloadLocalAsr(ctx),
            uploadedCount = uploadedCount(ctx),
            lastChannel = p.getString(KEY_LAST_CHANNEL, "待检测").orEmpty(),
            lastServer = p.getString(KEY_LAST_SERVER, "").orEmpty(),
            lastSyncAt = p.getString(KEY_LAST_SYNC_AT, "").orEmpty(),
            lastError = p.getString(KEY_LAST_ERROR, "").orEmpty(),
        )
    }

    private fun recordStatus(ctx: Context, channel: String? = null, server: String? = null, error: String? = null, synced: Boolean = false) {
        val e = prefs(ctx).edit()
        if (channel != null) e.putString(KEY_LAST_CHANNEL, channel)
        if (server != null) e.putString(KEY_LAST_SERVER, server)
        if (error != null) e.putString(KEY_LAST_ERROR, error)
        if (synced) e.putString(KEY_LAST_SYNC_AT, localClockNow())
        e.apply()
    }

    internal fun recordPermanentSkip(ctx: Context, title: String, reason: String) {
        recordStatus(ctx, error = "已跳过无法归档的文件（$title）：$reason")
    }

    private fun ledgerFile(ctx: Context): File = File(ctx.applicationContext.filesDir, "private_vault_uploaded.txt")

    private val uploaded = HashSet<String>()
    private var loaded = false

    @Synchronized private fun uploadedHashes(ctx: Context): Set<String> {
        if (!loaded) {
            val file = ledgerFile(ctx)
            if (file.exists()) file.forEachLine { line ->
                val hash = line.trim()
                if (hash.length == 64) uploaded.add(hash.lowercase(Locale.US))
            }
            loaded = true
        }
        return uploaded
    }

    @Synchronized fun isUploaded(ctx: Context, sha256: String) = sha256.lowercase(Locale.US) in uploadedHashes(ctx)

    @Synchronized fun markUploaded(ctx: Context, sha256: String) {
        if (isUploaded(ctx, sha256)) return
        val hash = sha256.lowercase(Locale.US)
        ledgerFile(ctx).appendText(hash + "\n")
        uploaded.add(hash)
    }

    @Synchronized fun uploadedCount(ctx: Context) = uploadedHashes(ctx).size

    /** Guard against active in-progress external recordings or known corrupt 0-sec containers (e.g. 4824 B MIUI m4a). */
    internal fun isLikelyActiveOrCorrupt(
        filename: String,
        sizeBytes: Long,
        modifiedMillis: Long,
        nowMillis: Long = System.currentTimeMillis(),
        checkRecentWriteWindow: Boolean = true,
    ): Boolean {
        if (sizeBytes <= 44L) return true
        val lower = filename.lowercase(Locale.US)
        if (lower.endsWith(".m4a") && sizeBytes == 4824L) return true
        if (checkRecentWriteWindow && modifiedMillis > 0L && nowMillis - modifiedMillis in 0L until 8_000L) return true
        return false
    }

    internal fun shouldEnqueueMicCapture(mode: String, id: String, sizeBytes: Long): Boolean =
        mode == "record" && id.isNotBlank() && sizeBytes > 44L

    internal fun classifyUploadException(t: Throwable): UploadFailureDisposition {
        if (t is SecurityException || t is org.json.JSONException) return UploadFailureDisposition.PERMANENT_REJECT
        if (t is VaultHttpException && t.code in setOf(400, 413, 415, 422)) {
            return UploadFailureDisposition.PERMANENT_REJECT
        }
        return UploadFailureDisposition.TRANSIENT_RETRY
    }

    internal fun selectBatchPolicy(
        forceReplace: Boolean,
        wakeBackedOff: Boolean,
        hasRunningBatch: Boolean,
    ): ExistingWorkPolicy = when {
        forceReplace -> ExistingWorkPolicy.REPLACE
        wakeBackedOff && !hasRunningBatch -> ExistingWorkPolicy.REPLACE
        else -> ExistingWorkPolicy.KEEP
    }

    /** Parse real recording timestamp from filename before falling back to file mtime. */
    internal fun parseRecordedAtIso(filename: String, fallbackMillis: Long, timeZone: TimeZone = TimeZone.getDefault()): String {
        val patterns = listOf(
            Regex("""(20\d{2})[-_./](\d{2})[-_./](\d{2})[\sT_-](\d{2})[:_-](\d{2})[:_-](\d{2})"""),
            Regex("""(20\d{2})(\d{2})(\d{2})[_-](\d{2})(\d{2})(\d{2})"""),
            Regex("""(?<!\d)(20\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(?!\d)"""),
        )
        for (rx in patterns) {
            val m = rx.find(filename) ?: continue
            val y = m.groupValues[1].toIntOrNull() ?: continue
            val mo = m.groupValues[2].toIntOrNull() ?: continue
            val d = m.groupValues[3].toIntOrNull() ?: continue
            val h = m.groupValues[4].toIntOrNull() ?: continue
            val mi = m.groupValues[5].toIntOrNull() ?: continue
            val s = m.groupValues[6].toIntOrNull() ?: continue
            if (mo !in 1..12 || d !in 1..31 || h !in 0..23 || mi !in 0..59 || s !in 0..59) continue
            val cal = Calendar.getInstance(timeZone, Locale.US).apply {
                isLenient = false
                set(y, mo - 1, d, h, mi, s)
                set(Calendar.MILLISECOND, 0)
            }
            val ms = runCatching { cal.timeInMillis }.getOrNull() ?: continue
            return isoNow(ms)
        }
        return isoNow(fallbackMillis)
    }

    private fun workConstraints(ctx: Context): Constraints {
        val netType = if (isWifiOnly(ctx)) NetworkType.UNMETERED else NetworkType.CONNECTED
        return Constraints.Builder().setRequiredNetworkType(netType).build()
    }

    fun enqueueFile(ctx: Context, file: File, displayName: String, source: String, replaceExisting: Boolean = false) {
        if (!isAvailable() || !isEnabled(ctx)) return
        if (!file.exists() || !file.isFile) return
        val name = displayName.ifBlank { file.name }
        val size = file.length()
        val mod = file.lastModified()
        // enqueueFile is only invoked for app-owned completed captures/imports after closing the stream.
        if (isLikelyActiveOrCorrupt(name, size, mod, checkRecentWriteWindow = false)) return
        if (token(ctx).isEmpty()) return

        val data = workDataOf(
            "path" to file.absolutePath,
            "filename" to name,
            "source" to source,
            "recordedAt" to parseRecordedAtIso(name, mod)
        )
        val req = OneTimeWorkRequestBuilder<VaultUploadWorker>()
            .setInputData(data)
            .setConstraints(workConstraints(ctx))
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            .build()
        val unique = "vault-up-" + LocalStore.hash(file.absolutePath + "|" + size).take(16)
        WorkManager.getInstance(ctx.applicationContext)
            .enqueueUniqueWork(unique, if (replaceExisting) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP, req)
    }

    fun requestBackfill(ctx: Context) {
        val work = OneTimeWorkRequestBuilder<com.bob.recordinghelper.AutoScanWorker>()
            .setInputData(workDataOf("vaultOnly" to true)).build()
        WorkManager.getInstance(ctx).enqueueUniqueWork("vault-discovery", ExistingWorkPolicy.KEEP, work)
    }

    private fun isBatchCurrentlyRunning(ctx: Context): Boolean = runCatching {
        WorkManager.getInstance(ctx).getWorkInfosForUniqueWork("vault-batch")
            .get(2, TimeUnit.SECONDS)
            .any { it.state == WorkInfo.State.RUNNING }
    }.getOrDefault(false)

    fun wakePendingBatch(ctx: Context) {
        if (!isEnabled(ctx) || token(ctx).isEmpty()) return
        if (!VaultQueue.of(ctx).hasPending()) return
        val policy = selectBatchPolicy(
            forceReplace = false,
            wakeBackedOff = true,
            hasRunningBatch = isBatchCurrentlyRunning(ctx),
        )
        scheduleBatch(ctx, policy)
    }

    fun enqueueDiscoveredSources(ctx: Context, sources: List<RecordingSource>, replaceExisting: Boolean = false): Int {
        if (!isEnabled(ctx) || token(ctx).isEmpty()) return 0
        val queue = VaultQueue.of(ctx)
        val count = queue.add(sources, replaceExisting)
        if (queue.hasPending()) {
            val policy = selectBatchPolicy(
                forceReplace = replaceExisting,
                wakeBackedOff = true,
                hasRunningBatch = isBatchCurrentlyRunning(ctx),
            )
            scheduleBatch(ctx, policy)
        }
        return count
    }

    internal fun scheduleBatch(ctx: Context, policy: ExistingWorkPolicy) {
        val request = OneTimeWorkRequestBuilder<VaultBatchWorker>()
            .setConstraints(workConstraints(ctx))
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS).build()
        WorkManager.getInstance(ctx).enqueueUniqueWork("vault-batch", policy, request)
    }

    fun enqueueAllLocalMicRecordings(ctx: Context, replaceExisting: Boolean = false): Int {
        if (!isAvailable() || !isEnabled(ctx)) return 0
        val dir = MicArchive.dir(ctx)
        val files = dir.listFiles { f -> f.extension == "wav" && f.length() > 44L }.orEmpty()
        val recordings = files.mapNotNull { wav ->
            val meta = runCatching { MicArchive.get(ctx, wav.nameWithoutExtension) }.getOrNull() ?: return@mapNotNull null
            if (meta.optString("mode") != "record" || MicState.snapshot().let { it.busy && it.id == wav.nameWithoutExtension }) return@mapNotNull null
            val title = meta.optString("title").ifBlank { wav.name }
            RecordingSources.file(wav).copy(title = if (title.endsWith(".wav", true)) title else "$title.wav")
        }
        return enqueueDiscoveredSources(ctx, recordings, replaceExisting)
    }

    /** Backfill both in-app mic recordings and all authorized system recordings (independent of local ASR model). */
    fun enqueueAllRecordings(ctx: Context, replaceExisting: Boolean = false): Int {
        if (!isAvailable() || !isEnabled(ctx)) return 0
        var count = enqueueAllLocalMicRecordings(ctx, replaceExisting)
        if (AutoImportSettings.hasAccess(ctx)) {
            val inv = runCatching { RecordingSources.collect(ctx) { false } }.getOrNull()
            if (inv != null) {
                count += enqueueDiscoveredSources(ctx, inv.files, replaceExisting)
            }
        }
        return count
    }

    internal fun sha256File(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(256 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    fun probeServer(ctx: Context): Pair<String?, String> {
        val lan = lanUrl(ctx)
        val ts = tsUrl(ctx)
        val candidates = listOf(lan to "家庭局域网", ts to "Tailscale").filter { it.first.isNotBlank() }
        for ((base, label) in candidates) {
            try {
                val conn = (URL("$base/api/vault/health").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                    connectTimeout = 2500
                    readTimeout = 2500
                    requestMethod = "GET"
                }
                val code = conn.responseCode
                runCatching { (if (code in 200..299) conn.inputStream else conn.errorStream)?.use { it.readBytes() } }
                conn.disconnect()
                if (code == 200) {
                    recordStatus(ctx, channel = label, server = base, error = "")
                    return base to label
                }
            } catch (_: Throwable) {
            }
        }
        recordStatus(ctx, channel = "离线", server = "", error = "未连接到家庭局域网或 Tailscale")
        return null to "离线"
    }

    fun workbenchUrl(ctx: Context): String =
        prefs(ctx).getString(KEY_WORKBENCH_URL, null)?.takeIf { it.isNotBlank() }
            ?: BuildConfig.PRIVATE_VAULT_WORKBENCH_URL.trim().trimEnd('/')

    fun preferredWorkbenchUrl(ctx: Context): String {
        val (base, _) = probeServer(ctx)
        if (!base.isNullOrBlank()) return "$base/"
        val remote = workbenchUrl(ctx)
        return if (remote.isNotBlank()) remote else ""
    }

    internal fun resolveServer(ctx: Context): String? = probeServer(ctx).first

    internal fun uploadUriBlocking(
        ctx: Context,
        uriString: String,
        filename: String,
        source: String,
        recordedAt: String,
        baseOverride: String? = null,
    ): Boolean {
        val tmp = File.createTempFile("vault-saf-", ".tmp", ctx.applicationContext.cacheDir)
        return try {
            val input = ctx.contentResolver.openInputStream(Uri.parse(uriString)) ?: return false
            input.use { stream -> tmp.outputStream().use { out -> stream.copyTo(out, 256 * 1024) } }
            if (isLikelyActiveOrCorrupt(filename, tmp.length(), 0L, checkRecentWriteWindow = false)) return false
            uploadFileBlocking(ctx, tmp, filename, source, recordedAt, baseOverride = baseOverride)
        } finally {
            runCatching { tmp.delete() }
        }
    }

    internal fun uploadFileBlocking(
        ctx: Context,
        file: File,
        filename: String,
        source: String,
        recordedAt: String,
        baseOverride: String? = null,
    ): Boolean {
        if (!file.exists() || file.length() <= 0L) return true
        val tok = token(ctx)
        if (tok.isEmpty()) return false
        val sha = sha256File(file)
        if (isUploaded(ctx, sha)) return true
        val base = baseOverride?.takeIf { it.isNotBlank() } ?: resolveServer(ctx) ?: return false
        val device = "${Build.BRAND}-${Build.MODEL}".replace(Regex("\\s+"), "-")

        val initPayload = JSONObject()
            .put("sha256", sha)
            .put("filename", filename)
            .put("sizeBytes", file.length())
            .put("chunkSize", CHUNK_SIZE)
            .put("device", device)
            .put("source", source)
            .put("recordedAt", recordedAt)
        val initRes = postJson("$base/api/vault/uploads/init", tok, initPayload)
        if (initRes.optBoolean("dedup", false)) {
            markUploaded(ctx, sha)
            recordStatus(ctx, error = "", synced = true)
            return true
        }
        val uploadId = initRes.getString("uploadId")
        val chunkSize = initRes.optInt("chunkSize", CHUNK_SIZE)
        val totalChunks = initRes.getInt("totalChunks")
        val received = mutableSetOf<Int>()
        val arr: JSONArray? = initRes.optJSONArray("receivedChunks")
        if (arr != null) for (i in 0 until arr.length()) received.add(arr.getInt(i))

        RandomAccessFile(file, "r").use { raf ->
            val buf = ByteArray(256 * 1024)
            for (idx in 0 until totalChunks) {
                if (received.contains(idx)) continue
                val offset = idx.toLong() * chunkSize.toLong()
                val len = minOf(chunkSize.toLong(), file.length() - offset).toInt()
                val conn = (URL("$base/api/vault/uploads/$uploadId/chunk/$idx").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                    requestMethod = "PUT"
                    doOutput = true
                    connectTimeout = 10_000
                    readTimeout = 60_000
                    setFixedLengthStreamingMode(len)
                    setRequestProperty("X-Auth-Token", tok)
                    setRequestProperty("Content-Type", "application/octet-stream")
                    setRequestProperty("Connection", "close")
                }
                raf.seek(offset)
                conn.outputStream.use { out ->
                    var rem = len
                    while (rem > 0) {
                        val n = raf.read(buf, 0, minOf(buf.size, rem))
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        rem -= n
                    }
                }
                val code = conn.responseCode
                conn.disconnect()
                if (code !in 200..299) throw VaultHttpException(code, "chunk $idx failed HTTP $code")
            }
        }
        val commitRes = postJson("$base/api/vault/uploads/$uploadId/commit", tok, JSONObject())
        if (commitRes.has("assetId")) {
            markUploaded(ctx, sha)
            recordStatus(ctx, error = "", synced = true)
            return true
        }
        return false
    }

    private fun postJson(urlStr: String, token: String, body: JSONObject): JSONObject {
        val bytes = body.toString().toByteArray(Charsets.UTF_8)
        val conn = (URL(urlStr).openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 10_000
            readTimeout = 60_000
            setFixedLengthStreamingMode(bytes.size)
            setRequestProperty("X-Auth-Token", token)
            setRequestProperty("Content-Type", "application/json; charset=utf-8")
            setRequestProperty("Connection", "close")
        }
        conn.outputStream.use { it.write(bytes) }
        val code = conn.responseCode
        val text = (if (code in 200..299) conn.inputStream else conn.errorStream)?.bufferedReader()?.readText().orEmpty()
        conn.disconnect()
        if (code !in 200..299) throw VaultHttpException(code, "HTTP $code: $text")
        return JSONObject(text.ifBlank { "{}" })
    }

    private fun isoNow(millis: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date(if (millis > 0L) millis else System.currentTimeMillis()))
    }

    private fun localClockNow(): String {
        val fmt = SimpleDateFormat("MM-dd HH:mm", Locale.US)
        return fmt.format(Date())
    }
}

class VaultUploadWorker(ctx: Context, params: WorkerParameters) : CoroutineWorker(ctx, params) {
    override suspend fun doWork(): Result {
        if (!PrivateVaultUpload.isAvailable() || !PrivateVaultUpload.isEnabled(applicationContext)) {
            return Result.success()
        }
        val uri = inputData.getString("uri")
        val path = inputData.getString("path")
        val filename = inputData.getString("filename") ?: path?.let { File(it).name } ?: "recording.audio"
        val source = inputData.getString("source") ?: "auto"
        val recordedAt = inputData.getString("recordedAt") ?: ""
        return try {
            val ok = when {
                !uri.isNullOrBlank() -> PrivateVaultUpload.uploadUriBlocking(applicationContext, uri, filename, source, recordedAt)
                !path.isNullOrBlank() -> PrivateVaultUpload.uploadFileBlocking(applicationContext, File(path), filename, source, recordedAt)
                else -> true
            }
            if (ok) Result.success() else Result.retry()
        } catch (t: Throwable) {
            if (PrivateVaultUpload.classifyUploadException(t) == PrivateVaultUpload.UploadFailureDisposition.PERMANENT_REJECT) {
                PrivateVaultUpload.recordPermanentSkip(applicationContext, filename, t.message ?: t.javaClass.simpleName)
                return Result.failure()
            }
            applicationContext.getSharedPreferences("private_vault_prefs", Context.MODE_PRIVATE)
                .edit().putString("last_error", t.message ?: t.javaClass.simpleName).apply()
            if (runAttemptCount < 8) Result.retry() else Result.failure()
        }
    }
}

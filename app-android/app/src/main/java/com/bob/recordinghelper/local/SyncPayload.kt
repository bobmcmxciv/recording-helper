package com.bob.recordinghelper.local

import java.io.ByteArrayOutputStream
import org.json.JSONObject

/** The v2 wire contract excludes device paths, audio metadata and private analysis traces. */
object SyncPayload {
    private val recordingFields = setOf("id", "title", "text", "polished", "summary", "occurredAt", "status", "error", "createdAt", "ownerDevice", "deleted")
    private val todoFields = setOf("id", "title", "due", "evidence", "recordingId", "done", "reviewed", "createdAt", "deleted", "category")
    private fun fields(kind: String) = when (kind) {
        "recording" -> recordingFields
        "todo" -> todoFields
        else -> error("未知同步类型")
    }
    fun body(kind: String, source: JSONObject): JSONObject = JSONObject().also { result ->
        for (key in fields(kind)) if (source.has(key) && !source.isNull(key)) result.put(key, source.get(key))
    }
    fun received(kind: String, incoming: JSONObject, local: JSONObject?): JSONObject = body(kind, incoming).also { result ->
        if (local != null) for (key in local.keys()) if (key !in fields(kind)) result.put(key, local.get(key))
    }
    /** UTF-8 bytes, not Java string length. Leave headroom below the server's 10 MiB limit. */
    fun batch(device: String, changes: List<JSONObject>, maxBytes: Int = 9 * 1024 * 1024): ByteArray {
        val bytes = ByteArrayOutputStream()
        bytes.write(("{\"device\":" + JSONObject.quote(device) + ",\"changes\":[").toByteArray(Charsets.UTF_8))
        var count = 0
        for (change in changes) {
            if (count == 50) break
            val row = change.toString().toByteArray(Charsets.UTF_8)
            val separator = if (count == 0) 0 else 1
            if (bytes.size() + separator + row.size + 2 > maxBytes) {
                check(count > 0) { "单条录音超过同步请求大小限制，请导出后精简文字再同步" }
                break
            }
            if (count > 0) bytes.write(','.code)
            bytes.write(row); count++
        }
        bytes.write(']'.code); bytes.write('}'.code)
        check(bytes.size() <= maxBytes) { "同步请求超过大小限制" }
        return bytes.toByteArray()
    }
}

package com.bob.recordinghelper.local

import org.json.JSONObject

/** List-only metadata. Full transcripts, corrections and model traces stay in LocalStore.get/export. */
object RecordingListItems {
    val SPEAKER_LINE = Regex("^([^：:\\n]{1,20})[：:](.*)$")

    fun speakerCount(text: String): Int = text.lineSequence()
        .mapNotNull { SPEAKER_LINE.find(it.trim())?.groupValues?.get(1) }.distinct().count()

    fun matches(recording: JSONObject, query: String): Boolean = query.isEmpty() ||
        recording.optString("title").contains(query, true) ||
        recording.optString("text").contains(query, true) ||
        recording.optString("summary").contains(query, true)

    fun project(recording: JSONObject): JSONObject {
        val text = recording.optString("text")
        return index(recording)
            .put("summary", recording.optString("summary"))
            .put("textPreview", text.trim().take(140).replace('\n', ' '))
            .put("textLength", text.length)
            .put("speakerCount", speakerCount(text))
    }

    fun index(recording: JSONObject): JSONObject = JSONObject()
        .put("id", recording.getString("id"))
        .put("title", recording.optString("title"))
        .put("occurredAt", recording.optString("occurredAt"))
        .put("status", recording.optString("status"))
        .put("error", recording.optString("error"))
        .put("ownerDevice", recording.optString("ownerDevice"))
        .put("sourceKey", recording.optString("sourceKey"))
        .put("audioBytes", recording.optLong("audioBytes"))
        .put("deleted", recording.optBoolean("deleted"))
        .put("quickExtracted", recording.optBoolean("quickExtracted"))
        .put("hasText", recording.optString("text").isNotBlank())
}

package com.bob.recordinghelper.local

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class RecordingListItemsTest {
    @Test fun searchStillFindsTextBeyondTheCardPreview() {
        val original = JSONObject().put("id", "rec-long").put("title", "会议")
            .put("text", "开场文字".repeat(300) + "SQLite_尾部关键词")
        val card = RecordingListItems.project(original)
        assertFalse(card.getString("textPreview").contains("尾部关键词"))
        assertTrue(RecordingListItems.matches(original, "sqlite_尾部关键词"))
        assertFalse(RecordingListItems.matches(original, "不存在的词"))
    }

    @Test fun listMetadataCountsSpeakersAndCharactersFromTheWholeTranscript() {
        val text = "甲：" + "较长发言".repeat(100) + "\n乙：第二个人\n甲：再次发言"
        val card = RecordingListItems.project(JSONObject().put("id", "rec-speakers").put("text", text))
        assertEquals(2, card.getInt("speakerCount"))
        assertEquals(text.length, card.getInt("textLength"))
        assertTrue(card.getBoolean("hasText"))
        val blank = RecordingListItems.project(JSONObject().put("id", "rec-blank").put("text", " \n\t"))
        assertFalse(blank.getBoolean("hasText"))
    }
}

package com.bob.recordinghelper.local

import androidx.work.ExistingWorkPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.TimeZone

class PrivateVaultUploadTest {
    @Test
    fun parseRecordedAtIso_extractsTimestampFromChineseAndCallFilenames() {
        val shanghai = TimeZone.getTimeZone("Asia/Shanghai")
        assertEquals(
            "2026-11-11T07:38:28Z",
            PrivateVaultUpload.parseRecordedAtIso("现场录音 2026-11-11 15:38:28.wav", 1000L, shanghai)
        )
        assertEquals(
            "2026-11-28T06:05:09Z",
            PrivateVaultUpload.parseRecordedAtIso("01000000003_20261128140509.mp3", 1000L, shanghai)
        )
        assertEquals(
            "2026-12-01T01:02:03Z",
            PrivateVaultUpload.parseRecordedAtIso("rec_20261201_090203.m4a", 1000L, shanghai)
        )
    }

    @Test
    fun parseRecordedAtIso_fallsBackToModifiedMillisWhenFilenameHasNoDate() {
        val shanghai = TimeZone.getTimeZone("Asia/Shanghai")
        assertEquals(
            "1970-01-01T00:00:01Z",
            PrivateVaultUpload.parseRecordedAtIso("meeting_note.wav", 1000L, shanghai)
        )
    }

    @Test
    fun isLikelyActiveOrCorrupt_filtersEmptyMiuiContainerAndActiveExternalRecording_butAllowsClosedAppRecording() {
        val now = 1_700_000_000_000L
        assertTrue(PrivateVaultUpload.isLikelyActiveOrCorrupt("call.m4a", 4824L, now - 60_000L, now))
        assertTrue(PrivateVaultUpload.isLikelyActiveOrCorrupt("empty.wav", 44L, now - 60_000L, now))
        assertTrue(PrivateVaultUpload.isLikelyActiveOrCorrupt("recording.wav", 200_000L, now - 3_000L, now))
        // Completed in-app microphone recording or manual import closed milliseconds ago must NOT be dropped:
        assertFalse(
            PrivateVaultUpload.isLikelyActiveOrCorrupt(
                "现场录音.wav", 200_000L, now - 50L, now, checkRecentWriteWindow = false
            )
        )
        // Corrupt containers must still be filtered even when checkRecentWriteWindow = false:
        assertTrue(
            PrivateVaultUpload.isLikelyActiveOrCorrupt(
                "corrupt.m4a", 4824L, now - 50L, now, checkRecentWriteWindow = false
            )
        )
        assertFalse(PrivateVaultUpload.isLikelyActiveOrCorrupt("meeting.wav", 200_000L, now - 30_000L, now))
        assertFalse(PrivateVaultUpload.isLikelyActiveOrCorrupt("voice.m4a", 96_000L, now - 30_000L, now))
    }

    @Test
    fun classifyUploadException_isolatesPermanent4xxWithoutBlockingTransientRetries() {
        assertEquals(
            PrivateVaultUpload.UploadFailureDisposition.PERMANENT_REJECT,
            PrivateVaultUpload.classifyUploadException(VaultHttpException(400, "HTTP 400: invalid sizeBytes"))
        )
        assertEquals(
            PrivateVaultUpload.UploadFailureDisposition.PERMANENT_REJECT,
            PrivateVaultUpload.classifyUploadException(VaultHttpException(413, "HTTP 413: payload too large"))
        )
        assertEquals(
            PrivateVaultUpload.UploadFailureDisposition.TRANSIENT_RETRY,
            PrivateVaultUpload.classifyUploadException(VaultHttpException(401, "HTTP 401: unauthorized"))
        )
        assertEquals(
            PrivateVaultUpload.UploadFailureDisposition.TRANSIENT_RETRY,
            PrivateVaultUpload.classifyUploadException(VaultHttpException(503, "HTTP 503: unavailable"))
        )
        assertEquals(
            PrivateVaultUpload.UploadFailureDisposition.TRANSIENT_RETRY,
            PrivateVaultUpload.classifyUploadException(SocketTimeoutException("connect timed out"))
        )
        assertEquals(
            PrivateVaultUpload.UploadFailureDisposition.TRANSIENT_RETRY,
            PrivateVaultUpload.classifyUploadException(IOException("connection reset"))
        )
    }

    @Test
    fun selectBatchPolicy_wakesBackedOffQueueWithoutInterruptingRunningUpload() {
        assertEquals(
            ExistingWorkPolicy.REPLACE,
            PrivateVaultUpload.selectBatchPolicy(forceReplace = true, wakeBackedOff = false, hasRunningBatch = true)
        )
        assertEquals(
            ExistingWorkPolicy.KEEP,
            PrivateVaultUpload.selectBatchPolicy(forceReplace = false, wakeBackedOff = true, hasRunningBatch = true)
        )
        assertEquals(
            ExistingWorkPolicy.REPLACE,
            PrivateVaultUpload.selectBatchPolicy(forceReplace = false, wakeBackedOff = true, hasRunningBatch = false)
        )
        assertEquals(
            ExistingWorkPolicy.KEEP,
            PrivateVaultUpload.selectBatchPolicy(forceReplace = false, wakeBackedOff = false, hasRunningBatch = false)
        )
    }

    @Test
    fun shouldEnqueueMicCapture_acceptsCompletedRecordModeAndRejectsVoiceprintModes() {
        assertTrue(PrivateVaultUpload.shouldEnqueueMicCapture("record", "mic-123", 32_044L))
        assertFalse(PrivateVaultUpload.shouldEnqueueMicCapture("record", "mic-123", 44L))
        assertFalse(PrivateVaultUpload.shouldEnqueueMicCapture("self", "mic-123", 32_044L))
        assertFalse(PrivateVaultUpload.shouldEnqueueMicCapture("other", "mic-123", 32_044L))
        assertFalse(PrivateVaultUpload.shouldEnqueueMicCapture("identify", "mic-123", 32_044L))
    }

    @Test
    fun recorderFolderObserver_triggersOnlyOnNonHiddenSupportedAudioExtensions() {
        assertTrue(RecorderFolderObserver.shouldTriggerOnFsEvent("示例乙(01000002)_20261226204000.mp3"))
        assertTrue(RecorderFolderObserver.shouldTriggerOnFsEvent("微信录音_20261226204000.aac"))
        assertTrue(RecorderFolderObserver.shouldTriggerOnFsEvent("meeting.WAV"))
        assertFalse(RecorderFolderObserver.shouldTriggerOnFsEvent(".nomedia"))
        assertFalse(RecorderFolderObserver.shouldTriggerOnFsEvent(".pending-12345.mp3"))
        assertFalse(RecorderFolderObserver.shouldTriggerOnFsEvent("notes.json"))
        assertFalse(RecorderFolderObserver.shouldTriggerOnFsEvent(null))
    }
}

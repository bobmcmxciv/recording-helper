import XCTest
import AVFoundation
import Speech
import CoreMedia
@testable import RecordingHelper

final class LiveTranscriptTests: XCTestCase {
    func testRangeRevisionsReplaceAndFinalCannotRegress() {
        var transcript = LiveTranscript()
        let generation = transcript.generation
        transcript.update("请小王", start: 0, end: 100, final: false, generation: generation)
        transcript.update("请小王带上项目报告。", start: 0, end: 120, final: true, generation: generation)
        XCTAssertFalse(transcript.update("旧的猜测", start: 0, end: 100, final: false, generation: generation))
        XCTAssertFalse(transcript.update("重复终稿", start: 0, end: 120, final: true, generation: generation))
        transcript.update("下午三点开会。", start: 120, end: 200, final: false, generation: generation)
        XCTAssertEqual(transcript.text, "请小王带上项目报告。\n下午三点开会。")
    }

    func testOutOfOrderNonoverlappingRangesRemainChronological() {
        var transcript = LiveTranscript()
        transcript.update("第二句。", start: 100, end: 200, final: true, generation: transcript.generation)
        transcript.update("第一句。", start: 0, end: 100, final: true, generation: transcript.generation)
        XCTAssertEqual(transcript.text, "第一句。\n第二句。")
    }

    func testOverlappingVolatileRangesAreReplacedWithoutDuplication() {
        var transcript = LiveTranscript()
        transcript.update("未完成", start: 0, end: 100, final: false, generation: transcript.generation)
        transcript.update("未完成的句子。", start: 0, end: 200, final: false, generation: transcript.generation)
        XCTAssertEqual(transcript.text, "未完成的句子。")
        let old = transcript.generation
        transcript.reset()
        XCTAssertFalse(transcript.update("上一录音的迟到结果", start: 0, end: 200, final: true, generation: old))
        XCTAssertEqual(transcript.text, "")
    }
}

final class LiveSpeechFeedTests: XCTestCase {
    func testUnsupportedAnalyzerFormatIsRejectedBeforeFrameworkTrap() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        XCTAssertThrowsError(try LiveSpeechFeed(inputFormat: format, outputFormat: format) { _ in }) { error in
            guard case SpeechService.Failure.unavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }
    func testOwnedBuffersAndMonotonicAudioTime() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let output = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let feed = try LiveSpeechFeed(inputFormat: format, outputFormat: output) { message in XCTFail(message) }
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        input.frameLength = 320
        let samples = try XCTUnwrap(input.floatChannelData?[0])
        for i in 0..<320 { samples[i] = 0.4 }
        feed.consume(input)
        for i in 0..<320 { samples[i] = -0.4 }
        feed.consume(input)
        feed.finish()
        var offset: Int64 = 0
        var first = true
        for await item in feed.stream {
            let time = try XCTUnwrap(item.bufferStartTime)
            XCTAssertEqual(CMTimeConvertScale(time, timescale: 16_000, method: .roundHalfAwayFromZero).value, offset)
            let pcm = item.buffer
            if first {
                try withExtendedLifetime(pcm) {
                    XCTAssertGreaterThan(Float(try XCTUnwrap(pcm.int16ChannelData?[0])[0]) / 32768, 0.3, "A reused input must not overwrite an already queued PCM buffer")
                }
                first = false
            }
            offset += Int64(pcm.frameLength)
        }
        XCTAssertEqual(offset, 640)
    }

    func testQueueOverloadIsExplicitAndArchiveKeepsRecording() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let overload = expectation(description: "Bounded live queue reports overload exactly once")
        overload.assertForOverFulfill = true
        let output = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let feed = try LiveSpeechFeed(inputFormat: format, outputFormat: output) { _ in
            overload.fulfill()
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let capture = try AudioCapture(url: url, inputFormat: format)
        capture.setConsumer { feed.consume($0) }
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        input.frameLength = 800
        let samples = try XCTUnwrap(input.floatChannelData?[0])
        for i in 0..<800 { samples[i] = 0.4 }
        for _ in 0..<80 { capture.consume(input) }
        let saved = capture.finish()
        wait(for: [overload], timeout: 1)
        XCTAssertNil(saved.error)
        XCTAssertEqual(saved.duration, 4, accuracy: 0.005)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 4, accuracy: 0.005)
    }
}

final class AudioCaptureTests: XCTestCase {
    func testResamplingFlushesTailAndPauseDoesNotWriteFrames() throws {
        for rate in [8_000.0, 16_000.0, 44_100.0, 48_000.0] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
            let capture = try AudioCapture(url: url, inputFormat: format)
            let framesPerPart = Int(rate / 2)
            try feed(capture, format: format, frames: framesPerPart)
            capture.setPaused(true)
            let beforePause = capture.snapshot().duration
            try feed(capture, format: format, frames: framesPerPart)
            XCTAssertEqual(capture.snapshot().duration, beforePause, "Paused buffers must not enter the saved audio")
            capture.setPaused(false)
            try feed(capture, format: format, frames: framesPerPart)
            let closed = capture.finish()
            XCTAssertNil(closed.error)
            XCTAssertEqual(closed.duration, 1, accuracy: 0.005, "All active input, including the resampler tail, must be written at \(rate) Hz")
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, closed.duration, accuracy: 0.005)
            let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: decoded)
            let samples = try XCTUnwrap(decoded.floatChannelData?[0])
            let energy = (0..<Int(decoded.frameLength)).reduce(0.0) { $0 + Double(samples[$1] * samples[$1]) } / Double(decoded.frameLength)
            XCTAssertGreaterThan(energy, 0.01, "The reopened AAC must contain the captured signal, not silence")
            let afterClose = capture.snapshot().duration
            try feed(capture, format: format, frames: framesPerPart)
            XCTAssertEqual(capture.snapshot().duration, afterClose, "Late audio callbacks cannot modify a closed recording")
        }
    }

    private func feed(_ capture: AudioCapture, format: AVAudioFormat, frames: Int) throws {
        let sizes = [127, 511, 2048, 73]
        var offset = 0
        var chunk = 0
        while offset < frames {
            let count = min(sizes[chunk % sizes.count], frames - offset)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<count { samples[i] = Float(sin(Double(offset + i) * 2 * .pi * 440 / format.sampleRate) * 0.4) }
            capture.consume(buffer)
            offset += count
            chunk += 1
        }
    }
}

@MainActor
final class LiveDraftPersistenceTests: XCTestCase {
    func testDraftSurvivesRestartButDoesNotBecomeSyncedTranscript() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(directory: directory, ownerDevice: "draft-test")
        let id = store.addAudioRecording(key: "draft", title: "draft", occurredAt: Date(), audioFile: "draft.m4a", duration: 1, source: "microphone")
        store.setLocal(id) { $0.liveDraft = "尚未确认的实时草稿。" }
        store.saveNow()
        let restored = Store(directory: directory, ownerDevice: "draft-test")
        XCTAssertEqual(restored.local(id)?.liveDraft, "尚未确认的实时草稿。")
        XCTAssertEqual(restored.recording(id)?.text, "")
        XCTAssertTrue(restored.pending().isEmpty)
        restored.update(recording: id) { $0.text = "整段最终转写。" }
        restored.setLocal(id) { $0.needsTranscription = false }
        let change = try XCTUnwrap(restored.pending().first { $0.id == id })
        let data = try JSONEncoder().encode(change)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let body = try XCTUnwrap(object["body"] as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "整段最终转写。")
        XCTAssertNil(body["liveDraft"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("尚未确认"))
    }
}

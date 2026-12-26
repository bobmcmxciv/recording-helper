import Foundation
import AVFoundation
import Speech
import CoreMedia

/// Each async input owns its PCM. The queue is bounded; overload stops captions, not the archive.
final class LiveSpeechFeed: @unchecked Sendable {
    let stream: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let lock = NSLock()
    private var closed = false
    private var submittedFrames: Int64 = 0
    private let onFailure: @Sendable (String) -> Void

    init(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat, onFailure: @escaping @Sendable (String) -> Void) throws {
        guard outputFormat.commonFormat == .pcmFormatInt16, outputFormat.channelCount == 1 else {
            throw SpeechService.Failure.unavailable("系统实时识别需要16位单声道PCM输入")
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw SpeechService.Failure.unavailable("实时语音识别不支持当前音频格式")
        }
        self.converter = converter
        self.outputFormat = outputFormat
        self.onFailure = onFailure
        (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(32))
    }

    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        var supplied = false
        convert(capacity: AVAudioFrameCount(ceil(Double(buffer.frameLength) * outputFormat.sampleRate / buffer.format.sampleRate)) + 64) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
    }

    func finish() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        convert(capacity: 1024) { _, state in state.pointee = .endOfStream; return nil }
        closed = true
        continuation.finish()
    }

    private func convert(capacity: AVAudioFrameCount, input: AVAudioConverterInputBlock) {
        while !closed {
            // This ownership allocation is required: Speech exposes no acknowledgement for safely
            // recycling a submitted mutable PCM buffer. Never yield the archive's reusable buffer.
            guard let owned = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                fail("无法分配实时识别缓冲"); return
            }
            var error: NSError?
            let status = converter.convert(to: owned, error: &error, withInputFrom: input)
            if let error { fail(error.localizedDescription); return }
            if status == .error { fail("实时识别音频转换失败"); return }
            if owned.frameLength > 0 {
                let time = CMTime(value: submittedFrames, timescale: CMTimeScale(outputFormat.sampleRate.rounded()))
                switch continuation.yield(AnalyzerInput(buffer: owned, bufferStartTime: time)) {
                case .enqueued: submittedFrames += Int64(owned.frameLength)
                case .dropped: fail("实时识别处理速度不足"); return
                case .terminated: fail("实时识别输入已结束"); return
                @unknown default: fail("实时识别队列不可用"); return
                }
            }
            if status != .haveData { return }
        }
    }

    private func fail(_ message: String) {
        closed = true
        continuation.finish()
        onFailure(message)
    }
}

@MainActor
final class LiveSpeechSession {
    let feed: LiveSpeechFeed
    private let analyzer: SpeechAnalyzer
    private var resultsTask: Task<Void, Never>?

    private init(feed: LiveSpeechFeed, analyzer: SpeechAnalyzer) {
        self.feed = feed
        self.analyzer = analyzer
    }

    static func prepare(locale: Locale, engine: SpeechEngineChoice, hints: [String], onResult: @escaping @MainActor (String, Int64, Int64, Bool) -> Void,
                        onFailure: @escaping @MainActor (String) -> Void) async throws -> LiveSpeechSession {
        let transcriber = try await SpeechService.systemTranscriber(engine, locale: locale, live: true)
        try Task.checkCancellation()
        let natural = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let preferred = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        var compatible = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber.module], considering: preferred)
        if compatible?.commonFormat != .pcmFormatInt16 || compatible?.channelCount != 1 {
            compatible = (await transcriber.module.availableCompatibleAudioFormats).first { $0.commonFormat == .pcmFormatInt16 && $0.channelCount == 1 }
        }
        guard let format = compatible else {
            throw SpeechService.Failure.unavailable("找不到系统实时转写支持的16位PCM音频格式")
        }
        let feed = try LiveSpeechFeed(inputFormat: natural, outputFormat: format) { message in
            Task { @MainActor in onFailure(message) }
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber.module])
        try await SpeechService.configure(analyzer, engine: engine, hints: hints)
        let session = LiveSpeechSession(feed: feed, analyzer: analyzer)
        session.resultsTask = Task {
            do {
                try await transcriber.results { text, range, final in
                    guard !Task.isCancelled else { return }
                    let start = CMTimeConvertScale(range.start, timescale: 16_000, method: .roundHalfAwayFromZero).value
                    let end = CMTimeConvertScale(CMTimeRangeGetEnd(range), timescale: 16_000, method: .roundHalfAwayFromZero).value
                    await MainActor.run { onResult(text, start, end, final) }
                }
            } catch {
                if !Task.isCancelled { onFailure(error.localizedDescription) }
            }
        }
        do {
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            try await analyzer.start(inputSequence: feed.stream)
            return session
        } catch {
            session.cancel()
            throw error
        }
    }

    /// Give queued tail audio a chance to finalize without allowing caption shutdown to hang Save.
    func finish() async {
        feed.finish()
        let analyzer = analyzer
        let collector = resultsTask
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var completed = false
            var deadline: Task<Void, Never>?
            let complete: @MainActor () -> Void = {
                guard !completed else { return }
                completed = true
                deadline?.cancel()
                continuation.resume()
            }
            Task {
                do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
                catch { collector?.cancel() }
                await collector?.value
                complete()
            }
            deadline = Task {
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
                collector?.cancel()
                Task { await analyzer.cancelAndFinishNow() }
                complete()
            }
        }
        resultsTask = nil
    }

    func cancel() {
        resultsTask?.cancel(); resultsTask = nil
        feed.finish()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}

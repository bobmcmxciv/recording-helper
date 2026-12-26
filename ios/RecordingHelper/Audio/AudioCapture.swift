import Foundation
import AVFoundation
import Accelerate

/// One microphone tap feeds the durable 16 kHz AAC file and a synchronous PCM consumer.
/// Never hold this lock while stopping the engine or cancelling a speech session.
final class AudioCapture: @unchecked Sendable {
    struct Snapshot {
        let duration: TimeInterval
        let level: Float
        let error: String?
    }
    private let lock = NSLock()
    private let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private var file: AVAudioFile?
    private var consumer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var paused = false
    private var frames: AVAudioFramePosition = 0
    private var meter: Float = 0
    private var failure: String?

    init(url: URL, inputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw NSError(domain: "Recorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "麦克风音频格式不可用"])
        }
        self.converter = converter
        self.output = output
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func matches(_ format: AVAudioFormat) -> Bool { inputFormat == format }

    func setConsumer(_ consumer: (@Sendable (AVAudioPCMBuffer) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        self.consumer = consumer
    }

    func setPaused(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        paused = value
        if value { meter = 0 }
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshotLocked()
    }

    /// Engine input and reusable output never escape this callback. Async consumers must copy.
    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !paused, file != nil, failure == nil else { return }
        guard matches(buffer.format) else {
            failure = "音频输入格式已变化，请完成保存后重新录音"
            return
        }
        var supplied = false
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true
                state.pointee = .haveData
                return buffer
            }
            if let error { failure = error.localizedDescription; return }
            guard status != .error else { failure = "录音音频转换失败"; return }
            guard writeOutput() else { return }
            if status != .haveData { return }
        }
    }

    /// Input must already be stopped. Drain PCM before releasing the AAC writer.
    func finish() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        if file != nil, failure == nil {
            while true {
                output.frameLength = 0
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, state in
                    state.pointee = .endOfStream
                    return nil
                }
                if let error { failure = error.localizedDescription; break }
                if status == .error { failure = "录音音频收尾失败"; break }
                if !writeOutput() || status != .haveData { break }
            }
        }
        consumer = nil
        file = nil
        meter = 0
        return snapshotLocked()
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(duration: Double(frames) / 16_000, level: meter, error: failure)
    }

    private func writeOutput() -> Bool {
        guard output.frameLength > 0, let file else { return true }
        do { try file.write(from: output) }
        catch { failure = error.localizedDescription; return false }
        frames += AVAudioFramePosition(output.frameLength)
        if let samples = output.floatChannelData?[0] {
            var rms: Float = 0
            vDSP_rmsqv(samples, 1, &rms, vDSP_Length(output.frameLength))
            meter = max(0, min(1, (20 * log10(max(rms, 0.000_001)) + 55) / 55))
        }
        consumer?(output)
        return true
    }
}

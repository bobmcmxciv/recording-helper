import Foundation
import AVFoundation

/// Stateful decoder; memory is bounded by one caller-sized PCM block, never by recording duration.
final class PCMReader {
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let source: AVAudioPCMBuffer
    private let target: AVAudioFormat
    private let lastFrame: AVAudioFramePosition
    private var finished = false
    let duration: Double

    init(url: URL, start: Double = 0, duration requested: Double? = nil) throws {
        file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0, start.isFinite, start >= 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target),
              let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw SpeechService.Failure.unavailable("无法解码此音频")
        }
        let total = Double(file.length) / format.sampleRate
        guard start <= total, requested == nil || (requested!.isFinite && requested! > 0) else { throw SpeechService.Failure.unavailable("音频时间范围无效") }
        duration = min(requested ?? total, total - start)
        self.target = target; self.converter = converter; self.source = source
        file.framePosition = AVAudioFramePosition(start * format.sampleRate)
        lastFrame = min(file.length, AVAudioFramePosition((start + duration) * format.sampleRate))
    }

    func read(maxSamples: Int) throws -> [Float] {
        guard !finished else { return [] }
        guard (1...720_000).contains(maxSamples), let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(maxSamples)) else {
            throw SpeechService.Failure.unavailable("音频缓冲区大小无效")
        }
        try Task.checkCancellation()
        var decodeError: Error?
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { needed, state in
            let remaining = self.lastFrame - self.file.framePosition
            guard remaining > 0 else { state.pointee = .endOfStream; return nil }
            do {
                try self.file.read(into: self.source, frameCount: min(needed, self.source.frameCapacity, AVAudioFrameCount(min(remaining, 4096))))
                state.pointee = self.source.frameLength > 0 ? .haveData : .endOfStream
                return self.source.frameLength > 0 ? self.source : nil
            } catch { decodeError = error; state.pointee = .endOfStream; return nil }
        }
        if let decodeError { throw decodeError }
        if let conversionError { throw conversionError }
        if status == .endOfStream { finished = true }
        guard status != .error, output.frameLength > 0 || finished else { throw SpeechService.Failure.unavailable("音频解码未能继续") }
        guard let pcm = output.floatChannelData?[0], output.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: pcm, count: Int(output.frameLength)))
    }
}

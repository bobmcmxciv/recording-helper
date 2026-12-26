import Foundation
import CoreML

/// Warm-cached SenseVoice CoreML session so consecutive recordings do not reload 469 MB of weights and 25,055 tokens.
actor SenseVoiceService {
    struct Segment: Sendable { let start: Double; let end: Double; let text: String }
    private let queue: SenseVoiceAsyncQueue
    private let frontend: SenseVoiceFrontend.Worker
    private let tokens: [String]
    private var features = [Float](repeating: 0, count: 167 * 560)

    private static let poolLock = NSLock()
    private nonisolated(unsafe) static var cachedPath: String = ""
    private nonisolated(unsafe) static var cachedInstance: SenseVoiceService?

    static func shared(for package: ModelPackages.Installed) throws -> SenseVoiceService {
        let path = package.directory.path
        poolLock.lock()
        defer { poolLock.unlock() }
        if let existing = cachedInstance, cachedPath == path {
            return existing
        }
        let fresh = try SenseVoiceService(package: package)
        cachedPath = path
        cachedInstance = fresh
        return fresh
    }

    static func evictCached() {
        poolLock.lock()
        cachedPath = ""
        cachedInstance = nil
        poolLock.unlock()
    }

    init(package: ModelPackages.Installed) throws {
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndNeuralEngine
        let model = try MLModel(contentsOf: package.directory.appendingPathComponent("SenseVoice.mlmodelc"), configuration: config)
        tokens = try JSONDecoder().decode([String].self, from: Data(contentsOf: package.directory.appendingPathComponent("tokens.json")))
        guard tokens.count == SenseVoiceAsyncQueue.vocabSize else { throw SpeechService.Failure.unavailable("SenseVoice 词表不兼容") }
        queue = try SenseVoiceAsyncQueue(model: model, vocab: tokens)
        frontend = SenseVoiceFrontend.Worker(tables: try SenseVoiceFrontend.Tables(tablesURL: package.directory.appendingPathComponent("fbank_tables.bin")))
    }

    func transcribe(url: URL, progress: @escaping @Sendable (Double) -> Void,
                    onSegment: @escaping @Sendable (Segment) -> Void = { _ in }) async throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let reader = try PCMReader(url: url)
        var window = [Float](); window.reserveCapacity(160_560)
        var offset = 0
        var start = 0
        var quiet = 0
        var voiced = 0
        var lines: [String] = []
        var index = 0
        // Energy segmentation only: not a semantic speech/noise detector. Never used as identity evidence.
        while true {
            try Task.checkCancellation()
            let block = try reader.read(maxSamples: 320)
            let ended = block.isEmpty
            if !ended {
                let energy = block.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(block.count)
                let audible = energy.isFinite && energy > 0.00001
                if window.isEmpty { start = offset }
                if audible { voiced += block.count; quiet = 0 } else { quiet += block.count }
                window.append(contentsOf: block); offset += block.count
            }
            if ended || window.count >= 160_000 || (quiet >= 6400 && !window.isEmpty) {
                if voiced >= 3200, window.count >= 400 {
                    let frames = window.withUnsafeBufferPointer { pcm in
                        features.withUnsafeMutableBufferPointer { frontend.compute(samples: pcm, into: $0.baseAddress!) }
                    }
                    let result = try await queue.predict(features, index: index)
                    let text = SenseVoiceAsyncQueue.decodeCTC(ids: result.ids, vocab: tokens, toFrame: min(4 + frames, result.ids.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        lines.append(text)
                        onSegment(Segment(start: Double(start) / 16000, end: Double(offset) / 16000, text: text))
                    }
                    index += 1
                }
                window.removeAll(keepingCapacity: true); quiet = 0; voiced = 0
            }
            progress(reader.duration > 0 ? min(1, Double(offset) / 16000 / reader.duration) : 1)
            if ended { break }
        }
        return lines.joined(separator: "\n")
    }
}

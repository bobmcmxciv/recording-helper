import Foundation
import AVFoundation
import CoreML

struct VoiceSample {
    let modelID: String
    let vectors: [[Float]]
    let start: Double
    let duration: Double
    let consideredWindows: Int
}

struct VoiceScan {
    let windows: [VoiceRelations.Window]
    let fingerprint: String
}

/// One actor serializes the model and its input/FFT buffers. No audio or templates leave the device.
actor VoiceprintEngine {
    private let model: MLModel
    let modelID: String
    private let frontend: VoiceFrontend
    private let input: MLMultiArray
    private let provider: MLDictionaryFeatureProvider
    private var features = [Float](repeating: 0, count: 148 * 80)

    init(modelDirectory: URL? = nil, bundle: Bundle = .main) throws {
        guard let url = modelDirectory?.appendingPathComponent("CAMPPlus.mlmodelc") ?? bundle.url(forResource: "CAMPPlus", withExtension: "mlmodelc"),
              let manifestURL = modelDirectory?.appendingPathComponent("voice-model.json") ?? bundle.url(forResource: "voice-model", withExtension: "json") else {
            throw VoiceprintError.model("未安装 CAM++ 声纹模型，请更新完整应用安装包")
        }
        struct Manifest: Decodable { let id: String }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: url, configuration: configuration)
        let identity = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String]
        guard identity?["voice_model_id"] == manifest.id,
              model.modelDescription.inputDescriptionsByName["features"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, 148, 80],
              model.modelDescription.outputDescriptionsByName["embedding"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, 192] else {
            throw VoiceprintError.model("声纹模型或输入输出规格不匹配，未执行识别")
        }
        modelID = manifest.id
        frontend = try VoiceFrontend()
        input = try MLMultiArray(shape: [1, 148, 80], dataType: .float32)
        provider = try MLDictionaryFeatureProvider(dictionary: ["features": MLFeatureValue(multiArray: input)])
    }

    func extract(url: URL, start: Double, duration: Double, progress: @escaping @Sendable (Double) -> Void = { _ in }) throws -> VoiceSample {
        guard start.isFinite, start >= 0, duration.isFinite, (8...45).contains(duration) else {
            throw VoiceprintError.audio("请选择开始时间 ≥ 0 秒、时长 8–45 秒的单人语音片段")
        }
        try Task.checkCancellation()
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let pcm = try Self.decode(url: url, start: start, duration: duration)
        let count = 1 + (pcm.count - VoiceFrontend.samples) / VoiceFrontend.hop
        var vectors: [[Float]] = []
        vectors.reserveCapacity(count)
        for index in 0..<count {
            try Task.checkCancellation()
            let offset = index * VoiceFrontend.hop
            if VoiceFrontend.audible(pcm, offset: offset) {
                vectors.append(try embedding(pcm, offset: offset))
            }
            progress(Double(index + 1) / Double(count))
        }
        guard vectors.count >= 6 else { throw VoiceprintError.insufficientSpeech }
        guard VoiceMatcher.coherent(vectors) else { throw VoiceprintError.mixedSpeech }
        return VoiceSample(modelID: modelID, vectors: vectors, start: start, duration: Double(pcm.count) / 16000, consideredWindows: count)
    }

    /// Decode only the selected interval, bounding memory to <=45 seconds of mono PCM.
    static func decode(url: URL, start: Double, duration: Double) throws -> [Float] {
        let reader = try PCMReader(url: url, start: start, duration: duration)
        let pcm = try reader.read(maxSamples: Int(duration * 16000))
        guard pcm.count >= 8 * 16000 else { throw VoiceprintError.insufficientSpeech }
        return pcm
    }

    private func embedding(_ pcm: [Float], offset: Int) throws -> [Float] {
        try frontend.features(pcm, offset: offset, into: &features)
        features.withUnsafeBufferPointer { buffer in
            input.dataPointer.assumingMemoryBound(to: Float.self).update(from: buffer.baseAddress!, count: features.count)
        }
        let result = try model.prediction(from: provider)
        guard let output = result.featureValue(for: "embedding")?.multiArrayValue, output.count == 192 else {
            throw VoiceprintError.model("声纹模型未返回 192 维向量")
        }
        return try VoiceMatcher.normalized((0..<192).map { output[$0].floatValue })
    }

    func scan(url: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) throws -> VoiceScan {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let reader = try PCMReader(url: url)
        guard reader.duration >= 8, reader.duration <= 7200 else {
            throw VoiceprintError.audio("自动分析支持 8 秒至 2 小时的录音；不会静默截断超长文件")
        }
        var pcm = try reader.read(maxSamples: VoiceFrontend.samples)
        var identity = VoiceAudioIdentity()
        try identity.append(pcm)
        var offset = 0
        var windows: [VoiceRelations.Window] = []
        windows.reserveCapacity(Int(reader.duration / 0.75))
        while pcm.count == VoiceFrontend.samples {
            try Task.checkCancellation()
            if VoiceFrontend.audible(pcm, offset: 0) {
                windows.append(VoiceRelations.Window(start: offset, vector: try embedding(pcm, offset: 0)))
            }
            progress(min(1, Double(offset + pcm.count) / 16000 / reader.duration))
            let next = try reader.read(maxSamples: VoiceFrontend.hop)
            try identity.append(next)
            guard next.count == VoiceFrontend.hop else { break }
            pcm.withUnsafeMutableBufferPointer { buffer in
                memmove(buffer.baseAddress!, buffer.baseAddress! + VoiceFrontend.hop, VoiceFrontend.hop * MemoryLayout<Float>.stride)
                next.withUnsafeBufferPointer { source in
                    (buffer.baseAddress! + VoiceFrontend.hop).update(from: source.baseAddress!, count: next.count)
                }
            }
            offset += VoiceFrontend.hop
        }
        return VoiceScan(windows: windows, fingerprint: identity.finish())
    }
}

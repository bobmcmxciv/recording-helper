import Foundation
import CoreML
import Accelerate

/// Window prediction result from a bounded async Core ML SenseVoice queue.
struct SenseVoiceWindowPrediction: Sendable, Equatable {
    let index: Int
    let ids: [Int32]
    let apiMilliseconds: Double
}

enum SenseVoiceQueueError: Error, LocalizedError {
    case invalidInput
    case invalidOutput
    case duplicateOutput
    case incompleteOutput

    var errorDescription: String? {
        switch self {
        case .invalidInput: "SenseVoice 输入特征张量形状或参数无效"
        case .invalidOutput: "SenseVoice 输出张量形状或数值异常"
        case .duplicateOutput: "SenseVoice 异步队列返回了重复片段索引"
        case .incompleteOutput: "SenseVoice 异步队列未完成全部片段推理"
        }
    }
}

/// Bounded asynchronous Core ML prediction queue (shared by iOS 17+ / macOS 14+).
/// `MLModel`'s async prediction API is thread-safe while each task owns its private input/output `MLMultiArray`
/// and `vDSP_maxvi` performs vectorized CTC frame argmax. Results are reassembled strictly in `0..<count` order.
@available(iOS 17.0, macOS 14.0, *)
final class SenseVoiceAsyncQueue: @unchecked Sendable {
    static let inputFrames = 167
    static let featureDim = 560
    static let outputFrames = 171
    static let promptFrames = 4
    static let vocabSize = 25055

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let vocab: [String]

    init(model: MLModel, vocab: [String] = []) throws {
        guard model.modelDescription.inputDescriptionsByName.count == 1,
              model.modelDescription.outputDescriptionsByName.count == 1,
              let input = model.modelDescription.inputDescriptionsByName.first,
              let output = model.modelDescription.outputDescriptionsByName.first,
              input.value.multiArrayConstraint?.shape.map({ $0.intValue }) == [1, Self.inputFrames, Self.featureDim],
              output.value.multiArrayConstraint?.shape.map({ $0.intValue }) == [1, Self.outputFrames, Self.vocabSize],
              output.value.multiArrayConstraint?.dataType == .float32
        else { throw SenseVoiceQueueError.invalidInput }
        self.model = model
        self.inputName = input.key
        self.outputName = output.key
        self.vocab = vocab
    }

    private func prepare(_ values: [Float]) throws -> MLDictionaryFeatureProvider {
        guard values.count == Self.inputFrames * Self.featureDim else { throw SenseVoiceQueueError.invalidInput }
        let a = try MLMultiArray(shape: [1, NSNumber(value: Self.inputFrames), NSNumber(value: Self.featureDim)], dataType: .float32)
        guard a.strides[1].intValue == Self.featureDim, a.strides[2].intValue == 1 else {
            throw SenseVoiceQueueError.invalidInput
        }
        values.withUnsafeBufferPointer { buffer in
            a.dataPointer.assumingMemoryBound(to: Float.self).update(from: buffer.baseAddress!, count: values.count)
        }
        return try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: a)])
    }

    private func consume(_ output: MLFeatureProvider, index: Int, apiMilliseconds: Double) throws -> SenseVoiceWindowPrediction {
        guard let a = output.featureValue(for: outputName)?.multiArrayValue,
              a.shape.map({ $0.intValue }) == [1, Self.outputFrames, Self.vocabSize],
              a.dataType == .float32,
              a.strides[2].intValue == 1
        else { throw SenseVoiceQueueError.invalidOutput }
        let p = a.dataPointer.assumingMemoryBound(to: Float.self)
        let rowStride = a.strides[1].intValue
        var ids = [Int32](repeating: 0, count: Self.outputFrames)
        for frame in 0..<Self.outputFrames {
            var maximum: Float = 0
            var at: vDSP_Length = 0
            vDSP_maxvi(p.advanced(by: frame * rowStride), 1, &maximum, &at, vDSP_Length(Self.vocabSize))
            guard maximum.isFinite else { throw SenseVoiceQueueError.invalidOutput }
            ids[frame] = Int32(at)
        }
        return SenseVoiceWindowPrediction(index: index, ids: ids, apiMilliseconds: apiMilliseconds)
    }

    func predict(_ values: [Float], index: Int) async throws -> SenseVoiceWindowPrediction {
        try Task.checkCancellation()
        let input = try prepare(values)
        let t = DispatchTime.now().uptimeNanoseconds
        let output = try await model.prediction(from: input, options: MLPredictionOptions())
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
        try Task.checkCancellation()
        return try consume(output, index: index, apiMilliseconds: ms)
    }

    /// Runs `inputs` with bounded `inFlight` (1...4) concurrency and returns predictions strictly ordered by window index.
    func run(_ inputs: [[Float]], inFlight: Int = 1) async throws -> [SenseVoiceWindowPrediction] {
        guard !inputs.isEmpty, (1...4).contains(inFlight) else { throw SenseVoiceQueueError.invalidInput }
        let count = inputs.count
        return try await withThrowingTaskGroup(of: SenseVoiceWindowPrediction.self) { group in
            var completed = [SenseVoiceWindowPrediction?](repeating: nil, count: count)
            var next = 0
            for i in 0..<min(inFlight, count) {
                group.addTask { try await self.predict(inputs[i], index: i) }
                next += 1
            }
            while let result = try await group.next() {
                guard completed[result.index] == nil else { throw SenseVoiceQueueError.duplicateOutput }
                completed[result.index] = result
                if next < count {
                    let i = next
                    group.addTask { try await self.predict(inputs[i], index: i) }
                    next += 1
                }
            }
            guard completed.allSatisfy({ $0 != nil }) else { throw SenseVoiceQueueError.incompleteOutput }
            return completed.map { $0! }
        }
    }

    /// Greedy CTC decode over frames after the 4 prompt frames, collapsing repeats and dropping blank (0) and `<|...|>` tags.
    static func decodeCTC(ids: [Int32], vocab: [String], fromFrame: Int = promptFrames, toFrame: Int? = nil) -> String {
        let end = min(ids.count, toFrame ?? ids.count)
        guard fromFrame < end else { return "" }
        var out = ""
        var prev: Int32 = fromFrame > 0 ? ids[fromFrame - 1] : -1
        for t in fromFrame..<end {
            let best = ids[t]
            if best != prev && best > 0 && Int(best) < vocab.count {
                let piece = vocab[Int(best)]
                if !piece.hasPrefix("<|") {
                    out += piece.replacingOccurrences(of: "▁", with: " ")
                }
            }
            prev = best
        }
        return out
    }
}

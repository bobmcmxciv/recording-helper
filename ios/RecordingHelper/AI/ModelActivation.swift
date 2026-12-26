import Foundation
import CoreML

extension ModelPackages {
    static func activate(_ manifest: ModelPackage, staged: URL, root: URL = root) async throws {
        try manifest.validate()
        for asset in manifest.files { try verify(asset, at: staged.appendingPathComponent(asset.path)) }
        switch manifest.kind {
        case .senseVoice:
            let tokens = try JSONDecoder().decode([String].self, from: Data(contentsOf: staged.appendingPathComponent("tokens.json")))
            guard tokens.count == SenseVoiceAsyncQueue.vocabSize else { throw AnalysisError.message("SenseVoice 词表维度错误") }
            _ = try SenseVoiceFrontend.Tables(tablesURL: staged.appendingPathComponent("fbank_tables.bin"))
            let compiled = try await MLModel.compileModel(at: staged.appendingPathComponent("SenseVoice.mlpackage"))
            defer { try? FileManager.default.removeItem(at: compiled) }
            let config = MLModelConfiguration(); config.computeUnits = .cpuAndNeuralEngine
            let model = try MLModel(contentsOf: compiled, configuration: config)
            _ = try SenseVoiceAsyncQueue(model: model, vocab: tokens)
            let destination = staged.appendingPathComponent("SenseVoice.mlmodelc")
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.copyItem(at: compiled, to: destination)
        case .qwen:
            let handle = try FileHandle(forReadingFrom: staged.appendingPathComponent("model.gguf")); defer { try? handle.close() }
            let header = try handle.read(upToCount: 8)
            guard header == Data([0x47, 0x47, 0x55, 0x46, 3, 0, 0, 0]) else { throw AnalysisError.message("需要 GGUF v3 模型文件") }
            try await LocalGGUFEngine.validateModel(at: staged.appendingPathComponent("model.gguf"))
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var protectedRoot = root
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try protectedRoot.setResourceValues(values)
        // A reinstall gets a fresh generation too: repair never mutates a directory held by another engine.
        let generation = manifest.fingerprint + "-" + UUID().uuidString.lowercased()
        let destination = root.appendingPathComponent(generation, isDirectory: true)
        try JSONEncoder().encode(manifest).write(to: staged.appendingPathComponent("manifest.json"), options: .atomic)
        try FileManager.default.moveItem(at: staged, to: destination)
        try Task.checkCancellation()
        try JSONEncoder().encode(generation).write(to: root.appendingPathComponent("\(manifest.kind.rawValue)-active.json"), options: .atomic)
    }
}

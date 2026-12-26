import Foundation
import CoreML

private final class LocalLLMHandle: @unchecked Sendable {
    let raw: OpaquePointer
    init() throws {
        guard let raw = rh_llm_create() else { throw AnalysisError.message("无法分配离线模型会话") }
        self.raw = raw
    }
    func cancel() { rh_llm_cancel(raw) }
    var stats: String {
        guard let s = rh_llm_stats(raw) else { return "" }
        return String(cString: s)
    }
    deinit { rh_llm_destroy(raw) }
}

private final class LocalLLMOutput {
    var pending = Data()
    var text = ""
    let onStream: @Sendable (String) -> Void
    init(_ onStream: @escaping @Sendable (String) -> Void) { self.onStream = onStream }
    func consume(_ bytes: UnsafePointer<CChar>, count: Int) {
        pending.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: count)
        if let piece = String(data: pending, encoding: .utf8) {
            pending.removeAll(keepingCapacity: true); text += piece; onStream(piece)
        }
    }
}

/// Serialized model session kept warm across recordings so the Metal-backed weights are loaded only once.
private actor LocalLLMSession {
    private let handle: LocalLLMHandle
    let path: String

    init(path: String) throws {
        self.path = path
        handle = try LocalLLMHandle()
    }

    func generateWithStats(system: String, user: String, json: Bool, onStream: @escaping @Sendable (String) -> Void) async throws -> (text: String, stats: String) {
        try Task.checkCancellation()
        let prompt = "<|im_start|>system\n\(system)<|im_end|>\n<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        let handle = self.handle
        return try await withTaskCancellationHandler {
            let output = LocalLLMOutput(onStream)
            let code = path.withCString { path in
                prompt.withCString { promptBytes in
                    rh_llm_generate(handle.raw, path, promptBytes, Int32(prompt.utf8.count), 1200, json ? 1 : 0, { bytes, count, context in
                        guard let bytes, let context else { return }
                        Unmanaged<LocalLLMOutput>.fromOpaque(context).takeUnretainedValue().consume(bytes, count: Int(count))
                    }, Unmanaged.passUnretained(output).toOpaque())
                }
            }
            try Task.checkCancellation()
            if code == 1 { throw CancellationError() }
            guard code == 0 else { throw AnalysisError.message(String(cString: rh_llm_error(handle.raw))) }
            guard output.pending.isEmpty, !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AnalysisError.message("离线模型返回了空结果或无效 UTF-8") }
            return (output.text, handle.stats)
        } onCancel: { handle.cancel() }
    }

    func generate(system: String, user: String, json: Bool, onStream: @escaping @Sendable (String) -> Void) async throws -> String {
        try await generateWithStats(system: system, user: user, json: json, onStream: onStream).text
    }
}

/// Warm cache for the active model so consecutive recordings and TodoAdvisor calls do not reload weights from disk.
private final class LocalLLMSessionPool: @unchecked Sendable {
    static let shared = LocalLLMSessionPool()
    private let lock = NSLock()
    private var cachedPath: String = ""
    private var cachedSession: LocalLLMSession?

    func session(for path: String) throws -> LocalLLMSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = cachedSession, cachedPath == path {
            return existing
        }
        let fresh = try LocalLLMSession(path: path)
        cachedPath = path
        cachedSession = fresh
        return fresh
    }

    func evict() {
        lock.lock()
        cachedPath = ""
        cachedSession = nil
        lock.unlock()
    }
}

struct LocalGGUFEngine: AnalysisEngine, PortfolioEngine {
    let chunkChars = 750
    let modelLabel: String
    private let session: LocalLLMSession

    init(package: ModelPackages.Installed) throws {
        guard package.manifest.kind == .qwen else { throw AnalysisError.message("所选模型不是离线纪要模型") }
        // Decode runs in llama.cpp on the Metal GPU plus CPU threads; the ANE model is an experimental probe only.
        modelLabel = "本机 \(package.manifest.name) · Metal GPU 推理 + 投机解码"
        let modelPath = package.directory.appendingPathComponent("model.gguf").path
        session = try LocalLLMSessionPool.shared.session(for: modelPath)
    }

    static func evictCached() {
        LocalLLMSessionPool.shared.evict()
    }

    static func validateModel(at url: URL) async throws {
        let handle = try LocalLLMHandle()
        try await withTaskCancellationHandler {
            let worker = Task.detached {
                let code = url.path.withCString { rh_llm_validate(handle.raw, $0) }
                if code == 1 { throw CancellationError() }
                guard code == 0 else { throw AnalysisError.message(String(cString: rh_llm_error(handle.raw))) }
            }
            try await worker.value
            try Task.checkCancellation()
        } onCancel: { handle.cancel() }
    }

    func analyzeChunk(system: String, user: String) async throws -> RawChunk {
        try await analyzeChunk(system: system, user: user, onStream: { _ in })
    }

    func portfolioAdvice(user: String) async throws -> GuidedPortfolioResult {
        let raw = try await session.generate(system: TodoAdvisor.systemPrompt, user: user, json: true, onStream: { _ in })
        return try JSONDecoder().decode(GuidedPortfolioResult.self, from: Data(Analysis.extractJSON(raw).utf8))
    }

    func analyzeChunk(system: String, user: String, onStream: @escaping @Sendable (String) -> Void) async throws -> RawChunk {
        let out = try await session.generateWithStats(system: system, user: user, json: true, onStream: onStream)
        var chunk = try Analysis.parseJSON(out.text)
        if !out.stats.isEmpty {
            chunk.rawText = "【\(out.stats)】\n" + out.text
        }
        return chunk
    }

    func correctionChunk(user: String, candidates: [KnownPerson], onStream: @escaping @Sendable (String) -> Void) async throws -> TranscriptCorrections.Response {
        let out = try await session.generateWithStats(system: TranscriptCorrections.system, user: user, json: true, onStream: onStream)
        var resp = try TranscriptCorrections.response(out.text)
        if !out.stats.isEmpty {
            resp.trace = "【\(out.stats)】\n" + resp.trace
        }
        return resp
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal (正常冷静)"
        case .fair: return "fair (微温)"
        case .serious: return "serious (偏热)"
        case .critical: return "critical (过热降频)"
        @unknown default: return "unknown"
        }
    }

    /// Verifies the installed model deployment and writes a report to Documents.
    /// Read-only: never deletes installed models, staged packages, or user documents — non-active model
    /// generations stay on disk so the active pointer can be switched back to them (rollback).
    static func verifyLocalModelDeployment() {
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }

            let modelsDir = Store.supportDirectory.appendingPathComponent("Models", isDirectory: true)
            let activeQwenId = (try? JSONDecoder().decode(String.self, from: Data(contentsOf: modelsDir.appendingPathComponent("qwen-active.json")))) ?? ""
            let activeSVId   = (try? JSONDecoder().decode(String.self, from: Data(contentsOf: modelsDir.appendingPathComponent("senseVoice-active.json")))) ?? ""
            let installedIds = ((try? fm.contentsOfDirectory(atPath: modelsDir.path)) ?? [])
                .filter { $0 != "qwen-active.json" && $0 != "senseVoice-active.json" && !$0.hasPrefix("staging-") }

            var report: [String: Any] = [
                "report_purpose": "deployment inventory + production-path verification (read-only, no deletions)",
                "active_qwen_id": activeQwenId,
                "active_sensevoice_id": activeSVId,
                "installed_model_generations": installedIds,
                "thermal_before": thermalLabel(ProcessInfo.processInfo.thermalState)
            ]

            if let pkg = try? ModelPackages.installed(.qwen) {
                // Experimental 4-layer CoreML probe (3 GDN + 1 attention layer). Never used for generation;
                // production decode runs the full model in llama.cpp on the Metal GPU. The 32-layer figure is
                // an extrapolation from one 4-layer chunk, not a measured full-model rate.
                let aneURL = pkg.directory.appendingPathComponent("Qwen35ANE.mlmodelc")
                if fm.fileExists(atPath: aneURL.path) {
                    do {
                        let cfg = MLModelConfiguration()
                        cfg.computeUnits = .cpuAndNeuralEngine
                        let plan = try await MLComputePlan.load(contentsOf: aneURL, configuration: cfg)
                        var aneOps = 0; var cpuOps = 0; var gpuOps = 0
                        if case let .program(prog) = plan.modelStructure, let fn = prog.functions["main"] {
                            for op in fn.block.operations {
                                let d = plan.deviceUsage(for: op)?.preferred.description ?? "none"
                                if d.contains("NeuralEngine") { aneOps += 1 }
                                else if d.contains("GPU") { gpuOps += 1 }
                                else if d.contains("CPU") { cpuOps += 1 }
                            }
                        }
                        let m = try MLModel(contentsOf: aneURL, configuration: cfg)
                        let xArr = try MLMultiArray(shape: [1, 2560, 1, 1], dataType: .float16)
                        let maskArr = try MLMultiArray(shape: [1, 1, 1, 512], dataType: .float16)
                        let cosArr = try MLMultiArray(shape: [1, 1, 1, 64], dataType: .float16)
                        let sinArr = try MLMultiArray(shape: [1, 1, 1, 64], dataType: .float16)
                        let csArr = try MLMultiArray(shape: [1, 8192, 1, 3], dataType: .float16)
                        let rsArr = try MLMultiArray(shape: [1, 32, 128, 128], dataType: .float16)
                        let kcArr = try MLMultiArray(shape: [1, 4, 511, 256], dataType: .float16)
                        let prov = try MLDictionaryFeatureProvider(dictionary: [
                            "x_in": MLFeatureValue(multiArray: xArr),
                            "mask": MLFeatureValue(multiArray: maskArr),
                            "cos": MLFeatureValue(multiArray: cosArr), "sin": MLFeatureValue(multiArray: sinArr),
                            "cs0": MLFeatureValue(multiArray: csArr), "rs0": MLFeatureValue(multiArray: rsArr),
                            "cs1": MLFeatureValue(multiArray: csArr), "rs1": MLFeatureValue(multiArray: rsArr),
                            "cs2": MLFeatureValue(multiArray: csArr), "rs2": MLFeatureValue(multiArray: rsArr),
                            "kc3": MLFeatureValue(multiArray: kcArr), "vc3": MLFeatureValue(multiArray: kcArr),
                        ])
                        for _ in 0..<5 { _ = try await m.prediction(from: prov) }
                        let t0 = CFAbsoluteTimeGetCurrent()
                        for _ in 0..<20 { _ = try await m.prediction(from: prov) }
                        let chunkMs = ((CFAbsoluteTimeGetCurrent() - t0) / 20.0) * 1000.0
                        report["experimental_4layer_ane_probe"] = [
                            "status": "experimental benchmark only — not used for generation",
                            "installed_path": aneURL.lastPathComponent,
                            "layers": 4,
                            "ane_ops": aneOps,
                            "cpu_ops": cpuOps,
                            "gpu_ops": gpuOps,
                            "per_4layer_chunk_ms": chunkMs,
                            "extrapolated_32layer_tok_per_s_estimate": 1000.0 / (chunkMs * 8.0)
                        ]
                    } catch {
                        report["experimental_4layer_ane_probe_error"] = error.localizedDescription
                    }
                } else {
                    report["experimental_4layer_ane_probe"] = "not installed"
                }

                do {
                    let engine = try LocalGGUFEngine(package: pkg)
                    let case1User = "录音时间：2026-11-06\n资料：\n[1] 今天讨论项目安排请小林在周五提交预算报告请小王在下周一确认会议室以上两项工作都需要跟进请不要遗漏"
                    _ = try await engine.session.generateWithStats(system: Analysis.system, user: case1User, json: true, onStream: { _ in })
                    let t1 = Date()
                    let r1 = try await engine.session.generateWithStats(system: Analysis.system, user: case1User, json: true, onStream: { _ in })
                    let d1 = Date().timeIntervalSince(t1)

                    let case3User = "录音时间：2026-10-26
资料：
[1] 本次例会确认客户端与同步服务的版本发布分工：张明负责音频分段断点续传，李华负责本地数据库迁移校验，王芳负责设置页权限提示核对。
[2] 周三下午四点前完成多设备增量同步回归测试，并将测试报告归档至项目文档目录。
[3] 周五上午十点进行发布前代码复核，所有配置项统一改为环境变量注入。"
                    let t3 = Date()
                    let r3 = try await engine.session.generateWithStats(system: Analysis.system, user: case3User, json: true, onStream: { _ in })
                    let d3 = Date().timeIntervalSince(t3)

                    report["verified_e2e_runs"] = [
                        "production_backend": "llama.cpp Metal GPU + CPU threads + n-gram speculative decoding; NPU is not used for generation",
                        "short_meeting": ["wall_seconds": d1, "stats": r1.stats, "output": r1.text],
                        "long_meeting": ["wall_seconds": d3, "stats": r3.stats, "output": r3.text]
                    ]
                } catch {
                    report["verified_e2e_error"] = error.localizedDescription
                }
            }

            report["thermal_after"] = thermalLabel(ProcessInfo.processInfo.thermalState)
            let outURL = docs.appendingPathComponent("local-model-deployment-verification.json")
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                try? data.write(to: outURL, options: .atomic)
            }
        }
    }
}

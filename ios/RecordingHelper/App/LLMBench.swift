import Foundation
import UIKit
import FoundationModels
import Darwin

enum LLMBench {
    static func docsDir() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func runAppleIntelligenceBench(outPath: URL) async {
        print("[LLMBench] Starting Apple Intelligence FoundationModels benchmark...")
        let avail = OnDeviceEngine.availability
        let idleA = ASRBench.snapRUsage()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let idleB = ASRBench.snapRUsage()

        let loadA = ASRBench.snapRUsage()
        let session = LanguageModelSession()
        let loadB = ASRBench.snapRUsage()
        let loadS = max(0.001, loadB.t - loadA.t)

        let longPassage = "项目组本周完成了录音助手的本地转写测试，手机端使用 NPU 推理，整段四十九分钟的会议录音在一分钟内转写完成，准确率与云端服务基本一致。接下来的重点是把特征提取和音频解码移到原生代码，并评估在平板上运行本地大模型进行摘要的可行性，同时关注功耗和发热。"
        let shortPrompt = "请用三句话概括：本地运行大模型有哪些好处和限制？"
        let longPrompt = "以下是一段会议记录，请阅读后用三句话总结要点。\n" + String(repeating: longPassage, count: 12) + "\n" + shortPrompt

        let cases: [(name: String, prompt: String, maxTokens: Int)] = [
            ("long_prompt", longPrompt, 256),
            ("short_prompt_r0", shortPrompt, 128),
            ("short_prompt_r1", shortPrompt, 128),
            ("arithmetic", "请只输出计算结果的数字：17乘以23等于多少？", 32),
            ("translation", "将下面的话翻译成英文，只输出译文：明天下午三点开会。", 64),
            ("todos", "下面是虚构记录：小林负责周五提交预算，小王负责下周一确认会议室。只输出JSON数组，每项包含负责人、事项、时间，不要添加记录中没有的信息。", 128)
        ]

        var caseResults: [[String: Any]] = []

        for c in cases {
            let s = LanguageModelSession()
            let preA = ASRBench.snapRUsage()
            var preB = preA
            var gotFirst = false
            var chunkCount = 0
            var finalText = ""
            var errText = ""

            do {
                let opts = GenerationOptions(temperature: 0.0, maximumResponseTokens: c.maxTokens)
                let stream = s.streamResponse(to: c.prompt, options: opts)
                for try await partial in stream {
                    let cur = partial.content
                    if !gotFirst && !cur.isEmpty {
                        preB = ASRBench.snapRUsage()
                        gotFirst = true
                    }
                    chunkCount += 1
                    finalText = cur
                }
            } catch {
                errText = "\(error)"
                if !gotFirst {
                    preB = ASRBench.snapRUsage()
                }
            }
            let decB = ASRBench.snapRUsage()
            if !gotFirst {
                preB = decB
            }

            let ttftS = max(1e-6, preB.t - preA.t)
            let ttftMs = ttftS * 1000.0
            let decS = max(1e-6, decB.t - preB.t)
            let totalS = max(1e-6, decB.t - preA.t)
            print(String(format: "[LLMBench] Apple case=%@ ttft=%.1fms dec_s=%.3fs chunks=%d chars=%d err=%@",
                         c.name, ttftMs, decS, chunkCount, finalText.count, errText))

            caseResults.append([
                "case": c.name,
                "prompt_chars": c.prompt.count,
                "ttft_ms": round(ttftMs * 10) / 10,
                "decode_s": round(decS * 1000) / 1000,
                "total_s": round(totalS * 1000) / 1000,
                "chunk_count": chunkCount,
                "output_chars": finalText.count,
                "output": finalText,
                "error": errText,
                "rusage_prefill": ASRBench.diffRUsage(preA, preB),
                "rusage_decode": ASRBench.diffRUsage(preB, decB),
                "rusage_total": ASRBench.diffRUsage(preA, decB)
            ])
        }

        // Also test @Generable GuidedChunk structured extraction on the todos prompt
        do {
            let gs = LanguageModelSession(instructions: Analysis.guidedSystem)
            let gA = ASRBench.snapRUsage()
            let resp = try await gs.respond(
                to: "[1] 小林负责周五提交预算。\n[2] 小王负责下周一确认会议室。",
                generating: GuidedChunk.self,
                options: GenerationOptions(temperature: 0.0)
            )
            let gB = ASRBench.snapRUsage()
            let c = resp.content
            let todosArr = c.todos.map { ["title": $0.title, "due": $0.due, "category": $0.category, "evidenceId": $0.evidenceId] as [String: Any] }
            caseResults.append([
                "case": "todos_guided_generable",
                "total_s": round((gB.t - gA.t) * 1000) / 1000,
                "summary": c.summary,
                "todos": todosArr,
                "rusage_total": ASRBench.diffRUsage(gA, gB)
            ])
        } catch {
            caseResults.append([
                "case": "todos_guided_generable",
                "error": "\(error)"
            ])
        }

        let report: [String: Any] = [
            "model_id": "apple-foundation-models-3b",
            "runtime": "FoundationModels",
            "compute_unit": "npu_ane_gpu",
            "soc": "Apple A19 Pro",
            "availability_ok": avail.ok,
            "availability_reason": avail.reason,
            "load_s": round(loadS * 1000) / 1000,
            "rusage_idle": ASRBench.diffRUsage(idleA, idleB),
            "rusage_load": ASRBench.diffRUsage(loadA, loadB),
            "cases": caseResults
        ]

        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: outPath)
            print("[LLMBench] Wrote Apple Intelligence report to \(outPath.path)")
        }
    }

    static func runCLI(mode: String) async {
        await MainActor.run {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        let benchDir = docsDir().appendingPathComponent("bench")
        let outDir = benchDir.appendingPathComponent("llm_out")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        if mode == "clean" {
            for fn in ["Qwen3-4B-Instruct-2507-Q4_0.gguf", "Qwen3.5-4B-Q4_0.gguf"] {
                let p = benchDir.appendingPathComponent(fn)
                if FileManager.default.fileExists(atPath: p.path) {
                    try? FileManager.default.removeItem(at: p)
                    print("[LLMBench] Removed \(p.path)")
                }
            }
            print("[LLMBench] ALL_LLM_BENCH_DONE mode=clean")
            exit(0)
        }

        if mode == "apple" || mode == "all" {
            let outPath = outDir.appendingPathComponent("iphone-apple-foundation.json")
            await runAppleIntelligenceBench(outPath: outPath)
        }

        let models: [(id: String, file: String)] = [
            ("qwen3-4b-2507-q4_0", "Qwen3-4B-Instruct-2507-Q4_0.gguf"),
            ("qwen3.5-4b-q4_0", "Qwen3.5-4B-Q4_0.gguf")
        ]

        for m in models {
            let modelURL = benchDir.appendingPathComponent(m.file)
            guard FileManager.default.fileExists(atPath: modelURL.path) else {
                print("[LLMBench] Skipping \(m.id) (file not present at \(modelURL.path))")
                continue
            }
            let units: [String]
            if mode == "gpu" {
                units = ["gpu"]
            } else if mode == "cpu" {
                units = ["cpu"]
            } else if mode == "gguf" || mode == "all" {
                units = ["gpu", "cpu"]
            } else if mode == "\(m.id)-gpu" {
                units = ["gpu"]
            } else if mode == "\(m.id)-cpu" {
                units = ["cpu"]
            } else if mode == "\(m.id)-cpu_amx" {
                units = ["cpu_amx"]
            } else if mode == "\(m.id)-cpu_sme2" {
                units = ["cpu_sme2"]
            } else if mode == "\(m.id)-cpu_pure" {
                units = ["cpu_pure"]
            } else {
                units = []
            }

            for cu in units {
                let outPath = outDir.appendingPathComponent("iphone-\(m.id)-\(cu).json")
                let rc = run_gguf_bench_suite(m.id, modelURL.path, cu, 6, outPath.path)
                print("[LLMBench] Finished \(m.id) \(cu) with rc=\(rc)")
            }
        }
        print("[LLMBench] ALL_LLM_BENCH_DONE mode=\(mode)")
        exit(0)
    }
}

import Foundation
import UIKit
import CoreML
import Accelerate
import AVFoundation
import AudioToolbox
import Speech
import Darwin

@_silgen_name("proc_pid_rusage")
private func c_proc_pid_rusage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer) -> Int32

enum ASRBench {
    static let T = 167
    static let D = 560
    static let SR = 16000
    static let MAXN = 160560
    static let NCLASS = 25055
    static let RING = 8

    struct RUsageSnap {
        var t: Double
        var userTime: UInt64
        var sysTime: UInt64
        var billedSysTime: UInt64
        var instructions: UInt64
        var cycles: UInt64
        var billedEnergy: UInt64
        var servicedEnergy: UInt64
        var pUserTime: UInt64
        var pSysTime: UInt64
        var pInstructions: UInt64
        var pCycles: UInt64
        var energyNJ: UInt64
        var pEnergyNJ: UInt64
        var neuralFootprint: UInt64
        var maxNeuralFootprint: UInt64
        var physFootprint: UInt64
    }

    static func snapRUsage() -> RUsageSnap {
        var r = [UInt64](repeating: 0, count: 56)
        _ = r.withUnsafeMutableBytes { ptr in
            c_proc_pid_rusage(getpid(), 6, ptr.baseAddress!)
        }
        return RUsageSnap(
            t: CFAbsoluteTimeGetCurrent(),
            userTime: r[2],
            sysTime: r[3],
            billedSysTime: r[27],
            instructions: r[31],
            cycles: r[32],
            billedEnergy: r[33],
            servicedEnergy: r[34],
            pUserTime: r[38],
            pSysTime: r[39],
            pInstructions: r[40],
            pCycles: r[41],
            energyNJ: r[42],
            pEnergyNJ: r[43],
            neuralFootprint: r[46],
            maxNeuralFootprint: r[47],
            physFootprint: r[9]
        )
    }

    static func diffRUsage(_ a: RUsageSnap, _ b: RUsageSnap) -> [String: Any] {
        let dt = max(1e-6, b.t - a.t)
        let dEnergyJ = Double(b.energyNJ &- a.energyNJ) * 1e-9
        let dPEnergyJ = Double(b.pEnergyNJ &- a.pEnergyNJ) * 1e-9
        let dBilledJ = Double(b.billedEnergy &- a.billedEnergy) * 1e-9
        let dServicedJ = Double(b.servicedEnergy &- a.servicedEnergy) * 1e-9
        return [
            "dt_s": round(dt * 1000) / 1000,
            "cpu_energy_j": round(dEnergyJ * 10000) / 10000,
            "pcpu_energy_j": round(dPEnergyJ * 10000) / 10000,
            "ecpu_energy_j": round((dEnergyJ - dPEnergyJ) * 10000) / 10000,
            "billed_energy_j": round(dBilledJ * 10000) / 10000,
            "serviced_energy_j": round(dServicedJ * 10000) / 10000,
            "cpu_avg_w": round((dEnergyJ / dt) * 1000) / 1000,
            "billed_avg_w": round((dBilledJ / dt) * 1000) / 1000,
            "instructions_m": round(Double(b.instructions &- a.instructions) / 1e6 * 10) / 10,
            "cycles_m": round(Double(b.cycles &- a.cycles) / 1e6 * 10) / 10,
            "phys_mb": round(Double(b.physFootprint) / (1024 * 1024) * 10) / 10,
            "neural_mb": round(Double(b.maxNeuralFootprint) / (1024 * 1024) * 10) / 10
        ]
    }

    static func benchDir() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("bench")
    }

    static func outDir() -> URL {
        let d = benchDir().appendingPathComponent("out")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }


    static func copyPtrToMultiArray(_ src: UnsafePointer<Float>, into arr: MLMultiArray) {
        let s1 = arr.strides[1].intValue
        let s2 = arr.strides[2].intValue
        let dst = arr.dataPointer.assumingMemoryBound(to: Float.self)
        if s1 == D && s2 == 1 {
            memcpy(dst, src, T * D * 4)
        } else {
            for r in 0 ..< T {
                if s2 == 1 {
                    memcpy(dst + r * s1, src + r * D, D * 4)
                } else {
                    for c in 0 ..< D {
                        dst[r * s1 + c * s2] = src[r * D + c]
                    }
                }
            }
        }
    }

    static func argmaxLogits(_ logits: MLMultiArray, frames: Int = 171) -> [Int32] {
        let s1 = logits.strides[1].intValue
        let s2 = logits.strides[2].intValue
        var ids = [Int32](repeating: 0, count: frames)
        if logits.dataType == .float32 {
            let ptr = logits.dataPointer.assumingMemoryBound(to: Float.self)
            for t in 0 ..< frames {
                let row = ptr + t * s1
                var maxVal: Float = 0
                var maxIdx: vDSP_Length = 0
                vDSP_maxvi(row, vDSP_Stride(s2), &maxVal, &maxIdx, vDSP_Length(NCLASS))
                ids[t] = Int32(maxIdx)
            }
        }
        return ids
    }

    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--asr-bench") else { return }
        let mode = (idx + 1 < args.count) ? args[idx + 1] : "all"
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        print("ASR_BENCH_START mode=\(mode)")
        Thread.detachNewThread {
            autoreleasepool {
                do {
                    if mode == "win" || mode == "all" {
                        try runWinBench()
                    }
                    if mode == "e2e" || mode == "all" {
                        try runE2EBench(filterMode: nil)
                    } else if mode == "e2e-NE" {
                        try runE2EBench(filterMode: "cml-NE")
                    } else if mode == "e2e-GPU" {
                        try runE2EBench(filterMode: "cml-GPU")
                    } else if mode == "e2e-CPU" {
                        try runE2EBench(filterMode: "cml-CPU")
                    } else if mode == "inapp" {
                        try runE2EBench(filterMode: "inapp")
                    } else if mode == "fmt" {
                        try runFmtBench()
                    } else if mode == "clean" {
                        try? FileManager.default.removeItem(at: benchDir())
                        print("CLEANED_BENCH_DIR")
                    }
                    if mode == "speech" || mode == "all" {
                        let sem = DispatchSemaphore(value: 0)
                        Task {
                            do {
                                try await runSpeechAnalyzerBench()
                            } catch {
                                print("SPEECH_BENCH_ERROR: \(error)")
                            }
                            sem.signal()
                        }
                        sem.wait()
                    }
                } catch {
                    print("ASR_BENCH_ERROR: \(error)")
                }
                print("ASR_BENCH_DONE")
                fflush(stdout)
                exit(0)
            }
        }
    }

    static func runWinBench() throws {
        let bdir = benchDir()
        let tables = try SenseVoiceFrontend.Tables(tablesURL: bdir.appendingPathComponent("fbank_tables.bin"))
        let worker = SenseVoiceFrontend.Worker(tables: tables)

        let audioData = try Data(contentsOf: bdir.appendingPathComponent("win6_audio.bin"))
        let refXData = try Data(contentsOf: bdir.appendingPathComponent("win6_x.bin"))
        let refIdsData = try Data(contentsOf: bdir.appendingPathComponent("win6_ref_ids.bin"))

        let audioFloats = audioData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let refXFloats = refXData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let refIds = refIdsData.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }

        var swiftX = [Float](repeating: 0, count: T * D)
        var maxFbankDiff: Float = 0
        let tFbank0 = CFAbsoluteTimeGetCurrent()
        for w in 0 ..< 6 {
            let aSlice = Array(audioFloats[w * MAXN ..< (w + 1) * MAXN])
            _ = aSlice.withUnsafeBufferPointer { sBuf in
                swiftX.withUnsafeMutableBufferPointer { dBuf in
                    worker.compute(samples: sBuf, into: dBuf.baseAddress!)
                }
            }
            let pyXOff = w * T * D
            for i in 0 ..< (T * D) {
                let d = abs(swiftX[i] - refXFloats[pyXOff + i])
                if d > maxFbankDiff { maxFbankDiff = d }
            }
        }
        let fbankMsPerWin = (CFAbsoluteTimeGetCurrent() - tFbank0) * 1000.0 / 6.0
        print(String(format: "FBANK_VERIFY max_abs_diff=%.6f ms_per_10s_win=%.2f", maxFbankDiff, fbankMsPerWin))

        let modelURL = bdir.appendingPathComponent("sv_fp16.mlmodelc")
        let unitsList: [(String, MLComputeUnits)] = [
            ("CPU_AND_NE", .cpuAndNeuralEngine),
            ("CPU_AND_GPU", .cpuAndGPU),
            ("ALL", .all),
            ("CPU_ONLY", .cpuOnly)
        ]

        for (uName, cu) in unitsList {
            try autoreleasepool {
                let xArr = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
                let cfg = MLModelConfiguration()
                cfg.computeUnits = cu
                let tLoad0 = CFAbsoluteTimeGetCurrent()
                let model = try MLModel(contentsOf: modelURL, configuration: cfg)

                try autoreleasepool {
                    refXFloats.withUnsafeBufferPointer { ptr in
                        copyPtrToMultiArray(ptr.baseAddress!, into: xArr)
                    }
                    let prov0 = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xArr)])
                    _ = try model.prediction(from: prov0)
                }
                let loadS = CFAbsoluteTimeGetCurrent() - tLoad0

                var agreeSum = 0.0
                var agreeMin = 1.0
                for w in 0 ..< 6 {
                    try autoreleasepool {
                        refXFloats.withUnsafeBufferPointer { ptr in
                            copyPtrToMultiArray(ptr.baseAddress! + w * T * D, into: xArr)
                        }
                        let prov = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xArr)])
                        let out = try model.prediction(from: prov)
                        let logits = out.featureValue(for: "logits")!.multiArrayValue!
                        let ids = argmaxLogits(logits, frames: 171)
                        var match = 0
                        for f in 4 ..< 171 {
                            if ids[f] == refIds[w * 171 + f] { match += 1 }
                        }
                        let ag = Double(match) / Double(171 - 4)
                        agreeSum += ag
                        if ag < agreeMin { agreeMin = ag }
                    }
                }
                let agreeMean = agreeSum / 6.0

                var times30 = [Double]()
                let ru0 = snapRUsage()
                for w in 0 ..< 3 {
                    refXFloats.withUnsafeBufferPointer { ptr in
                        copyPtrToMultiArray(ptr.baseAddress! + w * T * D, into: xArr)
                    }
                    let prov = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xArr)])
                    for _ in 0 ..< 10 {
                        try autoreleasepool {
                            let t0 = CFAbsoluteTimeGetCurrent()
                            _ = try model.prediction(from: prov)
                            times30.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                        }
                    }
                }
                let ru1 = snapRUsage()
                times30.sort()
                let medMs = times30[times30.count / 2]
                let minMs = times30.first!
                let maxMs = times30.last!
                let meanMs = times30.reduce(0, +) / Double(times30.count)
                let ruDiff = diffRUsage(ru0, ru1)
                print(String(format: "WIN_BENCH unit=%@ load_s=%.2f median_ms=%.2f mean_ms=%.2f min_ms=%.2f max_ms=%.2f argmax_agree=%.4f (min %.4f) rusage=%@",
                             uName, loadS, medMs, meanMs, minMs, maxMs, agreeMean, agreeMin, "\(ruDiff)"))
            }
        }
    }

    static func loadWAVFloat32(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        var dataOffset = 44
        if data.count > 44 {
            for i in 12 ..< min(200, data.count - 8) {
                if data[i] == 0x64 && data[i+1] == 0x61 && data[i+2] == 0x74 && data[i+3] == 0x61 {
                    dataOffset = i + 8
                    break
                }
            }
        }
        let nSamples = (data.count - dataOffset) / 2
        var out = [Float](repeating: 0, count: nSamples)
        data.withUnsafeBytes { rawPtr in
            let i16Ptr = rawPtr.baseAddress!.advanced(by: dataOffset).assumingMemoryBound(to: Int16.self)
            vDSP_vflt16(i16Ptr, 1, &out, 1, vDSP_Length(nSamples))
            var div: Float = 32768.0
            vDSP_vsdiv(out, 1, &div, &out, 1, vDSP_Length(nSamples))
        }
        return out
    }

    static func decodeTokens(_ ids: [Int32], frames: Int, tokens: [String]) -> String {
        var out = ""
        var prev: Int32 = -1
        let limit = min(frames, ids.count)
        for i in 0 ..< limit {
            let t = ids[i]
            if t != prev && t != 0 && t > 0 && Int(t) < tokens.count {
                let tok = tokens[Int(t)]
                if !tok.hasPrefix("<|") {
                    out += tok
                }
            }
            prev = t
        }
        return out.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func runE2EBench(filterMode: String?) throws {
        let bdir = benchDir()
        let odir = outDir()
        let tables = try SenseVoiceFrontend.Tables(tablesURL: bdir.appendingPathComponent("fbank_tables.bin"))
        let tokensData = try Data(contentsOf: bdir.appendingPathComponent("tokens.json"))
        let tokens = try JSONDecoder().decode([String].self, from: tokensData)
        let modelURL = bdir.appendingPathComponent("sv_fp16.mlmodelc")

        let wavs = ["rec_muvierd026438b", "rec_muviexhxdd3398"]
        let allModes: [(String, MLComputeUnits)] = [
            ("cml-NE", .cpuAndNeuralEngine),
            ("cml-GPU", .cpuAndGPU),
            ("cml-CPU", .cpuOnly)
        ]
        let modes = allModes.filter { filterMode == nil || filterMode == $0.0 }

        for (mName, cu) in modes {
            try autoreleasepool {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = cu
                let tLoad0 = CFAbsoluteTimeGetCurrent()
                let model = try MLModel(contentsOf: modelURL, configuration: cfg)
                try autoreleasepool {
                    let xWarm = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
                    let pWarm = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xWarm)])
                    _ = try model.prediction(from: pWarm)
                }
                let tLoad = CFAbsoluteTimeGetCurrent() - tLoad0

                for wav in wavs {
                    try autoreleasepool {
                        let winJsonData = try Data(contentsOf: bdir.appendingPathComponent("windows_\(wav).json"))
                        let winObj = try JSONSerialization.jsonObject(with: winJsonData) as! [String: Any]
                        let windows = winObj["windows"] as! [[[Int]]]
                        let durS = winObj["audio_s"] as! Double
                        let nWin = windows.count

                        // Bounded ring buffer of RING=8 windows (only 3 MB!)
                        let featBuf = UnsafeMutablePointer<Float>.allocate(capacity: RING * T * D)
                        let frameCntBuf = UnsafeMutablePointer<Int>.allocate(capacity: RING)
                        defer {
                            featBuf.deallocate()
                            frameCntBuf.deallocate()
                        }
                        let slotFree = (0 ..< RING).map { _ in DispatchSemaphore(value: 1) }
                        let slotReady = (0 ..< RING).map { _ in DispatchSemaphore(value: 0) }

                        let ruStart = snapRUsage()
                        let tStart = CFAbsoluteTimeGetCurrent()
                        let samples = try loadWAVFloat32(bdir.appendingPathComponent("\(wav).wav"))
                        let tWavRead = CFAbsoluteTimeGetCurrent() - tStart

                        // Single sequential producer thread feeding the 8-slot ring buffer
                        DispatchQueue.global(qos: .userInitiated).async {
                            autoreleasepool {
                                let worker = SenseVoiceFrontend.Worker(tables: tables)
                                var audioWin = [Float]()
                                audioWin.reserveCapacity(MAXN)
                                for wIdx in 0 ..< nWin {
                                    let slot = wIdx % RING
                                    slotFree[slot].wait()
                                    audioWin.removeAll(keepingCapacity: true)
                                    let wPieces = windows[wIdx]
                                    for (k, piece) in wPieces.enumerated() {
                                        if k > 0 {
                                            audioWin.append(contentsOf: repeatElement(Float(0), count: 1600))
                                        }
                                        let st = piece[0]
                                        let ln = piece[1]
                                        let end = min(st + ln, samples.count)
                                        if st < end {
                                            audioWin.append(contentsOf: samples[st ..< end])
                                        }
                                    }
                                    let nFr = audioWin.withUnsafeBufferPointer { sBuf in
                                        worker.compute(samples: sBuf, into: featBuf + slot * T * D)
                                    }
                                    frameCntBuf[slot] = nFr
                                    slotReady[slot].signal()
                                }
                            }
                        }

                        let xArr = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
                        var tFeatWait = 0.0
                        var tInfer = 0.0
                        var tDecode = 0.0
                        var totalFrames = 0
                        var lines = [String]()
                        lines.reserveCapacity(nWin)

                        for wIdx in 0 ..< nWin {
                            let slot = wIdx % RING
                            let a0 = CFAbsoluteTimeGetCurrent()
                            slotReady[slot].wait()
                            tFeatWait += CFAbsoluteTimeGetCurrent() - a0

                            let nFrames = frameCntBuf[slot]
                            totalFrames += nFrames
                            copyPtrToMultiArray(featBuf + slot * T * D, into: xArr)
                            slotFree[slot].signal()

                            try autoreleasepool {
                                let a1 = CFAbsoluteTimeGetCurrent()
                                let prov = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xArr)])
                                let out = try model.prediction(from: prov)
                                tInfer += CFAbsoluteTimeGetCurrent() - a1

                                let a2 = CFAbsoluteTimeGetCurrent()
                                let logits = out.featureValue(for: "logits")!.multiArrayValue!
                                let allIds = argmaxLogits(logits, frames: 4 + nFrames)
                                let sliceIds = Array(allIds[4 ..< (4 + nFrames)])
                                let txt = decodeTokens(sliceIds, frames: nFrames, tokens: tokens)
                                let stSec = Double(windows[wIdx][0][0]) / Double(SR)
                                lines.append(String(format: "%.2f %@", stSec, txt))
                                tDecode += CFAbsoluteTimeGetCurrent() - a2
                            }
                        }

                        let procS = CFAbsoluteTimeGetCurrent() - tStart
                        let ruEnd = snapRUsage()
                        let ruDiff = diffRUsage(ruStart, ruEnd)

                        let outTxtURL = odir.appendingPathComponent("e2e-v2-\(mName)-\(wav).txt")
                        try (lines.joined(separator: "\n") + "\n").write(to: outTxtURL, atomically: true, encoding: .utf8)

                        let prof: [String: Any] = [
                            "mode": mName,
                            "wav": wav,
                            "audio_s": durS,
                            "windows": nWin,
                            "fill": round(Double(totalFrames) / Double(nWin * T) * 1000) / 1000,
                            "model_load_s": round(tLoad * 100) / 100,
                            "wav_read_s": round(tWavRead * 1000) / 1000,
                            "feat_wait_s": round(tFeatWait * 100) / 100,
                            "infer_s": round(tInfer * 100) / 100,
                            "infer_ms_per_window": round(tInfer / Double(nWin) * 10000) / 10,
                            "decode_s": round(tDecode * 100) / 100,
                            "process_s": round(procS * 100) / 100,
                            "x_realtime": round(durS / procS * 10) / 10,
                            "rusage": ruDiff
                        ]
                        let jsData = try JSONSerialization.data(withJSONObject: prof, options: [.sortedKeys])
                        print("E2E_RESULT " + String(data: jsData, encoding: .utf8)!)
                    }
                }
            }
        }

        // Also run full self-contained In-App pipeline (energy segmentation + fbank + cml-NE)
        if filterMode == nil || filterMode == "inapp" {
            try autoreleasepool {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .cpuAndNeuralEngine
            let model = try MLModel(contentsOf: modelURL, configuration: cfg)
            let xWarm = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
            _ = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xWarm)]))

            for wav in wavs {
                try autoreleasepool {
                    let ru0 = snapRUsage()
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let samples = try loadWAVFloat32(bdir.appendingPathComponent("\(wav).wav"))
                    let durS = Double(samples.count) / Double(SR)

                    let tSeg0 = CFAbsoluteTimeGetCurrent()
                    var segs = [(Int, Int)]()
                    var st = 0
                    samples.withUnsafeBufferPointer { buf in
                        let base = buf.baseAddress!
                        while st < samples.count {
                            let rem = samples.count - st
                            if rem <= MAXN {
                                segs.append((st, rem))
                                break
                            }
                            var bestOff = 6 * SR
                            var minEnergy = Float.greatestFiniteMagnitude
                            var off = 6 * SR
                            while off + 3200 <= MAXN {
                                var dot: Float = 0
                                vDSP_dotpr(base + st + off, 1, base + st + off, 1, &dot, 3200)
                                if dot < minEnergy { minEnergy = dot; bestOff = off }
                                off += 160
                            }
                            let cut = bestOff + 1600
                            var segEnergy: Float = 0
                            vDSP_dotpr(base + st, 1, base + st, 1, &segEnergy, vDSP_Length(cut))
                            if segEnergy / Float(cut) > 4e-6 {
                                segs.append((st, cut))
                            }
                            st += cut
                        }
                    }
                    let tSeg = CFAbsoluteTimeGetCurrent() - tSeg0
                    let nSeg = segs.count

                    let featBuf = UnsafeMutablePointer<Float>.allocate(capacity: RING * T * D)
                    let frameCntBuf = UnsafeMutablePointer<Int>.allocate(capacity: RING)
                    defer {
                        featBuf.deallocate()
                        frameCntBuf.deallocate()
                    }
                    let slotFree = (0 ..< RING).map { _ in DispatchSemaphore(value: 1) }
                    let slotReady = (0 ..< RING).map { _ in DispatchSemaphore(value: 0) }

                    DispatchQueue.global(qos: .userInitiated).async {
                        autoreleasepool {
                            let worker = SenseVoiceFrontend.Worker(tables: tables)
                            for sIdx in 0 ..< nSeg {
                                let slot = sIdx % RING
                                slotFree[slot].wait()
                                let (sSt, sLn) = segs[sIdx]
                                samples.withUnsafeBufferPointer { fullBuf in
                                    let sliceBuf = UnsafeBufferPointer(start: fullBuf.baseAddress! + sSt, count: sLn)
                                    frameCntBuf[slot] = worker.compute(samples: sliceBuf, into: featBuf + slot * T * D)
                                }
                                slotReady[slot].signal()
                            }
                        }
                    }

                    let xArr = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
                    var tInfer = 0.0
                    var tWait = 0.0
                    var lines = [String]()
                    for sIdx in 0 ..< nSeg {
                        let slot = sIdx % RING
                        let w0 = CFAbsoluteTimeGetCurrent()
                        slotReady[slot].wait()
                        tWait += CFAbsoluteTimeGetCurrent() - w0
                        let nFrames = frameCntBuf[slot]
                        copyPtrToMultiArray(featBuf + slot * T * D, into: xArr)
                        slotFree[slot].signal()

                        try autoreleasepool {
                            let a1 = CFAbsoluteTimeGetCurrent()
                            let prov = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xArr)])
                            let out = try model.prediction(from: prov)
                            tInfer += CFAbsoluteTimeGetCurrent() - a1
                            let logits = out.featureValue(for: "logits")!.multiArrayValue!
                            let allIds = argmaxLogits(logits, frames: 4 + nFrames)
                            let txt = decodeTokens(Array(allIds[4 ..< (4 + nFrames)]), frames: nFrames, tokens: tokens)
                            lines.append(String(format: "%.2f %@", Double(segs[sIdx].0) / Double(SR), txt))
                        }
                    }
                    let totalS = CFAbsoluteTimeGetCurrent() - t0
                    let ru1 = snapRUsage()
                    let outTxtURL = odir.appendingPathComponent("e2e-inapp-cml-NE-\(wav).txt")
                    try (lines.joined(separator: "\n") + "\n").write(to: outTxtURL, atomically: true, encoding: .utf8)
                    let res: [String: Any] = [
                        "mode": "inapp-cml-NE",
                        "wav": wav,
                        "audio_s": round(durS * 10) / 10,
                        "segments": nSeg,
                        "seg_s": round(tSeg * 1000) / 1000,
                        "feat_wait_s": round(tWait * 100) / 100,
                        "infer_s": round(tInfer * 100) / 100,
                        "process_s": round(totalS * 100) / 100,
                        "x_realtime": round(durS / totalS * 10) / 10,
                        "rusage": diffRUsage(ru0, ru1)
                    ]
                    let jsData = try JSONSerialization.data(withJSONObject: res, options: [.sortedKeys])
                    print("E2E_INAPP " + String(data: jsData, encoding: .utf8)!)
                }
            }
        }
        }
    }

    static func runSpeechAnalyzerBench() async throws {
        let bdir = benchDir()
        let odir = outDir()
        let locale = Locale(identifier: "zh-CN")
        let wavs = ["rec_muvierd026438b", "rec_muviexhxdd3398"]
        for wav in wavs {
            let url = bdir.appendingPathComponent("\(wav).wav")
            let file = try AVAudioFile(forReading: url)
            let durS = Double(file.length) / file.processingFormat.sampleRate
            let ru0 = snapRUsage()
            let t0 = CFAbsoluteTimeGetCurrent()
            let text = try await SpeechService.transcribe(url: url, locale: locale) { _ in }
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            let ru1 = snapRUsage()
            let outURL = odir.appendingPathComponent("e2e-speechanalyzer-\(wav).txt")
            try text.write(to: outURL, atomically: true, encoding: .utf8)
            let res: [String: Any] = [
                "mode": "SpeechAnalyzer",
                "wav": wav,
                "audio_s": round(durS * 10) / 10,
                "process_s": round(elapsed * 100) / 100,
                "x_realtime": round(durS / elapsed * 10) / 10,
                "chars": text.count,
                "rusage": diffRUsage(ru0, ru1)
            ]
            let jsData = try JSONSerialization.data(withJSONObject: res, options: [.sortedKeys])
            print("SPEECHANALYZER_RESULT " + String(data: jsData, encoding: .utf8)!)
        }
    }

    static func decodeExtAudioFile16kMono(_ url: URL) throws -> [Float] {
        var extRef: ExtAudioFileRef?
        let stOpen = ExtAudioFileOpenURL(url as CFURL, &extRef)
        guard stOpen == noErr, let ext = extRef else {
            throw NSError(domain: "ExtAudioFileOpen", code: Int(stOpen))
        }
        defer { ExtAudioFileDispose(ext) }

        var fileDesc = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        _ = ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &propSize, &fileDesc)
        let srcSR = fileDesc.mSampleRate > 0 ? fileDesc.mSampleRate : 16000.0

        func tryRead(sampleRate: Double) -> [Float]? {
            _ = ExtAudioFileSeek(ext, 0)
            let avFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: true)!
            var clientDesc = avFmt.streamDescription.pointee
            let stProp = ExtAudioFileSetProperty(
                ext,
                kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &clientDesc
            )
            if stProp != noErr { return nil }
            var out = [Float]()
            out.reserveCapacity(Int(sampleRate) * 400)
            let chunkFrames: UInt32 = 32768
            var chunk = [Float](repeating: 0, count: Int(chunkFrames))
            while true {
                var numFrames = chunkFrames
                let stRead = chunk.withUnsafeMutableBytes { rawPtr -> OSStatus in
                    var abl = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 1,
                            mDataByteSize: numFrames * 4,
                            mData: rawPtr.baseAddress
                        )
                    )
                    return ExtAudioFileRead(ext, &numFrames, &abl)
                }
                if stRead != noErr { return nil }
                if numFrames == 0 { break }
                out.append(contentsOf: chunk[0 ..< Int(numFrames)])
            }
            return out.isEmpty ? nil : out
        }

        if let direct = tryRead(sampleRate: 16000.0) {
            return direct
        }
        if let native = tryRead(sampleRate: srcSR) {
            if abs(srcSR - 16000.0) < 1.0 {
                return native
            } else if abs(srcSR - 8000.0) < 1.0 {
                // 2x linear interpolation from 8 kHz to 16 kHz
                var up = [Float](repeating: 0, count: native.count * 2)
                for i in 0 ..< native.count - 1 {
                    up[2 * i] = native[i]
                    up[2 * i + 1] = 0.5 * (native[i] + native[i + 1])
                }
                if let last = native.last {
                    up[2 * native.count - 2] = last
                    up[2 * native.count - 1] = last
                }
                return up
            }
        }
        throw NSError(domain: "ExtAudioFileDecodeFailed", code: Int(fileDesc.mFormatID))
    }

    static func runFmtBench() throws {
        let bdir = benchDir()
        let fdir = bdir.appendingPathComponent("fmt")
        let tables = try SenseVoiceFrontend.Tables(tablesURL: bdir.appendingPathComponent("fbank_tables.bin"))
        let tokensData = try Data(contentsOf: bdir.appendingPathComponent("tokens.json"))
        let tokens = try JSONDecoder().decode([String].self, from: tokensData)
        let modelURL = bdir.appendingPathComponent("sv_fp16.mlmodelc")

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        let model = try MLModel(contentsOf: modelURL, configuration: cfg)
        try autoreleasepool {
            let xWarm = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
            _ = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xWarm)]))
        }

        let files: [(String, String)] = [
            ("MP3", "call.mp3"),
            ("WAV_48k", "call_48k.wav"),
            ("AMR_NB", "call_nb.amr"),
            ("AMR_WB", "call_wb.awb"),
            ("AMR_3GP", "call_amr.3gp"),
            ("M4A", "call.m4a"),
            ("AAC", "call.aac")
        ]

        for (label, fname) in files {
            var url = fdir.appendingPathComponent(fname)
            if !FileManager.default.fileExists(atPath: url.path) {
                let alt = fdir.appendingPathComponent("iphone_fmt").appendingPathComponent(fname)
                if FileManager.default.fileExists(atPath: alt.path) {
                    url = alt
                }
            }
            do {
                let tDec0 = CFAbsoluteTimeGetCurrent()
                let samplesDec = try decodeExtAudioFile16kMono(url)
                let decOnlyS = CFAbsoluteTimeGetCurrent() - tDec0

                let t0 = CFAbsoluteTimeGetCurrent()
                let samples = try decodeExtAudioFile16kMono(url)
                let durS = Double(samples.count) / Double(SR)

                var segs = [(Int, Int)]()
                var st = 0
                samples.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    while st < samples.count {
                        let rem = samples.count - st
                        if rem <= MAXN {
                            segs.append((st, rem))
                            break
                        }
                        var bestOff = 6 * SR
                        var minEnergy = Float.greatestFiniteMagnitude
                        var off = 6 * SR
                        while off + 3200 <= MAXN {
                            var dot: Float = 0
                            vDSP_dotpr(base + st + off, 1, base + st + off, 1, &dot, 3200)
                            if dot < minEnergy { minEnergy = dot; bestOff = off }
                            off += 160
                        }
                        let cut = bestOff + 1600
                        var segEnergy: Float = 0
                        vDSP_dotpr(base + st, 1, base + st, 1, &segEnergy, vDSP_Length(cut))
                        if segEnergy / Float(cut) > 4e-6 {
                            segs.append((st, cut))
                        }
                        st += cut
                    }
                }
                let nSeg = segs.count
                let featBuf = UnsafeMutablePointer<Float>.allocate(capacity: RING * T * D)
                let frameCntBuf = UnsafeMutablePointer<Int>.allocate(capacity: RING)
                defer {
                    featBuf.deallocate()
                    frameCntBuf.deallocate()
                }
                let slotFree = (0 ..< RING).map { _ in DispatchSemaphore(value: 1) }
                let slotReady = (0 ..< RING).map { _ in DispatchSemaphore(value: 0) }

                DispatchQueue.global(qos: .userInitiated).async {
                    autoreleasepool {
                        let worker = SenseVoiceFrontend.Worker(tables: tables)
                        for sIdx in 0 ..< nSeg {
                            let slot = sIdx % RING
                            slotFree[slot].wait()
                            let (sSt, sLn) = segs[sIdx]
                            samples.withUnsafeBufferPointer { fullBuf in
                                let sliceBuf = UnsafeBufferPointer(start: fullBuf.baseAddress! + sSt, count: sLn)
                                frameCntBuf[slot] = worker.compute(samples: sliceBuf, into: featBuf + slot * T * D)
                            }
                            slotReady[slot].signal()
                        }
                    }
                }

                let xArr = try MLMultiArray(shape: [1, NSNumber(value: T), NSNumber(value: D)], dataType: .float32)
                var chars = 0
                for sIdx in 0 ..< nSeg {
                    let slot = sIdx % RING
                    slotReady[slot].wait()
                    let nFrames = frameCntBuf[slot]
                    copyPtrToMultiArray(featBuf + slot * T * D, into: xArr)
                    slotFree[slot].signal()
                    try autoreleasepool {
                        let prov = try MLDictionaryFeatureProvider(dictionary: ["x": MLFeatureValue(multiArray: xArr)])
                        let out = try model.prediction(from: prov)
                        let logits = out.featureValue(for: "logits")!.multiArrayValue!
                        let allIds = argmaxLogits(logits, frames: 4 + nFrames)
                        let txt = decodeTokens(Array(allIds[4 ..< (4 + nFrames)]), frames: nFrames, tokens: tokens)
                        chars += txt.count
                    }
                }
                let totalS = CFAbsoluteTimeGetCurrent() - t0
                let res: [String: Any] = [
                    "fmt": label,
                    "file": fname,
                    "ok": true,
                    "samples": samplesDec.count,
                    "audio_s": round(durS * 10) / 10,
                    "decode_s": round(decOnlyS * 1000) / 1000,
                    "total_s": round(totalS * 100) / 100,
                    "chars": chars
                ]
                let jsData = try JSONSerialization.data(withJSONObject: res, options: [.sortedKeys])
                print("FMT_RESULT " + String(data: jsData, encoding: .utf8)!)
            } catch {
                let res: [String: Any] = [
                    "fmt": label,
                    "file": fname,
                    "ok": false,
                    "error": "\(error)"
                ]
                let jsData = try JSONSerialization.data(withJSONObject: res, options: [.sortedKeys])
                print("FMT_RESULT " + String(data: jsData, encoding: .utf8)!)
            }
        }
    }
}

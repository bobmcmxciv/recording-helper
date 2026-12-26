import Foundation
import Accelerate

/// Shared production and benchmark frontend. One worker per serialized ASR session.
enum SenseVoiceFrontend {
    final class Tables: @unchecked Sendable {
        let means: [Float]      // [560]
        let scales: [Float]     // [560]
        let WT: [Float]         // [256 * 80]
        let win: [Float]        // [400]

        init(tablesURL: URL) throws {
            let data = try Data(contentsOf: tablesURL)
            guard data.count == (560 + 560 + 256 * 80 + 400) * 4 else { throw AnalysisError.message("SenseVoice 前处理表大小不兼容") }
            var offset = 0
            func readFloats(_ count: Int) -> [Float] {
                let sub = data.subdata(in: offset ..< offset + count * 4)
                offset += count * 4
                return stride(from: 0, to: sub.count, by: 4).map { i in
                    Float(bitPattern: sub.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self)) })
                }
            }
            self.means = readFloats(560)
            self.scales = readFloats(560)
            self.WT = readFloats(256 * 80)
            self.win = readFloats(400)
            guard (means + scales + WT + win).allSatisfy(\.isFinite) else { throw AnalysisError.message("SenseVoice 前处理表包含无效数值") }
        }
    }

    final class Worker: @unchecked Sendable {
        let tables: Tables
        let fftSetup: FFTSetup
        var powerSpec = [Float](repeating: 0, count: 1005 * 256)
        var fb = [Float](repeating: 0, count: 1005 * 80)
        var frame = [Float](repeating: 0, count: 400)
        var pre = [Float](repeating: 0, count: 512)
        var realp = [Float](repeating: 0, count: 256)
        var imagp = [Float](repeating: 0, count: 256)

        init(tables: Tables) {
            self.tables = tables
            self.fftSetup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
        }

        deinit {
            vDSP_destroy_fftsetup(fftSetup)
        }

        func compute(samples: UnsafeBufferPointer<Float>, into dstOut: UnsafeMutablePointer<Float>) -> Int {
            precondition(samples.count <= 160560)
            let len = samples.count
            let n = 1 + (len - 400) / 160
            if n <= 0 {
                memset(dstOut, 0, SenseVoiceAsyncQueue.inputFrames * SenseVoiceAsyncQueue.featureDim * 4)
                return 0
            }
            let basePtr = samples.baseAddress!
            var scale32k: Float = 32768.0
            var neg097: Float = -0.97
            var quarter: Float = 0.25

            tables.win.withUnsafeBufferPointer { winBuf in
                let winPtr = winBuf.baseAddress!
                frame.withUnsafeMutableBufferPointer { frBuf in
                    let frPtr = frBuf.baseAddress!
                    pre.withUnsafeMutableBufferPointer { preBuf in
                        let prePtr = preBuf.baseAddress!
                        realp.withUnsafeMutableBufferPointer { rBuf in
                            imagp.withUnsafeMutableBufferPointer { iBuf in
                                powerSpec.withUnsafeMutableBufferPointer { psBuf in
                                    let psPtr = psBuf.baseAddress!
                                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                                    for i in 0 ..< n {
                                        let src = basePtr + i * 160
                                        vDSP_vsmul(src, 1, &scale32k, frPtr, 1, 400)
                                        var mean: Float = 0
                                        vDSP_meanv(frPtr, 1, &mean, 400)
                                        var negMean = -mean
                                        vDSP_vsadd(frPtr, 1, &negMean, frPtr, 1, 400)

                                        prePtr[0] = (frPtr[0] - 0.97 * frPtr[0]) * winPtr[0]
                                        vDSP_vsma(frPtr, 1, &neg097, frPtr + 1, 1, prePtr + 1, 1, 399)
                                        vDSP_vmul(prePtr + 1, 1, winPtr + 1, 1, prePtr + 1, 1, 399)
                                        memset(prePtr + 400, 0, 112 * 4)

                                        prePtr.withMemoryRebound(to: DSPComplex.self, capacity: 256) { cPtr in
                                            vDSP_ctoz(cPtr, 2, &split, 1, 256)
                                        }
                                        vDSP_fft_zrip(fftSetup, &split, 1, 9, FFTDirection(kFFTDirection_Forward))
                                        iBuf.baseAddress![0] = 0
                                        let pRow = psPtr + i * 256
                                        vDSP_zvmags(&split, 1, pRow, 1, 256)
                                        vDSP_vsmul(pRow, 1, &quarter, pRow, 1, 256)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let totalFb = n * 80
            powerSpec.withUnsafeBufferPointer { psBuf in
                tables.WT.withUnsafeBufferPointer { wtBuf in
                    fb.withUnsafeMutableBufferPointer { fbBuf in
                        let fbPtr = fbBuf.baseAddress!
                        vDSP_mmul(psBuf.baseAddress!, 1, wtBuf.baseAddress!, 1, fbPtr, 1, vDSP_Length(n), 80, 256)
                        var eps: Float = Float.ulpOfOne
                        var hi: Float = Float.greatestFiniteMagnitude
                        vDSP_vclip(fbPtr, 1, &eps, &hi, fbPtr, 1, vDSP_Length(totalFb))
                        var cnt = Int32(totalFb)
                        vvlogf(fbPtr, fbPtr, &cnt)
                    }
                }
            }

            let tLfr = min((n + 5) / 6, SenseVoiceAsyncQueue.inputFrames)
            fb.withUnsafeBufferPointer { fbBuf in
                let fbPtr = fbBuf.baseAddress!
                tables.means.withUnsafeBufferPointer { mBuf in
                    tables.scales.withUnsafeBufferPointer { sBuf in
                        let mPtr = mBuf.baseAddress!
                        let sPtr = sBuf.baseAddress!
                        for t in 0 ..< tLfr {
                            let rowPtr = dstOut + t * 560
                            for m in 0 ..< 7 {
                                let srcFrame = min(max(t * 6 + m - 3, 0), n - 1)
                                memcpy(rowPtr + m * 80, fbPtr + srcFrame * 80, 80 * 4)
                            }
                            vDSP_vadd(rowPtr, 1, mPtr, 1, rowPtr, 1, 560)
                            vDSP_vmul(rowPtr, 1, sPtr, 1, rowPtr, 1, 560)
                        }
                    }
                }
            }
            if tLfr < SenseVoiceAsyncQueue.inputFrames {
                memset(dstOut + tLfr * 560, 0, (SenseVoiceAsyncQueue.inputFrames - tLfr) * 560 * 4)
            }
            return tLfr
        }
    }
}

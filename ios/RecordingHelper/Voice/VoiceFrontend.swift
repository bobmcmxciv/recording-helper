import Foundation
import Accelerate

/// Fixed CAM++ input contract: 16 kHz mono [-1,1], 1.5s -> [148,80] Kaldi Povey log-mel CMN.
/// A serial engine owns this mutable FFT scratch; it is never shared between concurrent predictions.
final class VoiceFrontend {
    static let samples = 24_000
    static let hop = 12_000
    static let frames = 148
    static let bins = 80
    private let fft: FFTSetupD
    private let window: [Double]
    private let filters: [(start: Int, weights: [Double])]
    private var real = [Double](repeating: 0, count: 256)
    private var imag = [Double](repeating: 0, count: 256)
    private var power = [Double](repeating: 0, count: 256)
    private var means = [Double](repeating: 0, count: 80)

    init() throws {
        guard let fft = vDSP_create_fftsetupD(9, FFTRadix(kFFTRadix2)) else { throw VoiceprintError.model("无法创建声纹 FFT") }
        self.fft = fft
        window = (0..<400).map { pow(0.5 - 0.5 * cos(2 * .pi * Double($0) / 399), 0.85) }
        func mel(_ hz: Double) -> Double { 1127 * log(1 + hz / 700) }
        let lo = mel(20), step = (mel(8000) - lo) / 81
        filters = (0..<80).map { m in
            let left = lo + Double(m) * step, center = left + step, right = center + step
            let values = (0..<256).map { bin -> Double in
                let hz = mel(Double(bin) * 16000 / 512)
                return max(0, min((hz-left) / step, (right-hz) / step))
            }
            let start = values.firstIndex(where: { $0 > 0 }) ?? 0
            let end = (values.lastIndex(where: { $0 > 0 }) ?? start) + 1
            return (start, Array(values[start..<end]))
        }
    }

    deinit { vDSP_destroy_fftsetupD(fft) }

    /// Reject silence and heavily clipped windows; energy is a quality gate, not a speech classifier.
    static func audible(_ pcm: [Float], offset: Int) -> Bool {
        guard offset >= 0, offset + samples <= pcm.count else { return false }
        var audibleFrames = 0, clipped = 0
        for frame in 0..<150 {
            var energy = 0.0
            for i in (offset + frame * 160)..<(offset + (frame + 1) * 160) {
                guard pcm[i].isFinite else { return false }
                let sample = Double(pcm[i]) * 32768
                energy += sample * sample
                if abs(sample) > 32000 { clipped += 1 }
            }
            if energy >= 200 * 200 * 160 { audibleFrames += 1 }
        }
        return audibleFrames >= 100 && clipped <= samples / 20
    }

    func features(_ pcm: [Float], offset: Int, into output: inout [Float]) throws {
        guard offset >= 0, offset + Self.samples <= pcm.count, output.count == Self.frames * Self.bins else { throw VoiceprintError.invalidVector }
        for m in 0..<80 { means[m] = 0 }
        for frame in 0..<148 {
            let start = offset + frame * 160
            var mean = 0.0
            for i in start..<(start + 400) { mean += Double(pcm[i]) * 32768 }
            mean /= 400
            var previous = Double(pcm[start]) * 32768 - mean
            for i in 0..<400 {
                let sample = Double(pcm[start+i]) * 32768 - mean
                let value = (sample - 0.97 * previous) * window[i]
                previous = sample
                if i & 1 == 0 { real[i/2] = value } else { imag[i/2] = value }
            }
            for i in 200..<256 { real[i] = 0; imag[i] = 0 }
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPDoubleSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    vDSP_fft_zripD(fft, &split, 1, 9, FFTDirection(FFT_FORWARD))
                }
            }
            // vDSP's real FFT is 2x the conventional DFT. imag[0] is Nyquist, not DC's imaginary part.
            power[0] = real[0] * real[0] * 0.25
            for bin in 1..<256 { power[bin] = (real[bin] * real[bin] + imag[bin] * imag[bin]) * 0.25 }
            for m in 0..<80 {
                let filter = filters[m]
                var sum = 0.0
                for i in filter.weights.indices { sum += power[filter.start+i] * filter.weights[i] }
                let value = Float(log(max(sum, Double(Float.ulpOfOne))))
                output[frame * 80 + m] = value
                means[m] += Double(value)
            }
        }
        for frame in 0..<148 {
            for m in 0..<80 { output[frame * 80 + m] -= Float(means[m] / 148) }
        }
    }
}

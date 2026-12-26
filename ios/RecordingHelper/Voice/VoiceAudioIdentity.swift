import Foundation
import CryptoKit

/// Hash canonical 16 kHz mono PCM, not filenames or container metadata. Mirrors Android evidence identity.
struct VoiceAudioIdentity {
    private var digest = SHA256()
    private var quantized = [Int16](repeating: 0, count: 24000)

    mutating func append(_ pcm: [Float]) throws {
        precondition(pcm.count <= quantized.count)
        for i in pcm.indices {
            guard pcm[i].isFinite else { throw VoiceprintError.audio("音频包含无效采样，不能作为声纹依据") }
            quantized[i] = Int16(min(32767, max(-32768, pcm[i] * 32768))).littleEndian
        }
        quantized.withUnsafeBytes { raw in
            digest.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[0..<(pcm.count * 2)]))
        }
    }
    mutating func finish() -> String { digest.finalize().map { String(format: "%02x", $0) }.joined() }

    static func fingerprint(_ url: URL) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let reader = try PCMReader(url: url)
        guard reader.duration >= 8, reader.duration <= 7200 else { throw VoiceprintError.audio("录音时间范围已改变，请重新分析") }
        var hash = VoiceAudioIdentity()
        while true {
            let pcm = try reader.read(maxSamples: 24000)
            if pcm.isEmpty { break }
            try hash.append(pcm)
        }
        return hash.finish()
    }
}

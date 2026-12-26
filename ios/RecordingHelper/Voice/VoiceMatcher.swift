import Foundation

struct VoiceProfile: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let modelID: String
    let createdAt: Date
    let embedding: [Float]
    var isSelf: Bool?
}

enum VoiceprintError: LocalizedError {
    case invalidVector, insufficientSpeech, mixedSpeech, invalidName, duplicateName, invalidModel, corruptLibrary
    case audio(String), model(String)

    var errorDescription: String? {
        switch self {
        case .invalidVector: "声纹向量无效，请重新选择清晰语音"
        case .insufficientSpeech: "有效语音不足，请选择 8–45 秒清晰、连续的单人语音"
        case .mixedSpeech: "片段内声音不一致，可能包含多人或噪声；请缩小到同一人说话的片段"
        case .invalidName: "请输入 1–40 字的声纹名称"
        case .duplicateName: "该名称已存在，请使用其他名称或先删除旧声纹"
        case .invalidModel: "声纹模型标识无效"
        case .corruptLibrary: "声纹库读取失败；为保护已有数据，已禁止写入，请保留文件并联系维护人员"
        case .audio(let message), .model(let message): message
        }
    }
}

/// Cosine similarity is not a probability or proof of identity. Never used for authentication.
enum VoiceMatcher {
    static let dimension = 192
    static let threshold = 0.70
    static let requiredMargin = 0.10

    enum Reason: String { case matched, unknown, ambiguous, emptyLibrary, incompatibleModel, invalidVector }
    struct Match {
        let profile: VoiceProfile?
        let score: Double
        let margin: Double
        let reason: Reason
    }

    static func valid(_ vector: [Float]) -> Bool {
        vector.count == dimension && vector.allSatisfy(\.isFinite) && vector.contains { abs($0) > 1e-6 }
    }

    static func normalized(_ vector: [Float]) throws -> [Float] {
        guard valid(vector) else { throw VoiceprintError.invalidVector }
        let length = sqrt(vector.reduce(0.0) { $0 + Double($1) * Double($1) })
        return vector.map { Float(Double($0) / length) }
    }

    static func score(_ a: [Float], _ b: [Float]) -> Double {
        guard valid(a), valid(b) else { return -1 }
        var dot = 0.0, aa = 0.0, bb = 0.0
        for i in 0..<dimension {
            let x = Double(a[i]), y = Double(b[i])
            dot += x * y; aa += x * x; bb += y * y
        }
        return min(1, max(-1, dot / sqrt(aa * bb)))
    }

    static func center(_ vectors: [[Float]]) throws -> [Float] {
        guard !vectors.isEmpty else { throw VoiceprintError.invalidVector }
        var sum = [Float](repeating: 0, count: dimension)
        for vector in vectors {
            let unit = try normalized(vector)
            for i in 0..<dimension { sum[i] += unit[i] }
        }
        return try normalized(sum)
    }

    static func coherent(_ vectors: [[Float]]) -> Bool {
        guard vectors.count >= 6, let centroid = try? center(vectors) else { return false }
        return vectors.filter { score($0, centroid) >= 0.75 }.count >= Int(ceil(Double(vectors.count) * 0.85))
    }

    static func match(vector: [Float], profiles: [VoiceProfile], modelID: String) -> Match {
        guard valid(vector) else { return Match(profile: nil, score: -1, margin: 0, reason: .invalidVector) }
        guard !profiles.isEmpty else { return Match(profile: nil, score: -1, margin: 0, reason: .emptyLibrary) }
        var best: VoiceProfile?, first = -Double.infinity, second = -Double.infinity
        for profile in profiles where profile.modelID == modelID && valid(profile.embedding) {
            let value = score(vector, profile.embedding)
            if value > first { second = first; first = value; best = profile }
            else if value > second { second = value }
        }
        guard let best else { return Match(profile: nil, score: -1, margin: 0, reason: .incompatibleModel) }
        let margin = first - (second.isFinite ? second : -1)
        guard first >= threshold else { return Match(profile: nil, score: first, margin: margin, reason: .unknown) }
        guard margin >= requiredMargin else { return Match(profile: nil, score: first, margin: margin, reason: .ambiguous) }
        return Match(profile: best, score: first, margin: margin, reason: .matched)
    }
}

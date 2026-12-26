import Foundation

/// Port of Android VoiceRelations. Evidence only: not overlap detection or proof of identity.
enum VoiceRelations {
    struct Window: Sendable { let start: Int; let vector: [Float] }
    struct Evidence: Sendable {
        let sourceID: String
        let selfScore: Double
        let otherSeconds: Double
        let vector: [Float]
        let samples: [[Float]]
        let previewStart: Double
        let previewSeconds: Double
    }
    struct Report: Sendable { let evidence: Evidence?; let reason: String }
    struct Candidate: Identifiable, Sendable {
        let calls: [Evidence]
        let vector: [Float]
        let ambiguous: Bool
        let ready: Bool
        var id: String { calls.map(\.sourceID).joined(separator: ":") }
        var samples: [[Float]] { calls.flatMap(\.samples) }
    }

    static func analyze(sourceID: String, windows: [Window], anchor: VoiceProfile, profiles: [VoiceProfile]) throws -> Report {
        guard VoiceMatcher.valid(anchor.embedding) else { throw VoiceprintError.invalidVector }
        var seen = Set<Int>()
        let clean = windows.filter { $0.start >= 0 && VoiceMatcher.valid($0.vector) && seen.insert($0.start).inserted }.sorted { $0.start < $1.start }
        guard clean.count >= 14 else { return Report(evidence: nil, reason: "有效声音太少，需要两位说话人各有约 6 秒清晰语音") }
        var micro: [[Window]] = []
        var centers: [[Float]] = []
        var sums: [[Float]] = []
        for window in clean {
            try Task.checkCancellation()
            let unit = try VoiceMatcher.normalized(window.vector)
            let best = centers.indices.max { VoiceMatcher.score(window.vector, centers[$0]) < VoiceMatcher.score(window.vector, centers[$1]) }
            if let best, VoiceMatcher.score(window.vector, centers[best]) >= 0.78 {
                micro[best].append(window)
                for i in 0..<VoiceMatcher.dimension { sums[best][i] += unit[i] }
                centers[best] = try VoiceMatcher.normalized(sums[best])
            } else if micro.count < 48 {
                micro.append([window]); centers.append(unit); sums.append(unit)
            }
        }
        let groups = completeGroups(centers, threshold: 0.72).map { indices in indices.flatMap { micro[$0] } }
        let stable = groups.indices.filter { groups[$0].count >= 6 && seconds(groups[$0]) >= 6 && VoiceMatcher.coherent(groups[$0].map(\.vector)) }
        guard stable.count == 2 else { return Report(evidence: nil, reason: "未得到两个稳定声音组；可能单人、多人、噪声或说话太短，不强行建档") }
        guard !groups.indices.contains(where: { !stable.contains($0) && groups[$0].count >= 3 && seconds(groups[$0]) >= 3 }) else {
            return Report(evidence: nil, reason: "存在第三个持续声音组，不把其声音并入对方")
        }
        guard Double(stable.reduce(0) { $0 + groups[$1].count }) / Double(clean.count) >= 0.85 else {
            return Report(evidence: nil, reason: "未归属声音过多，可能混入第三人或重叠说话")
        }
        let vectors = try stable.map { try VoiceMatcher.center(groups[$0].map(\.vector)) }
        let scores = vectors.map { VoiceMatcher.score($0, anchor.embedding) }
        let me = scores[0] >= scores[1] ? 0 : 1
        let other = 1 - me
        let match = VoiceMatcher.match(vector: vectors[me], profiles: profiles, modelID: anchor.modelID)
        guard scores[me] >= 0.72, scores[me] - scores[other] >= 0.15, match.profile?.id == anchor.id else {
            return Report(evidence: nil, reason: "未可靠找到本人声音；电话音质可能不同，请使用本人清晰通话片段重新录入")
        }
        guard scores[other] <= 0.55, VoiceMatcher.score(vectors[me], vectors[other]) <= 0.55 else {
            return Report(evidence: nil, reason: "两个声音过于相似，保留未知，不强行区分")
        }
        let others = groups[stable[other]].sorted { $0.start < $1.start }
        let preview = longestRun(others)
        guard preview.duration >= 3 else { return Report(evidence: nil, reason: "缺少至少 3 秒连续片段，无法提供试听依据") }
        let all = others.map(\.vector)
        let samples = all.count <= 12 ? all : (0..<12).map { all[$0 * (all.count - 1) / 11] }
        guard VoiceMatcher.coherent(samples) else { return Report(evidence: nil, reason: "代表样本不一致，请换更清晰的通话") }
        return Report(evidence: Evidence(sourceID: sourceID, selfScore: scores[me], otherSeconds: seconds(others), vector: try VoiceMatcher.center(samples), samples: samples,
                                         previewStart: preview.start, previewSeconds: min(6, preview.duration)), reason: "检测到疑似本人和另一声音，等待跨录音佐证与试听确认")
    }

    static func candidates(_ evidence: [Evidence]) throws -> [Candidate] {
        var seen = Set<String>()
        let unique = evidence.filter { seen.insert($0.sourceID).inserted }.sorted { $0.sourceID < $1.sourceID }
        let groups = completeGroups(unique.map(\.vector), threshold: 0.78).map { indices in indices.map { unique[$0] } }
        let centers = try groups.map { try VoiceMatcher.center($0.map(\.vector)) }
        return groups.indices.map { index in
            let calls = groups[index]
            let ambiguous = centers.indices.contains { $0 != index && VoiceMatcher.score(centers[index], centers[$0]) >= 0.68 }
            let ready = calls.count >= 2 && !ambiguous && calls.reduce(0.0, { $0 + $1.otherSeconds }) >= 12 && VoiceMatcher.coherent(calls.flatMap(\.samples))
            return Candidate(calls: calls, vector: centers[index], ambiguous: ambiguous, ready: ready)
        }.sorted { $0.calls.count == $1.calls.count ? $0.id < $1.id : $0.calls.count > $1.calls.count }
    }

    static func completeGroups(_ vectors: [[Float]], threshold: Double) -> [[Int]] {
        let scores = vectors.indices.map { i in vectors.indices.map { VoiceMatcher.score(vectors[i], vectors[$0]) } }
        var groups = vectors.indices.map { [$0] }
        while true {
            var best = threshold
            var pair: (Int, Int)?
            for i in groups.indices {
                for j in groups.indices where j > i {
                    var minimum = 1.0
                    for a in groups[i] { for b in groups[j] { minimum = min(minimum, scores[a][b]) } }
                    if minimum >= best { best = minimum; pair = (i, j) }
                }
            }
            guard let (a, b) = pair else { break }
            groups[a].append(contentsOf: groups[b]); groups.remove(at: b)
        }
        return groups
    }

    static func seconds(_ windows: [Window]) -> Double {
        var end = -1
        var total = 0
        for window in windows.sorted(by: { $0.start < $1.start }) {
            total += max(0, window.start + 24000 - max(window.start, end))
            end = max(end, window.start + 24000)
        }
        return Double(total) / 16000
    }
    static func longestRun(_ windows: [Window]) -> (start: Double, duration: Double) {
        var start = -1, end = -1, bestStart = 0, bestLength = 0
        for window in windows.sorted(by: { $0.start < $1.start }) {
            if start < 0 || window.start > end { start = window.start }
            end = window.start + 24000
            if end - start > bestLength { bestStart = start; bestLength = end - start }
        }
        return (Double(bestStart) / 16000, Double(bestLength) / 16000)
    }
}

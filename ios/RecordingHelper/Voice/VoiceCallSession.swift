import Foundation
import Combine

struct VoiceCallSource: Identifiable, Sendable {
    let id: String
    let title: String
    let url: URL
}

private actor VoiceCallAnalyzer {
    let engine: VoiceprintEngine
    init() throws { engine = try VoiceprintEngine() }
    struct Result: Sendable {
        let candidates: [VoiceRelations.Candidate]
        let reports: [String]
        let sources: [String: VoiceCallSource]
        let modelID: String
    }
    func analyze(_ sources: [VoiceCallSource], anchor: VoiceProfile, profiles: [VoiceProfile],
                 progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        let modelID = await engine.modelID
        guard anchor.modelID == modelID else { throw VoiceprintError.model("本人声纹来自其他模型，请重新录入") }
        var evidence: [VoiceRelations.Evidence] = []
        var reports: [String] = []
        var unique: [String: VoiceCallSource] = [:]
        for (index, source) in sources.enumerated() {
            try Task.checkCancellation()
            let access = source.url.startAccessingSecurityScopedResource()
            defer { if access { source.url.stopAccessingSecurityScopedResource() } }
            // The first decode avoids duplicate inference; the scan digest also detects input changes during analysis.
            let hash = try VoiceAudioIdentity.fingerprint(source.url)
            guard unique[hash] == nil else { reports.append("\(source.title)：同一音频已选过，不重复计算证据"); continue }
            unique[hash] = source
            let scan = try await engine.scan(url: source.url) { value in progress((Double(index) + value) / Double(sources.count)) }
            guard scan.fingerprint == hash else { throw VoiceprintError.audio("录音在分析期间发生变化，请重新选择") }
            let report = try VoiceRelations.analyze(sourceID: hash, windows: scan.windows, anchor: anchor, profiles: profiles)
            reports.append("\(source.title)：\(report.reason)")
            if let value = report.evidence { evidence.append(value) }
        }
        return Result(candidates: try VoiceRelations.candidates(evidence), reports: reports, sources: unique, modelID: modelID)
    }
}

@MainActor
final class VoiceCallSession: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var progress = 0.0
    @Published private(set) var notice = "请选择 2–8 段由本人参与、已获同意用于声纹分析的通话。"
    @Published private(set) var candidates: [VoiceRelations.Candidate] = []
    @Published private(set) var reports: [String] = []
    private(set) var sources: [String: VoiceCallSource] = [:]
    private var profiles: [VoiceProfile] = []
    private var modelID = ""
    private var work: Task<Void, Never>?

    func analyze(_ selected: [VoiceCallSource], library: VoiceLibrary) {
        guard !busy else { return }
        guard DeviceWork.canAnalyzeVoice else { notice = "请先结束录音、模型安装或转写整理"; return }
        guard library.loadError == nil, let anchor = library.profiles.first(where: { $0.isSelf == true }) else { notice = library.loadError ?? "请先录入明确标记为本人的声纹"; return }
        guard (2...8).contains(selected.count) else { notice = "请选择 2–8 段通话"; return }
        DeviceWork.voice = true; busy = true; progress = 0
        let snapshot = library.profiles
        notice = "正在本机寻找声音组，不会自动写入声纹库…"
        work = Task {
            defer { DeviceWork.voice = false; busy = false; work = nil }
            do {
                let analyzer = try await Task.detached { try VoiceCallAnalyzer() }.value
                let result = try await analyzer.analyze(selected, anchor: anchor, profiles: snapshot) { [weak self] value in
                    Task { @MainActor [weak self] in self?.progress = value }
                }
                try Task.checkCancellation()
                guard snapshot == library.profiles else { throw VoiceprintError.audio("声纹库已改变，请重新分析") }
                candidates = result.candidates; reports = result.reports; sources = result.sources
                profiles = snapshot; modelID = result.modelID
                notice = "分析完成：\(candidates.count) 个候选；\(candidates.filter(\.ready).count) 个有跨录音依据。请试听确认。"
            } catch is CancellationError { notice = "已取消，本次结果未保存；已有声纹与上次候选保留" }
            catch { notice = error.localizedDescription }
        }
    }
    func match(_ candidate: VoiceRelations.Candidate, library: VoiceLibrary) -> VoiceMatcher.Match {
        VoiceMatcher.match(vector: candidate.vector, profiles: library.profiles, modelID: modelID)
    }
    func save(_ candidate: VoiceRelations.Candidate, name: String, heardSources: Set<String>, consent: Bool, library: VoiceLibrary) async throws {
        guard !busy, profiles == library.profiles, candidates.contains(where: { $0.id == candidate.id }), candidate.ready,
              heardSources.intersection(Set(candidate.calls.map(\.sourceID))).count >= 2, consent else {
            throw VoiceprintError.audio("请重新核对：需两段不同录音的试听、同一人确认与授权；声纹库变化后必须重新分析")
        }
        guard match(candidate, library: library).profile == nil else { throw VoiceprintError.audio("已有疑似对应声纹，不重复建档") }
        guard DeviceWork.canAnalyzeVoice else { throw VoiceprintError.audio("请先结束其他处理任务") }
        let inputs = try candidate.calls.map { call -> (String, URL) in
            guard let source = sources[call.sourceID] else { throw VoiceprintError.audio("试听来源已失效，请重新分析") }
            return (call.sourceID, source.url)
        }
        busy = true; DeviceWork.voice = true
        defer { busy = false; DeviceWork.voice = false }
        notice = "正在核对录音是否改变；完成前不保存声纹…"
        let verification = Task.detached {
            for (expected, url) in inputs {
                try Task.checkCancellation()
                guard try VoiceAudioIdentity.fingerprint(url) == expected else { throw VoiceprintError.audio("录音内容已改变，请重新分析和试听；未保存声纹") }
            }
        }
        try await withTaskCancellationHandler { try await verification.value } onCancel: { verification.cancel() }
        try Task.checkCancellation()
        guard profiles == library.profiles else { throw VoiceprintError.audio("声纹库已改变，请重新分析") }
        _ = try library.enroll(name: name, modelID: modelID, vectors: candidate.samples)
        candidates = []; sources = [:]; profiles = []
        notice = "已保存所确认的声纹；历史转写和人物标签未改写。其他候选请重新分析。"
    }
    func selectionChanged() {
        guard !busy else { return }
        candidates = []; reports = []; sources = [:]; profiles = []
        notice = "选择已改变，请确认授权后重新分析。"
    }
    func cancel() { work?.cancel() }
}

import SwiftUI
import UniformTypeIdentifiers

struct VoiceCallsView: View {
    @ObservedObject var library: VoiceLibrary
    @EnvironmentObject private var store: Store
    @Environment(Processor.self) private var processor
    @StateObject private var session = VoiceCallSession()
    @StateObject private var preview = VoicePreview()
    @State private var selected = Set<String>()
    @State private var imported: [VoiceCallSource] = []
    @State private var available: [VoiceCallSource] = []
    @State private var files = false
    @State private var consent = false
    @State private var heard = Set<String>()
    @State private var names: [String: String] = [:]
    @State private var confirmed = Set<String>()
    @State private var error = ""
    @State private var saving: Task<Void, Never>?

    private var recordings: [VoiceCallSource] { available + imported }

    private func refreshAvailable() {
        available = store.recordings.compactMap { recording in
            guard let file = store.local(recording.id)?.audioFile, FileManager.default.fileExists(atPath: AudioFiles.url(file).path) else { return nil }
            return VoiceCallSource(id: recording.id, title: recording.title, url: AudioFiles.url(file))
        }
    }
    var body: some View {
        Form {
            Section("选择通话，不用填写秒数") {
                if processor.running { Button("停止当前处理，为声纹分析让出资源") { processor.stop() } }
                ForEach(recordings) { source in
                    Toggle(source.title, isOn: Binding(get: { selected.contains(source.id) }, set: { value in
                        if value { selected.insert(source.id) } else { selected.remove(source.id) }
                        consent = false
                    })).accessibilityIdentifier("voice.call.\(source.id)")
                }
                Button("从文件多选音频") { files = true }.accessibilityIdentifier("voice.calls.import")
                Toggle("所选通话由我参与，已获其他说话人同意进行声纹分析", isOn: $consent)
                Button("自动分析所选通话（\(selected.count)）") {
                    preview.stop(); heard = []; confirmed = []; error = ""
                    session.analyze(recordings.filter { selected.contains($0.id) }, library: library)
                }.accessibilityIdentifier("voice.calls.analyze")
                    .disabled(!consent || !(2...8).contains(selected.count) || processor.running)
            }.disabled(session.busy)
            Section {
                if session.busy {
                    ProgressView(value: session.progress)
                    Button("取消处理") { session.cancel(); saving?.cancel() }
                }
                Text(session.notice).accessibilityIdentifier("voice.calls.result")
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                if let error = preview.error { Text(error).foregroundStyle(.red) }
            }
            ForEach(session.candidates) { candidate in
                Section("跨录音候选 · \(candidate.calls.count) 段依据") {
                    let match = session.match(candidate, library: library)
                    if let profile = match.profile {
                        Text("疑似 \(profile.name) · 相似度 \(match.score, specifier: "%.3f")，不是身份概率")
                    } else {
                        Text(candidate.ambiguous ? "候选存在歧义，不允许建档" : candidate.ready ? "证据满足候选条件，仍需人工试听确认" : "依据不足，不允许建档")
                    }
                    ForEach(candidate.calls, id: \.sourceID) { call in
                        if let source = session.sources[call.sourceID] {
                            Button {
                                preview.play(url: source.url, start: call.previewStart, duration: call.previewSeconds, evidenceID: call.sourceID)
                            } label: {
                                Label("\(source.title) · \(call.previewStart, specifier: "%.1f") 秒起\(heard.contains(call.sourceID) ? " · 已试听" : "")", systemImage: "play.circle")
                            }.disabled(session.busy)
                        }
                    }
                    if candidate.ready && match.profile == nil {
                        TextField("确认后的声纹名称", text: Binding(get: { names[candidate.id] ?? "" }, set: { names[candidate.id] = $0 }))
                        Toggle("确认不同录音里是同一位，且已获其建档同意", isOn: Binding(get: { confirmed.contains(candidate.id) }, set: { value in
                            if value { confirmed.insert(candidate.id) } else { confirmed.remove(candidate.id) }
                        }))
                        Button("确认并保存这个声纹") {
                            preview.stop()
                            saving = Task {
                                do {
                                    try await session.save(candidate, name: names[candidate.id] ?? "", heardSources: heard, consent: confirmed.contains(candidate.id), library: library)
                                } catch { self.error = error.localizedDescription }
                            }
                        }.disabled(session.busy || !confirmed.contains(candidate.id) || heard.intersection(Set(candidate.calls.map(\.sourceID))).count < 2)
                    }
                }
            }
            if !session.reports.isEmpty {
                Section("每段录音的检查结果") {
                    ForEach(Array(session.reports.enumerated()), id: \.offset) { _, report in Text(report).font(.footnote) }
                }
            }
            Section {
                Text("不会根据文件名、电话号码或文字猜身份；不强行分成两个人。电话音质、噪声和重叠讲话可能使分析拒绝确认。只处理本次选择的音频，原音和声纹不上传。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("从通话中发现声音")
        .fileImporter(isPresented: $files, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard imported.count + urls.count <= 8 else { error = "一次最多选择 8 个文件"; return }
                for url in urls where !imported.contains(where: { $0.url == url }) {
                    let source = VoiceCallSource(id: UUID().uuidString, title: url.lastPathComponent, url: url)
                    imported.append(source); selected.insert(source.id)
                }
                consent = false
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .onChange(of: selected) { _, _ in
            preview.stop(); heard = []; confirmed = []; names = [:]; consent = false
            session.selectionChanged()
        }
        .task(id: store.revision) { refreshAvailable() }
        .onChange(of: preview.completedID) { _, id in if let id { heard.insert(id) } }
        .onDisappear { session.cancel(); saving?.cancel(); preview.stop() }
    }
}

import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class VoiceprintSession: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var progress = 0.0
    @Published private(set) var modelID: String?
    @Published private(set) var notice = "正在加载本机 CAM++ 声纹模型…"
    @Published private(set) var match: VoiceMatcher.Match?
    private var engine: VoiceprintEngine?
    private var work: Task<Void, Never>?
    private var generation = UUID()

    func prepare() async {
        guard engine == nil else { return }
        do {
            let engine = try await Task.detached(priority: .userInitiated) { try VoiceprintEngine() }.value
            guard !Task.isCancelled else { return }
            self.engine = engine
            modelID = await engine.modelID
            notice = "CAM++ 已就绪 · 全程本机处理"
        } catch { notice = error.localizedDescription }
    }

    func cancel() {
        generation = UUID()
        work?.cancel(); work = nil
        if busy { notice = "已取消，未保存声纹" }
        busy = false; progress = 0; match = nil
    }

    func suspend() {
        cancel()
        engine = nil; modelID = nil
    }

    func run(url: URL, start: Double, duration: Double, enrollName: String?, library: VoiceLibrary, selfVoice: Bool = false) {
        guard !busy, let engine else { return }
        guard DeviceWork.canAnalyzeVoice else { notice = "请先结束其他录音、转写或模型安装"; return }
        cancel()
        DeviceWork.voice = true
        let id = generation
        busy = true
        notice = "正在读取片段并提取声纹…"
        work = Task {
            defer { DeviceWork.voice = false }
            do {
                let sample = try await engine.extract(url: url, start: start, duration: duration) { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == id else { return }
                        self.progress = value
                    }
                }
                try Task.checkCancellation()
                guard generation == id else { return }
                if let name = enrollName {
                    let profile = try library.enroll(name: name, modelID: sample.modelID, vectors: sample.vectors, selfVoice: selfVoice)
                    notice = "已录入「\(profile.name)」：\(sample.vectors.count) 个有效窗口。声纹仅保存在本机。"
                } else {
                    let result = VoiceMatcher.match(vector: try VoiceMatcher.center(sample.vectors), profiles: library.profiles, modelID: sample.modelID)
                    match = result
                    switch result.reason {
                    case .matched: notice = "匹配到「\(result.profile!.name)」"
                    case .unknown: notice = "未匹配：相似度未达到阈值，不确认身份"
                    case .ambiguous: notice = "无法确认：多个声纹过于相近，请选择更清晰的片段"
                    case .emptyLibrary: notice = "声纹库为空，请先录入已获授权的样本"
                    case .incompatibleModel: notice = "已有声纹来自不同模型，请重新录入；旧声纹未删除"
                    case .invalidVector: notice = "声纹无效，未进行身份匹配"
                    }
                }
            } catch is CancellationError {
                if generation == id { notice = "已取消，未保存声纹" }
            } catch {
                if generation == id { notice = error.localizedDescription }
            }
            if generation == id { busy = false; work = nil }
        }
    }
}

struct VoiceprintView: View {
    @EnvironmentObject private var store: Store
    @StateObject private var library = VoiceLibrary()
    @StateObject private var session = VoiceprintSession()
    @State private var selectedURL: URL?
    @State private var selectedTitle: String
    @State private var showFiles = false
    @State private var showRecordings = false
    @State private var start = 0.0
    @State private var duration = 10.0
    @State private var name = "我的声音"
    @State private var consent = false
    @State private var selfVoice = false
    @State private var deleteProfile: VoiceProfile?
    @State private var libraryError: String?
    private enum Field: Hashable { case start, duration, name }
    @FocusState private var focusedField: Field?

    init(initialURL: URL? = nil, initialTitle: String = "尚未选择音频") {
        _selectedURL = State(initialValue: initialURL)
        _selectedTitle = State(initialValue: initialTitle)
    }

    var body: some View {
        Form {
            Section {
                Label("CAM++ · 192 维 · 本机离线", systemImage: "waveform.badge.person.crop")
                    .accessibilityIdentifier("voice.model")
                Text("仅比较已明确录入的声音，不根据姓名、文件名或转写内容猜测身份。相似度不是身份概率，不用于认证。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let error = library.loadError { Text(error).foregroundStyle(.red) }
            }
            Section("便捷操作") {
                NavigationLink("录入或更新我的声音") { VoiceEnrollmentView(library: library) }
                    .accessibilityIdentifier("voice.openSelf")
                NavigationLink("从多段通话自动发现声音") { VoiceCallsView(library: library) }
                    .accessibilityIdentifier("voice.openCalls")
                Text("先录入本人，之后多选通话；自动找片段，试听确认后命名，不用手填秒数。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.disabled(session.busy)
            Section("高级：选择已知的单人片段") {
                Text(selectedTitle).lineLimit(2).accessibilityIdentifier("voice.source")
                Button("从本机录音选择") { showRecordings = true }
                    .accessibilityIdentifier("voice.chooseRecording")
                Button("从文件导入音频") { showFiles = true }
                    .accessibilityIdentifier("voice.chooseFile")
                HStack {
                    Text("开始时间（秒）")
                    TextField("0", value: $start, format: .number)
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("voice.start")
                        .focused($focusedField, equals: .start)
                }
                HStack {
                    Text("片段时长（秒）")
                    TextField("10", value: $duration, format: .number)
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("voice.duration")
                        .focused($focusedField, equals: .duration)
                }
                Text("请选择 8–45 秒仅由一人说话的片段。先在录音详情试听；多人交谈、静音或严重失真会被拒绝，不能据此判定整段录音只有一位说话人。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.disabled(session.busy)

            Section("2. 录入已授权的声纹") {
                TextField("声纹名称", text: $name).accessibilityIdentifier("voice.name")
                    .focused($focusedField, equals: .name)
                Toggle("确认是本人声音，或已获得说话人同意", isOn: $consent)
                    .accessibilityIdentifier("voice.consent")
                Toggle("此片段只有我本人说话，设为本人锚点", isOn: $selfVoice)
                Button("将片段录入声纹库") {
                    guard let selectedURL else { return }
                    session.run(url: selectedURL, start: start, duration: duration, enrollName: name, library: library, selfVoice: selfVoice)
                }.accessibilityIdentifier("voice.enroll")
                    .disabled(selectedURL == nil || !consent || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.modelID == nil || session.busy || library.loadError != nil)
            }.disabled(session.busy)

            Section("3. 对照片段匹配") {
                Button("匹配所选片段") {
                    guard let selectedURL else { return }
                    session.run(url: selectedURL, start: start, duration: duration, enrollName: nil, library: library)
                }.accessibilityIdentifier("voice.match")
                    .disabled(selectedURL == nil || session.modelID == nil || session.busy || library.profiles.isEmpty || library.loadError != nil)
                if session.busy {
                    ProgressView(value: session.progress)
                    Button("取消分析", role: .cancel) { session.cancel() }
                }
                Text(session.notice).accessibilityIdentifier("voice.result")
                    .textSelection(.enabled)
                if let match = session.match, match.score >= -1 {
                    Text(String(format: "余弦相似度 %.3f · 与第二候选差值 %.3f\n确认条件：相似度 ≥ 0.70 且差值 ≥ 0.10", match.score, match.margin))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error = libraryError { Text(error).foregroundStyle(.red) }
            }

            Section {
                if library.profiles.isEmpty { Text("尚未录入声纹").foregroundStyle(.secondary) }
                ForEach(library.profiles) { profile in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(profile.name)
                            Text(profile.modelID == session.modelID ? "当前模型兼容" : "不同模型，需重新录入")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) { deleteProfile = profile } label: { Image(systemName: "trash") }
                            .accessibilityLabel("删除声纹 \(profile.name)")
                            .disabled(session.busy)
                    }
                }
            } header: { Text("本机声纹库（\(library.profiles.count)）") }
            footer: { Text("声纹为敏感生物特征，仅保存在此设备的受保护目录，不上传、不参与多端同步或 JSON 备份。删除声纹不会删除原录音。更换设备需重新录入。") }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focusedField = nil }
            }
        }
        .navigationTitle("声纹匹配")
        .navigationBarTitleDisplayMode(.inline)
        .task { await session.prepare() }
        .onDisappear { session.suspend() }
        .onChange(of: selectedURL) { _, _ in consent = false; selfVoice = false }
        .onChange(of: start) { _, _ in consent = false; selfVoice = false }
        .onChange(of: duration) { _, _ in consent = false; selfVoice = false }
        .sheet(isPresented: $showRecordings) {
            NavigationStack {
                List {
                    ForEach(store.recordings.filter { r in
                        guard let file = store.local(r.id)?.audioFile else { return false }
                        return FileManager.default.fileExists(atPath: AudioFiles.url(file).path)
                    }) { recording in
                        Button(recording.title) {
                            guard let file = store.local(recording.id)?.audioFile else { return }
                            session.cancel()
                            selectedURL = AudioFiles.url(file); selectedTitle = recording.title
                            showRecordings = false
                        }.accessibilityIdentifier("voice.recording.\(recording.id)")
                    }
                }.navigationTitle("选择本机录音")
                    .toolbar { Button("取消") { showRecordings = false } }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): session.cancel(); selectedURL = url; selectedTitle = url.lastPathComponent
            case .failure(let error): libraryError = error.localizedDescription
            }
        }
        .confirmationDialog("删除此声纹？原录音不受影响。", isPresented: Binding(get: { deleteProfile != nil }, set: { if !$0 { deleteProfile = nil } }), titleVisibility: .visible) {
            Button("删除声纹", role: .destructive) {
                guard let profile = deleteProfile else { return }
                do { try library.delete(id: profile.id); session.cancel() } catch { libraryError = error.localizedDescription }
                deleteProfile = nil
            }
        }
    }
}

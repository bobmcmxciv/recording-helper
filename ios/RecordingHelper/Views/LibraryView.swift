import SwiftUI

struct LibraryView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case all = "全部"
        case ready = "已完成"
        case pending = "待处理"
        case withTodos = "含待办"
        case failed = "异常"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    @State private var query = ""
    @State private var scope: Scope = .all
    @State private var showRecorder = false
    @State private var showFiles = false
    @State private var showText = false
    @State private var showDemoDetail = false
    @State private var pendingDelete: Recording?
    @State private var confirmDelete = false

    var body: some View {
        let allRecordings = store.recordings
        let items = allRecordings.filter { r in
            let matchesQuery = query.isEmpty
                || r.title.localizedCaseInsensitiveContains(query)
                || (r.summary ?? "").localizedCaseInsensitiveContains(query)
                || (r.polished ?? "").localizedCaseInsensitiveContains(query)
                || r.text.localizedCaseInsensitiveContains(query)
            guard matchesQuery else { return false }
            let local = store.local(r.id)
            switch scope {
            case .all:
                return true
            case .ready:
                return r.status == .ready && local?.needsTranscription != true && local?.transcribeError == nil
            case .pending:
                return local?.needsTranscription == true || r.status == .pending || r.status == .analyzing
            case .withTodos:
                return !store.todos(for: r.id).isEmpty
            case .failed:
                return local?.transcribeError != nil || r.status == .error
            }
        }

        List {
            if !allRecordings.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(Scope.allCases) { item in
                                    let selected = (scope == item)
                                    Button {
                                        Haptics.selection()
                                        withAnimation(.snappy(duration: 0.22)) { scope = item }
                                    } label: {
                                        Text(item.rawValue)
                                            .font(.caption.weight(selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? .blue : .primary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7)
                                            .glassEffect(
                                                selected ? .regular.tint(.blue.opacity(0.22)).interactive() : .regular.interactive(),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                .listRowBackground(Color.clear)
            }

            ForEach(items) { r in
                NavigationLink(value: r.id) {
                    RecordingRow(recording: r)
                }
                .swipeActions(edge: .leading) {
                    Button {
                        Haptics.medium()
                        processor.rewrite(r.id, fromAudio: false, includePolish: true)
                        app.banner = "已开始一键重写「\(r.title)」"
                    } label: {
                        Label("一键重写", systemImage: "wand.and.stars")
                    }
                    .tint(.indigo)
                    if processor.isPriorityQueued(r.id) {
                        Button {
                            Haptics.selection()
                            processor.prioritize(r.id)
                            app.banner = "已置顶「\(r.title)」"
                        } label: {
                            Label("置顶", systemImage: "arrow.up.to.line")
                        }
                        .tint(.blue)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button("删除", role: .destructive) { pendingDelete = r; confirmDelete = true }
                    if processor.isPriorityQueued(r.id) || r.status == .pending {
                        Button("移出队列") {
                            Haptics.light()
                            processor.removeFromQueue(r.id)
                            app.banner = "已从队列移出「\(r.title)」"
                        }
                        .tint(.orange)
                    }
                }
                .contextMenu {
                    Button {
                        processor.rewrite(r.id, fromAudio: false, includePolish: true)
                        app.banner = "已开始一键重写「\(r.title)」"
                    } label: {
                        Label("一键重写（校对 + 纪要）", systemImage: "wand.and.stars")
                    }
                    Button {
                        processor.rewrite(r.id, fromAudio: false, includePolish: false)
                        app.banner = "已开始重写「\(r.title)」纪要与待办"
                    } label: {
                        Label("仅重写纪要与待办", systemImage: "sparkles")
                    }
                    if store.local(r.id)?.audioFile != nil {
                        Button {
                            processor.rewrite(r.id, fromAudio: true, includePolish: true)
                            app.banner = "已开始从原音重新转写并重写「\(r.title)」"
                        } label: {
                            Label("从原音重新转写并重写", systemImage: "waveform")
                        }
                    }
                    if processor.isPriorityQueued(r.id) || r.status == .pending {
                        Divider()
                        Button {
                            processor.prioritize(r.id)
                            app.banner = "已置顶优先处理"
                        } label: {
                            Label("置顶优先处理", systemImage: "arrow.up.to.line")
                        }
                        Button(role: .destructive) {
                            processor.removeFromQueue(r.id)
                            app.banner = "已移出队列"
                        } label: {
                            Label("移出队列 / 跳过", systemImage: "xmark.circle")
                        }
                    }
                }
            }
        }
        .overlay {
            if allRecordings.isEmpty {
                ContentUnavailableView(
                    "还没有录音",
                    systemImage: "waveform.badge.mic",
                    description: Text("点击右上角“+”开始录音、导入音频文件或粘贴文字。")
                )
            } else if items.isEmpty {
                if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    ContentUnavailableView("当前筛选下没有录音", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .searchable(text: $query, prompt: "搜索标题、原文、摘要")
        .navigationTitle("录音")
        .navigationDestination(for: String.self) { id in RecordingDetailView(id: id) }
        .navigationDestination(isPresented: $showDemoDetail) { RecordingDetailView(id: "rec-demo-1") }
        .onAppear {
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if let idx = args.firstIndex(of: "--ui-preview"), idx + 1 < args.count, args[idx + 1] == "detail" {
                showDemoDetail = true
            }
            #endif
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { showRecorder = true } label: { Label("开始录音", systemImage: "mic.fill") }
                    Button { showFiles = true } label: { Label("导入音频文件", systemImage: "square.and.arrow.down") }
                    Button { showText = true } label: { Label("粘贴文字内容", systemImage: "doc.on.clipboard") }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .importActions(recorder: $showRecorder, files: $showFiles, text: $showText)
        .confirmationDialog("删除这条录音？本机原音和关联待办会一起删除，删除状态会同步。", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("确认删除", role: .destructive) {
                if let pendingDelete { store.delete(pendingDelete.id) }
                pendingDelete = nil
            }
        }
    }
}

struct RecordingDetailView: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss
    @State private var player = Player()
    let id: String
    @State private var confirmDelete = false
    @State private var confirmRepolish = false
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var showRawText = false
    @State private var editingTodo: Todo?
    @State private var correctionNotice = ""

    var body: some View {
        if let r = store.recording(id), !r.isDeleted {
            let local = store.local(id)
            let todos = store.todos(for: id)
            let unreviewed = todos.filter(\.needsReview)
            let queuePos = processor.priorityPosition(id)

            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .center) {
                            Label(Dates.long(r.date), systemImage: "calendar")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let pos = queuePos {
                                Text("优先队列 #\(pos)")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.blue.opacity(0.15), in: Capsule())
                                    .foregroundStyle(.blue)
                            }
                            StatusBadge(recording: r, local: local)
                        }

                        if let e = local?.transcribeError {
                            Label(e, systemImage: "exclamationmark.octagon.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        if r.status == .error, let e = r.error, !e.isEmpty {
                            Label(e, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        if processor.currentId == id {
                            ActiveJobProgressView(id: id)
                        } else if let pos = queuePos {
                            HStack {
                                Text("已在优先队列第 \(pos) 位，等待前序任务完成…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if pos > 1 {
                                    Button("置顶") {
                                        processor.prioritize(id)
                                    }
                                    .font(.caption.weight(.semibold))
                                }
                                Button("取消排队", role: .destructive) {
                                    processor.removeFromQueue(id)
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }

                        if let file = local?.audioFile,
                           FileManager.default.fileExists(atPath: AudioFiles.url(file).path) || ProcessInfo.processInfo.arguments.contains("--ui-preview") {
                            PlayerRow(player: player)
                                .onAppear { player.load(AudioFiles.url(file)) }
                        }
                    }
                    .padding(.vertical, 4)
                }

                if let file = local?.audioFile, FileManager.default.fileExists(atPath: AudioFiles.url(file).path) {
                    Section {
                        NavigationLink {
                            VoiceprintView(initialURL: AudioFiles.url(file), initialTitle: r.title)
                        } label: {
                            Label("选择片段进行声纹匹配 / 录入", systemImage: "person.wave.2")
                        }
                        .accessibilityIdentifier("voice.fromRecording")
                    }
                }

                if !r.text.isEmpty || (r.summary?.isEmpty == false) || local?.audioFile != nil {
                    Section {
                        if processor.currentId == id {
                            ActiveLiveStreamSummary(id: id, summary: r.summary)
                        } else if let s = r.summary, !s.isEmpty {
                            Text(s)
                                .font(.body)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .padding(.vertical, 2)
                        } else {
                            Text("尚未生成摘要，可点击下方「一键重写」立即整理。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }

                        if let model = local?.analysisModel, !model.isEmpty {
                            let stats = local?.analysisStats ?? ""
                            Text(stats.isEmpty ? model : "\(model) · \(stats)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 10) {
                            if processor.currentId == id && processor.running {
                                Button(role: .destructive) {
                                    Haptics.warning()
                                    processor.removeFromQueue(id)
                                } label: {
                                    Label("取消当前重写", systemImage: "stop.circle.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.capsule)
                            } else {
                                Menu {
                                    if !r.text.isEmpty {
                                        Button {
                                            Haptics.medium()
                                            confirmRepolish = true
                                        } label: {
                                            Label("一键重写（重新校对 + 提炼纪要与待办）", systemImage: "wand.and.stars")
                                        }
                                        Button {
                                            Haptics.medium()
                                            processor.rewrite(id, fromAudio: false, includePolish: false)
                                            app.banner = "已开始重写纪要与待办"
                                        } label: {
                                            Label("仅重写纪要与待办（保留当前文稿）", systemImage: "sparkles")
                                        }
                                    }
                                    if local?.audioFile != nil {
                                        Button {
                                            Haptics.medium()
                                            processor.rewrite(id, fromAudio: true, includePolish: true)
                                            app.banner = "已开始从原音重新转写并重写"
                                        } label: {
                                            Label("从原音重新转写并重写", systemImage: "waveform")
                                        }
                                    }
                                } label: {
                                    let btnLabel = (local?.quickExtracted == true) ? "一键 AI 深度重写" : ((r.summary?.isEmpty == false) ? "一键重写" : "立即整理")
                                    Label(btnLabel, systemImage: "wand.and.stars")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.glassProminent)
                                .buttonBorderShape(.capsule)
                            }

                            Button {
                                Haptics.selection()
                                app.openLiveTrace(for: id)
                            } label: {
                                Label("查看推理过程", systemImage: "terminal")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                        }
                        .padding(.top, 4)
                    } header: {
                        Label("AI 摘要与一键重写", systemImage: "sparkles")
                    }
                }

                if !todos.isEmpty {
                    Section {
                        ForEach(todos) { t in
                            TodoRow(todo: t, showEvidence: true)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    Haptics.selection()
                                    editingTodo = t
                                }
                                .swipeActions(edge: .leading) {
                                    Button(t.done ? "未完成" : "完成") {
                                        Haptics.success()
                                        store.setDone(t.id, !t.done)
                                    }
                                    .tint(.green)
                                    Button("提醒事项") {
                                        Task {
                                            do {
                                                try await Reminders.add(t, recordingTitle: r.title)
                                                Haptics.success()
                                                app.banner = "已添加到系统提醒事项"
                                            } catch {
                                                Haptics.warning()
                                                app.banner = error.localizedDescription
                                            }
                                        }
                                    }
                                    .tint(.orange)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button("删除", role: .destructive) {
                                        Haptics.warning()
                                        store.delete(t.id)
                                    }
                                    if t.needsReview {
                                        Button("确认") {
                                            Haptics.success()
                                            store.markReviewed(t.id)
                                        }
                                        .tint(.blue)
                                    }
                                }
                        }
                        Button {
                            player.stop()
                            app.openTodos(forRecordingId: r.id)
                        } label: {
                            HStack {
                                Label("跳转到“待办”页管理这 \(todos.count) 项事项", systemImage: "checklist")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        HStack {
                            Label("关联待办（点按编辑 · 可跳待办页）", systemImage: "checklist")
                            Spacer()
                            if !unreviewed.isEmpty {
                                Button("全部确认 (\(unreviewed.count))") {
                                    Haptics.success()
                                    for item in unreviewed { store.markReviewed(item.id) }
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }
                    }
                }

                Section {
                    if !r.text.isEmpty {
                        Picker("文稿版本", selection: $showRawText) {
                            Text("原始转写").tag(true)
                            Text("AI 润色稿").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .padding(.vertical, 2)
                    }
                    if !r.text.isEmpty {
                        NavigationLink { CorrectionReviewView(id: id) } label: {
                            Label("逐处校对与原文依据", systemImage: "text.badge.checkmark")
                        }
                        .accessibilityIdentifier("corrections.review")
                    }

                    let hasPolished = (r.polished?.isEmpty == false) && (r.polished != r.text)
                    if !showRawText && !r.text.isEmpty {
                        if let polished = r.polished, !polished.isEmpty {
                            if !correctionNotice.isEmpty {
                                Text(correctionNotice).font(.caption).foregroundStyle(.orange)
                            }
                            TranscriptContentView(text: polished).equatable()
                        } else {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("尚未生成 AI 润色校对稿。润色会修正同音错字、补全标点并去除口头禅，同时保持说话人与原意不变。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        Button {
                            Haptics.medium()
                            confirmRepolish = true
                        } label: {
                            Label(hasPolished ? "一键重写润色并总结" : "✨ 一键 AI 润色并总结", systemImage: "wand.and.stars")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(processor.running && processor.currentId == id)
                        .padding(.top, 4)
                    } else if r.text.isEmpty {
                        if let draft = local?.liveDraft, !draft.isEmpty {
                            Label("实时草稿 · 尚非最终转写", systemImage: "pencil.line")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TranscriptContentView(text: draft).equatable()
                        } else {
                            Text(local?.needsTranscription == true ? "等待本机转写…" : "没有识别到文字")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        TranscriptContentView(text: r.text).equatable()
                    }
                } header: {
                    Label("文字记录", systemImage: "doc.text")
                }
            }
            .navigationTitle(r.title)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if let r = store.recording(id), (r.polished?.isEmpty ?? true) {
                    showRawText = true
                }
                updateCorrectionNotice()
            }
            .onChange(of: r.text) { _, _ in updateCorrectionNotice() }
            .onChange(of: r.polished) { _, _ in updateCorrectionNotice() }
            .onDisappear { player.stop() }
            .sheet(item: $editingTodo) { TodoEditSheet(todo: $0) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { titleDraft = r.title; editingTitle = true } label: { Label("重命名", systemImage: "pencil") }
                        if !r.text.isEmpty {
                            Button {
                                showRawText = false
                                confirmRepolish = true
                            } label: { Label("一键重写（校对 + 纪要）", systemImage: "wand.and.stars") }
                            Button { processor.rewrite(id, fromAudio: false, includePolish: false) } label: { Label("仅重写纪要与待办", systemImage: "sparkles") }
                        }
                        if local?.audioFile != nil {
                            Button { processor.rewrite(id, fromAudio: true, includePolish: true) } label: { Label("从原音重新转写并重写", systemImage: "waveform") }
                        }
                        if !r.text.isEmpty {
                            Button { app.openLiveTrace(for: id) } label: { Label("查看推理过程", systemImage: "terminal") }
                        }
                        ShareLink(item: shareText(r)) { Label("分享文字与纪要", systemImage: "square.and.arrow.up") }
                        Divider()
                        Button(role: .destructive) { confirmDelete = true } label: { Label("删除", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .alert("重命名", isPresented: $editingTitle) {
                TextField("标题", text: $titleDraft)
                Button("保存") {
                    let t = titleDraft.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty { store.update(recording: id) { $0.title = String(t.prefix(300)) } }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("删除这条录音？音频和它的待办会一起删除。", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) { store.delete(id); dismiss() }
            }
            .confirmationDialog("重新校对会替换本条录音的校对账本，包括人工采用和拒绝决定。原文保留；在线模型会增加请求与费用。", isPresented: $confirmRepolish, titleVisibility: .visible) {
                Button("一键重写（重新校对并总结）", role: .destructive) { processor.polishAndAnalyze(id) }
            }
        } else {
            ContentUnavailableView("录音已删除", systemImage: "trash")
        }
    }

    private func updateCorrectionNotice() {
        do {
            correctionNotice = try processor.correctionSnapshot(id).document == nil
                ? "旧润色稿缺少逐处记录；重新校对后才能作为已核验结果用于整理。" : ""
        } catch { correctionNotice = "校对记录无法核验：\(error.localizedDescription)" }
    }

    private func shareText(_ r: Recording) -> String {
        var parts = ["# \(r.title)", Dates.long(r.date)]
        if let s = r.summary, !s.isEmpty { parts += ["", "## 摘要", s] }
        let todos = store.todos(for: r.id)
        if !todos.isEmpty {
            parts += ["", "## 待办"] + todos.map { "- [\($0.done ? "x" : " ")] \($0.title)\(($0.due ?? "").isEmpty ? "" : "（\($0.due!)）")" }
        }
        parts += ["", "## 原始转写", r.text]
        if let polished = r.polished, !polished.isEmpty, polished != r.text {
            parts += ["", "## 校对稿（不是原始转写）", polished]
        }
        return parts.joined(separator: "\n")
    }
}

/// Isolates fast progress updates so the detail list (and transcript) never re-renders per tick.
private struct ActiveJobProgressView: View {
    @Environment(Processor.self) private var processor
    let id: String

    var body: some View {
        if processor.currentId == id {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(processor.status)
                        .font(.footnote.weight(.medium))
                    Spacer()
                    Text("\(Int((processor.progress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: processor.progress)
                    .tint(.blue)
            }
        }
    }
}

private struct ActiveLiveStreamSummary: View {
    @Environment(Processor.self) private var processor
    let id: String
    let summary: String?

    var body: some View {
        if processor.currentId == id, !processor.liveStreamText.isEmpty {
            Text(processor.liveStreamText)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(8)
                .padding(.vertical, 2)
        } else if let s = summary, !s.isEmpty {
            Text(s)
                .font(.body)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.vertical, 2)
        } else {
            Text("尚未生成摘要，可点击下方「一键重写」立即整理。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

struct TranscriptContentView: View, Equatable {
    let text: String

    static func == (lhs: TranscriptContentView, rhs: TranscriptContentView) -> Bool {
        lhs.text == rhs.text
    }

    private struct Turn: Identifiable {
        let id: Int
        let speaker: String?
        let content: String
    }

    private var turns: [Turn] {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count > 1 else {
            return [Turn(id: 0, speaker: nil, content: text)]
        }
        return lines.enumerated().map { index, line in
            if let colonRange = line.range(of: "：") ?? line.range(of: ": ") {
                let prefix = String(line[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let body = String(line[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty && prefix.count <= 14 && !body.isEmpty {
                    return Turn(id: index, speaker: prefix, content: body)
                }
            }
            return Turn(id: index, speaker: nil, content: line)
        }
    }

    var body: some View {
        let parsed = turns
        if parsed.contains(where: { $0.speaker != nil }) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(parsed) { turn in
                    VStack(alignment: .leading, spacing: 4) {
                        if let speaker = turn.speaker {
                            Text(speaker)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.12), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                        Text(turn.content)
                            .font(.callout)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.vertical, 4)
        } else {
            Text(text)
                .font(.callout)
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.vertical, 4)
        }
    }
}

struct PlayerRow: View {
    let player: Player

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 10) {
                Slider(
                    value: Binding(get: { player.current }, set: { player.seek($0) }),
                    in: 0...max(player.duration, 1)
                )
                .tint(.blue)

                HStack {
                    Text(player.current.clock)
                    Spacer()
                    Text(player.duration.clock)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

                HStack(spacing: 24) {
                    Button {
                        player.seek(max(0, player.current - 15))
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.title3.weight(.medium))
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.glass)

                    Button {
                        player.toggle()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3.weight(.bold))
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)

                    Button {
                        player.seek(min(player.duration, player.current + 15))
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title3.weight(.medium))
                            .frame(width: 38, height: 38)
                    }
                    .buttonStyle(.glass)
                }
            }
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }
}

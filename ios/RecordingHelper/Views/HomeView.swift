import SwiftUI

struct HomeView: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings
    @Binding var tab: Int
    @State private var showRecorder = false
    @State private var showFiles = false
    @State private var showText = false
    @State private var showQueueSheet = false
    @State private var editingTodo: Todo?

    var body: some View {
        let todos = store.todos
        let open = todos.filter { !$0.done }
        let review = open.filter(\.needsReview)
        let allRecs = store.recordings

        List {
            Section {
                VStack(spacing: 14) {
                    GlassEffectContainer(spacing: 12) {
                        VStack(spacing: 10) {
                            Button {
                                Haptics.medium()
                                showRecorder = true
                            } label: {
                                HStack(spacing: 12) {
                                    ZStack {
                                        Circle()
                                            .fill(.white.opacity(0.22))
                                            .frame(width: 42, height: 42)
                                        Image(systemName: "mic.fill")
                                            .font(.title3.weight(.bold))
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("开始录音")
                                            .font(.headline.weight(.semibold))
                                        Text("锁屏继续录制 · 本机离线转写")
                                            .font(.caption)
                                            .opacity(0.88)
                                    }
                                    Spacer()
                                    Image(systemName: "waveform.circle.fill")
                                        .font(.title2)
                                        .opacity(0.9)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glassProminent)
                            .tint(.red)
                            .accessibilityIdentifier("record-start")

                            HStack(spacing: 10) {
                                glassActionTile(
                                    title: "导入音频",
                                    subtitle: "备忘录 / 文件",
                                    icon: "square.and.arrow.down.fill",
                                    tint: .blue
                                ) {
                                    showFiles = true
                                }

                                glassActionTile(
                                    title: "粘贴文字",
                                    subtitle: "聊天记录 / 纪要",
                                    icon: "doc.on.clipboard.fill",
                                    tint: .teal
                                ) {
                                    showText = true
                                }
                            }
                        }
                    }

                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            bentoStatCard(
                                value: "\(allRecs.count)",
                                label: "全部录音",
                                icon: "waveform",
                                tint: .blue
                            ) {
                                tab = 1
                            }

                            bentoStatCard(
                                value: "\(open.count)",
                                label: "未完成待办",
                                icon: "checklist",
                                tint: .indigo
                            ) {
                                tab = 2
                            }

                            bentoStatCard(
                                value: "\(review.count)",
                                label: "待核对建议",
                                icon: "sparkles",
                                tint: review.isEmpty ? .secondary : .orange
                            ) {
                                tab = 2
                            }
                        }
                    }
                }
                .padding(14)
                .background(
                    LinearGradient(
                        colors: [
                            Color.blue.opacity(0.14),
                            Color.purple.opacity(0.10),
                            Color.teal.opacity(0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous)
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            }

            HomeQueueSection(showQueueSheet: $showQueueSheet)

            if !review.isEmpty {
                Section {
                    ForEach(review.prefix(5)) { t in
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
                    if review.count > 5 {
                        Button {
                            Haptics.selection()
                            tab = 2
                        } label: {
                            HStack {
                                Text("查看全部 \(review.count) 条待核对事项")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Label("待核对的 AI 待办", systemImage: "sparkles")
                        Spacer()
                        Button("全部确认") {
                            Haptics.success()
                            for item in review { store.markReviewed(item.id) }
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            }

            Section {
                if allRecs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform.badge.mic")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("还没有录音记录")
                            .font(.subheadline.weight(.semibold))
                        Text("点上方“开始录音”，或从系统“语音备忘录”“文件”分享导入。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                } else {
                    ForEach(Array(allRecs.prefix(6))) { r in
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
                        }
                    }
                }
            } header: {
                HStack {
                    Text("最近录音")
                    Spacer()
                    if allRecs.count > 6 {
                        Button("全部 \(allRecs.count) 条") { tab = 1 }
                            .font(.caption.weight(.semibold))
                    }
                }
            }

            if settings.aiMode == .onDevice, !OnDeviceEngine.availability.ok {
                Section {
                    Label(OnDeviceEngine.availability.reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.orange)
                    Text("可先使用本机离线语音转写，或在“设置 > AI 整理”中切换为你自己的在线模型。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("录音助手")
        .navigationDestination(for: String.self) { id in RecordingDetailView(id: id) }
        .importActions(recorder: $showRecorder, files: $showFiles, text: $showText)
        .sheet(item: $editingTodo) { TodoEditSheet(todo: $0) }
        .sheet(isPresented: $showQueueSheet) { QueueManageSheet() }
        .onChange(of: app.requestStartRecording) { _, start in
            if start {
                app.requestStartRecording = false
                Haptics.medium()
                showRecorder = true
            }
        }
        .onAppear {
            if app.requestStartRecording {
                app.requestStartRecording = false
                showRecorder = true
            }
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if let idx = args.firstIndex(of: "--ui-preview"), idx + 1 < args.count, args[idx + 1] == "record" {
                showRecorder = true
            }
            #endif
        }
    }

    private func glassActionTile(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.light()
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular.tint(tint.opacity(0.08)).interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func bentoStatCard(
        value: String,
        label: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                Text(value)
                    .font(.title2.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Queue controls render independently so token/progress updates never invalidate the home list.
private struct HomeQueueSection: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    @Binding var showQueueSheet: Bool

    var body: some View {
        let allRecs = store.recordings
        let transcribeQueued = allRecs.filter { store.local($0.id)?.needsTranscription == true && !processor.isSkipped($0.id) }.count
        let priorityCount = processor.priorityQueue.count
        let pendingAnalysis = allRecs.filter { $0.status == .pending && !$0.text.isEmpty && store.local($0.id)?.needsTranscription != true && !processor.isSkipped($0.id) }.count
        let failedCount = allRecs.filter { store.local($0.id)?.transcribeError != nil || $0.status == .error }.count

        Section {
            VStack(alignment: .leading, spacing: 10) {
                if processor.running {
                    QueueLiveProgressRow()
                } else {
                    HStack {
                        Label(
                            processor.queuePaused ? "队列已暂停" : (priorityCount + transcribeQueued + pendingAnalysis > 0 ? "队列待处理" : "队列空闲 · 就绪"),
                            systemImage: processor.queuePaused ? "pause.circle.fill" : "list.bullet.Sparkles"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(processor.queuePaused ? .orange : .primary)
                        Spacer()
                        if failedCount > 0 {
                            Text("需重试 \(failedCount)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                    }
                }

                Text("优先排队 \(priorityCount) · 待转写 \(transcribeQueued) · 待整理 \(pendingAnalysis)" + (failedCount > 0 ? " · 异常 \(failedCount)" : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Menu {
                        if let latest = allRecs.first(where: { !$0.text.isEmpty || store.local($0.id)?.audioFile != nil }) {
                            Button {
                                Haptics.medium()
                                processor.rewrite(latest.id, fromAudio: false, includePolish: true)
                                app.banner = "已开始一键重写「\(latest.title)」"
                            } label: {
                                Label("一键重写最近一条（\(String(latest.title.prefix(14)))）", systemImage: "wand.and.stars")
                            }
                            if store.local(latest.id)?.audioFile != nil {
                                Button {
                                    Haptics.medium()
                                    processor.rewrite(latest.id, fromAudio: true, includePolish: true)
                                    app.banner = "已开始从原音重新转写并重写「\(latest.title)」"
                                } label: {
                                    Label("从原音重转并重写最近一条", systemImage: "waveform.badge.magnifyingglass")
                                }
                            }
                        }
                        let recentBatch = Array(allRecs.filter { !$0.text.isEmpty }.prefix(5))
                        if !recentBatch.isEmpty {
                            Button {
                                Haptics.medium()
                                processor.rewriteBatch(recentBatch.map(\.id), includePolish: true)
                                app.banner = "已加入优先队列：一键重写近期 \(recentBatch.count) 条录音"
                            } label: {
                                Label("一键重写近期 \(recentBatch.count) 条（校对+纪要）", systemImage: "sparkles.rectangle.stack")
                            }
                            Button {
                                Haptics.medium()
                                processor.rewriteBatch(recentBatch.map(\.id), includePolish: false)
                                app.banner = "已加入优先队列：仅重写近期 \(recentBatch.count) 条纪要"
                            } label: {
                                Label("仅重写近期 \(recentBatch.count) 条纪要与待办", systemImage: "arrow.trianglehead.2.clockwise")
                            }
                        }
                        if failedCount > 0 {
                            Divider()
                            Button {
                                Haptics.medium()
                                let count = processor.retryAllFailed(includePolish: true)
                                app.banner = "已重新排队重写 \(count) 条异常记录"
                            } label: {
                                Label("一键重写全部异常记录 (\(failedCount))", systemImage: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                            }
                        }
                    } label: {
                        Label("一键重写", systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(allRecs.isEmpty)

                    Button {
                        Haptics.selection()
                        showQueueSheet = true
                    } label: {
                        Label("队列管理", systemImage: "list.number")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)

                    if processor.running {
                        Button("暂停", role: .destructive) {
                            Haptics.warning()
                            processor.pauseQueue()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                    } else if processor.queuePaused || priorityCount + transcribeQueued + pendingAnalysis > 0 {
                        Button("继续") {
                            Haptics.medium()
                            processor.resumeQueue()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                    }
                }
            }
            .padding(.vertical, 4)
        } header: {
            HStack {
                Label("处理队列与一键重写", systemImage: "bolt.horizontal.circle")
                Spacer()
                if processor.running, let cid = processor.currentId {
                    Button("查看实时推理") {
                        app.openLiveTrace(for: cid)
                    }
                    .font(.caption.weight(.semibold))
                }
            }
        }
    }
}

private struct QueueLiveProgressRow: View {
    @Environment(Processor.self) private var processor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(processor.status.isEmpty ? "正在处理…" : processor.status, systemImage: "cpu")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(Int((processor.progress * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: processor.progress)
                .tint(.blue)
            if !processor.liveStreamText.isEmpty {
                Text(processor.liveStreamText.suffix(160))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
    }
}

struct QueueManageSheet: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let allRecs = store.recordings
        let priorityItems = processor.priorityQueue.compactMap { store.recording($0) }.filter { !$0.isDeleted }
        let transcribeItems = allRecs.filter { store.local($0.id)?.needsTranscription == true && !processor.isPriorityQueued($0.id) && processor.currentId != $0.id && !processor.isSkipped($0.id) }
        let pendingItems = allRecs.filter { $0.status == .pending && !$0.text.isEmpty && store.local($0.id)?.needsTranscription != true && !processor.isPriorityQueued($0.id) && processor.currentId != $0.id && !processor.isSkipped($0.id) }
        let failedItems = allRecs.filter { store.local($0.id)?.transcribeError != nil || $0.status == .error }

        NavigationStack {
            List {
                QueueManageStatusSection(hasQueued: !priorityItems.isEmpty || !transcribeItems.isEmpty || !pendingItems.isEmpty)

                Section("一键重写与批量调度") {
                    if let latest = allRecs.first(where: { !$0.text.isEmpty || store.local($0.id)?.audioFile != nil }) {
                        Button {
                            Haptics.medium()
                            processor.rewrite(latest.id, fromAudio: false, includePolish: true)
                            app.banner = "已开始一键重写「\(latest.title)」"
                        } label: {
                            Label("一键重写最近一条（\(latest.title)）", systemImage: "wand.and.stars")
                        }
                    }
                    let recent5 = Array(allRecs.filter { !$0.text.isEmpty }.prefix(5))
                    if !recent5.isEmpty {
                        Button {
                            Haptics.medium()
                            processor.rewriteBatch(recent5.map(\.id), includePolish: true)
                            app.banner = "已将近期 \(recent5.count) 条加入优先重写队列"
                        } label: {
                            Label("一键重写近期 \(recent5.count) 条（含逐处校对+纪要）", systemImage: "sparkles.rectangle.stack")
                        }
                    }
                    if !failedItems.isEmpty {
                        Button {
                            Haptics.medium()
                            let n = processor.retryAllFailed(includePolish: true)
                            app.banner = "已重新排队重写 \(n) 条失败记录"
                        } label: {
                            Label("一键重写全部异常记录（\(failedItems.count) 条）", systemImage: "arrow.clockwise.circle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    if !pendingItems.isEmpty {
                        Button {
                            Haptics.selection()
                            let n = processor.skipAllPendingBacklog()
                            app.banner = "已归档 \(n) 条后台待整理记录（原始转写完整保留）"
                        } label: {
                            Label("归档后台积压待整理（\(pendingItems.count) 条，仅保留原文）", systemImage: "archivebox")
                        }
                    }
                }

                if !priorityItems.isEmpty {
                    Section {
                        ForEach(Array(priorityItems.enumerated()), id: \.element.id) { idx, r in
                            HStack(spacing: 10) {
                                Text("#\(idx + 1)")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.blue)
                                    .frame(width: 28, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.title)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    let mode = store.local(r.id)?.needsTranscription == true
                                        ? "原音重转 + 整理"
                                        : (processor.isPolishQueued(r.id) ? "一键重写（校对 + 纪要）" : "整理纪要与待办")
                                    Text(mode)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if idx > 0 {
                                    Button {
                                        Haptics.selection()
                                        processor.prioritize(r.id)
                                    } label: {
                                        Image(systemName: "arrow.up.to.line")
                                            .font(.caption.weight(.bold))
                                    }
                                    .buttonStyle(.borderless)
                                }
                                Button(role: .destructive) {
                                    Haptics.light()
                                    processor.removeFromQueue(r.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    } header: {
                        HStack {
                            Text("优先重写/整理队列 (\(priorityItems.count))")
                            Spacer()
                            Button("清空优先队列") {
                                processor.clearPriorityQueue()
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                if !transcribeItems.isEmpty {
                    Section("待转写音频队列 (\(transcribeItems.count))") {
                        ForEach(transcribeItems.prefix(20)) { r in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.title).font(.subheadline).lineLimit(1)
                                    Text("等待本机语音转写").font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("置顶") {
                                    processor.prioritize(r.id)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderless)
                                Button("跳过", role: .destructive) {
                                    processor.removeFromQueue(r.id)
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                if !failedItems.isEmpty {
                    Section("异常与需重试记录 (\(failedItems.count))") {
                        ForEach(failedItems.prefix(20)) { r in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(r.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                let err = store.local(r.id)?.transcribeError ?? r.error ?? "处理未完成"
                                Text(err).font(.caption2).foregroundStyle(.red).lineLimit(2)
                                HStack(spacing: 12) {
                                    Button("一键重写") {
                                        processor.rewrite(r.id, fromAudio: store.local(r.id)?.transcribeError != nil, includePolish: true)
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderless)
                                    if !r.text.isEmpty {
                                        Button("仅重试纪要") {
                                            processor.rewrite(r.id, fromAudio: false, includePolish: false)
                                        }
                                        .font(.caption)
                                        .buttonStyle(.borderless)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if !pendingItems.isEmpty {
                    Section("后台待整理列表 (\(pendingItems.count))") {
                        ForEach(pendingItems.prefix(25)) { r in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.title).font(.subheadline).lineLimit(1)
                                    Text("\(r.text.count) 字 · 等待空闲整理").font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("优先重写") {
                                    processor.rewrite(r.id, fromAudio: false, includePolish: true)
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderless)
                                Button("跳过") {
                                    processor.removeFromQueue(r.id)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .navigationTitle("队列细化管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct QueueManageStatusSection: View {
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    let hasQueued: Bool

    var body: some View {
        Section("当前执行状态") {
            if processor.running, let cid = processor.currentId, let current = store.recording(cid) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(processor.status.isEmpty ? current.title : processor.status, systemImage: "bolt.fill")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(Int((processor.progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: processor.progress)
                        .tint(.blue)
                    HStack(spacing: 12) {
                        Button("跳过当前条", role: .destructive) {
                            Haptics.warning()
                            processor.removeFromQueue(cid)
                        }
                        .font(.caption.weight(.semibold))
                        Spacer()
                        Button("暂停整个队列", role: .destructive) {
                            Haptics.warning()
                            processor.pauseQueue()
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
                .padding(.vertical, 4)
            } else {
                HStack {
                    Text(processor.queuePaused ? "队列已暂停" : "当前无正在运行的模型任务")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if processor.queuePaused || hasQueued {
                        Button("立即启动队列") {
                            Haptics.medium()
                            processor.resumeQueue()
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            }
        }
    }
}

struct RecordView: View {
    @Environment(Recorder.self) private var recorder
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDiscard = false

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [
                        recorder.isPaused ? Color.orange.opacity(0.16) : Color.red.opacity(0.18),
                        Color.blue.opacity(0.08),
                        Color.clear
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                VStack(spacing: 14) {
                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        Circle()
                            .fill(recorder.isPaused ? Color.orange : Color.red)
                            .frame(width: 9, height: 9)
                        Text(recorder.isFinishing ? "正在保存录音" : recorder.isPaused ? "已暂停录制" : recorder.isRecording ? "正在录音 · 锁屏后继续" : "准备录音")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("recording-status")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .glassEffect(
                        .regular.tint((recorder.isPaused ? Color.orange : Color.red).opacity(0.16)),
                        in: Capsule()
                    )

                    RecordingClockAndWaveform()

                    if let e = recorder.lastError {
                        Text(e)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }

                    LiveTranscriptPanel(recorder: recorder)
                        .frame(maxHeight: .infinity)

                    GlassEffectContainer(spacing: 28) {
                        HStack(spacing: 28) {
                            Button {
                                recorder.togglePause()
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                                        .font(.title2.weight(.semibold))
                                        .frame(width: 64, height: 64)
                                        .glassEffect(.regular.interactive(), in: Circle())
                                    Text(recorder.isPaused ? "继续" : "暂停")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("record-pause")
                            .disabled(!recorder.isRecording || recorder.isFinishing || (recorder.isPaused && !recorder.canResume))

                            Button {
                                Task { await finish() }
                            } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "stop.fill")
                                        .font(.title.weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 84, height: 84)
                                        .glassEffect(.regular.tint(.red).interactive(), in: Circle())
                                    Text(recorder.isFinishing ? "正在保存…" : "完成并转写")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("record-finish")
                            .disabled(!recorder.isRecording || recorder.isFinishing)
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 16)
                    }
                    .padding(.bottom, 28)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        recorder.isRecording ? (confirmDiscard = true) : dismiss()
                    }
                    .disabled(recorder.isFinishing)
                }
            }
            .confirmationDialog("放弃这段录音？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("放弃录音", role: .destructive) { recorder.discard(); dismiss() }
                Button("继续录音", role: .cancel) {}
            }
            .task {
                if !recorder.isRecording {
                    processor.stop()
                    await recorder.start(locale: settings.locale, speechEngine: settings.speechEngine)
                }
            }
            .interactiveDismissDisabled(recorder.isRecording)
        }
    }

    private func finish() async {
        guard let r = await recorder.stop() else { return }
        processor.addMicrophoneRecording(file: r.file, duration: r.duration, startedAt: r.startedAt, liveDraft: r.draft)
        dismiss()
    }
}

/// Timer-driven display isolated so 5 Hz elapsed/level ticks never invalidate the whole recording screen.
private struct RecordingClockAndWaveform: View {
    @Environment(Recorder.self) private var recorder

    var body: some View {
        VStack(spacing: 14) {
            Text(recorder.elapsed.clock)
                .font(.system(size: 50, weight: .thin, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .accessibilityIdentifier("recording-elapsed")

            VStack(spacing: 12) {
                LiquidWaveformBar(
                    level: recorder.level,
                    isPaused: recorder.isPaused,
                    elapsed: recorder.elapsed
                )
                .frame(height: 46)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .padding(.horizontal, 24)

                Text("16 kHz AAC 本机录音 · 音频仅保存在这台 iPhone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct LiquidWaveformBar: View {
    let level: Float
    let isPaused: Bool
    let elapsed: TimeInterval

    private let barCount = 28

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            ForEach(0..<barCount, id: \.self) { index in
                let normalized = barHeight(for: index)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: isPaused
                                ? [Color.orange.opacity(0.75), Color.yellow.opacity(0.45)]
                                : [Color.red, Color.pink.opacity(0.75)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 4, height: max(8, 56 * normalized))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.18), value: level)
    }

    private func barHeight(for index: Int) -> CGFloat {
        guard !isPaused else { return 0.16 }
        let center = Double(barCount - 1) / 2.0
        let distance = abs(Double(index) - center) / center
        let envelope = max(0.2, 1.0 - distance * 0.72)
        let wave = abs(sin(elapsed * 4.5 + Double(index) * 0.55))
        let base = max(0.08, CGFloat(level))
        return min(1.0, max(0.12, base * CGFloat(envelope) * CGFloat(0.55 + 0.45 * wave)))
    }
}

struct TextImportSheet: View {
    @Environment(Processor.self) private var processor
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("标题") {
                    TextField("标题（可选，留空自动按内容生成）", text: $title)
                }
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 220)
                    HStack {
                        Button {
                            if let clip = UIPasteboard.general.string, !clip.isEmpty {
                                text = clip
                            }
                        } label: {
                            Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                        }
                        Spacer()
                        Text("\(text.count) 字")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("文字内容")
                } footer: {
                    Text("支持从微信复制的聊天记录、会议速记或语音转文字稿。导入后将按你在“设置”中选择的方式提取摘要与待办。")
                }
            }
            .navigationTitle("粘贴文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        if processor.importText(text, title: title, source: "paste") != nil {
                            app.banner = "已导入文字"
                        }
                        dismiss()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

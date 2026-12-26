import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
enum Haptics {
    private static let selectionGen = UISelectionFeedbackGenerator()
    private static let softGen = UIImpactFeedbackGenerator(style: .soft)
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGen = UIImpactFeedbackGenerator(style: .medium)
    private static let rigidGen = UIImpactFeedbackGenerator(style: .rigid)
    private static let notifyGen = UINotificationFeedbackGenerator()

    static func prepare() {
        selectionGen.prepare()
        softGen.prepare()
        lightGen.prepare()
        rigidGen.prepare()
    }
    static func dockSlide() {
        selectionGen.selectionChanged()
        rigidGen.impactOccurred(intensity: 0.65)
        selectionGen.prepare()
        rigidGen.prepare()
    }
    static func selection() {
        selectionGen.selectionChanged()
        selectionGen.prepare()
    }
    static func light() {
        lightGen.impactOccurred()
        lightGen.prepare()
    }
    static func medium() {
        mediumGen.impactOccurred()
        mediumGen.prepare()
    }
    static func success() {
        notifyGen.notificationOccurred(.success)
        notifyGen.prepare()
    }
    static func warning() {
        notifyGen.notificationOccurred(.warning)
        notifyGen.prepare()
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor

    var body: some View {
        @Bindable var app = app
        let onboarded = settings.onboarded
        // Bindings read lazily; touch these so programmatic navigation/trace changes invalidate this view.
        let _ = app.selectedTab
        let _ = app.libraryPath
        let _ = app.showLiveTrace
        let _ = app.traceRecordingId
        TabView(selection: $app.selectedTab) {
            Tab("概览", systemImage: "rectangle.grid.2x2.fill", value: 0) {
                NavigationStack { HomeView(tab: $app.selectedTab) }
            }
            Tab("录音", systemImage: "waveform", value: 1) {
                NavigationStack(path: $app.libraryPath) { LibraryView() }
            }
            Tab("待办", systemImage: "checklist", value: 2) {
                NavigationStack { TodosView() }
            }
            Tab("设置", systemImage: "gearshape.fill", value: 3) {
                NavigationStack { SettingsView() }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .sensoryFeedback(.selection, trigger: app.selectedTab)
        .processingAccessory(isEnabled: processor.running) {
            ProcessingAccessoryBar()
        }
        .sheet(isPresented: Binding(get: { !onboarded }, set: { if !$0 { settings.onboarded = true } })) {
            OnboardingView()
        }
        .sheet(isPresented: $app.showLiveTrace) {
            LiveTraceSheet(recordingId: app.traceRecordingId)
                .environment(app)
                .environmentObject(app.store)
                .environment(processor)
        }
        .overlay(alignment: .top) {
            BannerOverlay()
        }
        .onAppear {
            Haptics.prepare()
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if let idx = args.firstIndex(of: "--ui-preview"), idx + 1 < args.count {
                switch args[idx + 1] {
                case "library", "detail": app.selectedTab = 1
                case "todos": app.selectedTab = 2
                case "settings": app.selectedTab = 3
                default: app.selectedTab = 0
                }
            }
            #endif
        }
    }
}

/// Keeps progress/token updates out of RootView and the tab bodies.
private struct ProcessingAccessoryBar: View {
    @Environment(Processor.self) private var processor
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(processor.status.isEmpty ? "正在本机处理录音…" : processor.status)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if !processor.activeModelLabel.isEmpty {
                    Text(processor.activeModelLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text("\(Int((processor.progress * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Button("过程") {
                app.openLiveTrace(for: processor.currentId)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.blue)
            Button("暂停") {
                processor.stop()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.red)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

/// Banner changes only re-render this overlay, never the tab tree.
private struct BannerOverlay: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let text = app.banner {
            let isError = text.contains("失败") || text.contains("错误")
            HStack(spacing: 8) {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(isError ? .red : .green)
                Text(text)
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .glassEffect(.regular.tint(isError ? .red.opacity(0.18) : .green.opacity(0.14)).interactive(), in: Capsule())
            .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: text) {
                try? await Task.sleep(for: .seconds(2.6))
                withAnimation(.spring(duration: 0.35)) { app.banner = nil }
            }
        }
    }
}

/// Shared import actions: record, pick audio files, paste text.
struct ImportActions: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(Processor.self) private var processor
    @Binding var showRecorder: Bool
    @Binding var showFiles: Bool
    @Binding var showText: Bool

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $showRecorder) { RecordView() }
            .sheet(isPresented: $showText) { TextImportSheet() }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.audio, .mpeg4Movie], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    var ok = 0
                    for url in urls { if (try? processor.importAudio(from: url, source: "files")) != nil { ok += 1 } }
                    app.banner = "已导入 \(ok) 个文件"
                case .failure(let error):
                    app.banner = "导入失败：\(error.localizedDescription)"
                }
            }
    }
}

extension View {
    func importActions(recorder: Binding<Bool>, files: Binding<Bool>, text: Binding<Bool>) -> some View {
        modifier(ImportActions(showRecorder: recorder, showFiles: files, showText: text))
    }

    @ViewBuilder
    func processingAccessory<Content: View>(isEnabled: Bool, @ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26.1, *) {
            self.tabViewBottomAccessory(isEnabled: isEnabled, content: content)
        } else {
            self.safeAreaInset(edge: .bottom, spacing: 0) {
                if isEnabled { content().padding(.horizontal).background(.regularMaterial) }
            }
        }
    }
}

struct StatusBadge: View {
    let recording: Recording
    let local: LocalMeta?

    var body: some View {
        let (label, icon, color): (String, String, Color) = {
            if local?.transcribeError != nil { return ("转写失败", "exclamationmark.circle.fill", .red) }
            if local?.needsTranscription == true { return ("待转写", "waveform.badge.ellipsis", .orange) }
            switch recording.status {
            case .pending: return ("待整理", "clock.fill", .orange)
            case .analyzing: return ("整理中", "sparkles", .blue)
            case .ready: return ("已完成", "checkmark.seal.fill", .green)
            case .error: return ("整理失败", "exclamationmark.triangle.fill", .red)
            case .silent: return ("无语音", "speaker.slash.fill", .secondary)
            }
        }()
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(label)
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }
}

struct RecordingRow: View {
    @EnvironmentObject var store: Store
    let recording: Recording

    private var sourceIcon: (String, Color) {
        let meta = store.local(recording.id)
        switch meta?.source {
        case "microphone", "mic": return ("mic.fill", .red)
        case "paste", "shortcut-text": return ("doc.text.fill", .teal)
        case "shortcut" where meta?.audioFile == nil: return ("doc.text.fill", .teal)
        default: return meta?.audioFile == nil ? ("doc.text.fill", .teal) : ("waveform", .blue)
        }
    }

    var body: some View {
        let local = store.local(recording.id)
        let todos = store.todos(for: recording.id)
        let openTodos = todos.filter { !$0.done }.count
        HStack(alignment: .top, spacing: 12) {
            let (icon, tint) = sourceIcon
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(recording.title)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    StatusBadge(recording: recording, local: local)
                }

                let preview = recording.summary?.isEmpty == false ? recording.summary! : (!recording.text.isEmpty ? recording.text : (local?.liveDraft ?? ""))
                if !preview.isEmpty {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if local?.needsTranscription == true {
                    Text("等待本机语音引擎转写…")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 10) {
                    let dateStr = Dates.display(recording.date)
                    if !dateStr.isEmpty {
                        Label(dateStr, systemImage: "calendar")
                    }
                    if let d = local?.duration, d > 0 {
                        Label(d.clock, systemImage: "timer")
                            .monospacedDigit()
                    }
                    if !todos.isEmpty {
                        Label(openTodos > 0 ? "\(openTodos)/\(todos.count) 待办" : "\(todos.count) 待办", systemImage: "checklist")
                            .foregroundStyle(openTodos > 0 ? .blue : .secondary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
                .labelStyle(.titleAndIcon)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Full-screen / sheet viewer for live or historical AI reasoning trace (aligned with Android TranscribeLiveActivity).
struct LiveTraceSheet: View {
    let recordingId: String?
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                let targetId = recordingId ?? processor.currentId
                let rec = targetId.flatMap { store.recording($0) }
                let local = targetId.flatMap { store.local($0) }
                let isCurrentRunning = processor.running && (targetId == nil || processor.currentId == targetId)

                VStack(alignment: .leading, spacing: 16) {
                    // Status header card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: isCurrentRunning ? "sparkles" : "checkmark.seal.fill")
                                .font(.title3)
                                .foregroundStyle(isCurrentRunning ? .purple : .blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(isCurrentRunning ? (processor.status.isEmpty ? "模型正在推理…" : processor.status) : (rec?.title ?? (processor.lastTraceTitle.isEmpty ? "转写与推理过程" : processor.lastTraceTitle)))
                                    .font(.headline)
                                let modelName = isCurrentRunning ? processor.activeModelLabel : (local?.analysisModel ?? processor.lastTraceModel)
                                if !modelName.isEmpty {
                                    Text(modelName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if isCurrentRunning {
                                ProgressView()
                            }
                        }

                        if isCurrentRunning {
                            ProgressView(value: processor.progress)
                                .tint(.purple)
                        } else if let stats = local?.analysisStats, !stats.isEmpty {
                            Label(stats, systemImage: "speedometer")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                    .glassEffect(.regular.tint(.purple.opacity(0.08)), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    // Trace output card
                    let traceText: String = {
                        if isCurrentRunning && !processor.liveStreamText.isEmpty {
                            return processor.liveStreamText
                        }
                        if let saved = local?.analysisTrace, !saved.isEmpty {
                            return saved
                        }
                        if !processor.lastTrace.isEmpty {
                            return processor.lastTrace
                        }
                        if let sum = rec?.summary, !sum.isEmpty {
                            return "【已生成纪要】\n\(sum)"
                        }
                        return "暂无推理记录。点击录音详情页的“一键重新总结”或“一键 AI 润色并总结”即可实时观察模型输出。"
                    }()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(isCurrentRunning ? "模型实时推理流" : "模型推理与整理记录", systemImage: "terminal.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = traceText
                                app.banner = "已复制推理记录"
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                        }

                        Text(traceText)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .padding(16)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
                .padding(16)
            }
            .navigationTitle("转写与推理过程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if processor.running {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("停止任务", role: .destructive) {
                            processor.stop()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

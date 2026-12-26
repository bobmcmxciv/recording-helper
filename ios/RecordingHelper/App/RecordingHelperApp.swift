import SwiftUI
import Observation

@main
struct RecordingHelperApp: App {
    @State private var app = AppModel.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .environment(app.processor)
                .environment(app.recorder)
                .environment(app.settings)
                .environmentObject(app.store)
                .onOpenURL { url in app.open(url) }
        }
        .onChange(of: phase) { _, newPhase in
            switch newPhase {
            case .active: app.becameActive()
            case .background: app.store.saveNow()
            default: break
            }
        }
    }
}

/// Wires the long-lived objects together. A singleton so that App Intents reach the same instances.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let settings: AppSettings
    let store: Store
    let processor: Processor
    let recorder = Recorder()
    var banner: String?
    var requestStartRecording = false
    var selectedTab: Int = 0
    var libraryPath: [String] = []
    var filterRecordingIdInTodos: String? = nil
    var showLiveTrace = false
    var traceRecordingId: String? = nil
    private var syncTask: Task<Void, Never>?

    func openRecordingDetail(_ recordingId: String) {
        Haptics.selection()
        selectedTab = 1
        libraryPath = [recordingId]
    }

    func openTodos(forRecordingId recordingId: String? = nil) {
        Haptics.selection()
        filterRecordingIdInTodos = recordingId
        selectedTab = 2
    }

    func openLiveTrace(for recordingId: String? = nil) {
        Haptics.selection()
        traceRecordingId = recordingId
        showLiveTrace = true
    }

    private init() {
        settings = AppSettings()
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--ui-preview"), idx + 1 < args.count {
            let previewDir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-preview-\(UUID().uuidString)")
            store = Store(directory: previewDir, ownerDevice: settings.deviceId)
            processor = Processor(store: store, settings: settings)
            seedPreviewData(screen: args[idx + 1])
            return
        }
        #endif
        store = Store(ownerDevice: settings.deviceId)
        processor = Processor(store: store, settings: settings)
        store.onLocalChange = { [weak self] in self?.scheduleSync() }
    }

    func becameActive() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-preview") { return }
        #endif
        processor.kick()
        scheduleSync(delay: 0)
        PrivateVaultUploader.backfillAllLocalAudio()
    }

    /// Files opened with "Open in…" / AirDrop / the Files app, delivered as copies in Documents/Inbox.
    func open(_ url: URL) {
        guard url.isFileURL else { return }
        do {
            try processor.importAudio(from: url, source: "open-in")
            banner = "已导入：\(url.lastPathComponent)"
            if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
        } catch {
            banner = "导入失败：\(error.localizedDescription)"
        }
    }

    func scheduleSync(delay: Double = 3) {
        guard settings.syncEnabled else { return }
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled else { return }
            await SyncClient.sync(store: self.store, settings: self.settings)
        }
    }

    func syncNow() async {
        syncTask?.cancel()
        await SyncClient.sync(store: store, settings: settings)
    }

    #if DEBUG
    private func seedPreviewData(screen: String) {
        settings.onboarded = (screen != "onboarding")
        let rec1 = Recording(
            id: "rec-demo-1",
            title: "产品周会：iOS 26 液态玻璃改版评审",
            text: "林总：本周重点是把 iOS 客户端升级到 iOS 26 的 Liquid Glass 视觉语言，底部导航栏下滑自动折叠。\n张工：语音转写已经默认走 iPhone 本机 SpeechAnalyzer 离线模型，音频完全不上传。\n林总：很好，请张工在周五前完成真机签名安装指引，并把同步接口压测报告发群里。",
            polished: "林总：本周重点是将 iOS 客户端升级至 iOS 26 Liquid Glass 液态玻璃设计语言，并支持下滑自动折叠底部标签栏。\n张工：本机离线语音转写已默认接入 SpeechAnalyzer，原始音频绝不上传服务器。\n林总：请在周五前整理好真机安装指引，并将同步服务的压测报告同步到项目群。",
            summary: "评审通过了 iOS 26 Liquid Glass 界面改版方案，确认语音转写全程在 iPhone 本机离线执行，并明确了周五前交付安装指引与压测报告两项行动项。",
            occurredAt: Dates.string(Date().addingTimeInterval(-3600)),
            status: .ready,
            error: nil,
            createdAt: Dates.nowMillis - 3_600_000,
            ownerDevice: settings.deviceId,
            deleted: false
        )
        let rec2 = Recording(
            id: "rec-demo-2",
            title: "客户电话：私有化 HTTPS 同步节点部署",
            text: "王经理：我们团队有 6 台设备，希望只同步转写后的文字和待办，原始录音留在各自手机里。\n张工：没问题，服务端支持 Docker 一键部署，配置 X-Auth-Token 即可多端增量同步，下周二前给您部署文档。",
            polished: nil,
            summary: "与客户确认了多设备仅同步文稿与待办、不同步原始音频的隐私策略，约定下周二前提供自建 HTTPS 同步节点部署手册。",
            occurredAt: Dates.string(Date().addingTimeInterval(-18_000)),
            status: .ready,
            error: nil,
            createdAt: Dates.nowMillis - 18_000_000,
            ownerDevice: settings.deviceId,
            deleted: false
        )
        let rec3 = Recording(
            id: "rec-demo-3",
            title: "现场访谈录音（正在转写整理）",
            text: "受访者：平时开会录音最怕漏掉领导交代的截止时间，所以每条待办最好都能附上当时说的那句原话……",
            polished: nil,
            summary: nil,
            occurredAt: Dates.string(Date().addingTimeInterval(-86_400)),
            status: .analyzing,
            error: nil,
            createdAt: Dates.nowMillis - 86_400_000,
            ownerDevice: settings.deviceId,
            deleted: false
        )
        store.put(.recording(rec3), local: LocalMeta(audioFile: "demo3.m4a", duration: 194, needsTranscription: false, source: "files"))
        store.put(.recording(rec2), local: LocalMeta(audioFile: "demo2.m4a", duration: 412, needsTranscription: false, source: "files"))
        store.put(.recording(rec1), local: LocalMeta(audioFile: "demo1.m4a", duration: 845, needsTranscription: false, source: "microphone"))

        let todo1 = Todo(
            id: "todo-demo-1",
            title: "完成 iOS 26 真机侧载安装指引与压测报告",
            due: "周五前",
            evidence: "请张工在周五前完成真机签名安装指引，并把同步接口压测报告发群里。",
            recordingId: rec1.id,
            done: false,
            reviewed: false,
            createdAt: Dates.nowMillis - 3_500_000,
            deleted: false,
            category: "work"
        )
        let todo2 = Todo(
            id: "todo-demo-2",
            title: "发送私有化 HTTPS 同步节点 Docker 部署文档",
            due: "下周二前",
            evidence: "服务端支持 Docker 一键部署，配置 X-Auth-Token 即可多端增量同步，下周二前给您部署文档。",
            recordingId: rec2.id,
            done: false,
            reviewed: false,
            createdAt: Dates.nowMillis - 17_000_000,
            deleted: false,
            category: "work"
        )
        let todo3 = Todo(
            id: "todo-demo-3",
            title: "周末带家人去临港天文馆并预约停车位",
            due: "本周六",
            evidence: nil,
            recordingId: nil,
            done: false,
            reviewed: true,
            createdAt: Dates.nowMillis - 25_000_000,
            deleted: false,
            category: "personal"
        )
        store.put(.todo(todo3))
        store.put(.todo(todo2))
        store.put(.todo(todo1))

        if screen == "home" {
            banner = "已完成本机离线转写并提取 2 条待办"
        }
    }
    #endif
}

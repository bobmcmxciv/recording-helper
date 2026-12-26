import AppIntents
import UniformTypeIdentifiers

/// Shortcuts actions. A shortcut with "Show in Share Sheet" turned on gives Voice Memos, Files and
/// other apps a share-sheet route into the app without a share extension (which would need App Groups,
/// not available to free Apple IDs).
struct ImportAudioIntent: AppIntent {
    static let title: LocalizedStringResource = "导入录音到录音助手"
    static let description = IntentDescription("把音频文件交给录音助手，在本机转写并整理。")
    static let openAppWhenRun = true

    @Parameter(title: "音频文件", supportedContentTypes: [.audio, .mpeg4Movie])
    var files: [IntentFile]

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        var count = 0
        for f in files {
            let name = f.filename.isEmpty ? "audio.m4a" : f.filename
            if let url = f.fileURL {
                try AppModel.shared.processor.importAudio(from: url, source: "shortcut")
            } else {
                try AppModel.shared.processor.importAudio(data: f.data, fileName: name, source: "shortcut")
            }
            count += 1
        }
        return .result(dialog: "已导入 \(count) 个录音，正在本机转写。")
    }
}

struct ImportTextIntent: AppIntent {
    static let title: LocalizedStringResource = "把文字交给录音助手整理"
    static let description = IntentDescription("例如从微信复制的聊天记录，整理成摘要和待办。")
    static let openAppWhenRun = true

    @Parameter(title: "文字", inputOptions: String.IntentInputOptions(multiline: true))
    var text: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard AppModel.shared.processor.importText(text, title: nil, source: "shortcut") != nil else {
            return .result(dialog: "没有收到文字。")
        }
        return .result(dialog: "已收到文字，正在整理。")
    }
}

struct StartRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "开始新录音"
    static let description = IntentDescription("打开录音助手并立即开始现场或会议录音。")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        AppModel.shared.requestStartRecording = true
        return .result(dialog: "正在打开录音助手开始录音。")
    }
}

struct ListPendingTodosIntent: AppIntent {
    static let title: LocalizedStringResource = "查看未完成待办"
    static let description = IntentDescription("由 Siri 或 Apple 智能直接播报录音助手中的未完成待办事项。")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let open = AppModel.shared.store.todos.filter { !$0.done }
        if open.isEmpty {
            return .result(dialog: "你在录音助手里目前没有未完成的待办事项。")
        }
        let preview = open.prefix(5).enumerated().map { idx, t in
            let due = (t.due?.isEmpty == false) ? "（\(t.due!)）" : ""
            return "\(idx + 1). \(t.title)\(due)"
        }.joined(separator: "；")
        return .result(dialog: "你有 \(open.count) 条未完成待办：\(preview)")
    }
}

struct QuickAddTodoIntent: AppIntent {
    static let title: LocalizedStringResource = "用录音助手添加待办"
    static let description = IntentDescription("通过 Siri 新建一条待办事项，并可选同步写入系统提醒事项。")
    static let openAppWhenRun = false

    @Parameter(title: "事项内容")
    var title: String

    @Parameter(title: "期限（如：明天、本周五）")
    var due: String?

    @Parameter(title: "同时写入系统提醒事项", default: true)
    var addToReminders: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return .result(dialog: "请提供待办事项内容。")
        }
        let id = AppModel.shared.store.addTodo(title: clean, due: due ?? "", category: "work")
        if addToReminders, let todo = AppModel.shared.store.todo(id) {
            try? await Reminders.add(todo, recordingTitle: nil)
            return .result(dialog: "已添加待办“\(clean)”并同步到系统提醒事项。")
        }
        return .result(dialog: "已添加待办“\(clean)”。")
    }
}

struct RecordingHelperShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartRecordingIntent(), phrases: ["用\(.applicationName)开始录音", "Start recording with \(.applicationName)"],
                    shortTitle: "开始录音", systemImageName: "mic.fill")
        AppShortcut(intent: ListPendingTodosIntent(), phrases: ["用\(.applicationName)查看待办", "Check todos in \(.applicationName)"],
                    shortTitle: "查看待办", systemImageName: "checklist")
        AppShortcut(intent: QuickAddTodoIntent(), phrases: ["用\(.applicationName)添加待办", "Add a todo in \(.applicationName)"],
                    shortTitle: "添加待办", systemImageName: "plus.circle.fill")
        AppShortcut(intent: ImportAudioIntent(), phrases: ["用\(.applicationName)导入录音", "Import audio into \(.applicationName)"],
                    shortTitle: "导入录音", systemImageName: "waveform.badge.plus")
        AppShortcut(intent: ImportTextIntent(), phrases: ["用\(.applicationName)整理文字", "Organize text with \(.applicationName)"],
                    shortTitle: "整理文字", systemImageName: "text.badge.checkmark")
    }
}

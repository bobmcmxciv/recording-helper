import Foundation
import AVFoundation
import Speech

enum SpeechEngineChoice: String, CaseIterable, Identifiable {
    case system, dictation, senseVoice
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "Apple 长音频转写"
        case .dictation: "Apple 本机听写（兼容设备）"
        case .senseVoice: "SenseVoice 独立离线转写"
        }
    }
}

/// File and live recording share capability checks. A failed engine never selects another engine.
enum SpeechService {
    enum Failure: LocalizedError {
        case unsupportedLocale(String), notAuthorized, unavailable(String)
        var errorDescription: String? {
            switch self {
            case .unsupportedLocale(let l): "所选本机模型不支持 \(l)"
            case .notAuthorized: "未获得语音识别授权，请在“设置 > 录音助手”中允许"
            case .unavailable(let m): m
            }
        }
    }
    struct Capability {
        let available: Bool
        let live: Bool
        let detail: String
    }

    static func capability(_ choice: SpeechEngineChoice, locale: Locale) async -> Capability {
        do {
            switch choice {
            case .senseVoice:
                let package = try ModelPackages.installed(.senseVoice)
                guard package.manifest.languages.contains(locale.identifier(.bcp47)) else { throw Failure.unsupportedLocale(locale.identifier) }
                return Capability(available: true, live: false, detail: "\(package.manifest.name) · \(package.manifest.version) · 录音后本机转写")
            case .system, .dictation:
                let supported = try await supportedLocale(choice, locale: locale)
                let installed = choice == .system ? await SpeechTranscriber.installedLocales : await DictationTranscriber.installedLocales
                let ready = installed.contains { $0.identifier(.bcp47) == supported.identifier(.bcp47) }
                let hints = choice == .dictation ? " · 使用本机人物与术语提示" : " · 人名纠错使用转写后逐处校对"
                return Capability(available: true, live: true, detail: choice.label + (ready ? " · 语言资源已安装" : " · 首次使用需下载系统语言资源") + hints)
            }
        } catch { return Capability(available: false, live: false, detail: error.localizedDescription) }
    }

    static func describe(locale: Locale, engine: SpeechEngineChoice = .system) async -> String {
        await capability(engine, locale: locale).detail
    }

    static func supportedLocale(_ choice: SpeechEngineChoice, locale: Locale) async throws -> Locale {
        switch choice {
        case .system:
            guard SpeechTranscriber.isAvailable else { throw Failure.unavailable("此设备不能使用 Apple 长音频转写，请在设置中选择本机听写或安装 SenseVoice") }
            guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw Failure.unsupportedLocale(locale.identifier) }
            return supported
        case .dictation:
            guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { throw Failure.unsupportedLocale(locale.identifier) }
            return supported
        case .senseVoice: throw Failure.unavailable("SenseVoice 使用独立模型，不是系统实时模块")
        }
    }

    enum SystemTranscriber {
        case speech(SpeechTranscriber), dictation(DictationTranscriber)
        var module: any SpeechModule {
            switch self { case .speech(let m): m; case .dictation(let m): m }
        }
        func results(_ receive: @escaping @Sendable (String, CMTimeRange, Bool) async -> Void) async throws {
            switch self {
            case .speech(let transcriber):
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    await receive(String(result.text.characters), result.range, result.isFinal)
                }
            case .dictation(let transcriber):
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    await receive(String(result.text.characters), result.range, result.isFinal)
                }
            }
        }
    }

    static func systemTranscriber(_ choice: SpeechEngineChoice, locale: Locale, live: Bool) async throws -> SystemTranscriber {
        let supported = try await supportedLocale(choice, locale: locale)
        let transcriber: SystemTranscriber
        if choice == .dictation {
            transcriber = .dictation(DictationTranscriber(locale: supported, contentHints: [.farField], transcriptionOptions: [.punctuation], reportingOptions: live ? [.volatileResults] : [], attributeOptions: [.audioTimeRange]))
        } else {
            transcriber = .speech(SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: live ? [.volatileResults, .fastResults] : [], attributeOptions: [.audioTimeRange]))
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber.module]) { try await request.downloadAndInstall() }
        try Task.checkCancellation()
        return transcriber
    }

    /// Apple documents contextualStrings for DictationTranscriber, not SpeechTranscriber.
    static func configure(_ analyzer: SpeechAnalyzer, engine: SpeechEngineChoice, hints: [String]) async throws {
        guard engine == .dictation, !hints.isEmpty else { return }
        let context = AnalysisContext()
        context.contextualStrings[.general] = hints
        try await analyzer.setContext(context)
    }

    private actor Lines {
        var values: [String] = []
        func append(_ text: String) { values.append(text) }
        func text() -> String { values.joined(separator: "\n") }
    }

    static func transcribe(url: URL, locale: Locale, engine: SpeechEngineChoice = .system, hints: [String] = [],
                           progress: @escaping @Sendable (Double) -> Void) async throws -> String {
        let state = await capability(engine, locale: locale)
        guard state.available else { throw Failure.unavailable(state.detail) }
        if engine == .senseVoice {
            let package = try ModelPackages.installed(.senseVoice)
            let service = try await Task.detached(priority: .userInitiated) { try SenseVoiceService.shared(for: package) }.value
            return try await service.transcribe(url: url, progress: progress)
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let transcriber = try await systemTranscriber(engine, locale: locale, live: false)
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let analyzer = SpeechAnalyzer(modules: [transcriber.module])
        try await configure(analyzer, engine: engine, hints: hints)
        let lines = Lines()
        let collector = Task {
            try await transcriber.results { text, range, final in
                guard final else { return }
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { await lines.append(text) }
                if duration > 0 { progress(min(1, range.end.seconds / duration)) }
            }
        }
        return try await withTaskCancellationHandler {
            do {
                if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) }
                else { await analyzer.cancelAndFinishNow() }
                try await collector.value
                try Task.checkCancellation()
                return await lines.text()
            } catch { collector.cancel(); await analyzer.cancelAndFinishNow(); throw error }
        } onCancel: {
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}

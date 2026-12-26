import Foundation
import Observation
import Security

enum AIMode: String, CaseIterable, Identifiable {
    case off, onDevice, localGGUF, remote
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "规则快筛（不使用大模型）"
        case .onDevice: "本机 Apple 模型"
        case .localGGUF: "独立离线模型（GGUF）"
        case .remote: "在线模型（自带密钥）"
        }
    }
}


enum LlmApi: String, CaseIterable { case openai, anthropic }

struct LlmProvider: Identifiable, Hashable {
    let id: String, name: String, api: LlmApi, baseUrl: String, defaultModel: String, note: String

    /// Same presets as the Android app; every field stays editable.
    static let all: [LlmProvider] = [
        .init(id: "deepseek", name: "DeepSeek", api: .openai, baseUrl: "https://api.deepseek.com/v1", defaultModel: "deepseek-flash", note: "OpenAI 兼容接口 · 最高 256 路并发"),
        .init(id: "dashscope", name: "阿里云百炼", api: .openai, baseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1", defaultModel: "qwen-plus", note: "OpenAI 兼容接口"),
        .init(id: "zhipu", name: "智谱 AI", api: .openai, baseUrl: "https://open.bigmodel.cn/api/paas/v4", defaultModel: "glm-4-flash", note: "OpenAI 兼容接口"),
        .init(id: "moonshot", name: "Moonshot（Kimi）", api: .openai, baseUrl: "https://api.moonshot.cn/v1", defaultModel: "moonshot-v1-32k", note: "OpenAI 兼容接口"),
        .init(id: "openai", name: "OpenAI", api: .openai, baseUrl: "https://api.openai.com/v1", defaultModel: "gpt-5-mini", note: "服务器在境外"),
        .init(id: "anthropic", name: "Anthropic", api: .anthropic, baseUrl: "https://api.anthropic.com", defaultModel: "claude-haiku-5-5", note: "服务器在境外"),
        .init(id: "gemini", name: "Google Gemini", api: .openai, baseUrl: "https://generativelanguage.googleapis.com/v1beta/openai", defaultModel: "gemini-2.5-flash", note: "服务器在境外"),
        .init(id: "openai-compatible", name: "自定义 · OpenAI 兼容", api: .openai, baseUrl: "", defaultModel: "", note: "任何提供 /chat/completions 的服务"),
        .init(id: "anthropic-compatible", name: "自定义 · Anthropic 兼容", api: .anthropic, baseUrl: "", defaultModel: "", note: "任何提供 /v1/messages 的服务"),
    ]
    static func byId(_ id: String) -> LlmProvider? { all.first { $0.id == id } }
    var defaultConcurrency: Int { id == "deepseek" ? AppSettings.maxRemoteConcurrency : 16 }
}

/// User preferences in UserDefaults; secrets (API key, sync token) in the Keychain.
/// Switching `aiMode` between local models (`.onDevice` / `.localGGUF` / `.off`) and `.remote`, or switching `providerId`,
/// preserves all saved API keys and consent so the user can toggle back and forth with one tap.
/// Global concurrency gate (1...256) shared across all online LLM requests.
actor OnlineConcurrencyGate {
    static let shared = OnlineConcurrencyGate()
    private var limit = 256
    private var inFlight = 0
    private var waiters: [(id: UUID, limit: Int, cont: CheckedContinuation<Void, Error>)] = []

    func configure(limit value: Int) {
        limit = min(max(value, 1), 256)
        drainWaiters()
    }

    func currentLimit() -> Int { limit }
    func counts() -> (inFlight: Int, waiting: Int) { (inFlight, waiters.count) }

    private func acquire(requestLimit: Int) async throws {
        let requested = min(max(requestLimit, 1), 256)
        try Task.checkCancellation()
        if waiters.isEmpty && inFlight < min(limit, requested) {
            inFlight += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                waiters.append((id: id, limit: requested, cont: cont))
                drainWaiters()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: idx)
            waiter.cont.resume(throwing: CancellationError())
            drainWaiters()
        }
    }

    private func release() {
        inFlight = max(0, inFlight - 1)
        drainWaiters()
    }

    private func drainWaiters() {
        while let first = waiters.first, inFlight < min(limit, first.limit) {
            let next = waiters.removeFirst()
            inFlight += 1
            next.cont.resume(returning: ())
        }
    }

    func withPermit<T: Sendable>(limit requestLimit: Int = 256, operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire(requestLimit: requestLimit)
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }
}

@MainActor
@Observable
final class AppSettings {
    nonisolated static let maxRemoteConcurrency = 256
    nonisolated static let remoteConcurrencyOptions = [1, 2, 4, 8, 16, 32, 64, 128, 256]
    nonisolated static func clampRemoteConcurrency(_ value: Int) -> Int { min(max(value, 1), maxRemoteConcurrency) }
    private let d: UserDefaults
    init(defaults: UserDefaults = .standard) {
        d = defaults
        speechLocale = d.string(forKey: "speechLocale") ?? "zh-CN"
        speechEngine = SpeechEngineChoice(rawValue: d.string(forKey: "speechEngine") ?? "") ?? .system
        aiMode = AIMode(rawValue: d.string(forKey: "aiMode") ?? "") ?? .onDevice
        autoAnalyze = d.object(forKey: "autoAnalyze") as? Bool ?? true
        autoCorrection = d.object(forKey: "autoCorrection") as? Bool ?? true
        remoteCorrectionConsentStamp = d.string(forKey: "remoteCorrectionConsentStamp") ?? ""
        remoteCorrectionExplicitlyOff = d.bool(forKey: "remoteCorrectionExplicitlyOff")
        let initialProvider = d.string(forKey: "providerId") ?? "deepseek"
        providerId = initialProvider
        remoteBaseUrl = d.string(forKey: "remoteBaseUrl") ?? "https://api.deepseek.com/v1"
        let storedModel = d.string(forKey: "remoteModel") ?? "deepseek-flash"
        if initialProvider == "deepseek" && storedModel == "deepseek-chat" {
            remoteModel = "deepseek-flash"
            d.set("deepseek-flash", forKey: "remoteModel")
            d.set("deepseek-flash", forKey: "remoteModel:deepseek")
        } else {
            remoteModel = storedModel
        }
        remoteApi = LlmApi(rawValue: d.string(forKey: "remoteApi") ?? "") ?? .openai
        let defaultConc = LlmProvider.byId(initialProvider)?.defaultConcurrency ?? Self.maxRemoteConcurrency
        let storedConc = (d.object(forKey: "remoteConcurrency:\(initialProvider)") as? Int) ?? (d.object(forKey: "remoteConcurrency") as? Int) ?? defaultConc
        let initialConc = Self.clampRemoteConcurrency(storedConc)
        remoteConcurrency = initialConc
        let gate = OnlineConcurrencyGate.shared
        Task { await gate.configure(limit: initialConc) }
        remoteConsentAt = d.object(forKey: "remoteConsentAt") as? Double
        remotePeopleConsentStamp = d.string(forKey: "remotePeopleConsentStamp") ?? ""
        remotePeopleExplicitlyOff = d.bool(forKey: "remotePeopleExplicitlyOff")
        syncEnabled = d.bool(forKey: "syncEnabled")
        syncUrl = d.string(forKey: "syncUrl") ?? ""
        syncStatus = d.string(forKey: "syncStatus") ?? ""
        onboarded = d.bool(forKey: "onboarded")
        if let id = d.string(forKey: "deviceId") { deviceId = id } else {
            deviceId = "ios-" + UUID().uuidString.lowercased().prefix(13).replacingOccurrences(of: "-", with: "")
            d.set(deviceId, forKey: "deviceId")
        }
    }

    let deviceId: String
    @ObservationIgnored private var apiKeyCache: [String: String] = [:]
    @ObservationIgnored private var legacyApiKeyCache: String?
    @ObservationIgnored private var syncTokenCache: String?
    private var apiKeyRevision = 0
    private var syncTokenRevision = 0
    var speechLocale: String { didSet { d.set(speechLocale, forKey: "speechLocale") } }
    var speechEngine: SpeechEngineChoice { didSet { d.set(speechEngine.rawValue, forKey: "speechEngine") } }
    var aiMode: AIMode { didSet { d.set(aiMode.rawValue, forKey: "aiMode") } }
    var autoAnalyze: Bool { didSet { d.set(autoAnalyze, forKey: "autoAnalyze") } }
    var autoCorrection: Bool { didSet { d.set(autoCorrection, forKey: "autoCorrection") } }
    private var remoteCorrectionConsentStamp: String
    private var remoteCorrectionExplicitlyOff: Bool
    var remoteCorrectionAllowed: Bool {
        get {
            guard remoteReady else { return false }
            if remoteCorrectionExplicitlyOff { return false }
            return true
        }
        set {
            remoteCorrectionExplicitlyOff = !newValue
            remoteCorrectionConsentStamp = newValue ? remoteConnectionStamp : ""
            d.set(remoteCorrectionExplicitlyOff, forKey: "remoteCorrectionExplicitlyOff")
            d.set(remoteCorrectionConsentStamp, forKey: "remoteCorrectionConsentStamp")
        }
    }
    var providerId: String {
        didSet {
            d.set(providerId, forKey: "providerId")
        }
    }
    var remoteBaseUrl: String {
        didSet {
            d.set(remoteBaseUrl, forKey: "remoteBaseUrl")
            d.set(remoteBaseUrl, forKey: "remoteBaseUrl:\(providerId)")
        }
    }
    var remoteModel: String {
        didSet {
            d.set(remoteModel, forKey: "remoteModel")
            d.set(remoteModel, forKey: "remoteModel:\(providerId)")
        }
    }
    var remoteApi: LlmApi { didSet { d.set(remoteApi.rawValue, forKey: "remoteApi") } }
    var remoteConcurrency: Int {
        didSet {
            let clamped = Self.clampRemoteConcurrency(remoteConcurrency)
            if remoteConcurrency != clamped {
                remoteConcurrency = clamped
            }
            d.set(clamped, forKey: "remoteConcurrency")
            d.set(clamped, forKey: "remoteConcurrency:\(providerId)")
            let gate = OnlineConcurrencyGate.shared
            Task { await gate.configure(limit: clamped) }
        }
    }

    /// The user has read that the selected text leaves the device. Preserved across local/remote mode switches.
    var remoteConsentAt: Double? {
        didSet {
            d.set(remoteConsentAt, forKey: "remoteConsentAt")
            if remoteConsentAt != nil {
                remoteCorrectionExplicitlyOff = false
                remotePeopleExplicitlyOff = false
                remoteCorrectionConsentStamp = remoteConnectionStamp
                remotePeopleConsentStamp = remoteConnectionStamp
                d.set(false, forKey: "remoteCorrectionExplicitlyOff")
                d.set(false, forKey: "remotePeopleExplicitlyOff")
                d.set(remoteCorrectionConsentStamp, forKey: "remoteCorrectionConsentStamp")
                d.set(remotePeopleConsentStamp, forKey: "remotePeopleConsentStamp")
            } else {
                remotePeopleAllowed = false
                remoteCorrectionAllowed = false
            }
        }
    }
    private var remotePeopleConsentStamp: String
    private var remotePeopleExplicitlyOff: Bool
    var remotePeopleAllowed: Bool {
        get {
            guard remoteReady else { return false }
            if remotePeopleExplicitlyOff { return false }
            return true
        }
        set {
            remotePeopleExplicitlyOff = !newValue
            remotePeopleConsentStamp = newValue ? remoteConnectionStamp : ""
            d.set(remotePeopleExplicitlyOff, forKey: "remotePeopleExplicitlyOff")
            d.set(remotePeopleConsentStamp, forKey: "remotePeopleConsentStamp")
            d.removeObject(forKey: "remotePeopleAllowed")
        }
    }
    var remoteConnectionStamp: String {
        TranscriptCorrections.hash([providerId, remoteBaseUrl, remoteModel, remoteApi.rawValue, apiKey].joined(separator: "\u{0}"))
    }
    var syncEnabled: Bool { didSet { d.set(syncEnabled, forKey: "syncEnabled") } }
    var syncUrl: String { didSet { d.set(syncUrl, forKey: "syncUrl") } }
    var syncStatus: String { didSet { d.set(syncStatus, forKey: "syncStatus") } }
    var onboarded: Bool { didSet { d.set(onboarded, forKey: "onboarded") } }

    var syncConnectionStamp: String {
        let base = syncUrl.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return TranscriptCorrections.hash(base + "\u{0}" + syncToken)
    }

    /// Per-provider + fallback API key stored in Keychain; switching to local mode never deletes it.
    var apiKey: String {
        get {
            _ = apiKeyRevision
            if let cached = apiKeyCache[providerId] { return cached }
            if let perProvider = Keychain.get("llm-api-key-\(providerId)"), !perProvider.isEmpty {
                apiKeyCache[providerId] = perProvider
                legacyApiKeyCache = perProvider
                return perProvider
            }
            if let legacy = legacyApiKeyCache { return legacy }
            let legacy = Keychain.get("llm-api-key") ?? ""
            legacyApiKeyCache = legacy
            return legacy
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            apiKeyCache[providerId] = trimmed
            legacyApiKeyCache = trimmed
            apiKeyRevision &+= 1
            Keychain.set(trimmed, for: "llm-api-key-\(providerId)")
            Keychain.set(trimmed, for: "llm-api-key")
            if !trimmed.isEmpty && remoteConsentAt == nil {
                remoteConsentAt = Date().timeIntervalSince1970 * 1000
            }
        }
    }

    func savedBaseUrl(for provider: LlmProvider) -> String {
        if let saved = d.string(forKey: "remoteBaseUrl:\(provider.id)"), !saved.isEmpty { return saved }
        return provider.baseUrl
    }

    func savedModel(for provider: LlmProvider) -> String {
        if let saved = d.string(forKey: "remoteModel:\(provider.id)"), !saved.isEmpty {
            if provider.id == "deepseek" && saved == "deepseek-chat" { return "deepseek-flash" }
            return saved
        }
        return provider.defaultModel
    }

    func savedConcurrency(for provider: LlmProvider) -> Int {
        if let saved = d.object(forKey: "remoteConcurrency:\(provider.id)") as? Int {
            return Self.clampRemoteConcurrency(saved)
        }
        return Self.clampRemoteConcurrency(provider.defaultConcurrency)
    }

    func clearSavedApiKey() {
        apiKeyCache[providerId] = ""
        legacyApiKeyCache = ""
        apiKeyRevision &+= 1
        Keychain.set("", for: "llm-api-key-\(providerId)")
        Keychain.set("", for: "llm-api-key")
        remoteConsentAt = nil
    }

    var syncToken: String {
        get {
            _ = syncTokenRevision
            if let cached = syncTokenCache { return cached }
            let value = Keychain.get("sync-token") ?? ""
            syncTokenCache = value
            return value
        }
        set {
            syncTokenCache = newValue
            syncTokenRevision &+= 1
            Keychain.set(newValue, for: "sync-token")
        }
    }

    var remoteReady: Bool {
        remoteBaseUrl.hasPrefix("https://") && !remoteModel.isEmpty && !apiKey.isEmpty && remoteConsentAt != nil
    }

    var locale: Locale { Locale(identifier: speechLocale) }
}

enum Keychain {
    private static let service = "RecordingHelper"

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, for account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

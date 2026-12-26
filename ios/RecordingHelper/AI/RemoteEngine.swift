import Foundation

private final class OnlineSessionPool: @unchecked Sendable {
    static let shared = OnlineSessionPool()
    private let lock = NSLock()
    private var sessions: [String: URLSession] = [:]

    func session(for origin: URL) -> URLSession {
        let key = "\(origin.scheme ?? "https")://\(origin.host ?? ""):\(origin.port ?? 443)"
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[key] { return existing }
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 256
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 180
        let created = URLSession(configuration: config, delegate: HTTPSPolicy(origin: origin), delegateQueue: nil)
        sessions[key] = created
        return created
    }
}

/// Online chat API chosen and paid for by the user: OpenAI-style `/chat/completions` or
/// Anthropic-style `/v1/messages`. Only the text passed in leaves the device.
struct RemoteEngine: AnalysisEngine, PortfolioEngine {
    let api: LlmApi
    let baseUrl: String
    let apiKey: String
    let model: String
    var maxConcurrency: Int = AppSettings.maxRemoteConcurrency
    var chunkChars: Int { 1200 }
    var modelLabel: String { "在线模型 · \(model)" }

    func analyzeChunk(system: String, user: String) async throws -> RawChunk {
        try await analyzeChunk(system: system, user: user, onStream: { _ in })
    }

    func analyzeChunk(system: String, user: String, onStream: @escaping @Sendable (String) -> Void) async throws -> RawChunk {
        let raw = try await chat(system: system, user: user, maxTokens: 1200)
        onStream(raw + "\n")
        return try Analysis.parseJSON(raw)
    }

    func correctionChunk(user: String, candidates: [KnownPerson], onStream: @escaping @Sendable (String) -> Void) async throws -> TranscriptCorrections.Response {
        let out = try await chat(system: TranscriptCorrections.system, user: user, maxTokens: 1400)
        onStream(out + "\n")
        return try TranscriptCorrections.response(out)
    }

    func portfolioAdvice(user: String) async throws -> GuidedPortfolioResult {
        let raw = try await chat(system: TodoAdvisor.systemPrompt, user: user, maxTokens: 1500)
        return try JSONDecoder().decode(GuidedPortfolioResult.self, from: Data(Analysis.extractJSON(raw).utf8))
    }

    func chat(system: String, user: String, maxTokens: Int) async throws -> String {
        let primaryBudget = min(max(maxTokens * 8, 6144), 16384)
        do {
            return try await requestChatWithRetry(system: system, user: user, budget: primaryBudget)
        } catch let error as AnalysisError {
            let msg = error.localizedDescription
            if msg.contains("推理占满了输出预算") || msg.contains("输出被截断") {
                let conciseSystem = system.isEmpty
                    ? "请勿输出长篇思考过程，直接输出最终结果。"
                    : system + "\n【重要约束：请跳过长篇思考推理，思考不超过100字，立即直接输出最终JSON结果】"
                let conciseUser = user + "\n\n（请勿展开思考过程，直接输出最终JSON）"
                return try await requestChatWithRetry(system: conciseSystem, user: conciseUser, budget: 8192)
            }
            if msg.contains("HTTP 400") && primaryBudget > 4096 && msg.lowercased().contains("max_tokens") {
                return try await requestChatWithRetry(system: system, user: user, budget: 4096)
            }
            throw error
        }
    }

    static func isTransientNetworkError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is URLError { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain || ns.domain == NSPOSIXErrorDomain || ns.domain == "kCFErrorDomainCFNetwork" {
            return true
        }
        let msg = error.localizedDescription
        return msg.contains("网络连接") || msg.contains("连接已中断") || msg.contains("请求超时") ||
            msg.contains("似乎已断开") || msg.contains("Software caused connection abort") ||
            msg.contains("Connection reset") || msg.contains("network connection")
    }

    private func requestChatWithRetry(system: String, user: String, budget: Int) async throws -> String {
        var lastError: Error?
        let delays: [UInt64] = [1_500_000_000, 3_000_000_000, 5_000_000_000, 8_000_000_000]
        for attempt in 0...delays.count {
            try Task.checkCancellation()
            do {
                return try await requestChat(system: system, user: user, budget: budget, closeConnection: attempt > 0)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isTransientNetworkError(error) {
                    lastError = error
                    guard attempt < delays.count else { break }
                    try await Task.sleep(nanoseconds: delays[attempt])
                } else {
                    throw error
                }
            }
        }
        throw lastError ?? AnalysisError.message("网络连接中断，请稍后重试")
    }

    private func requestChat(system: String, user: String, budget: Int, closeConnection: Bool = false) async throws -> String {
        let base = baseUrl.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let origin = URL(string: base), origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil else {
            throw AnalysisError.message("接口地址必须是不含凭据的 HTTPS 地址")
        }
        var body: [String: Any]
        var req: URLRequest
        switch api {
        case .openai:
            guard let url = URL(string: base + "/chat/completions") else { throw AnalysisError.message("接口地址无效") }
            req = URLRequest(url: url)
            var messages: [[String: String]] = []
            if !system.isEmpty { messages.append(["role": "system", "content": system]) }
            messages.append(["role": "user", "content": user])
            body = ["model": model, "temperature": 0.2, "max_tokens": budget, "messages": messages]
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            guard let url = URL(string: base + "/v1/messages") else { throw AnalysisError.message("接口地址无效") }
            req = URLRequest(url: url)
            body = ["model": model, "max_tokens": budget, "system": system, "messages": [["role": "user", "content": user]]]
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if closeConnection {
            req.setValue("close", forHTTPHeaderField: "Connection")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let limit = min(max(maxConcurrency, 1), 256)
        let (data, response): (Data, URLResponse) = try await OnlineConcurrencyGate.shared.withPermit(limit: limit) {
            if closeConnection {
                let freshSession = URLSession(configuration: .ephemeral, delegate: HTTPSPolicy(origin: origin), delegateQueue: nil)
                defer { freshSession.invalidateAndCancel() }
                return try await freshSession.data(for: req)
            }
            let pooled = OnlineSessionPool.shared.session(for: origin)
            return try await pooled.data(for: req)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            let err = (o["error"] as? [String: Any])?["message"] as? String ?? o["message"] as? String
                ?? String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw AnalysisError.message("HTTP \(code) \(err.prefix(200))")
        }
        switch api {
        case .openai:
            guard let choice = (o["choices"] as? [[String: Any]])?.first else { throw AnalysisError.message("模型未返回内容") }
            let content = (choice["message"] as? [String: Any])?["content"] as? String ?? ""
            if content.trimmingCharacters(in: .whitespaces).isEmpty, choice["finish_reason"] as? String == "length" {
                throw AnalysisError.message("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
            }
            return content
        case .anthropic:
            let parts = o["content"] as? [[String: Any]] ?? []
            let text = parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, o["stop_reason"] as? String == "max_tokens" {
                throw AnalysisError.message("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
            }
            return text
        }
    }

    /// A tiny round trip used by the settings screen.
    func test() async throws -> String {
        let reply = try await chat(system: "你是连接测试助手。", user: "请只回复两个字：收到", maxTokens: 20)
        let t = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "（空回复）" : String(t.prefix(40))
    }
}


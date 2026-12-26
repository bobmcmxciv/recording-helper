import Foundation

/// Optional, explicit opt-in sync with the self-hosted hub (server/). Text and todos only; never
/// audio, file paths or models. Same protocol as the Android `SyncWorker`.
@MainActor
enum SyncClient {
    private struct PushReply: Decodable { let results: [Result] ; struct Result: Decodable { let item: ServerItem; let localVersion: Int; let conflict: Bool? } }
    private struct PullReply: Decodable { let items: [ServerItem]; let cursor: Int; let more: Bool }

    static func sync(store: Store, settings: AppSettings) async {
        guard settings.syncEnabled else { return }
        do {
            let connection = settings.syncConnectionStamp
            var cursor = try store.beginSync(connection: connection)
            var rounds = 0
            while store.hasPending(), rounds < 20 {
                rounds += 1
                let changes = store.pending()
                guard settings.syncConnectionStamp == connection else { throw AnalysisError.message("同步连接已改变，请重试") }
                let data = try await call("POST", settings: settings, body: try SyncPayload.data(device: settings.deviceId, changes: changes))
                let reply = try JSONDecoder().decode(PushReply.self, from: data)
                guard settings.syncEnabled && settings.syncConnectionStamp == connection else { throw AnalysisError.message("同步连接已改变或已关闭，请重试") }
                store.batch {
                    for r in reply.results { store.receive(r.item, sentVersion: r.localVersion, conflict: r.conflict ?? false) }
                }
            }
            try store.saveDurably()
            while true {
                guard settings.syncEnabled && settings.syncConnectionStamp == connection else { return }
                let data = try await call("GET", settings: settings, cursor: cursor)
                let page = try JSONDecoder().decode(PullReply.self, from: data)
                guard settings.syncConnectionStamp == connection else { throw AnalysisError.message("同步连接已改变，请重试") }
                try store.receivePage(page.items, cursor: page.cursor, connection: connection)
                cursor = page.cursor
                if !page.more { break }
            }
            settings.syncStatus = "同步成功 · " + Date().formatted(date: .omitted, time: .standard)
        } catch {
            settings.syncStatus = "同步失败，本地数据不受影响：\(error.localizedDescription)"
        }
    }


    static func test(settings: AppSettings) async -> String {
        do {
            guard let base = baseURL(settings) else { return "地址无效（须为 https://）" }
            let healthURL = base.appendingPathComponent("api/v2/health")
            let (data, resp) = try await URLSession.shared.data(from: healthURL)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return "HTTP \(code)" }
            guard !settings.syncToken.isEmpty else {
                return "服务可达（尚未填写同步密钥）：\(String(data: data, encoding: .utf8) ?? "")"
            }
            var req = URLRequest(url: base.appendingPathComponent("api/v2/stats"))
            req.timeoutInterval = 15
            req.setValue(settings.syncToken, forHTTPHeaderField: "X-Auth-Token")
            let (_, statsResp) = try await URLSession.shared.data(for: req)
            let statsCode = (statsResp as? HTTPURLResponse)?.statusCode ?? 0
            if statsCode == 401 { return "服务可达，但同步密钥无效（HTTP 401）" }
            return statsCode == 200 ? "连接成功（已验证密钥）" : "HTTP \(statsCode)"
        } catch { return "连接失败：\(error.localizedDescription)" }
    }

    private static func baseURL(_ settings: AppSettings) -> URL? {
        var s = settings.syncUrl.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), url.scheme == "https", url.user == nil else { return nil }
        return url
    }

    private static func call(_ method: String, settings: AppSettings, body: Data? = nil, cursor: Int = 0) async throws -> Data {
        guard let base = baseURL(settings) else { throw AnalysisError.message("同步服务器必须使用 HTTPS") }
        guard !settings.syncToken.isEmpty else { throw AnalysisError.message("请填写同步密钥") }
        var comps = URLComponents(url: base.appendingPathComponent("api/v2/sync"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "cursor", value: String(cursor))]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.setValue(settings.syncToken, forHTTPHeaderField: "X-Auth-Token")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw AnalysisError.message("HTTP \(code)") }
        return data
    }
}

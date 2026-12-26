import Foundation
import CryptoKit
import UIKit

/// Private personal NAS auto-archive uploader.
/// Active only when compiled with `-DRH_PRIVATE_VAULT` (local personal xcconfig); public/store builds compile to a no-op.
enum PrivateVaultUploader {
    static let statusDidChangeNotification = Notification.Name("RHPrivateVaultStatusDidChange")
    static var remoteWorkbenchURLString: String {
        ((Bundle.main.object(forInfoDictionaryKey: "RHPrivateVaultWorkbenchURL") as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct StatusSnapshot: Equatable {
        let state: String
        let channel: String
        let server: String
        let fileCount: Int
        let uploadedCount: Int
        let lastError: String
        let needsLocalNetworkPermission: Bool
        let updatedAt: String
    }

    #if RH_PRIVATE_VAULT
    private static let enabledKey = "rh.privateVault.enabled"
    private static let wifiOnlyKey = "rh.privateVault.wifiOnly"
    private static let offloadKey = "rh.privateVault.offloadLocal"
    private static let lanKey = "rh.privateVault.lanUrl"
    private static let tsKey = "rh.privateVault.tsUrl"
    private static let tokenKey = "rh.privateVault.token"
    private static let chunkSize = 8 * 1024 * 1024
    private static let ledgerLock = NSLock()
    private static var lastAutoBackfillAt: Date = .distantPast

    static var isAvailable: Bool { true }

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey); postChange() }
    }

    static var wifiOnly: Bool {
        get {
            if UserDefaults.standard.object(forKey: wifiOnlyKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: wifiOnlyKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: wifiOnlyKey); postChange() }
    }

    static var offloadLocalProcessing: Bool {
        get { UserDefaults.standard.bool(forKey: offloadKey) }
        set { UserDefaults.standard.set(newValue, forKey: offloadKey); postChange() }
    }

    static var shouldOffloadLocalProcessing: Bool {
        isAvailable && isEnabled && offloadLocalProcessing && !token.isEmpty
    }

    static var lanUrl: String {
        get {
            let stored = UserDefaults.standard.string(forKey: lanKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let stored, !stored.isEmpty { return stored }
            return ((Bundle.main.object(forInfoDictionaryKey: "RHPrivateVaultLanURL") as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: lanKey) }
    }

    static var tsUrl: String {
        get {
            let stored = UserDefaults.standard.string(forKey: tsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let stored, !stored.isEmpty { return stored }
            return ((Bundle.main.object(forInfoDictionaryKey: "RHPrivateVaultTsURL") as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: tsKey) }
    }

    static var token: String {
        get {
            let stored = UserDefaults.standard.string(forKey: tokenKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let stored, !stored.isEmpty { return stored }
            return ((Bundle.main.object(forInfoDictionaryKey: "RHPrivateVaultToken") as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: tokenKey) }
    }

    private static var ledgerURL: URL {
        Store.supportDirectory.appendingPathComponent("vault-uploaded.json")
    }

    private static var statusURL: URL {
        Store.supportDirectory.appendingPathComponent("vault-status.json")
    }

    private static func postChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: statusDidChangeNotification, object: nil)
        }
    }

    private static func writeStatus(_ info: [String: Any]) {
        var payload = info
        payload["updatedAt"] = Dates.string(Date())
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: statusURL, options: [.atomic])
        }
        postChange()
    }

    static func currentSnapshot() -> StatusSnapshot {
        let localCount = ((try? FileManager.default.contentsOfDirectory(at: AudioFiles.directory, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 44 }
            .count
        let uploaded = loadLedger().count
        if let data = try? Data(contentsOf: statusURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let server = (obj["server"] as? String) ?? ""
            let channel: String
            if let ch = obj["channel"] as? String, !ch.isEmpty {
                channel = ch
            } else if !lanUrl.isEmpty && server == lanUrl {
                channel = "局域网"
            } else if !tsUrl.isEmpty && server == tsUrl {
                channel = "远程内网"
            } else {
                channel = "离线"
            }
            let probeErrors = (obj["probeErrors"] as? [String]) ?? []
            let lastErr = (obj["lastError"] as? String) ?? probeErrors.first ?? ""
            let needsLanPerm = (obj["needsLocalNetworkPermission"] as? Bool)
                ?? probeErrors.contains(where: { $0.contains(":-1005") || $0.contains(":-1009") || $0.contains("Local network") })
            return StatusSnapshot(
                state: (obj["state"] as? String) ?? "idle",
                channel: channel,
                server: server,
                fileCount: (obj["fileCount"] as? Int) ?? localCount,
                uploadedCount: max(uploaded, (obj["uploadedCount"] as? Int) ?? 0),
                lastError: lastErr,
                needsLocalNetworkPermission: needsLanPerm,
                updatedAt: (obj["updatedAt"] as? String) ?? ""
            )
        }
        return StatusSnapshot(
            state: isEnabled ? "ready" : "paused",
            channel: "待检测",
            server: "",
            fileCount: localCount,
            uploadedCount: uploaded,
            lastError: "",
            needsLocalNetworkPermission: false,
            updatedAt: ""
        )
    }

    private static func loadLedger() -> Set<String> {
        ledgerLock.lock(); defer { ledgerLock.unlock() }
        guard let data = try? Data(contentsOf: ledgerURL),
              let arr = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(arr)
    }

    private static func markUploaded(_ sha256: String) {
        ledgerLock.lock(); defer { ledgerLock.unlock() }
        var cur = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: ledgerURL))) ?? []
        if !cur.contains(sha256) {
            cur.append(sha256)
            if let data = try? JSONEncoder().encode(cur) {
                try? data.write(to: ledgerURL, options: [.atomic])
            }
        }
    }

    static var uploadedCount: Int { loadLedger().count }

    static func parseRecordedAt(from filename: String, fallback: Date) -> Date {
        let patterns = [
            #"(20\d{2})[-_./](\d{2})[-_./](\d{2})[\sT_-](\d{2})[:_-](\d{2})[:_-](\d{2})"#,
            #"(20\d{2})(\d{2})(\d{2})[_-](\d{2})(\d{2})(\d{2})"#,
            #"(?<!\d)(20\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(?!\d)"#
        ]
        for pat in patterns {
            guard let rx = try? NSRegularExpression(pattern: pat) else { continue }
            let range = NSRange(filename.startIndex..<filename.endIndex, in: filename)
            guard let match = rx.firstMatch(in: filename, range: range), match.numberOfRanges == 7 else { continue }
            func num(_ idx: Int) -> Int? {
                guard let r = Range(match.range(at: idx), in: filename) else { return nil }
                return Int(filename[r])
            }
            guard let y = num(1), let mo = num(2), let d = num(3),
                  let h = num(4), let mi = num(5), let s = num(6),
                  (1...12).contains(mo), (1...31).contains(d),
                  (0...23).contains(h), (0...59).contains(mi), (0...59).contains(s) else { continue }
            var comps = DateComponents()
            comps.calendar = Calendar(identifier: .gregorian)
            comps.timeZone = TimeZone.current
            comps.year = y; comps.month = mo; comps.day = d
            comps.hour = h; comps.minute = mi; comps.second = s
            if let dt = comps.date { return dt }
        }
        return fallback
    }

    static func enqueueAudio(fileName: String, displayTitle: String, source: String, recordedAt: Date = Date()) {
        guard isEnabled, !token.isEmpty else { return }
        let fileURL = AudioFiles.url(fileName)
        let ext = fileURL.pathExtension.isEmpty ? "m4a" : fileURL.pathExtension
        let safeTitle = displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let uploadName = safeTitle.isEmpty ? fileName : (safeTitle.hasSuffix(".\(ext)") ? safeTitle : "\(safeTitle).\(ext)")
        let realDate = parseRecordedAt(from: uploadName, fallback: recordedAt)
        let recordedISO = Dates.string(realDate)
        Task.detached(priority: .utility) {
            await uploadFile(fileURL: fileURL, filename: uploadName, source: source, recordedAt: recordedISO)
        }
    }

    static func backfillAllLocalAudio(force: Bool = false) {
        guard isEnabled, !token.isEmpty else {
            writeStatus(["state": "disabled_or_no_token", "channel": "已暂停", "enabled": isEnabled, "hasToken": !token.isEmpty])
            return
        }
        let now = Date()
        if !force && now.timeIntervalSince(lastAutoBackfillAt) < 15 { return }
        lastAutoBackfillAt = now

        let dir = AudioFiles.directory
        Task.detached(priority: .utility) {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey]) else {
                writeStatus(["state": "dir_read_failed", "channel": "异常", "dir": dir.path])
                return
            }
            let valid = files.filter { url in
                guard url.isFileURL else { return false }
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey])
                let sz = vals?.fileSize ?? 0
                if sz <= 44 { return false }
                if url.pathExtension.lowercased() == "m4a" && sz == 4824 { return false }
                return true
            }
            let (server, channel, probeErrors, needsLanPerm) = await resolveServerWithDiag()
            guard let server else {
                writeStatus([
                    "state": "server_unreachable",
                    "channel": "离线",
                    "fileCount": valid.count,
                    "uploadedCount": loadLedger().count,
                    "lanUrl": lanUrl,
                    "tsUrl": tsUrl,
                    "probeErrors": probeErrors,
                    "needsLocalNetworkPermission": needsLanPerm,
                    "lastError": needsLanPerm ? "需在系统设置中开启“本地网络”权限" : (probeErrors.first ?? "未连接到家庭 NAS 或 Tailscale")
                ])
                return
            }
            writeStatus(["state": "uploading", "channel": channel, "server": server, "fileCount": valid.count, "uploadedCount": loadLedger().count, "needsLocalNetworkPermission": false, "lastError": ""])
            var lastErr = ""
            for url in valid {
                let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let fallbackDate = vals?.creationDate ?? vals?.contentModificationDate ?? Date()
                let realDate = parseRecordedAt(from: url.lastPathComponent, fallback: fallbackDate)
                let iso = Dates.string(realDate)
                if let err = await uploadFile(fileURL: url, filename: url.lastPathComponent, source: "ios-backfill", recordedAt: iso, resolvedBase: server) {
                    lastErr = err
                }
            }
            writeStatus([
                "state": lastErr.isEmpty ? "idle_ok" : "partial_error",
                "channel": channel,
                "server": server,
                "fileCount": valid.count,
                "uploadedCount": loadLedger().count,
                "needsLocalNetworkPermission": false,
                "lastError": lastErr
            ])
        }
    }

    static func preferredWorkbenchURL() async -> URL? {
        let (server, _, _, _) = await resolveServerWithDiag(timeout: 2.5)
        if let server, !server.isEmpty, let url = URL(string: "\(server)/") {
            return url
        }
        let fallback = remoteWorkbenchURLString
        return fallback.isEmpty ? nil : URL(string: fallback)
    }

    private static func sha256Stream(of url: URL) throws -> (String, Int64) {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try fh.read(upToCount: 512 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    private static func directSession(timeout: TimeInterval = 60, allowCellular: Bool? = nil) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.allowsExpensiveNetworkAccess = allowCellular ?? !wifiOnly
        cfg.allowsConstrainedNetworkAccess = true
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 120)
        return URLSession(configuration: cfg)
    }

    private static func resolveServerWithDiag(timeout: TimeInterval = 4) async -> (String?, String, [String], Bool) {
        let session = directSession(timeout: timeout, allowCellular: true)
        var errors: [String] = []
        var needsLanPerm = false
        let candidates: [(String, String)] = [(lanUrl, "家庭局域网"), (tsUrl, "Tailscale")]
        for (raw, label) in candidates {
            let base = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            guard !base.isEmpty, let url = URL(string: "\(base)/api/vault/health") else {
                errors.append("bad_url:\(raw)")
                continue
            }
            do {
                let (_, resp) = try await session.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                    return (base, label, errors, false)
                }
                errors.append("\(base):status=\((resp as? HTTPURLResponse)?.statusCode ?? -1)")
            } catch {
                let ns = error as NSError
                if label == "家庭局域网" && (ns.code == -1005 || ns.code == -1009 || ns.code == -1003) {
                    needsLanPerm = true
                }
                errors.append("\(base):[\(ns.domain):\(ns.code)] \(error.localizedDescription)")
            }
        }
        return (nil, "离线", errors, needsLanPerm)
    }

    private static func resolveServer() async -> String? {
        await resolveServerWithDiag().0
    }

    @discardableResult
    private static func uploadFile(fileURL: URL, filename: String, source: String, recordedAt: String, resolvedBase: String? = nil) async -> String? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return "file_missing" }
        let tok = token
        guard !tok.isEmpty else { return "no_token" }
        guard let (sha, size) = try? sha256Stream(of: fileURL), size > 44 else { return "sha_failed_or_empty" }
        if loadLedger().contains(sha) { return nil }
        let base: String
        if let resolvedBase {
            base = resolvedBase
        } else if let found = await resolveServer() {
            base = found
        } else {
            return "server_unreachable"
        }

        let device = await MainActor.run { UIDevice.current.name.replacingOccurrences(of: " ", with: "-") }
        let initBody: [String: Any] = [
            "sha256": sha,
            "filename": filename,
            "sizeBytes": size,
            "chunkSize": chunkSize,
            "device": device,
            "source": source,
            "recordedAt": recordedAt
        ]
        do {
            let initRes = try await postJSON(url: "\(base)/api/vault/uploads/init", token: tok, body: initBody)
            if (initRes["dedup"] as? Bool) == true {
                markUploaded(sha)
                return nil
            }
            guard let uploadId = initRes["uploadId"] as? String else { return "missing_upload_id" }
            let srvChunk = (initRes["chunkSize"] as? Int) ?? chunkSize
            let totalChunks = (initRes["totalChunks"] as? Int) ?? Int((size + Int64(srvChunk) - 1) / Int64(srvChunk))
            let received = Set((initRes["receivedChunks"] as? [Int]) ?? [])

            let fh = try FileHandle(forReadingFrom: fileURL)
            defer { try? fh.close() }
            let session = directSession(timeout: 60)

            for idx in 0..<totalChunks {
                if received.contains(idx) { continue }
                let offset = UInt64(idx) * UInt64(srvChunk)
                try fh.seek(toOffset: offset)
                let len = Int(min(Int64(srvChunk), size - Int64(offset)))
                guard let chunkData = try fh.read(upToCount: len), !chunkData.isEmpty else { break }
                guard let url = URL(string: "\(base)/api/vault/uploads/\(uploadId)/chunk/\(idx)") else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "PUT"
                req.setValue(tok, forHTTPHeaderField: "X-Auth-Token")
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                req.setValue("close", forHTTPHeaderField: "Connection")
                let (_, resp) = try await session.upload(for: req, from: chunkData)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    return "chunk_\(idx)_http_\((resp as? HTTPURLResponse)?.statusCode ?? -1)"
                }
            }
            let commitRes = try await postJSON(url: "\(base)/api/vault/uploads/\(uploadId)/commit", token: tok, body: [:])
            if commitRes["assetId"] != nil {
                markUploaded(sha)
                return nil
            }
            return "commit_no_asset_id"
        } catch {
            let ns = error as NSError
            return "[\(ns.domain):\(ns.code)] \(error.localizedDescription)"
        }
    }

    private static func postJSON(url: String, token: String, body: [String: Any]) async throws -> [String: Any] {
        guard let u = URL(string: url) else { throw URLError(.badURL) }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-Auth-Token")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("close", forHTTPHeaderField: "Connection")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await directSession(timeout: 60).data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    #else
    static var isAvailable: Bool { false }
    static var isEnabled: Bool { get { false } set {} }
    static var wifiOnly: Bool { get { true } set {} }
    static var offloadLocalProcessing: Bool { get { false } set {} }
    static var shouldOffloadLocalProcessing: Bool { false }
    static var uploadedCount: Int { 0 }
    static func currentSnapshot() -> StatusSnapshot {
        StatusSnapshot(state: "disabled", channel: "", server: "", fileCount: 0, uploadedCount: 0, lastError: "", needsLocalNetworkPermission: false, updatedAt: "")
    }
    static func enqueueAudio(fileName: String, displayTitle: String, source: String, recordedAt: Date = Date()) {}
    static func backfillAllLocalAudio(force: Bool = false) {}
    static func preferredWorkbenchURL() async -> URL? { remoteWorkbenchURLString.isEmpty ? nil : URL(string: remoteWorkbenchURLString) }
    #endif
}

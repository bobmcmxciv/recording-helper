import Foundation
import CryptoKit

/// Synced item kinds. Field names and allowed values mirror server/lib/sync-store.js; the hub rejects
/// any field that is not on its whitelist, so device-only data lives in `LocalMeta` instead.
enum ItemKind: String, Codable { case recording, todo }

enum RecordingStatus: String, Codable { case pending, analyzing, ready, error, silent }

struct Recording: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var text: String
    var polished: String?
    var summary: String?
    var occurredAt: String?
    var status: RecordingStatus
    var error: String?
    var createdAt: Double?
    var ownerDevice: String?
    var deleted: Bool?

    var isDeleted: Bool { deleted == true }
    var date: Date? { occurredAt.flatMap(Dates.parse) }
}

struct Todo: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var due: String?
    var evidence: String?
    var recordingId: String?
    var done: Bool
    var reviewed: Bool?
    var createdAt: Double?
    var deleted: Bool?
    var category: String?

    var isDeleted: Bool { deleted == true }
    var needsReview: Bool { reviewed == false && !done }
}

/// Never leaves the device: audio file name, transcription bookkeeping, and local AI trace metadata.
struct LocalMeta: Codable, Hashable {
    var audioFile: String?
    var duration: Double?
    var needsTranscription: Bool = false
    var transcribeError: String?
    var liveDraft: String?
    var source: String?
    var analysisTrace: String?
    var analysisModel: String?
    var analysisStats: String?
    var quickExtracted: Bool?
    var deletedWithRecording: Bool?
}

/// The body is decoded by its sibling `kind` field, so only encoding is synthesized here.
enum ItemBody: Encodable, Hashable {
    case recording(Recording)
    case todo(Todo)

    var id: String {
        switch self { case .recording(let r): r.id; case .todo(let t): t.id }
    }
    var kind: ItemKind {
        switch self { case .recording: .recording; case .todo: .todo }
    }
    var isDeleted: Bool {
        switch self { case .recording(let r): r.isDeleted; case .todo(let t): t.isDeleted }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .recording(let r): try r.encode(to: encoder)
        case .todo(let t): try t.encode(to: encoder)
        }
    }

    static func decode(kind: ItemKind, from decoder: Decoder) throws -> ItemBody {
        switch kind {
        case .recording: return .recording(try Recording(from: decoder))
        case .todo: return .todo(try Todo(from: decoder))
        }
    }
}

/// One row of the local store, the same shape as the Android `items` table.
struct StoredItem: Codable {
    var body: ItemBody
    var version: Int
    var rev: Int
    var dirty: Bool
    var order: Int
    var local: LocalMeta?

    enum CodingKeys: String, CodingKey { case kind, body, version, rev, dirty, order, local }

    init(body: ItemBody, version: Int, rev: Int, dirty: Bool, order: Int, local: LocalMeta?) {
        self.body = body; self.version = version; self.rev = rev; self.dirty = dirty; self.order = order; self.local = local
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(ItemKind.self, forKey: .kind)
        body = try ItemBody.decode(kind: kind, from: try c.superDecoder(forKey: .body))
        version = try c.decode(Int.self, forKey: .version)
        rev = try c.decode(Int.self, forKey: .rev)
        dirty = try c.decode(Bool.self, forKey: .dirty)
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        local = try c.decodeIfPresent(LocalMeta.self, forKey: .local)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(body.kind, forKey: .kind)
        try body.encode(to: c.superEncoder(forKey: .body))
        try c.encode(version, forKey: .version)
        try c.encode(rev, forKey: .rev)
        try c.encode(dirty, forKey: .dirty)
        try c.encode(order, forKey: .order)
        try c.encodeIfPresent(local, forKey: .local)
    }
}

/// An item as returned by the hub: `{ id, kind, body, rev }`.
struct ServerItem: Decodable {
    let id: String
    let kind: ItemKind
    let body: ItemBody
    let rev: Int

    enum CodingKeys: String, CodingKey { case id, kind, body, rev }

    init(id: String, kind: ItemKind, body: ItemBody, rev: Int) {
        self.id = id; self.kind = kind; self.body = body; self.rev = rev
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(ItemKind.self, forKey: .kind)
        body = try ItemBody.decode(kind: kind, from: try c.superDecoder(forKey: .body))
        rev = try c.decode(Int.self, forKey: .rev)
    }
}

struct SyncChange: Encodable {
    let id: String
    let kind: ItemKind
    let body: ItemBody
    let localVersion: Int
    let baseRev: Int
}

enum SyncPayload {
    /// Encode each row once, keeping the complete UTF-8 envelope below the Hub request limit.
    static func data(device: String, changes: [SyncChange], maxBytes: Int = 9 * 1024 * 1024) throws -> Data {
        let encoder = JSONEncoder()
        var data = Data("{\"device\":".utf8)
        data.append(try encoder.encode(device))
        data.append(contentsOf: ",\"changes\":[".utf8)
        var count = 0
        for change in changes.prefix(50) {
            let row = try encoder.encode(change)
            let separator = count == 0 ? 0 : 1
            guard data.count + separator + row.count + 2 <= maxBytes else {
                guard count > 0 else { throw AnalysisError.message("单条录音超过同步请求大小限制，请导出后精简文字再同步") }
                break
            }
            if count > 0 { data.append(0x2c) }
            data.append(row); count += 1
        }
        data.append(contentsOf: "]}".utf8)
        guard data.count <= maxBytes else { throw AnalysisError.message("同步请求超过大小限制") }
        return data
    }
}

enum Ids {
    static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func recording(key: String) -> String { "rec-" + sha256(key) }
    static func todo(recordingId: String, title: String) -> String { "todo-" + sha256(recordingId + "|" + title) }
    static func manualTodo() -> String { "todo-" + UUID().uuidString.lowercased() }
}

enum Dates {
    private static let formatterLock = NSLock()
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    private enum FastParseResult { case date(Date), invalid, unhandled }

    /// Fast, thread-safe RFC3339 / ISO8601 parser avoiding ICU formatter overhead on hot sort paths.
    static func parse(_ s: String) -> Date? {
        switch parseFastISO8601(s) {
        case .date(let d): return d
        case .invalid: return nil
        case .unhandled:
            formatterLock.lock()
            defer { formatterLock.unlock() }
            return iso.date(from: s) ?? isoPlain.date(from: s)
        }
    }

    private static func parseFastISO8601(_ s: String) -> FastParseResult {
        let b = Array(s.utf8)
        let n = b.count
        guard n >= 20 else { return .unhandled }
        func digit(_ i: Int) -> Int? {
            let v = Int(b[i]) - 48
            return (v >= 0 && v <= 9) ? v : nil
        }
        func num2(_ i: Int) -> Int? {
            guard let a = digit(i), let c = digit(i + 1) else { return nil }
            return a * 10 + c
        }
        func num4(_ i: Int) -> Int? {
            guard let a = num2(i), let c = num2(i + 2) else { return nil }
            return a * 100 + c
        }
        // YYYY-MM-DD[T|t| ]HH:MM:SS
        guard b[4] == 45, b[7] == 45, (b[10] == 84 || b[10] == 116 || b[10] == 32), b[13] == 58, b[16] == 58 else { return .unhandled }
        guard let year = num4(0), let month = num2(5), let day = num2(8),
              let hour = num2(11), let minute = num2(14), let second = num2(17) else { return .unhandled }
        guard (1...12).contains(month), (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return .invalid }
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeap ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard (1...maxDay).contains(day) else { return .invalid }

        var idx = 19
        var frac: Double = 0
        if idx < n && (b[idx] == 46 || b[idx] == 44) {
            idx += 1
            var scale: Double = 0.1
            var count = 0
            while idx < n, let d = digit(idx) {
                if count < 9 {
                    frac += Double(d) * scale
                    scale *= 0.1
                }
                count += 1
                idx += 1
            }
            guard count > 0 else { return .unhandled }
        }

        var tzOffsetSeconds = 0
        guard idx < n else { return .unhandled }
        if b[idx] == 90 || b[idx] == 122 {
            idx += 1
            guard idx == n else { return .unhandled }
        } else if b[idx] == 43 || b[idx] == 45 {
            let sign = b[idx] == 43 ? 1 : -1
            idx += 1
            let tzH: Int
            let tzM: Int
            if idx + 5 == n && b[idx + 2] == 58 {
                guard let h = num2(idx), let m = num2(idx + 3) else { return .unhandled }
                tzH = h; tzM = m
            } else if idx + 4 == n {
                guard let h = num2(idx), let m = num2(idx + 2) else { return .unhandled }
                tzH = h; tzM = m
            } else {
                return .unhandled
            }
            guard (0...23).contains(tzH), (0...59).contains(tzM) else { return .unhandled }
            tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
        } else {
            return .unhandled
        }

        // Proleptic Gregorian days since 1970-01-01 (Howard Hinnant algorithm)
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mPrime = month + (month > 2 ? -3 : 9)
        let doy = (153 * mPrime + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        let totalSeconds = Double(days * 86400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds) + frac
        return .date(Date(timeIntervalSince1970: totalSeconds))
    }

    static func string(_ d: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return isoPlain.string(from: d)
    }
    static var nowMillis: Double { (Date().timeIntervalSince1970 * 1000).rounded() }

    static func display(_ d: Date?) -> String {
        guard let d else { return "" }
        return d.formatted(.dateTime.month().day().hour().minute())
    }
    static func long(_ d: Date?) -> String {
        guard let d else { return "" }
        return d.formatted(.dateTime.year().month().day().weekday().hour().minute())
    }
}

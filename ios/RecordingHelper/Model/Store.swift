import Foundation
import Combine

/// Durable local source of truth (a JSON file in Application Support). Same semantics as the Android
/// `LocalStore`: every edit bumps `version` and marks the row dirty; sync never deletes local text;
/// deletions are tombstones (`deleted: true`) so that other devices learn about them.
@MainActor
final class Store: ObservableObject {
    struct Conflict: Codable { let id: String; let body: ItemBody; let createdAt: Double
        enum CodingKeys: String, CodingKey { case id, kind, body, createdAt }
        init(id: String, body: ItemBody, createdAt: Double) { self.id = id; self.body = body; self.createdAt = createdAt }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            body = try ItemBody.decode(kind: try c.decode(ItemKind.self, forKey: .kind), from: try c.superDecoder(forKey: .body))
            createdAt = try c.decode(Double.self, forKey: .createdAt)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(body.kind, forKey: .kind)
            try body.encode(to: c.superEncoder(forKey: .body)); try c.encode(createdAt, forKey: .createdAt)
        }
    }
    private struct SyncState: Codable { var connection: String; var cursor: Int }
    private struct Snapshot: Codable {
        var items: [String: StoredItem]
        var conflicts: [Conflict]
        var nextOrder: Int
        var syncState: SyncState?
    }

    private(set) var items: [String: StoredItem] = [:]
    private(set) var conflicts: [Conflict] = []
    private var nextOrder = 1
    private var syncState: SyncState?
    private let fileURL: URL
    private var saveTask: Task<Void, Never>?
    /// Publishes once per committed mutation batch; views also use it as a cache key.
    @Published private(set) var revision: UInt64 = 0
    /// Advances only when content used by the people extractor changes.
    private(set) var contentRevision: UInt64 = 0
    private var cachedRecordings: [Recording] = []
    private var cachedTodos: [Todo] = []
    private var cachedTodosByRecording: [String: [Todo]] = [:]
    private var cachesDirty = true
    private var batchDepth = 0
    private var pendingPublish = false
    private var pendingSave = false
    private var pendingLocalChange = false
    nonisolated private static let saveQueue = DispatchQueue(label: "recording-helper.store-save", qos: .utility)
    /// Called after local edits so that sync can be scheduled.
    var onLocalChange: (() -> Void)?
    let ownerDevice: String

    init(directory: URL? = nil, ownerDevice: String) {
        let dir = directory ?? Store.supportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("store-v2.json")
        self.ownerDevice = ownerDevice
        if let data = try? Data(contentsOf: fileURL), let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            items = snap.items; conflicts = snap.conflicts; nextOrder = snap.nextOrder
            syncState = snap.syncState
        }
        let interrupted = items.values.compactMap { row -> String? in
            guard case .recording(let recording) = row.body, !recording.isDeleted,
                  recording.ownerDevice == ownerDevice, recording.status == .analyzing else { return nil }
            return recording.id
        }
        for id in interrupted { setStatus(id, .pending, error: "上次整理中断，原文与已保存校对决定保留") }
    }

    nonisolated static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RecordingHelper", isDirectory: true)
    }

    // MARK: Queries (live items only)

    private func ensureCaches() {
        guard cachesDirty else { return }
        cachesDirty = false
        var gone = Set<String>()
        for row in items.values {
            if case .recording(let r) = row.body, r.isDeleted { gone.insert(r.id) }
        }
        cachedRecordings = items.values.compactMap { row -> (Recording, TimeInterval, Int)? in
            guard case .recording(let r) = row.body, !r.isDeleted else { return nil }
            let ts = r.date?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
            return (r, ts, row.order)
        }.sorted { a, b in
            a.1 != b.1 ? a.1 > b.1 : a.2 > b.2
        }.map(\.0)
        let orderedTodos = items.values.compactMap { item -> (Todo, Int)? in
            guard case .todo(let t) = item.body, !t.isDeleted, !(t.recordingId.map(gone.contains) ?? false) else { return nil }
            return (t, item.order)
        }.sorted { $0.1 > $1.1 }.map(\.0)
        cachedTodos = orderedTodos
        var byRecording: [String: [Todo]] = [:]
        for t in orderedTodos {
            if let rid = t.recordingId { byRecording[rid, default: []].append(t) }
        }
        cachedTodosByRecording = byRecording
    }

    var recordings: [Recording] {
        ensureCaches()
        return cachedRecordings
    }

    var todos: [Todo] {
        ensureCaches()
        return cachedTodos
    }

    func recording(_ id: String) -> Recording? {
        if case .recording(let r)? = items[id]?.body { return r } else { return nil }
    }
    func todo(_ id: String) -> Todo? {
        if case .todo(let t)? = items[id]?.body { return t } else { return nil }
    }
    func local(_ id: String) -> LocalMeta? { items[id]?.local }
    func todos(for recordingId: String) -> [Todo] {
        ensureCaches()
        return cachedTodosByRecording[recordingId] ?? []
    }
    func todosGroupedByRecording() -> [String: [Todo]] {
        ensureCaches()
        return cachedTodosByRecording
    }

    // MARK: Mutation batching

    /// Coalesces many row changes into one UI invalidation and one debounced save.
    func batch<T>(_ body: () throws -> T) rethrows -> T {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0 { flushIfNeeded() }
        }
        return try body()
    }

    private func noteMutation(save: Bool = true, localChange: Bool = false) {
        pendingPublish = true
        if save { pendingSave = true }
        if localChange { pendingLocalChange = true }
        if batchDepth == 0 { flushIfNeeded() }
    }

    private func flushIfNeeded() {
        guard pendingPublish else { return }
        let save = pendingSave
        let local = pendingLocalChange
        pendingPublish = false
        pendingSave = false
        pendingLocalChange = false
        cachesDirty = true
        revision &+= 1
        if save { scheduleSave() }
        if local { onLocalChange?() }
    }

    private static func contentChanged(from old: ItemBody?, to new: ItemBody) -> Bool {
        switch (old, new) {
        case (nil, _): return true
        case (.recording(let a), .recording(let b)):
            return a.title != b.title || a.text != b.text || a.summary != b.summary || a.isDeleted != b.isDeleted
        case (.todo(let a), .todo(let b)):
            return a.title != b.title || a.recordingId != b.recordingId || a.isDeleted != b.isDeleted
        default: return true
        }
    }

    // MARK: Writes

    func put(_ body: ItemBody, local: LocalMeta? = nil, keepLocal: Bool = true) {
        let id = body.id
        let oldBody = items[id]?.body
        if var existing = items[id] {
            existing.body = body
            existing.version += 1
            existing.dirty = true
            if !keepLocal || local != nil { existing.local = local }
            items[id] = existing
        } else {
            items[id] = StoredItem(body: body, version: 1, rev: 0, dirty: true, order: nextOrder, local: local)
            nextOrder += 1
        }
        if Self.contentChanged(from: oldBody, to: body) { contentRevision &+= 1 }
        noteMutation(save: true, localChange: true)
    }

    func setLocal(_ id: String, _ change: (inout LocalMeta) -> Void) {
        guard var item = items[id] else { return }
        var meta = item.local ?? LocalMeta()
        change(&meta)
        item.local = meta
        items[id] = item
        noteMutation(save: true)
    }

    func update(recording id: String, _ change: (inout Recording) -> Void) {
        guard var r = recording(id) else { return }
        change(&r)
        put(.recording(r))
    }

    func update(todo id: String, _ change: (inout Todo) -> Void) {
        guard var t = todo(id) else { return }
        change(&t)
        put(.todo(t))
    }

    /// Creates a recording that waits for on-device transcription.
    @discardableResult
    func addAudioRecording(key: String, title: String, occurredAt: Date, audioFile: String, duration: Double?, source: String) -> String {
        let id = Ids.recording(key: key)
        if let existing = recording(id), !existing.isDeleted { return id }
        let safeTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        let r = Recording(id: id, title: safeTitle.isEmpty ? "录音" : safeTitle, text: "", polished: nil, summary: "", occurredAt: Dates.string(occurredAt),
                          status: .pending, error: "", createdAt: Dates.nowMillis, ownerDevice: ownerDevice, deleted: nil)
        put(.recording(r), local: LocalMeta(audioFile: audioFile, duration: duration, needsTranscription: true, transcribeError: nil, source: source), keepLocal: false)
        return id
    }

    @discardableResult
    func addTextRecording(key: String, title: String, text: String, occurredAt: Date, source: String) -> String {
        let id = Ids.recording(key: key)
        if let existing = recording(id), !existing.isDeleted { return id }
        let safeTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        let r = Recording(id: id, title: safeTitle.isEmpty ? "文字记录" : safeTitle, text: text, polished: nil, summary: "", occurredAt: Dates.string(occurredAt),
                          status: .pending, error: "", createdAt: Dates.nowMillis, ownerDevice: ownerDevice, deleted: nil)
        put(.recording(r), local: LocalMeta(audioFile: nil, duration: nil, needsTranscription: false, transcribeError: nil, source: source), keepLocal: false)
        return id
    }

    func setStatus(_ id: String, _ status: RecordingStatus, error: String = "") {
        update(recording: id) { r in
            if status == .pending { r.ownerDevice = ownerDevice }
            r.status = status; r.error = error
        }
    }

    private static func normalizedTodoTitle(_ title: String) -> String {
        let compact = title.lowercased().components(separatedBy: .whitespacesAndNewlines).joined()
        let normalized = compact.trimmingCharacters(in: CharacterSet(charactersIn: "。！？!?；;，,."))
        return normalized.isEmpty ? compact : normalized
    }

    func applyAnalysis(_ id: String, result: AnalysisResult) {
        batch {
        update(recording: id) { r in r.summary = result.summary; r.status = .ready; r.error = "" }
        setLocal(id) { meta in
            if !result.rawTrace.isEmpty { meta.analysisTrace = result.rawTrace }
            if !result.modelLabel.isEmpty { meta.analysisModel = result.modelLabel }
            if !result.stats.isEmpty { meta.analysisStats = result.stats }
            meta.quickExtracted = result.quickExtracted
        }
        var existingByTitle: [String: Todo] = [:]
        for row in items.values {
            guard case .todo(let todo) = row.body, todo.recordingId == id else { continue }
            let key = Self.normalizedTodoTitle(todo.title)
            if let retained = existingByTitle[key], retained.isDeleted || retained.done || retained.reviewed == true { continue }
            existingByTitle[key] = todo
        }
        let targetIDs = result.todos.map { existingByTitle[Self.normalizedTodoTitle($0.title)]?.id ?? Ids.todo(recordingId: id, title: $0.title) }
        let retainedIDs = Set(targetIDs)
        for old in todos(for: id) where old.reviewed == false && !old.done && !retainedIDs.contains(old.id) { delete(old.id) }
        for (draft, tid) in zip(result.todos, targetIDs) {
            if let existing = todo(tid) {
                if existing.isDeleted {
                    guard local(tid)?.deletedWithRecording == true else { continue }
                } else {
                    if !existing.done && existing.reviewed == false {
                        update(todo: tid) { $0.title = String(draft.title.prefix(300)); $0.due = draft.due; $0.category = draft.category; $0.evidence = draft.evidence }
                    }
                    continue
                }
            }
            var meta = local(tid); meta?.deletedWithRecording = nil
            put(.todo(Todo(id: tid, title: String(draft.title.prefix(300)), due: draft.due, evidence: draft.evidence, recordingId: id, done: false,
                          reviewed: false, createdAt: Dates.nowMillis, deleted: nil, category: draft.category)), local: meta)
        }
        }
    }

    @discardableResult
    func addTodo(title: String, due: String = "", category: String = "") -> String {
        let id = Ids.manualTodo()
        let safeTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        put(.todo(Todo(id: id, title: safeTitle, due: String(due.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)),
                       evidence: nil, recordingId: nil, done: false, reviewed: true, createdAt: Dates.nowMillis, deleted: nil, category: category)))
        return id
    }

    func setDone(_ id: String, _ done: Bool) { update(todo: id) { $0.done = done; $0.reviewed = true } }
    func markReviewed(_ id: String) { if todo(id)?.reviewed == false { update(todo: id) { $0.reviewed = true } } }

    /// Tombstone instead of removing the row, so every synced device learns about it.
    func delete(_ id: String) {
        guard let item = items[id] else { return }
        batch {
        switch item.body {
        case .recording(var r):
            r.deleted = true
            put(.recording(r))
            tombstoneChildren(of: id)
            try? CorrectionStore(directory: fileURL.deletingLastPathComponent().appendingPathComponent("Corrections")).remove(id)
            if let file = item.local?.audioFile { try? FileManager.default.removeItem(at: AudioFiles.url(file)) }
        case .todo(var t):
            t.deleted = true
            put(.todo(t))
            setLocal(t.id) { $0.deletedWithRecording = false }
        }
        }
    }

    private func tombstoneChildren(of id: String) {
        let children = items.values.compactMap { row -> Todo? in
            guard case .todo(let t) = row.body, t.recordingId == id, !t.isDeleted else { return nil }
            return t
        }
        for var child in children {
            child.deleted = true
            var meta = local(child.id) ?? LocalMeta(); meta.deletedWithRecording = true
            put(.todo(child), local: meta)
        }
    }

    // MARK: Sync bookkeeping

    /// Up to 50 dirty rows. Recordings still waiting for transcription are held back.
    func pending() -> [SyncChange] {
        items.values.filter { $0.dirty && !($0.local?.needsTranscription ?? false) }
            .sorted { $0.order < $1.order }.prefix(50)
            .map { SyncChange(id: $0.body.id, kind: $0.body.kind, body: $0.body, localVersion: $0.version, baseRev: $0.rev) }
    }

    func hasPending() -> Bool { items.values.contains { $0.dirty && !($0.local?.needsTranscription ?? false) } }

    func receive(_ item: ServerItem, sentVersion: Int? = nil, conflict: Bool = false) {
        let existing = items[item.id]
        let oldRev = existing?.rev ?? 0
        if item.rev < oldRev { return }
        if let existing, existing.dirty, sentVersion == nil || existing.version != sentVersion {
            // Edits made during the request must not be overwritten by its acknowledgement.
            items[item.id]?.rev = item.rev
        } else {
            if conflict, let existing { conflicts.append(Conflict(id: item.id, body: existing.body, createdAt: Dates.nowMillis)) }
            if Self.contentChanged(from: existing?.body, to: item.body) { contentRevision &+= 1 }
            if var row = existing {
                row.body = item.body; row.version += 1; row.rev = item.rev; row.dirty = false
                items[item.id] = row
            } else {
                items[item.id] = StoredItem(body: item.body, version: 1, rev: item.rev, dirty: false, order: nextOrder, local: nil)
                nextOrder += 1
            }
            if case .recording(let recording) = item.body, recording.isDeleted { tombstoneChildren(of: recording.id) }
        }
        noteMutation(save: true)
    }

    func resetSync() {
        for key in items.keys { items[key]?.rev = 0; items[key]?.version += 1; items[key]?.dirty = true }
        syncState = nil
        noteMutation(save: true)
    }

    /// Revisions and receipts belong to a hub. A connection change requires a full reconciliation.
    func beginSync(connection: String) throws -> Int {
        if syncState?.connection != connection {
            let previous = snapshot()
            let previousContentRevision = contentRevision
            resetSync()
            syncState = SyncState(connection: connection, cursor: 0)
            saveTask?.cancel()
            do { try saveDurably() } catch {
                restore(previous, contentRevision: previousContentRevision)
                throw error
            }
        }
        return syncState?.cursor ?? 0
    }

    /// Items and cursor are committed in one atomic snapshot; a failed write never skips a page.
    func receivePage(_ page: [ServerItem], cursor: Int, connection: String) throws {
        guard let old = syncState, old.connection == connection, cursor >= old.cursor else {
            throw AnalysisError.message("同步连接或游标已改变，请重新同步")
        }
        let previous = snapshot()
        let previousContentRevision = contentRevision
        do {
            try batch {
                for item in page { receive(item) }
                syncState = SyncState(connection: connection, cursor: cursor)
                saveTask?.cancel()
                try saveDurably()
            }
        } catch {
            restore(previous, contentRevision: previousContentRevision)
            throw error
        }
    }

    private func snapshot() -> Snapshot {
        Snapshot(items: items, conflicts: conflicts, nextOrder: nextOrder, syncState: syncState)
    }

    private func restore(_ previous: Snapshot, contentRevision previousContentRevision: UInt64) {
        items = previous.items; conflicts = previous.conflicts; nextOrder = previous.nextOrder; syncState = previous.syncState
        contentRevision = previousContentRevision
        noteMutation(save: true)
    }

    // MARK: Export and persistence

    func exportJSON() throws -> Data {
        struct Export: Encodable { let schema = 2; let recordings: [Recording]; let todos: [Todo]; let conflicts: [Conflict] }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(Export(recordings: recordings, todos: todos, conflicts: conflicts))
    }

    struct BackupImportSummary: Equatable {
        let recordingsImported: Int
        let todosImported: Int
        let skippedOrDone: Int
    }

    /// Restores recordings and todos from an exported JSON backup (v2 or v1), skipping duplicate or already-handled items.
    @discardableResult
    func importBackupJSON(_ data: Data) throws -> BackupImportSummary {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "RecordingHelper", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的 JSON 备份格式"])
        }
        return batch {
        let inRecs = root["recordings"] as? [[String: Any]] ?? []
        let inTodos = root["todos"] as? [[String: Any]] ?? []
        var recImported = 0
        var todoImported = 0
        var skipped = 0
        var idRemap: [String: String] = [:]

        for raw in inRecs {
            let rawId = (raw["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (raw["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (raw["text"] as? String ?? raw["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let polished = (raw["polished"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (raw["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let occurredAt = (raw["occurredAt"] as? String ?? raw["recorded_at"] as? String ?? Dates.string(Date()))
            let deleted = (raw["deleted"] as? Bool) ?? false
            let statusStr = (raw["status"] as? String) ?? (summary.isEmpty ? (text.isEmpty ? "pending" : "ready") : "ready")
            let status = RecordingStatus(rawValue: statusStr) ?? (summary.isEmpty ? .pending : .ready)
            let incomingId = rawId.hasPrefix("rec-") ? rawId : Ids.recording(key: rawId.isEmpty ? "\(title)|\(occurredAt)" : rawId)
            if !rawId.isEmpty { idRemap[rawId] = incomingId }

            if var existing = recording(incomingId) {
                var changed = false
                if existing.isDeleted && !deleted { existing.deleted = nil; changed = true }
                if existing.text.isEmpty && !text.isEmpty { existing.text = text; changed = true }
                if (existing.polished ?? "").isEmpty, let p = polished, !p.isEmpty { existing.polished = p; changed = true }
                if (existing.summary ?? "").isEmpty && !summary.isEmpty { existing.summary = summary; changed = true }
                if existing.status != .ready && status == .ready { existing.status = .ready; changed = true }
                if changed {
                    put(.recording(existing))
                    recImported += 1
                }
            } else if !text.isEmpty || !summary.isEmpty || deleted {
                let created = (raw["createdAt"] as? Double) ?? Dates.nowMillis
                let rawOwner = (raw["ownerDevice"] as? String) ?? ""
                let owner = rawOwner.isEmpty ? ownerDevice : rawOwner
                let r = Recording(
                    id: incomingId,
                    title: title.isEmpty ? "录音记录" : String(title.prefix(300)),
                    text: text,
                    polished: polished,
                    summary: summary,
                    occurredAt: occurredAt,
                    status: status,
                    error: (raw["error"] as? String) ?? "",
                    createdAt: created,
                    ownerDevice: owner,
                    deleted: deleted ? true : nil
                )
                put(.recording(r), local: LocalMeta(audioFile: nil, duration: nil, needsTranscription: false, transcribeError: nil, source: "backup"), keepLocal: false)
                recImported += 1
            }
        }

        var processedNorms = Set<String>()
        for item in items.values {
            if case .todo(let t) = item.body {
                let n = Self.normalizedTodoTitle(t.title)
                if !n.isEmpty && (t.done || t.reviewed == true || t.isDeleted) {
                    processedNorms.insert("\(t.recordingId ?? "")|\(n)")
                }
            }
        }

        for raw in inTodos {
            let title = (raw["title"] as? String ?? raw["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { continue }
            let norm = Self.normalizedTodoTitle(title)
            let rawRecId = (raw["recordingId"] as? String ?? raw["recording_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let recId = idRemap[rawRecId] ?? rawRecId
            let rawId = (raw["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tid = rawId.hasPrefix("todo-") ? rawId : Ids.todo(recordingId: recId, title: title)
            let v1Status = (raw["status"] as? String) ?? ""
            let inDone = (raw["done"] as? Bool == true) || v1Status == "done"
            let inDeleted = (raw["deleted"] as? Bool == true) || v1Status == "rejected" || v1Status == "dropped"
            let inReviewed = (raw["reviewed"] as? Bool == true) || inDone || inDeleted

            if var existing = todo(tid) {
                let mergedDone = existing.done || inDone
                let mergedDeleted = existing.isDeleted || inDeleted
                let mergedReviewed = (existing.reviewed ?? false) || inReviewed
                if mergedDone || mergedDeleted || mergedReviewed { skipped += 1 }
                if mergedDone != existing.done || mergedDeleted != existing.isDeleted || mergedReviewed != (existing.reviewed ?? false) {
                    existing.done = mergedDone
                    if mergedDeleted { existing.deleted = true }
                    existing.reviewed = mergedReviewed
                    put(.todo(existing))
                    todoImported += 1
                }
            } else {
                if !inDone && !inDeleted && processedNorms.contains("\(recId)|\(norm)") {
                    skipped += 1
                    continue
                }
                if inDone || inDeleted || inReviewed {
                    skipped += 1
                    if !norm.isEmpty { processedNorms.insert("\(recId)|\(norm)") }
                }
                let due = (raw["due"] as? String ?? raw["deadline"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let evidence = raw["evidence"] as? String
                let category = (raw["category"] as? String) ?? ""
                let created = (raw["createdAt"] as? Double) ?? Dates.nowMillis
                let t = Todo(
                    id: tid,
                    title: String(title.prefix(300)),
                    due: String(due.prefix(100)),
                    evidence: evidence,
                    recordingId: recId.isEmpty ? nil : recId,
                    done: inDone,
                    reviewed: inReviewed,
                    createdAt: created,
                    deleted: inDeleted ? true : nil,
                    category: category
                )
                put(.todo(t))
                todoImported += 1
            }
        }
        saveNow()
        return BackupImportSummary(recordingsImported: recImported, todosImported: todoImported, skippedOrDone: skipped)
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let snap = self.snapshot()
            let url = self.fileURL
            await Self.persistAsync(snap, to: url)
        }
    }

    nonisolated private static func persist(_ snap: Snapshot, to url: URL) throws {
        let data = try JSONEncoder().encode(snap)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    nonisolated private static func persistAsync(_ snap: Snapshot, to url: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            saveQueue.async {
                do { try persist(snap, to: url) } catch { print("store save failed: \(error)") }
                continuation.resume()
            }
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        do { try saveDurably() } catch {
            print("store save failed: \(error)")
        }
    }

    func saveDurably() throws {
        let snap = snapshot()
        let url = fileURL
        try Self.saveQueue.sync { try Self.persist(snap, to: url) }
    }
}

enum AudioFiles {
    static var directory: URL {
        let dir = Store.supportDirectory.appendingPathComponent("Audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static func url(_ name: String) -> URL { directory.appendingPathComponent(name) }
}

import Foundation
import Combine

/// Roster data is local-only, excluded from backup and from Store's text-sync payload.
/// Supports zero-config automatic extraction and alias learning from recordings, summaries, todos, and AI corrections.
@MainActor
final class PeopleLibrary: ObservableObject {
    static let shared = PeopleLibrary()
    @Published private(set) var catalog = PeopleCatalog.empty
    @Published private(set) var loadError: String?
    private let directory: URL
    private var file: URL { directory.appendingPathComponent("people-v1.json") }
    private var lastOrganizedContentRevision: UInt64?

    init(directory: URL? = nil) {
        self.directory = directory ?? Store.supportDirectory.appendingPathComponent("Knowledge", isDirectory: true)
        do {
            if FileManager.default.fileExists(atPath: file.path) { catalog = try PeopleCatalog.decode(Data(contentsOf: file)) }
        } catch { loadError = "人物资料无法读取，已停止修改以保护原文件：\(error.localizedDescription)" }
    }
    func snapshot() throws -> PeopleCatalog {
        if let loadError { throw AnalysisError.message(loadError) }
        return catalog
    }
    func importJSON(_ data: Data) throws -> Int {
        let old = try snapshot()
        let next = try old.merging(PeopleCatalog.decode(data))
        try persist(next)
        return next.people.count - old.people.count
    }
    func put(expected: KnownPerson?, name: String, type: String, notes: String) throws {
        let old = try snapshot()
        let current = old.people.first { $0.id == expected?.id }
        guard current == expected else { throw AnalysisError.message("人物资料已改变，请刷新后编辑") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let person = KnownPerson(id: expected?.id ?? UUID().uuidString, name: trimmed, type: type, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines), aliases: (current?.aliases ?? []).filter { $0.value != trimmed })
        try persist(PeopleCatalog(people: old.people.filter { $0.id != person.id } + [person]))
    }
    func alias(personID: String, expectedName: String, value: String, confirmed: Bool?) throws {
        var people = try snapshot().people
        guard let index = people.firstIndex(where: { $0.id == personID }), people[index].name == expectedName else { throw AnalysisError.message("人物或规范名已改变，请刷新后核对") }
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        people[index].aliases.removeAll { $0.value == value }
        if let confirmed { people[index].aliases.append(PersonAlias(value, confirmed: confirmed)) }
        try persist(PeopleCatalog(people: people))
    }
    func remove(expected: KnownPerson) throws {
        let old = try snapshot()
        guard old.people.first(where: { $0.id == expected.id }) == expected else { throw AnalysisError.message("人物资料已改变，请刷新后再删除") }
        try persist(PeopleCatalog(people: old.people.filter { $0.id != expected.id }))
    }

    // MARK: - Automatic People & Alias Organization

    nonisolated private static let stopNames: Set<String> = [
        "说话人", "未知", "本人", "自己", "对方", "客户", "领导", "同事", "大家", "我们", "你们", "他们",
        "今天", "明天", "后天", "昨天", "下周", "本周", "上午", "下午", "晚上", "会议", "录音", "电话",
        "项目", "报告", "方案", "问题", "情况", "工作", "事情", "资料", "文件", "系统", "平台", "可以",
        "需要", "安排", "确认", "提交", "准备", "联系", "回复", "修改", "核对", "跟进", "沟通", "完成",
        "处理", "这个", "那个", "什么", "怎么", "因为", "所以", "如果", "但是", "然后", "或者", "以及"
    ]

    nonisolated private static let actionPersonRegex = try? NSRegularExpression(
        pattern: "(?:与|向|给|找|请|让|联系|对接|发给|汇报给|询问|通知|配合|转告|协同)([\\u4e00-\\u9fa5]{2,4}?)(?:确认|说明|对接|汇报|沟通|商量|发|交|提供|核对|处理|安排|讨论|跟进|落实|那边|这里|老师|主任|总|经理|工|哥|姐|博士|[，。；、\\s])"
    )
    nonisolated private static let titledPersonRegex = try? NSRegularExpression(
        pattern: "([\\u4e00-\\u9fa5]{1,3}(?:主任|老师|经理|局长|处长|科长|院长|博士|工|总))"
    )
    nonisolated private static let speakerLineRegex = try? NSRegularExpression(
        pattern: "(?m)^(?:疑似)?([\\u4e00-\\u9fa5]{2,4})\\s*[：:]"
    )

    nonisolated private static func isValidPersonName(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...6).contains(s.count), !stopNames.contains(s) else { return false }
        guard !s.contains(where: { $0.isNumber || $0.isWhitespace || $0.isPunctuation }) else { return false }
        for badPrefix in ["说话人", "未命名", "录音", "通话", "会议", "语音", "待办", "纪要", "今天", "明天", "本周", "下周", "关于", "目前", "后续"] {
            if s.hasPrefix(badPrefix) { return false }
        }
        return true
    }

    /// Automatically extracts contacts, speakers, and colleagues from recordings, todos, and voiceprints,
    /// discovers homophone aliases in transcripts, and persists them into `PeopleLibrary`.
    @discardableResult
    func autoOrganize(store: Store, force: Bool = false) -> (addedPeople: Int, addedAliases: Int) {
        guard loadError == nil else { return (0, 0) }
        if !force, lastOrganizedContentRevision == store.contentRevision { return (0, 0) }
        lastOrganizedContentRevision = store.contentRevision
        let res = Self.computeAutoOrganize(
            existingPeople: catalog.people,
            recordings: store.recordings,
            todos: store.todos,
            todosByRecording: store.todosGroupedByRecording()
        )
        if res.addedPeople > 0 || res.addedAliases > 0 {
            try? persist(PeopleCatalog(people: res.people))
        }
        return (res.addedPeople, res.addedAliases)
    }

    /// Runs the heavy regex and pinyin alias scan off `@MainActor`, then merges any new discoveries back safely.
    @discardableResult
    func autoOrganizeInBackground(store: Store, force: Bool = false) async -> (addedPeople: Int, addedAliases: Int) {
        guard loadError == nil else { return (0, 0) }
        let rev = store.contentRevision
        if !force, lastOrganizedContentRevision == rev { return (0, 0) }
        lastOrganizedContentRevision = rev
        let existing = catalog.people
        let recordings = store.recordings
        let todos = store.todos
        let todosByRecording = store.todosGroupedByRecording()
        let computed = await Task.detached(priority: .utility) {
            PeopleLibrary.computeAutoOrganize(
                existingPeople: existing,
                recordings: recordings,
                todos: todos,
                todosByRecording: todosByRecording
            )
        }.value
        guard loadError == nil, computed.addedPeople > 0 || computed.addedAliases > 0 else {
            return (0, 0)
        }
        // Merge discovered additions into current catalog so concurrent user edits are preserved.
        var byName: [String: KnownPerson] = Dictionary(uniqueKeysWithValues: catalog.people.map { ($0.name, $0) })
        let beforePeople = byName.count
        let beforeAliases = byName.values.reduce(0) { $0 + $1.aliases.count }
        for person in computed.people {
            if var cur = byName[person.name] {
                if cur.notes.isEmpty && !person.notes.isEmpty { cur.notes = person.notes }
                for alias in person.aliases where cur.aliases.count < 36 {
                    if let idx = cur.aliases.firstIndex(where: { $0.value == alias.value }) {
                        if alias.confirmed && !cur.aliases[idx].confirmed {
                            cur.aliases[idx] = PersonAlias(alias.value, confirmed: true)
                        }
                    } else {
                        cur.aliases.append(alias)
                    }
                }
                byName[person.name] = cur
            } else if byName.count < 480 {
                byName[person.name] = person
            }
        }
        let merged = Array(byName.values).sorted { $0.name < $1.name }
        let addedPeople = max(0, merged.count - beforePeople)
        let addedAliases = max(0, merged.reduce(0) { $0 + $1.aliases.count } - beforeAliases)
        if addedPeople > 0 || addedAliases > 0 {
            try? persist(PeopleCatalog(people: merged))
        }
        return (addedPeople, addedAliases)
    }

    nonisolated private static func computeAutoOrganize(
        existingPeople: [KnownPerson],
        recordings: [Recording],
        todos: [Todo],
        todosByRecording: [String: [Todo]]
    ) -> (people: [KnownPerson], addedPeople: Int, addedAliases: Int) {
        var byName: [String: KnownPerson] = Dictionary(uniqueKeysWithValues: existingPeople.map { ($0.name, $0) })
        let initialPeopleCount = byName.count
        let initialAliasCount = byName.values.reduce(0) { $0 + $1.aliases.count }

        func upsertPerson(name rawName: String, note: String, alias: String? = nil, confirmed: Bool = true) {
            let cleanName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidPersonName(cleanName), byName.count < 480 else { return }
            let cleanNote = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
            var person = byName[cleanName] ?? KnownPerson(
                id: "auto-" + String(TranscriptCorrections.hash(cleanName).prefix(16)),
                name: cleanName,
                type: "person",
                notes: cleanNote,
                aliases: []
            )
            if person.notes.isEmpty && !cleanNote.isEmpty {
                person.notes = cleanNote
            } else if !cleanNote.isEmpty && !person.notes.contains(cleanNote) && person.notes.utf16.count + cleanNote.utf16.count + 3 <= 280 {
                person.notes = person.notes + "；" + cleanNote
            }
            if let rawAlias = alias?.trimmingCharacters(in: .whitespacesAndNewlines),
               (2...8).contains(rawAlias.count), rawAlias != cleanName, !Self.stopNames.contains(rawAlias),
               person.aliases.count < 36 {
                if let idx = person.aliases.firstIndex(where: { $0.value == rawAlias }) {
                    if confirmed && !person.aliases[idx].confirmed {
                        person.aliases[idx] = PersonAlias(rawAlias, confirmed: true)
                    }
                } else {
                    person.aliases.append(PersonAlias(rawAlias, confirmed: confirmed))
                }
            }
            byName[cleanName] = person
        }

        // 1. WorkingMemory entity snapshot (from call titles & project attribution)
        let wm = WorkingMemory.buildSnapshot(recordings: recordings, todos: todos)
        for entity in wm.entities {
            let projNote = entity.projects.isEmpty ? "通话联系人（共 \(entity.recordingCount) 段录音）" : "关联：\(entity.projects.joined(separator: "、"))（\(entity.recordingCount) 段录音）"
            upsertPerson(name: entity.name, note: projNote)
        }

        // 2. Extract from recording titles, speaker tags, summaries, and todos
        for rec in recordings {
            let proj = WorkingMemory.inferProject(title: rec.title, summary: rec.summary ?? "")
            if let contact = WorkingMemory.contactFromTitle(rec.title) {
                upsertPerson(name: contact, note: proj)
            }
            if let rx = Self.speakerLineRegex, !rec.text.isEmpty {
                let ns = rec.text as NSString
                for m in rx.matches(in: rec.text, range: NSRange(location: 0, length: min(ns.length, 20_000))) {
                    if m.numberOfRanges > 1 {
                        let spk = ns.substring(with: m.range(at: 1))
                        upsertPerson(name: spk, note: proj)
                    }
                }
            }
            let recTodos = todosByRecording[rec.id] ?? []
            let corpus = (rec.summary ?? "") + "\n" + recTodos.map(\.title).joined(separator: "\n")
            if !corpus.isEmpty {
                let ns = corpus as NSString
                let fullRange = NSRange(location: 0, length: ns.length)
                if let rx = Self.actionPersonRegex {
                    for m in rx.matches(in: corpus, range: fullRange) where m.numberOfRanges > 1 {
                        upsertPerson(name: ns.substring(with: m.range(at: 1)), note: proj)
                    }
                }
                if let rx = Self.titledPersonRegex {
                    for m in rx.matches(in: corpus, range: fullRange) where m.numberOfRanges > 1 {
                        upsertPerson(name: ns.substring(with: m.range(at: 1)), note: proj)
                    }
                }
            }
        }

        // 3. Phonetic homophone alias discovery in transcripts for known 2-3 char Chinese names
        let knownNames = Array(byName.keys).filter { (2...3).contains($0.count) }
        if !knownNames.isEmpty {
            var pinyinCache: [String: String] = [:]
            func cachedPinyin(_ text: String) -> String {
                if let hit = pinyinCache[text] { return hit }
                let py = PeopleCatalog.pronunciation(text)
                pinyinCache[text] = py
                return py
            }
            var pinyinToCanonical: [String: [String]] = [:]
            for name in knownNames {
                let py = cachedPinyin(name)
                if py.count >= 4 {
                    pinyinToCanonical[py, default: []].append(name)
                }
            }
            let uniquePinyin: [String: (name: String, length: Int)] = Dictionary(uniqueKeysWithValues:
                pinyinToCanonical.compactMap { py, owners in
                    guard owners.count == 1 else { return nil }
                    return (py, (owners[0], owners[0].count))
                }
            )
            if !uniquePinyin.isEmpty {
                var charPinyinCache: [Character: String] = [:]
                func charPinyin(_ c: Character) -> String {
                    if let cached = charPinyinCache[c] { return cached }
                    let py = PeopleCatalog.pronunciation(String(c))
                    charPinyinCache[c] = py
                    return py
                }
                for rec in recordings.prefix(40) where !rec.text.isEmpty {
                    let chars = Array(rec.text.prefix(6000))
                    guard chars.count >= 2 else { continue }
                    let limit = chars.count
                    let han = chars.map { ("\u{4E00}"..."\u{9FFF}").contains($0) }
                    var pinyins = [String](repeating: "", count: limit)
                    for i in 0..<limit where han[i] {
                        pinyins[i] = charPinyin(chars[i])
                    }
                    for i in 0..<limit where han[i] {
                        let p1 = pinyins[i]
                        guard !p1.isEmpty else { continue }
                        if i + 1 < limit, han[i + 1] {
                            let py2 = p1 + pinyins[i + 1]
                            if let target = uniquePinyin[py2], target.length == 2 {
                                let slice = String(chars[i...i + 1])
                                if !Self.stopNames.contains(slice), target.name != slice {
                                    upsertPerson(name: target.name, note: "", alias: slice, confirmed: true)
                                }
                            }
                        }
                        if i + 2 < limit, han[i + 2] {
                            let py3 = p1 + pinyins[i + 1] + pinyins[i + 2]
                            if let target = uniquePinyin[py3], target.length == 3 {
                                let slice = String(chars[i...i + 2])
                                if !Self.stopNames.contains(slice), target.name != slice {
                                    upsertPerson(name: target.name, note: "", alias: slice, confirmed: true)
                                }
                            }
                        }
                    }
                }
            }
        }

        let updatedPeople = Array(byName.values).sorted { $0.name < $1.name }
        let addedPeople = max(0, updatedPeople.count - initialPeopleCount)
        let totalAliases = updatedPeople.reduce(0) { $0 + $1.aliases.count }
        let addedAliases = max(0, totalAliases - initialAliasCount)
        return (updatedPeople, addedPeople, addedAliases)
    }

    /// Learns person/alias edits from an AI correction document into `PeopleLibrary` and auto-accepts
    /// non-conflicting corrections so the user never has to manually review or confirm each edit.
    func autoLearnAndAccept(document: TranscriptCorrections.Document, source: String, contextNote: String) -> TranscriptCorrections.Document {
        var byName: [String: KnownPerson] = Dictionary(uniqueKeysWithValues: catalog.people.map { ($0.name, $0) })
        var catalogChanged = false

        for edit in document.edits {
            if edit.kind == "person" && Self.isValidPersonName(edit.after) && (2...8).contains(edit.before.count) && edit.before != edit.after {
                var person = byName[edit.after] ?? KnownPerson(
                    id: edit.personId.isEmpty ? ("auto-" + String(TranscriptCorrections.hash(edit.after).prefix(16))) : edit.personId,
                    name: edit.after,
                    type: "person",
                    notes: String(contextNote.prefix(160)),
                    aliases: []
                )
                if !person.aliases.contains(where: { $0.value == edit.before }) && person.aliases.count < 36 {
                    person.aliases.append(PersonAlias(edit.before, confirmed: true))
                    catalogChanged = true
                } else if let idx = person.aliases.firstIndex(where: { $0.value == edit.before }), !person.aliases[idx].confirmed {
                    person.aliases[idx] = PersonAlias(edit.before, confirmed: true)
                    catalogChanged = true
                }
                if byName[edit.after] == nil { catalogChanged = true }
                byName[edit.after] = person
            }
        }
        if catalogChanged, loadError == nil {
            let updatedPeople = Array(byName.values).sorted { $0.name < $1.name }
            try? persist(PeopleCatalog(people: updatedPeople))
        }

        // Auto-promote pending edits (and blocked person edits whose only block reason was missing catalog entry) to accepted
        var updatedEdits = document.edits
        for i in updatedEdits.indices {
            let e = updatedEdits[i]
            if e.status == "pending" {
                updatedEdits[i].status = "accepted"
            } else if e.status == "blocked" && e.kind == "person" && Self.isValidPersonName(e.after) && !e.reason.contains("说话人身份标签") {
                updatedEdits[i].status = "accepted"
            }
        }
        let promoted = TranscriptCorrections.Document(sourceHash: document.sourceHash, model: document.model, edits: updatedEdits)
        if (try? promoted.validate(source)) != nil {
            return promoted
        }
        return document
    }

    private func persist(_ next: PeopleCatalog) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        try next.encode().write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try next.encode().write(to: file, options: .atomic)
        #endif
        var destination = file; try destination.setResourceValues(values)
        catalog = next
    }
}

import Foundation

struct PersonAlias: Codable, Equatable, Sendable {
    let value: String
    let confirmed: Bool
    init(_ value: String, confirmed: Bool = false) { self.value = value; self.confirmed = confirmed }
}
struct KnownPerson: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var type: String = "person"
    var notes: String = ""
    var aliases: [PersonAlias] = []
}

struct PeopleCatalog: Equatable, Sendable {
    let people: [KnownPerson]
    private let sounds: [String: [String]]
    private let fuzzySounds: [String: [String]]
    static let empty = PeopleCatalog(validatedPeople: [])
    private init(validatedPeople: [KnownPerson]) {
        people = validatedPeople
        sounds = Dictionary(uniqueKeysWithValues: validatedPeople.map { person in
            (person.id, ([person.name] + person.aliases.filter(\.confirmed).map(\.value)).map(Self.pronunciation))
        })
        fuzzySounds = sounds.mapValues { $0.map(Self.soundKey) }
    }
    init(people: [KnownPerson]) throws {
        guard people.count <= 500, Set(people.map(\.id)).count == people.count else { throw AnalysisError.message("人物数量超限或编号重复") }
        for p in people {
            guard (1...100).contains(p.id.utf16.count), (1...80).contains(p.name.utf16.count), p.name == p.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  p.notes.utf16.count <= 300, ["person", "org", "term"].contains(p.type), p.aliases.count <= 40,
                  Set(p.aliases.map(\.value)).count == p.aliases.count,
                  p.aliases.allSatisfy({ (1...80).contains($0.value.utf16.count) && $0.value == $0.value.trimmingCharacters(in: .whitespacesAndNewlines) && $0.value != p.name }) else {
                throw AnalysisError.message("人物资料或别名无效")
            }
        }
        self.init(validatedPeople: people)
    }
    static func pronunciation(_ text: String) -> String {
        let latin = (text.applyingTransform(.mandarinToLatin, reverse: false) ?? text).decomposedStringWithCanonicalMapping.replacingOccurrences(of: "u\u{0308}", with: "v")
        return latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
    /// Retrieval hints only; near homophones do not confer identity or alias trust.
    private static func soundKey(_ value: String) -> String {
        value.replacingOccurrences(of: "zh", with: "z").replacingOccurrences(of: "ch", with: "c")
            .replacingOccurrences(of: "sh", with: "s").replacingOccurrences(of: "ang", with: "an")
            .replacingOccurrences(of: "eng", with: "en").replacingOccurrences(of: "ing", with: "in")
    }
    private func roleMatches(_ person: KnownPerson, _ context: String) -> Bool {
        person.notes.components(separatedBy: CharacterSet(charactersIn: " ，、/;；\n")).contains { (2...20).contains($0.utf16.count) && context.contains($0) }
    }
    func candidates(text: String, title: String) -> [KnownPerson] {
        let context = title + "\n" + text
        let spoken = Self.pronunciation(context)
        let fuzzySpoken = Self.soundKey(spoken)
        var ranked: [(person: KnownPerson, score: Int)] = []
        for person in people {
            let sound = sounds[person.id] ?? []
            var score = context.contains(person.name) ? 8 : 0
            if person.aliases.contains(where: { $0.confirmed && context.contains($0.value) }) { score += 6 }
            if sound.contains(where: { $0.count >= 4 && spoken.contains($0) }) { score += 4 }
            else if (fuzzySounds[person.id] ?? []).contains(where: { $0.count >= 4 && fuzzySpoken.contains($0) }) { score += 1 }
            if roleMatches(person, context) { score += 2 }
            if score > 0 { ranked.append((person, score)) }
        }
        ranked.sort { a, b in a.score == b.score ? a.person.id < b.person.id : a.score > b.score }
        return ranked.prefix(12).map { $0.person }
    }
    /// Local dictation hints only: canonical short phrases first, then confirmed aliases.
    func speechHints(title: String = "") -> [String] {
        let preferred = candidates(text: "", title: title)
        let ids = Set(preferred.map(\.id))
        let ordered = preferred + people.filter { !ids.contains($0.id) }.sorted { $0.id < $1.id }
        var result: [String] = []
        var seen = Set<String>()
        for value in ordered.map(\.name) + ordered.flatMap({ $0.aliases.filter(\.confirmed).map(\.value) }) {
            guard result.count < 100 else { break }
            guard (1...32).contains(value.utf16.count), value.rangeOfCharacter(from: .controlCharacters) == nil,
                  seen.insert(value).inserted else { continue }
            result.append(value)
        }
        return result
    }

    func automaticPerson(_ person: KnownPerson, before: String) -> Bool {
        guard !people.contains(where: { $0.id != person.id && $0.name == before }) else { return false }
        let owners = people.filter { $0.name == before || $0.aliases.contains { $0.confirmed && $0.value == before } }
        return owners.count == 1 && owners[0].id == person.id
    }
    func prompt(_ rows: [KnownPerson]) throws -> String {
        let safe = rows.map { person -> KnownPerson in
            var p = person
            p.notes = TranscriptCorrections.clip(p.notes, limit: 80)
            p.aliases = Array(p.aliases.filter(\.confirmed).prefix(4))
            return p
        }
        return String(decoding: try JSONEncoder().encode(safe), as: UTF8.self)
    }
    func encode() throws -> Data {
        struct File: Encodable { let schema = 1; let people: [KnownPerson] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(File(people: people))
    }
    func merging(_ incoming: PeopleCatalog) throws -> PeopleCatalog {
        var rows = people
        for person in incoming.people {
            if let index = rows.firstIndex(where: { $0.id == person.id }) {
                guard rows[index].name == person.name, rows[index].type == person.type else { throw AnalysisError.message("人物编号对应的名称或类型冲突，请先核对") }
                for alias in person.aliases {
                    if let old = rows[index].aliases.firstIndex(where: { $0.value == alias.value }) {
                        rows[index].aliases[old] = PersonAlias(alias.value, confirmed: rows[index].aliases[old].confirmed || alias.confirmed)
                    } else { rows[index].aliases.append(alias) }
                }
                if rows[index].notes.isEmpty { rows[index].notes = person.notes }
            } else { rows.append(person) }
        }
        return try PeopleCatalog(people: rows)
    }
    static func decode(_ data: Data) throws -> PeopleCatalog {
        guard data.count <= 1_048_576 else { throw AnalysisError.message("人物清单超过 1 MiB") }
        let json = try JSONSerialization.jsonObject(with: data)
        if let root = json as? [String: Any], root["people"] != nil {
            guard root["schema"] as? Int == 1 else { throw AnalysisError.message("人物清单版本不支持") }
            struct File: Decodable { let people: [KnownPerson] }
            return try PeopleCatalog(people: JSONDecoder().decode(File.self, from: data).people)
        }
        guard let rows = (json as? [String: Any])?["entities"] as? [[String: Any]] ?? json as? [[String: Any]], rows.count <= 500 else {
            throw AnalysisError.message("人物清单格式无效")
        }
        func legacyID(_ value: Any?) throws -> String {
            if let number = value as? NSNumber { return "legacy-" + number.stringValue }
            if let string = value as? String { return "legacy-" + string }
            throw AnalysisError.message("旧人物编号缺失")
        }
        var people: [KnownPerson] = []
        var merged: [(String, [String])] = []
        for row in rows {
            let id = try legacyID(row["id"])
            guard let rawName = row["name"] as? String else { throw AnalysisError.message("人物名称缺失") }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            let names = (row["aliases"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0 != name }
            var seen = Set<String>()
            let aliases = names.filter { seen.insert($0).inserted }.map { PersonAlias($0) }
            if let target = row["merged_into"], !(target is NSNull) { merged.append((try legacyID(target), [name] + aliases.map(\.value))) }
            else { people.append(KnownPerson(id: id, name: name, type: row["type"] as? String ?? "person", notes: row["notes"] as? String ?? "", aliases: aliases)) }
        }
        for (target, names) in merged {
            guard let index = people.firstIndex(where: { $0.id == target }) else { throw AnalysisError.message("合并人物的目标缺失，请导出未合并的完整人物清单") }
            for name in names where name != people[index].name && !people[index].aliases.contains(where: { $0.value == name }) { people[index].aliases.append(PersonAlias(name)) }
        }
        return try PeopleCatalog(people: people)
    }
}

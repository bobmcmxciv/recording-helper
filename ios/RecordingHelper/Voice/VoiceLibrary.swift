import Foundation
import Combine

/// Device-only biometric templates. Never part of Store, JSON export or text sync.
@MainActor
final class VoiceLibrary: ObservableObject {
    @Published private(set) var profiles: [VoiceProfile] = []
    @Published private(set) var loadError: String?
    private let directory: URL
    private var file: URL { directory.appendingPathComponent("voice-library-v1.json") }
    private struct Document: Codable { let schema: Int; let profiles: [VoiceProfile] }

    init(directory: URL? = nil) {
        self.directory = directory ?? Store.supportDirectory.appendingPathComponent("Voiceprints", isDirectory: true)
        do {
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            let saved = try JSONDecoder().decode(Document.self, from: Data(contentsOf: file))
            guard saved.schema == 1,
                  Set(saved.profiles.map(\.id)).count == saved.profiles.count,
                  Set(saved.profiles.map { Self.nameKey($0.name) }).count == saved.profiles.count,
                  saved.profiles.filter({ $0.isSelf == true }).count <= 1,
                  saved.profiles.allSatisfy({ Self.validModelID($0.modelID) && VoiceMatcher.valid($0.embedding) && Self.validName($0.name) })
            else { throw VoiceprintError.corruptLibrary }
            profiles = saved.profiles
        } catch {
            loadError = VoiceprintError.corruptLibrary.localizedDescription
        }
    }

    func enroll(name: String, modelID: String, vectors: [[Float]], selfVoice: Bool = false) throws -> VoiceProfile {
        guard loadError == nil else { throw VoiceprintError.corruptLibrary }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validName(name) else { throw VoiceprintError.invalidName }
        guard Self.validModelID(modelID) else { throw VoiceprintError.invalidModel }
        let retained = selfVoice ? profiles.filter { $0.isSelf != true } : profiles
        guard !retained.contains(where: { Self.nameKey($0.name) == Self.nameKey(name) }) else { throw VoiceprintError.duplicateName }
        guard vectors.count >= 6 else { throw VoiceprintError.insufficientSpeech }
        guard VoiceMatcher.coherent(vectors) else { throw VoiceprintError.mixedSpeech }
        let existing = selfVoice ? profiles.first(where: { $0.isSelf == true }) : nil
        let profile = VoiceProfile(id: existing?.id ?? UUID(), name: name, modelID: modelID, createdAt: Date(), embedding: try VoiceMatcher.center(vectors), isSelf: selfVoice)
        try persist(retained + [profile])
        return profile
    }

    func delete(id: UUID) throws {
        guard loadError == nil else { throw VoiceprintError.corruptLibrary }
        try persist(profiles.filter { $0.id != id })
    }

    private func persist(_ next: [VoiceProfile]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        #endif
        let data = try JSONEncoder().encode(Document(schema: 1, profiles: next))
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
        var destination = file
        try destination.setResourceValues(values)
        profiles = next
    }

    private static func nameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    private static func validName(_ name: String) -> Bool { (1...40).contains(name.count) && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private static func validModelID(_ id: String) -> Bool { id.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
}

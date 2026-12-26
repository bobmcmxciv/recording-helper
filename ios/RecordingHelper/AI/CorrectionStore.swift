import Foundation
import CryptoKit

/// Local sidecars; neither IDs/reasons nor the catalog enter the text synchronization body.
@MainActor
final class CorrectionStore {
    static let shared = CorrectionStore()
    struct Snapshot { let document: TranscriptCorrections.Document?; let revision: String }
    private let directory: URL
    init(directory: URL? = nil) { self.directory = directory ?? Store.supportDirectory.appendingPathComponent("Corrections", isDirectory: true) }
    private func file(_ id: String) throws -> URL {
        guard id.range(of: "^rec-[a-zA-Z0-9-]{8,80}$", options: .regularExpression) != nil else { throw AnalysisError.message("录音编号无效") }
        return directory.appendingPathComponent(id + ".json")
    }
    private func read(_ id: String) throws -> Data? {
        let url = try file(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func revision(_ id: String) throws -> String { try read(id).map(digest) ?? "none" }
    func snapshot(_ id: String, source: String) throws -> Snapshot {
        guard let data = try read(id) else { return Snapshot(document: nil, revision: "none") }
        return Snapshot(document: try TranscriptCorrections.decode(data, source: source), revision: digest(data))
    }
    func remove(_ id: String) throws {
        let url = try file(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    @discardableResult
    func save(_ id: String, source: String, document: TranscriptCorrections.Document, expectedRevision: String) throws -> String {
        try document.validate(source)
        guard try revision(id) == expectedRevision else { throw AnalysisError.message("校对记录已改变，未覆盖已有核对结果") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        let data = try document.encode(); var destination = try file(id)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: destination, options: .atomic)
        #endif
        try destination.setResourceValues(values)
        return digest(data)
    }
}

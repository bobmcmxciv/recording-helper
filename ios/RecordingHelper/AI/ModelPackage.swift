import Foundation
import CryptoKit
import CoreML

struct ModelPackage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case senseVoice, qwen }
    struct Asset: Codable, Equatable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
        let url: URL?
    }
    let schema: Int
    let id: String
    let name: String
    let version: String
    let license: String
    let kind: Kind
    let runtime: String
    let minimumOS: Int
    let languages: [String]
    let files: [Asset]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var fingerprint: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try! encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }

    func validate(osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) throws {
        guard schema == 1, minimumOS >= 26, minimumOS <= osMajor,
              !name.isEmpty, !version.isEmpty, !license.isEmpty,
              id.range(of: "^[a-zA-Z0-9_-]{1,80}$", options: .regularExpression) != nil,
              !files.isEmpty, files.count <= 256, Set(files.map(\.path)).count == files.count else {
            throw AnalysisError.message("模型清单版本、许可或系统要求不兼容")
        }
        var total: Int64 = 0
        for file in files {
            let components = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !file.path.contains("\\"), !file.path.contains(":"), !file.path.contains("\0"),
                  !["manifest.json", "active.json"].contains(file.path), file.bytes > 0,
                  file.bytes <= 8 * 1024 * 1024 * 1024,
                  file.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  file.url == nil || (file.url?.scheme == "https" && file.url?.host != nil && file.url?.user == nil && file.url?.password == nil)
            else { throw AnalysisError.message("模型文件路径、大小、校验值或 HTTPS 地址无效") }
            let added = total.addingReportingOverflow(file.bytes)
            guard !added.overflow, added.partialValue <= 12 * 1024 * 1024 * 1024 else { throw AnalysisError.message("模型包超过大小限制") }
            total = added.partialValue
        }
        switch kind {
        case .senseVoice:
            guard runtime == "sensevoice-coreml-167x560-v1", !languages.isEmpty,
                  files.contains(where: { $0.path == "tokens.json" }),
                  files.contains(where: { $0.path == "fbank_tables.bin" }),
                  files.contains(where: { $0.path == "SenseVoice.mlpackage/Manifest.json" }) else {
                throw AnalysisError.message("SenseVoice 模型、词表或前处理资源不完整")
            }
        case .qwen:
            guard runtime == "llama-qwen-chatml-v1", files.count == 1, files[0].path == "model.gguf" else {
                throw AnalysisError.message("仅支持带完整元数据的 Qwen ChatML GGUF 模型包")
            }
        }
    }
}

/// Immutable version directories; one atomic pointer change publishes a fully validated package.
/// Existing engines may safely finish using the previous version. Packages never enter Store/sync.
enum ModelPackages {
    struct Installed: Sendable { let manifest: ModelPackage; let directory: URL }
    static var root: URL { Store.supportDirectory.appendingPathComponent("Models", isDirectory: true) }

    static func installed(_ kind: ModelPackage.Kind, root: URL = root) throws -> Installed {
        let pointer = root.appendingPathComponent("\(kind.rawValue)-active.json")
        guard FileManager.default.fileExists(atPath: pointer.path) else { throw AnalysisError.message("尚未安装\(kind == .qwen ? "离线纪要" : "SenseVoice 转写")模型，请到模型中心安装") }
        let id = try JSONDecoder().decode(String.self, from: Data(contentsOf: pointer))
        guard id.range(of: "^[0-9a-f]{64}(-[0-9a-f-]{36})?$", options: .regularExpression) != nil else { throw AnalysisError.message("模型启用记录损坏，未自动选择其他模型") }
        let dir = root.appendingPathComponent(id, isDirectory: true)
        let manifest = try JSONDecoder().decode(ModelPackage.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
        try manifest.validate()
        guard manifest.fingerprint == String(id.prefix(64)), manifest.kind == kind else { throw AnalysisError.message("模型清单与启用记录不一致") }
        for asset in manifest.files {
            let url = dir.appendingPathComponent(asset.path)
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true, Int64(values.fileSize ?? -1) == asset.bytes else {
                throw AnalysisError.message("已安装模型文件缺失或大小变化，请重新安装")
            }
        }
        return Installed(manifest: manifest, directory: dir)
    }

    static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var digest = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verify(_ asset: ModelPackage.Asset, at url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true,
              Int64(values.fileSize ?? -1) == asset.bytes, try hash(url) == asset.sha256 else {
            throw AnalysisError.message("模型文件校验失败：\(asset.path)，原有模型未更换")
        }
    }

}

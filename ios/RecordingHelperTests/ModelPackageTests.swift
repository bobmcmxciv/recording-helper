import XCTest
import CryptoKit
@testable import RecordingHelper

final class ModelPackageTests: XCTestCase {
    private func package(files: [ModelPackage.Asset], minimumOS: Int = 26, runtime: String = "llama-qwen-chatml-v1") -> ModelPackage {
        ModelPackage(schema: 1, id: "qwen-test", name: "Test Qwen", version: "1", license: "Apache-2.0", kind: .qwen,
                     runtime: runtime, minimumOS: minimumOS, languages: [], files: files)
    }
    private func asset(_ path: String, url: URL? = nil) -> ModelPackage.Asset {
        ModelPackage.Asset(path: path, bytes: 10, sha256: String(repeating: "a", count: 64), url: url)
    }
    func testRejectsEscapingPathsDuplicatesAndUnknownRuntimeBeforeInstallation() {
        for path in ["../model.gguf", "/model.gguf", "a/../../model.gguf", "a\\model.gguf", "a//model.gguf"] {
            XCTAssertThrowsError(try package(files: [asset(path)]).validate(osMajor: 27))
        }
        XCTAssertThrowsError(try package(files: [asset("model.gguf"), asset("model.gguf")]).validate(osMajor: 27))
        XCTAssertThrowsError(try package(files: [asset("model.gguf")], runtime: "unknown").validate(osMajor: 27))
        XCTAssertThrowsError(try package(files: [asset("model.gguf")], minimumOS: 28).validate(osMajor: 27))
    }
    func testNonHttpsOrCredentialBearingModelUrlsAreRejected() {
        for address in ["http://example.invalid/model", "https://user:secret@example.invalid/model", "file:///tmp/model"] {
            XCTAssertThrowsError(try package(files: [asset("model.gguf", url: URL(string: address))]).validate(osMajor: 27))
        }
    }
    func testSenseVoiceRequiresEveryCompanionResource() {
        let value = ModelPackage(schema: 1, id: "sv", name: "SenseVoice", version: "1", license: "FunASR Model License", kind: .senseVoice,
                                 runtime: "sensevoice-coreml-167x560-v1", minimumOS: 26, languages: ["zh-CN"], files: [asset("SenseVoice.mlpackage/Manifest.json")])
        XCTAssertThrowsError(try value.validate(osMajor: 27))
    }
    func testSameLengthCorruptionIsRejectedAndDoesNotChangeFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("original".utf8)
        let damaged = Data("tampered".utf8)
        let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        let expected = ModelPackage.Asset(path: "model.gguf", bytes: Int64(original.count), sha256: digest, url: nil)
        try original.write(to: url)
        try ModelPackages.verify(expected, at: url)
        try damaged.write(to: url)
        XCTAssertThrowsError(try ModelPackages.verify(expected, at: url))
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }
    func testCorruptActivePointerDoesNotSelectAnOlderPackage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode("../old-version").write(to: dir.appendingPathComponent("qwen-active.json"))
        XCTAssertThrowsError(try ModelPackages.installed(.qwen, root: dir))
    }
}

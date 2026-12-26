import XCTest
@testable import RecordingHelper

final class VoiceMatcherTests: XCTestCase {
    private let model = String(repeating: "a", count: 64)
    private func vector(_ axis: Int) -> [Float] { (0..<192).map { $0 == axis ? 1 : 0 } }
    private func profile(_ name: String, _ axis: Int, modelID: String? = nil) -> VoiceProfile {
        VoiceProfile(id: UUID(), name: name, modelID: modelID ?? model, createdAt: Date(timeIntervalSince1970: 0), embedding: vector(axis))
    }

    func testSameSpeakerMatchesAndUnknownDoesNotAcquireAName() {
        let profiles = [profile("本人", 0), profile("乙", 1)]
        XCTAssertEqual(VoiceMatcher.match(vector: vector(0), profiles: profiles, modelID: model).profile?.name, "本人")
        let unknown = VoiceMatcher.match(vector: vector(2), profiles: profiles, modelID: model)
        XCTAssertNil(unknown.profile)
        XCTAssertEqual(unknown.reason, .unknown)
    }
    func testAmbiguousTemplatesCannotConfirmIdentity() {
        let match = VoiceMatcher.match(vector: vector(0), profiles: [profile("甲", 0), profile("乙", 0)], modelID: model)
        XCTAssertNil(match.profile)
        XCTAssertEqual(match.reason, .ambiguous)
    }
    func testDifferentModelsNeverMatchEvenIdenticalVector() {
        let match = VoiceMatcher.match(vector: vector(0), profiles: [profile("甲", 0, modelID: String(repeating: "b", count: 64))], modelID: model)
        XCTAssertNil(match.profile)
        XCTAssertEqual(match.reason, .incompatibleModel)
    }
    func testSilenceInvalidVectorsAndInsufficientOrMixedSpeechAreRejected() {
        for v in [[Float](repeating: 0, count: 192), [Float](repeating: .nan, count: 192), [Float](repeating: 1, count: 191)] {
            XCTAssertFalse(VoiceMatcher.valid(v))
            XCTAssertThrowsError(try VoiceMatcher.normalized(v))
        }
        XCTAssertFalse(VoiceMatcher.coherent(Array(repeating: vector(0), count: 5)))
        XCTAssertFalse(VoiceMatcher.coherent((0..<8).map { vector($0 % 2) }))
        XCTAssertTrue(VoiceMatcher.coherent(Array(repeating: vector(0), count: 6)))
        XCTAssertThrowsError(try VoiceMatcher.center([vector(0), vector(0).map { -$0 }]))
    }
    func testAmplitudeDoesNotChangeSimilarity() {
        XCTAssertEqual(VoiceMatcher.score(vector(0), vector(0).map { $0 * 900 }), 1, accuracy: 1e-7)
    }
}

@MainActor
final class VoiceLibraryTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private var vectors: [[Float]] { Array(repeating: (0..<192).map { $0 == 0 ? Float(1) : 0 }, count: 6) }
    private let model = String(repeating: "a", count: 64)

    func testEnrollmentAndDeletionPersistWithoutTouchingMainStore() throws {
        let dir = try directory()
        let library = VoiceLibrary(directory: dir)
        let p = try library.enroll(name: "  本人  ", modelID: model, vectors: vectors)
        let reopened = VoiceLibrary(directory: dir)
        XCTAssertEqual(reopened.profiles, [p])
        XCTAssertEqual(p.name, "本人")
        XCTAssertThrowsError(try reopened.enroll(name: "本人", modelID: model, vectors: vectors))
        try reopened.delete(id: p.id)
        XCTAssertEqual(VoiceLibrary(directory: dir).profiles, [])
    }
    func testBadOrMixedEnrollmentDoesNotWriteLibrary() throws {
        let dir = try directory()
        let library = VoiceLibrary(directory: dir)
        XCTAssertThrowsError(try library.enroll(name: "甲", modelID: "bad-model", vectors: vectors))
        XCTAssertThrowsError(try library.enroll(name: " ", modelID: model, vectors: vectors))
        XCTAssertThrowsError(try library.enroll(name: "甲", modelID: model, vectors: Array(vectors.prefix(5))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("voice-library-v1.json").path))
    }
    func testCorruptLibraryIsVisibleAndNeverOverwritten() throws {
        let dir = try directory()
        let file = dir.appendingPathComponent("voice-library-v1.json")
        let corrupt = Data("{broken".utf8)
        try corrupt.write(to: file)
        let library = VoiceLibrary(directory: dir)
        XCTAssertNotNil(library.loadError)
        XCTAssertThrowsError(try library.enroll(name: "甲", modelID: model, vectors: vectors))
        XCTAssertThrowsError(try library.delete(id: UUID()))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }
    func testVoiceTemplatesAreExcludedFromSystemBackup() throws {
        let dir = try directory()
        _ = try VoiceLibrary(directory: dir).enroll(name: "甲", modelID: model, vectors: vectors)
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try dir.appendingPathComponent("voice-library-v1.json").resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }
}

final class VoiceFrontendTests: XCTestCase {
    func testSilenceClippingAndNonfinitePcmDoNotBecomeVoiceEvidence() {
        XCTAssertFalse(VoiceFrontend.audible([Float](repeating: 0, count: 24000), offset: 0))
        XCTAssertFalse(VoiceFrontend.audible([Float](repeating: 1, count: 24000), offset: 0))
        XCTAssertFalse(VoiceFrontend.audible([Float](repeating: .nan, count: 24000), offset: 0))
        XCTAssertFalse(VoiceFrontend.audible([Float](repeating: 0.1, count: 16000), offset: 0))
    }
    func testCmnRemovesConstantAmplitudeGain() throws {
        let pcm = (0..<24000).map { Float(sin(Double($0) * 0.071) * 0.07 + sin(Double($0) * 0.013) * 0.1) }
        let frontend = try VoiceFrontend()
        var a = [Float](repeating: 0, count: 148*80), b = a
        try frontend.features(pcm, offset: 0, into: &a)
        try frontend.features(pcm.map { $0 * 2 }, offset: 0, into: &b)
        XCTAssertLessThan(zip(a,b).map { abs($0-$1) }.max()!, 0.0001)
        for m in 0..<80 { XCTAssertEqual((0..<148).reduce(0.0) { $0 + Double(a[$1*80+m]) } / 148, 0, accuracy: 0.00001) }
    }
}

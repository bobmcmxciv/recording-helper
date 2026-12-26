import XCTest
@testable import RecordingHelper

final class VoiceRelationsTests: XCTestCase {
    private let model = String(repeating: "a", count: 64)
    private func vector(_ axis: Int) -> [Float] { (0..<192).map { $0 == axis ? 1 : 0 } }
    private func part(_ axis: Int, start: Int, count: Int = 12) -> [VoiceRelations.Window] {
        (0..<count).map { VoiceRelations.Window(start: start + $0 * 12000, vector: vector(axis)) }
    }
    private var anchor: VoiceProfile { VoiceProfile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "本人", modelID: model, createdAt: Date(timeIntervalSince1970: 0), embedding: vector(0), isSelf: true) }
    private func call(_ id: String, other: Int = 1) throws -> VoiceRelations.Evidence {
        try XCTUnwrap(VoiceRelations.analyze(sourceID: id, windows: part(0, start: 0) + part(other, start: 200000), anchor: anchor, profiles: [anchor]).evidence)
    }
    func testOnlyKnownSelfAndStableOtherProduceEvidence() throws {
        let evidence = try call("a")
        XCTAssertEqual(evidence.previewStart, 12.5)
        XCTAssertEqual(evidence.otherSeconds, 9.75)
        XCTAssertEqual(VoiceMatcher.score(evidence.vector, vector(1)), 1, accuracy: 0.00001)
        XCTAssertNil(try VoiceRelations.analyze(sourceID: "unknown", windows: part(1, start: 0) + part(2, start: 200000), anchor: anchor, profiles: [anchor]).evidence)
    }
    func testSingleOrThirdSpeakerCannotBeForcedIntoTwoPeople() throws {
        XCTAssertNil(try VoiceRelations.analyze(sourceID: "solo", windows: part(0, start: 0, count: 36), anchor: anchor, profiles: [anchor]).evidence)
        let windows = part(0, start: 0) + part(1, start: 200000) + part(2, start: 400000, count: 3)
        XCTAssertNil(try VoiceRelations.analyze(sourceID: "third", windows: windows, anchor: anchor, profiles: [anchor]).evidence)
    }
    func testIndependentCallsRequiredAndDifferentOthersStaySeparate() throws {
        let duplicate = try VoiceRelations.candidates([call("same"), call("same")])
        XCTAssertFalse(try XCTUnwrap(duplicate.first).ready)
        let candidates = try VoiceRelations.candidates([call("a"), call("b"), call("c", other: 2)])
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates.filter(\.ready).count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(candidates.first).calls.map(\.sourceID)), Set(["a", "b"]))
    }
    func testOverlappingWindowsDoNotDoubleEvidenceDuration() {
        let windows = part(0, start: 0, count: 8)
        XCTAssertEqual(VoiceRelations.seconds(windows + windows), 6.75)
    }
    func testCompleteLinkPreventsTransitiveIdentityMerge() {
        func angle(_ degrees: Double) -> [Float] {
            var v = [Float](repeating: 0, count: 192)
            v[0] = Float(cos(degrees * .pi / 180)); v[1] = Float(sin(degrees * .pi / 180)); return v
        }
        let groups = VoiceRelations.completeGroups([angle(0), angle(30), angle(60)], threshold: 0.78)
        XCTAssertEqual(groups.count, 2)
        XCTAssertFalse(groups.contains { $0.count == 3 })
    }
    func testLookalikeTemplatePreventsSelfAssignment() throws {
        let other = VoiceProfile(id: UUID(), name: "近似声音", modelID: model, createdAt: Date(timeIntervalSince1970: 0), embedding: vector(0))
        let report = try VoiceRelations.analyze(sourceID: "ambiguous", windows: part(0, start: 0) + part(1, start: 200000), anchor: anchor, profiles: [anchor, other])
        XCTAssertNil(report.evidence)
    }
}

@MainActor
final class VoiceSelfRoleTests: XCTestCase {
    func testExplicitSelfUpdatePreservesOthersAndFailedSamplePreservesSelf() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = VoiceLibrary(directory: dir)
        let model = String(repeating: "b", count: 64)
        let a = Array(repeating: (0..<192).map { $0 == 0 ? Float(1) : 0 }, count: 6)
        let b = Array(repeating: (0..<192).map { $0 == 1 ? Float(1) : 0 }, count: 6)
        let other = try library.enroll(name: "我的声音", modelID: model, vectors: b)
        XCTAssertNotEqual(other.isSelf, true)
        let own = try library.enroll(name: "明确本人", modelID: model, vectors: a, selfVoice: true)
        XCTAssertThrowsError(try library.enroll(name: "失败更新", modelID: model, vectors: [], selfVoice: true))
        XCTAssertEqual(VoiceLibrary(directory: dir).profiles, library.profiles)
        let update = try library.enroll(name: "本人更新", modelID: model, vectors: a, selfVoice: true)
        XCTAssertEqual(update.id, own.id)
        XCTAssertEqual(library.profiles.filter { $0.isSelf == true }.count, 1)
        XCTAssertTrue(library.profiles.contains(other))
    }
}

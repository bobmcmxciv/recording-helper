import XCTest
@testable import RecordingHelper

@MainActor
final class CorrectionPersistenceTests: XCTestCase {
    func testCatalogConfirmationPersistsAndStalePersonCannotOverwrite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = PeopleLibrary(directory: directory)
        try library.put(expected: nil, name: "林铭", type: "person", notes: "预算")
        let original = try XCTUnwrap(library.catalog.people.first)
        try library.alias(personID: original.id, expectedName: original.name, value: "林明", confirmed: true)
        XCTAssertThrowsError(try library.put(expected: original, name: "林敏", type: "person", notes: "旧页面"))
        XCTAssertThrowsError(try library.alias(personID: original.id, expectedName: "别人", value: "误写", confirmed: true))
        let restored = PeopleLibrary(directory: directory)
        XCTAssertNil(restored.loadError)
        XCTAssertEqual(restored.catalog.people[0].name, "林铭")
        XCTAssertEqual(restored.catalog.people[0].aliases.count, 1)
        XCTAssertTrue(restored.catalog.people[0].aliases.first?.confirmed == true)
        let file = directory.appendingPathComponent("people-v1.json")
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try Data("broken".utf8).write(to: file)
        let corrupted = PeopleLibrary(directory: directory)
        XCTAssertNotNil(corrupted.loadError)
        XCTAssertThrowsError(try corrupted.put(expected: nil, name: "不能覆盖", type: "person", notes: ""))
        XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
    }

    func testLedgerSnapshotRejectsLateDecisionAndChangedSourceAfterReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = "周五提交报告。"
        let edit = TranscriptCorrections.Edit(id: "edit", segment: 1, start: 1, before: "五", after: "一", kind: "word", personId: "", reason: "日期须核对", status: "pending")
        let document = TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture", edits: [edit])
        let ledger = CorrectionStore(directory: directory)
        let id = "rec-correction-test"
        let first = try ledger.save(id, source: source, document: document, expectedRevision: "none")
        let accepted = try document.review(edit.id, accept: true)
        let second = try ledger.save(id, source: source, document: accepted, expectedRevision: first)
        XCTAssertNotEqual(first, second)
        XCTAssertThrowsError(try ledger.save(id, source: source, document: document.review(edit.id, accept: false), expectedRevision: first))
        let restored = CorrectionStore(directory: directory)
        let state = try restored.snapshot(id, source: source)
        XCTAssertEqual(state.revision, second)
        XCTAssertEqual(try state.document?.rendered(source), "周一提交报告。")
        XCTAssertThrowsError(try restored.snapshot(id, source: source + "新内容"))
        let file = directory.appendingPathComponent(id + ".json")
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testReanalysisUpdatesOnlyUnreviewedTodosAndKeepsOriginalEvidence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(directory: directory, ownerDevice: "correction-test")
        let source = "请林明提交报告。请确认会议室。"
        let id = store.addTextRecording(key: "correction-test", title: "受控样本", text: source, occurredAt: Date(), source: "test")
        store.applyAnalysis(id, result: AnalysisResult(summary: "旧", todos: [
            TodoDraft(title: "林明交报告", due: "", category: "work", evidence: "旧引用"),
            TodoDraft(title: "已核对事项", due: "原期限", category: "personal", evidence: "已核对依据"),
            TodoDraft(title: "会议室", due: "", category: "work", evidence: "改写过的引用")]))
        let original = try XCTUnwrap(store.todos(for: id).first { $0.title == "林明交报告" })
        let reviewed = try XCTUnwrap(store.todos(for: id).first { $0.title == "已核对事项" })
        store.markReviewed(reviewed.id)
        let retained = store.todo(reviewed.id)
        store.applyAnalysis(id, result: AnalysisResult(summary: "新", todos: [
            TodoDraft(title: "林铭交报告", due: "", category: "work", evidence: "请林明提交报告。"),
            TodoDraft(title: "会议室", due: "", category: "work", evidence: "请确认会议室。")]))
        XCTAssertTrue(store.todo(original.id)?.isDeleted == true)
        XCTAssertEqual(store.todo(reviewed.id), retained)
        XCTAssertEqual(store.todos(for: id).first { $0.title == "会议室" }?.evidence, "请确认会议室。")
        XCTAssertEqual(store.recording(id)?.text, source)
        store.saveNow()
    }
}

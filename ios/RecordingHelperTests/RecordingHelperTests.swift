import XCTest
@testable import RecordingHelper

final class AnalysisTests: XCTestCase {
    func testEvidenceLinesAreExactSubstrings() {
        let src = "明天下午三点开会。请小王把方案发给我！\n周五前交报告？好的"
        let lines = Analysis.evidenceLines(src)
        XCTAssertEqual(lines, ["明天下午三点开会。", "请小王把方案发给我！", "周五前交报告？", "好的"])
        for l in lines { XCTAssertTrue(src.contains(l)) }
    }

    func testChunksRespectSizeAndKeepAllText() {
        let src = String(repeating: "这是一句比较长的测试文字。", count: 200)
        let parts = Analysis.chunks(src, size: 300)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 300 })
        XCTAssertEqual(parts.joined().replacingOccurrences(of: "\n", with: ""), src)
    }

    func testOverlongSentenceIsCut() {
        let src = String(repeating: "长", count: 1000)
        let parts = Analysis.chunks(src, size: 300)
        XCTAssertEqual(parts.map(\.count), [300, 300, 300, 100])
    }

    func testParseMapsEvidenceIdToSourceSentence() throws {
        let src = "明天下午三点开会。请小王把方案发给我。"
        let lines = Analysis.evidenceLines(src)
        let raw = try Analysis.parseJSON("""
        好的，结果如下：```json
        {"summary":"安排开会和方案","todos":[{"title":"小王发方案","due":"","category":"工作","evidenceId":2}]}
        ```
        """)
        let result = try Analysis.validate(raw, lines: lines, source: src)
        XCTAssertEqual(result.summary, "安排开会和方案")
        XCTAssertEqual(result.todos.first?.evidence, "请小王把方案发给我。")
        XCTAssertEqual(result.todos.first?.category, "work")
    }

    func testRejectsUnknownEvidenceId() throws {
        let src = "只有一句。"
        let raw = try Analysis.parseJSON(#"{"summary":"s","todos":[{"title":"x","evidenceId":5}]}"#)
        XCTAssertThrowsError(try Analysis.validate(raw, lines: Analysis.evidenceLines(src), source: src))
    }

    func testReasoningTagsAreStripped() {
        XCTAssertEqual(Analysis.extractJSON("<think>{\"no\":1}</think> {\"summary\":\"a\"}"), "{\"summary\":\"a\"}")
    }

    func testRecoversTruncatedJsonAndSplitsOverbudgetChunk() async throws {
        let truncated = #"<think>推理</think>{"summary":"固话欠费通知","todos":[{"title":"注销名下固话","due":"","category":"personal","evidenceId":1},{"title":"半截未完"#
        let raw = try Analysis.parseJSON(truncated)
        XCTAssertEqual(raw.summary, "固话欠费通知")
        XCTAssertEqual(raw.todos.count, 1)
        XCTAssertEqual(raw.todos.first?.title, "注销名下固话")

        final class Calls: @unchecked Sendable { var count = 0 }
        struct SplittingEngine: AnalysisEngine {
            let calls: Calls
            var chunkChars: Int { 900 }
            func analyzeChunk(system: String, user: String) async throws -> RawChunk {
                calls.count += 1
                if user.contains("[2]") {
                    throw AnalysisError.message("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
                }
                return RawChunk(summary: "分段摘要", todos: [.init(title: "执行动作", due: "今天", category: "work", evidenceId: 1)])
            }
        }
        let calls = Calls()
        let result = try await Analysis.analyze(text: "第一句今天执行动作。第二句明天复核结果。", date: "2026-11-05", engine: SplittingEngine(calls: calls))
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(result.summary.contains("分段摘要"))
        XCTAssertEqual(result.todos.count, 1)
    }

    func testCategoryNormalization() {
        XCTAssertEqual(Analysis.category("Work"), "work")
        XCTAssertEqual(Analysis.category("私事"), "personal")
        XCTAssertEqual(Analysis.category("其他"), "")
    }

    func testMapReduceWithFakeEngine() async throws {
        struct Fake: AnalysisEngine {
            var chunkChars: Int { 20 }
            func analyzeChunk(system: String, user: String) async throws -> RawChunk {
                RawChunk(summary: "段", todos: [.init(title: "同一件事", due: "", category: "work", evidenceId: 1)])
            }
        }
        let text = String(repeating: "一二三四五六七八九十。", count: 6)
        let r = try await Analysis.analyze(text: text, date: "今天", engine: Fake())
        XCTAssertEqual(r.todos.count, 1, "duplicate titles across chunks are merged")
    }

    func testQuickExtractProducesEvidenceBackedTodos() throws {
        let src = "说话人 1：今天下午天气不错。\n说话人 2：请小王在明天下午之前把项目周报发给我。\n说话人 1：另外记得周末去超市买牛奶。"
        let res = try Analysis.quickExtract(text: src)
        XCTAssertTrue(res.quickExtracted)
        XCTAssertFalse(res.summary.isEmpty)
        XCTAssertEqual(res.todos.count, 2)
        XCTAssertEqual(res.todos[0].category, "work")
        XCTAssertEqual(res.todos[0].due, "明天")
        XCTAssertTrue(src.contains(res.todos[0].evidence))
        XCTAssertEqual(res.todos[1].category, "personal")
        XCTAssertEqual(res.todos[1].due, "周末")
    }

    func testRuleReanalysisUsesReviewedNameButQuotesImmutableSource() throws {
        let source = "请林明明天提交报告。"
        let edit = TranscriptCorrections.Edit(id: "name", segment: 1, start: 1, before: "林明", after: "林铭",
            kind: "person", personId: "p", reason: "需要核对", status: "pending")
        let document = TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture", edits: [edit])
        let pending = try Analysis.quickExtract(text: source, corrections: document)
        XCTAssertEqual(pending.todos.first?.title, "请林明明天提交报告")
        let accepted = try Analysis.quickExtract(text: source, corrections: document.review("name", accept: true))
        XCTAssertEqual(accepted.todos.first?.title, "请林铭明天提交报告")
        XCTAssertEqual(accepted.todos.first?.evidence, source)
        XCTAssertEqual(accepted.todos.first?.due, "明天")
        let rejected = try Analysis.quickExtract(text: source, corrections: document.review("name", accept: false))
        XCTAssertEqual(rejected.todos.first?.title, pending.todos.first?.title)
        XCTAssertThrowsError(try Analysis.quickExtract(text: source + "新增内容", corrections: document))
    }

    func testBlockedIdentityDoesNotAbortPolishAndAnalysisKeepsOriginalEvidence() async throws {
        struct Engine: AnalysisEngine {
            var chunkChars: Int { 900 }
            func correctionChunk(user: String, candidates: [KnownPerson], onStream: @escaping @Sendable (String) -> Void) async throws -> TranscriptCorrections.Response {
                .init(edits: [
                    .init(segment: 1, before: "陈小宁", after: "陈晓宁", kind: "person", personId: "", reason: "录音自述，尚无已确认人物"),
                    .init(segment: 1, before: "汇抱", after: "汇报", kind: "word", personId: "", reason: "同音错字")
                ])
            }
            func analyzeChunk(system: String, user: String) async throws -> RawChunk {
                XCTAssertTrue(user.contains("[1] 请陈小宁提交汇报。"))
                XCTAssertFalse(user.contains("陈晓宁"))
                return RawChunk(summary: "提交汇报", todos: [.init(title: "提交汇报", due: "", category: "work", evidenceId: 1)])
            }
        }
        let source = "请陈小宁提交汇抱。"
        let engine = Engine()
        let polished = try await Analysis.polish(text: source, title: "", engine: engine, people: .empty, peopleAuthorized: { true })
        XCTAssertEqual(polished.document.edits.map(\.status), ["blocked", "automatic"])
        XCTAssertEqual(polished.text, "请陈小宁提交汇报。")
        let result = try await Analysis.analyze(text: source, date: "2026-10-27", engine: engine, corrections: polished.document)
        XCTAssertEqual(result.todos.first?.evidence, source)
    }

    func testDistantIntroductionMakesNameProposalReviewable() async throws {
        let source = "林铭负责预算对接。" + String(repeating: "讨论项目进展。", count: 60) + "请小林提交报告。"
        let finalID = try XCTUnwrap(TranscriptCorrections.segments(source).last?.id)
        let finalBatch = TranscriptCorrections.batches(source).count
        final class Calls { var count = 0 }
        struct Engine: AnalysisEngine {
            let calls: Calls
            let finalID: Int
            let finalBatch: Int
            var chunkChars: Int { 900 }
            func analyzeChunk(system: String, user: String) async throws -> RawChunk { RawChunk(summary: "unused", todos: []) }
            func correctionChunk(user: String, candidates: [KnownPerson], onStream: @escaping @Sendable (String) -> Void) async throws -> TranscriptCorrections.Response {
                XCTAssertEqual(candidates.map(\.id), ["p"])
                XCTAssertTrue(user.contains("\"id\":\"p\""))
                calls.count += 1
                return .init(edits: calls.count == finalBatch ? [.init(segment: finalID, before: "小林", after: "林铭", kind: "person", personId: "p", reason: "远距候选须核对")] : [])
            }
        }
        let catalog = try PeopleCatalog(people: [KnownPerson(id: "p", name: "林铭")])
        let result = try await Analysis.polish(text: source, title: "", engine: Engine(calls: Calls(), finalID: finalID, finalBatch: finalBatch), people: catalog, peopleAuthorized: { true })
        let edit = try XCTUnwrap(result.document.edits.first)
        XCTAssertEqual(edit.status, "pending")
        XCTAssertEqual(result.text, source)
        XCTAssertTrue(try result.document.review(edit.id, accept: true).rendered(source).hasSuffix("请林铭提交报告。"))
        XCTAssertFalse(catalog.automaticPerson(catalog.people[0], before: "小林"))
    }

    func testGuidedCandidateIndexMapsOnlyToListedPeople() throws {
        let source = "请林明提交报告，并发送给财务补。"
        let segments = TranscriptCorrections.segments(source)
        let candidates = [KnownPerson(id: "p", name: "林铭")]
        let catalog = try PeopleCatalog(people: candidates)
        XCTAssertTrue(TranscriptCorrections.guidedCandidateList(candidates).contains("1. 林铭（person）"))
        func status(_ proposal: TranscriptCorrections.Proposal) throws -> (String, String, String) {
            let edit = try XCTUnwrap(TranscriptCorrections.proposals(.init(edits: [proposal]), segments: segments, source: source,
                catalog: catalog, candidates: candidates).first)
            return (edit.kind, edit.personId, edit.status)
        }
        let segment = try XCTUnwrap(segments.first).id
        let person = try status(TranscriptCorrections.guidedProposal(segment: segment, before: "林明", after: "林铭", style: false,
            candidate: 1, reason: "同音", candidates: candidates))
        XCTAssertEqual(person.0, "person"); XCTAssertEqual(person.1, "p"); XCTAssertNotEqual(person.2, "blocked")
        let outside = try status(TranscriptCorrections.guidedProposal(segment: segment, before: "林明", after: "林铭", style: false,
            candidate: 2, reason: "同音", candidates: candidates))
        XCTAssertEqual(outside.0, "person"); XCTAssertEqual(outside.1, ""); XCTAssertEqual(outside.2, "blocked")
        let word = try status(TranscriptCorrections.guidedProposal(segment: segment, before: "财务补", after: "财务部", style: false,
            candidate: 0, reason: "同音错字", candidates: candidates))
        XCTAssertEqual(word.0, "word"); XCTAssertEqual(word.1, ""); XCTAssertNotEqual(word.2, "blocked")
    }

    func testGuidedPunctuationCannotMasqueradeAsAWordCorrection() throws {
        let source = "请提交预蒜。"
        let segments = TranscriptCorrections.segments(source)
        func checked(_ before: String, _ after: String) throws -> TranscriptCorrections.Document {
            let proposal = TranscriptCorrections.guidedProposal(segment: 1, before: before, after: after, style: false,
                candidate: 0, reason: "模型标成word", candidates: [])
            let edits = try TranscriptCorrections.proposals(.init(edits: [proposal]), segments: segments, source: source,
                catalog: .empty, candidates: [])
            return try TranscriptCorrections.finalized(source: source, model: "fixture", edits: edits, catalog: .empty)
        }
        let punctuation = try checked("提交预蒜", "提交，预蒜")
        XCTAssertEqual(punctuation.edits.map(\.kind), ["style"])
        XCTAssertEqual(try punctuation.rendered(source), "请提交，预蒜。")
        let lexical = try checked("预蒜", "预算")
        XCTAssertEqual(lexical.edits.map(\.kind), ["word"])
        XCTAssertEqual(lexical.edits.map(\.status), ["automatic"])
        XCTAssertEqual(try lexical.rendered(source), "请提交预算。")
        let unchanged = try checked("预蒜", "预蒜")
        XCTAssertEqual(try unchanged.rendered(source), source)
        XCTAssertTrue(unchanged.edits.isEmpty)
    }

    func testSourceMismatchDistinguishesWrongSegmentWithoutRelocatingTheEdit() throws {
        let source = "请审阅周报。请发送预算。"
        let proposal = TranscriptCorrections.Proposal(segment: 1, before: "预算", after: "预蒜", kind: "word", personId: "", reason: "")
        do {
            _ = try TranscriptCorrections.proposals(.init(edits: [proposal]), segments: TranscriptCorrections.segments(source),
                source: source, catalog: .empty, candidates: [])
            XCTFail("A proposal must not be moved to another segment")
        } catch let failure as TranscriptCorrections.SourceMismatchFailure {
            XCTAssertEqual(failure.matchingSegmentIDs, [2])
            XCTAssertEqual(failure.matchingSegmentCount, 1)
            XCTAssertEqual(failure.firstSourceMatch, (source as NSString).range(of: "预算").location)
        }
    }

    func testSourceMismatchDiagnosticCapsMatchingSegmentIDs() throws {
        let source = "先核对原文。" + String(repeating: "请发送预算。", count: 20)
        let proposal = TranscriptCorrections.Proposal(segment: 1, before: "预算", after: "预蒜", kind: "word", personId: "", reason: "")
        do {
            _ = try TranscriptCorrections.proposals(.init(edits: [proposal]), segments: TranscriptCorrections.segments(source),
                source: source, catalog: .empty, candidates: [])
            XCTFail("A source mismatch must remain fatal")
        } catch let failure as TranscriptCorrections.SourceMismatchFailure {
            XCTAssertEqual(failure.matchingSegmentIDs, Array(2...9))
            XCTAssertEqual(failure.matchingSegmentCount, 20)
            XCTAssertTrue(failure.localDiagnostic(model: "fixture", build: "10").contains("idsTruncated=true"))
        }
    }

    func testPeopleContextRequiresSeparateConsentBeforeCallingModel() async throws {
        final class Calls { var count = 0 }
        struct Engine: AnalysisEngine {
            let calls: Calls
            var chunkChars: Int { 350 }
            func analyzeChunk(system: String, user: String) async throws -> RawChunk { RawChunk(summary: "unused", todos: []) }
            func correctionChunk(user: String, candidates: [KnownPerson], onStream: @escaping @Sendable (String) -> Void) async throws -> TranscriptCorrections.Response {
                calls.count += 1; return .init(edits: [])
            }
        }
        let calls = Calls()
        let people = try PeopleCatalog(people: [KnownPerson(id: "p", name: "林铭", aliases: [PersonAlias("林明", confirmed: true)])])
        do {
            _ = try await Analysis.polish(text: "请林明提交报告。", title: "", engine: Engine(calls: calls), people: people, peopleAuthorized: { false })
            XCTFail("Private catalog request was allowed")
        } catch { XCTAssertTrue(error is AnalysisError) }
        XCTAssertEqual(calls.count, 0)
    }
}

@MainActor
final class StoreTests: XCTestCase {
    private func makeStore() -> Store {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return Store(directory: dir, ownerDevice: "ios-test")
    }

    func testSourceMismatchTracePersistsLocallyButDoesNotEnterSyncOrExport() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir, ownerDevice: "ios-test")
        let source = "请发送预算。"
        let id = store.addTextRecording(key: "diagnostic", title: "诊断", text: source, occurredAt: Date(), source: "test")
        let before = "PRIVATE_BEFORE"
        let after = "PRIVATE_AFTER"
        let proposal = TranscriptCorrections.Proposal(segment: 1, before: before, after: after, kind: "word", personId: "", reason: "PRIVATE_REASON")
        do {
            _ = try TranscriptCorrections.proposals(.init(edits: [proposal]), segments: TranscriptCorrections.segments(source),
                source: source, catalog: .empty, candidates: [])
            XCTFail("Missing source text must fail")
        } catch let failure as TranscriptCorrections.SourceMismatchFailure {
            let diagnostic = failure.localDiagnostic(model: "fixture", build: "10")
            XCTAssertTrue(diagnostic.contains(before))
            XCTAssertTrue(diagnostic.contains(after))
            XCTAssertFalse(diagnostic.contains("PRIVATE_REASON"))
            XCTAssertEqual(failure.firstSourceMatch, -1)
            XCTAssertTrue(failure.matchingSegmentIDs.isEmpty)
            let publicForms = [failure.localizedDescription, String(describing: failure), String(reflecting: failure),
                String(describing: (failure as NSError).userInfo)]
            for value in publicForms {
                XCTAssertFalse(value.contains(before)); XCTAssertFalse(value.contains(after))
            }
            store.setLocal(id) { $0.analysisTrace = diagnostic; $0.analysisModel = "fixture" }
            store.setStatus(id, .error, error: failure.reason)
        }
        store.saveNow()
        let restored = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertTrue(restored.local(id)?.analysisTrace?.contains(before) == true)
        XCTAssertEqual(restored.recording(id)?.text, source)
        XCTAssertEqual(restored.recording(id)?.status, .error)
        XCTAssertEqual(restored.recording(id)?.error, "模型修改无法定位原文")
        XCTAssertTrue(restored.todos.isEmpty)
        let sync = String(decoding: try JSONEncoder().encode(restored.pending()), as: UTF8.self)
        let exported = try restored.exportJSON()
        for data in [Data(sync.utf8), exported] {
            let value = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(value.contains(before)); XCTAssertFalse(value.contains(after))
        }
        restored.applyAnalysis(id, result: AnalysisResult(summary: "整理完成", todos: [], rawTrace: "新整理依据"))
        restored.saveNow()
        let succeeded = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(succeeded.recording(id)?.status, .ready)
        XCTAssertEqual(succeeded.local(id)?.analysisTrace, "新整理依据")
    }

    func testSyncBodiesOnlyUseServerFields() throws {
        let store = makeStore()
        let id = store.addTextRecording(key: "k", title: "t", text: "正文。", occurredAt: Date(), source: "test")
        let change = try XCTUnwrap(store.pending().first { $0.id == id })
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(change)) as! [String: Any]
        let body = json["body"] as! [String: Any]
        let allowed: Set<String> = ["id", "title", "text", "polished", "summary", "occurredAt", "status", "error", "createdAt", "ownerDevice", "deleted"]
        XCTAssertTrue(Set(body.keys).isSubset(of: allowed), "unexpected keys: \(Set(body.keys).subtracting(allowed))")
        XCTAssertEqual(json["baseRev"] as? Int, 0)
        XCTAssertEqual(json["localVersion"] as? Int, 1)
        XCTAssertTrue(id.hasPrefix("rec-"))
    }

    func testRecordingsAwaitingTranscriptionAreNotSynced() {
        let store = makeStore()
        store.addAudioRecording(key: "a", title: "a", occurredAt: Date(), audioFile: "x.m4a", duration: 1, source: "test")
        XCTAssertTrue(store.pending().isEmpty)
    }

    func testAcknowledgementDoesNotOverwriteNewerLocalEdit() {
        let store = makeStore()
        let id = store.addTodo(title: "旧")
        let sent = store.pending().first!.localVersion
        store.update(todo: id) { $0.title = "新" }
        var acked = store.todo(id)!; acked.title = "旧"
        store.receive(ServerItem(id: id, kind: .todo, body: .todo(acked), rev: 7), sentVersion: sent)
        XCTAssertEqual(store.todo(id)?.title, "新")
        XCTAssertTrue(store.hasPending())
        XCTAssertEqual(store.pending().first?.baseRev, 7)
    }

    func testDeleteTombstonesRecordingAndTodos() {
        let store = makeStore()
        let id = store.addTextRecording(key: "k2", title: "t", text: "请发报告。", occurredAt: Date(), source: "test")
        store.applyAnalysis(id, result: AnalysisResult(summary: "s", todos: [TodoDraft(title: "发报告", due: "", category: "work", evidence: "请发报告。")]))
        XCTAssertEqual(store.todos.count, 1)
        let childID = store.todos[0].id
        store.delete(id)
        XCTAssertTrue(store.recordings.isEmpty)
        XCTAssertTrue(store.todos.isEmpty)
        XCTAssertEqual(store.pending().count, 2, "tombstones are pushed")
        XCTAssertTrue(store.todo(childID)?.isDeleted == true)
        let childChange = store.pending().first { $0.id == childID }
        if case .todo(let child)? = childChange?.body { XCTAssertTrue(child.isDeleted) }
        else { XCTFail("Child tombstone missing from sync") }
    }

    func testPersistenceRoundTrip() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let a = Store(directory: dir, ownerDevice: "ios-test")
        a.addTodo(title: "保存我")
        a.saveNow()
        let b = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(b.todos.first?.title, "保存我")
    }

    func testSyncPageCommitsCursorAndItemsTogetherAndSeparatesHubs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(try store.beginSync(connection: "hub-a"), 0)
        let todo = Todo(id: "todo-abcdefgh", title: "远端事项", done: false)
        try store.receivePage([ServerItem(id: todo.id, kind: .todo, body: .todo(todo), rev: 7)], cursor: 7, connection: "hub-a")
        let restored = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(restored.todo(todo.id)?.title, "远端事项")
        XCTAssertEqual(try restored.beginSync(connection: "hub-a"), 7)
        XCTAssertEqual(try restored.beginSync(connection: "hub-b"), 0)
        XCTAssertEqual(restored.pending().first?.baseRev, 0)
    }

    func testSyncWriteFailureDoesNotAdvanceCursor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(try store.beginSync(connection: "hub-a"), 0)
        let file = dir.appendingPathComponent("store-v2.json")
        let original = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let todo = Todo(id: "todo-abcdefgh", title: "故障窗口事项", done: false)
        XCTAssertThrowsError(try store.receivePage([ServerItem(id: todo.id, kind: .todo, body: .todo(todo), rev: 8)], cursor: 8, connection: "hub-a"))
        XCTAssertNil(store.todo(todo.id), "Failed durable page must also roll back the live store")
        XCTAssertEqual(try store.beginSync(connection: "hub-a"), 0)
        try FileManager.default.removeItem(at: file)
        try original.write(to: file)
        let restored = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(try restored.beginSync(connection: "hub-a"), 0)
        XCTAssertNil(restored.todo(todo.id))
        try restored.receivePage([ServerItem(id: todo.id, kind: .todo, body: .todo(todo), rev: 8)], cursor: 8, connection: "hub-a")
        XCTAssertEqual(restored.todo(todo.id)?.title, "故障窗口事项")
    }

    func testUtf8BatchLimitKeepsChineseRowsWhole() throws {
        let changes = (1...15).map { n in
            SyncChange(id: "todo-abcdefgh\(n)", kind: .todo, body: .todo(Todo(id: "todo-abcdefgh\(n)", title: String(repeating: "汉", count: 500), done: false)), localVersion: 1, baseRev: 0)
        }
        let data = try SyncPayload.data(device: "phoneA", changes: changes, maxBytes: 4000)
        XCTAssertLessThanOrEqual(data.count, 4000)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(body["changes"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1]["id"] as? String, "todo-abcdefgh2")
        XCTAssertThrowsError(try SyncPayload.data(device: "phoneA", changes: changes, maxBytes: 1000))
    }

    func testReimportAfterDeleteRevivesRecordingAndTodos() {
        let store = makeStore()
        let id = store.addTextRecording(key: "revive-key", title: "初版", text: "请提交周报。", occurredAt: Date(), source: "test")
        store.applyAnalysis(id, result: AnalysisResult(summary: "周报摘要", todos: [TodoDraft(title: "提交周报", due: "周五", category: "work", evidence: "请提交周报。")]))
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertEqual(store.todos.count, 1)
        store.delete(id)
        XCTAssertTrue(store.recordings.isEmpty)
        XCTAssertTrue(store.todos.isEmpty)

        let revivedId = store.addTextRecording(key: "revive-key", title: "重导版", text: "请提交周报。", occurredAt: Date(), source: "test")
        XCTAssertEqual(revivedId, id)
        XCTAssertEqual(store.recordings.count, 1)
        XCTAssertEqual(store.recording(id)?.isDeleted, false)
        XCTAssertEqual(store.recording(id)?.title, "重导版")
        store.applyAnalysis(id, result: AnalysisResult(summary: "重导摘要", todos: [TodoDraft(title: "提交周报", due: "周五", category: "work", evidence: "请提交周报。")]))
        XCTAssertEqual(store.todos.count, 1)
        XCTAssertEqual(store.todos.first?.isDeleted, false)
    }

    func testOverlongTitlesAreClampedForSyncValidation() {
        let store = makeStore()
        let longTitle = String(repeating: "题", count: 600)
        let recId = store.addTextRecording(key: "long-title", title: longTitle, text: "正文。", occurredAt: Date(), source: "test")
        let todoId = store.addTodo(title: longTitle)
        XCTAssertLessThanOrEqual(store.recording(recId)?.title.count ?? 999, 500)
        XCTAssertLessThanOrEqual(store.todo(todoId)?.title.count ?? 999, 500)
    }

    func testRestartRecoversOnlyThisDevicesInterruptedAnalysis() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir, ownerDevice: "ios-test")
        let own = store.addTextRecording(key: "own", title: "本机", text: "原文", occurredAt: Date(), source: "test")
        let remote = store.addTextRecording(key: "remote", title: "另一设备", text: "远端原文", occurredAt: Date(), source: "test")
        store.setStatus(own, .analyzing)
        store.update(recording: remote) { $0.ownerDevice = "other-phone"; $0.status = .analyzing }
        store.saveNow()
        let restored = Store(directory: dir, ownerDevice: "ios-test")
        XCTAssertEqual(restored.recording(own)?.status, .pending)
        XCTAssertEqual(restored.recording(own)?.text, "原文")
        XCTAssertEqual(restored.recording(remote)?.status, .analyzing)
        XCTAssertEqual(restored.recording(remote)?.ownerDevice, "other-phone")
    }

    func testExplicitBackupRestoreRevivesTombstonedRecording() throws {
        let store = makeStore()
        let id = store.addTextRecording(key: "restore", title: "恢复原音记录", text: "请发报告。", occurredAt: Date(), source: "test")
        store.delete(id)
        let backup: [String: Any] = ["recordings": [["id": id, "title": "恢复原音记录", "text": "请发报告。", "status": "ready", "deleted": false]], "todos": []]
        let result = try store.importBackupJSON(JSONSerialization.data(withJSONObject: backup))
        XCTAssertEqual(result.recordingsImported, 1)
        XCTAssertEqual(store.recording(id)?.isDeleted, false)
        XCTAssertEqual(store.recordings.map(\.id), [id])
    }

    func testReanalysisDoesNotReviveUserDeletedTodoOrPunctuationVariant() {
        let store = makeStore()
        let id = store.addTextRecording(key: "do-not-revive", title: "本次周报", text: "请提交周报。", occurredAt: Date(), source: "test")
        store.applyAnalysis(id, result: AnalysisResult(summary: "提交周报", todos: [.init(title: "提交周报。", due: "", category: "work", evidence: "请提交周报。")]))
        let dismissed = store.todos[0].id
        store.delete(dismissed)
        store.applyAnalysis(id, result: AnalysisResult(summary: "提交周报", todos: [.init(title: "提交周报", due: "", category: "work", evidence: "请提交周报。")]))
        XCTAssertEqual(store.todo(dismissed)?.isDeleted, true)
        XCTAssertTrue(store.todos(for: id).isEmpty)
        let next = store.addTextRecording(key: "next-week", title: "下次周报", text: "请提交周报。", occurredAt: Date(), source: "test")
        store.applyAnalysis(next, result: AnalysisResult(summary: "新周报", todos: [.init(title: "提交周报", due: "", category: "work", evidence: "请提交周报。")]))
        XCTAssertEqual(store.todos(for: next).map(\.title), ["提交周报"])
    }

    func testBackupImportKeepsUnrelatedRecurringTitlesAndHandledIds() throws {
        let store = makeStore()
        let doneId = store.addTodo(title: "已完成旧事项")
        store.setDone(doneId, true)

        let backup: [String: Any] = [
            "schema": 2,
            "recordings": [
                [
                    "id": "rec-b1",
                    "title": "示例乙(01000002)_20261023",
                    "text": "请把数字孪生方案发我。",
                    "summary": "讨论数字孪生方案调整为新版。",
                    "occurredAt": "2026-10-23T09:00:00Z",
                    "status": "ready"
                ]
            ],
            "todos": [
                ["id": doneId, "title": "已完成旧事项", "done": false],
                [
                    "id": "todo-b1",
                    "recordingId": "rec-b1",
                    "title": "已完成旧事项",
                    "done": false
                ],
                [
                    "id": "todo-b2",
                    "recordingId": "rec-b1",
                    "title": "发送新版数字孪生方案",
                    "due": "2026-10-28",
                    "evidence": "请把数字孪生方案发我。",
                    "category": "work",
                    "done": false
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: backup)
        let summary = try store.importBackupJSON(data)
        XCTAssertEqual(summary.recordingsImported, 1)
        XCTAssertEqual(summary.todosImported, 2)
        XCTAssertEqual(summary.skippedOrDone, 1)
        XCTAssertEqual(store.todo(doneId)?.done, true)
        XCTAssertEqual(store.todo("todo-b1")?.done, false)
        XCTAssertEqual(store.todo("todo-b1")?.recordingId, "rec-b1")
        let snap = WorkingMemory.buildSnapshot(recordings: store.recordings, todos: store.todos, ownerName: "张明")
        XCTAssertEqual(snap.entities.first?.name, "示例乙")
        XCTAssertEqual(snap.events.first?.project, "数字孪生与一张图")
    }

    func testRemoteConcurrencyClampedTo256AndAllowsLowerValues() {
        let suite = "rh.test.concurrency." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.remoteConcurrency, 256)
        settings.remoteConcurrency = 512
        XCTAssertEqual(settings.remoteConcurrency, 256)
        XCTAssertEqual(defaults.integer(forKey: "remoteConcurrency"), 256)
        settings.remoteConcurrency = 0
        XCTAssertEqual(settings.remoteConcurrency, 1)
        XCTAssertEqual(defaults.integer(forKey: "remoteConcurrency"), 1)
        XCTAssertEqual(defaults.integer(forKey: "remoteConcurrency:deepseek"), 1)
        let clampedReload = AppSettings(defaults: defaults)
        XCTAssertEqual(clampedReload.remoteConcurrency, 1)
        clampedReload.remoteConcurrency = 8
        XCTAssertEqual(clampedReload.remoteConcurrency, 8)
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.remoteConcurrency, 8)
    }

    func testConcurrentAnalyzeReassemblesChunksInStrictChronologicalOrder() async throws {
        actor SecondChunkBarrier {
            private var finished = false
            private var waiter: CheckedContinuation<Void, Never>?
            func markSecondFinished() {
                finished = true
                waiter?.resume()
                waiter = nil
            }
            func waitUntilSecondFinished() async {
                if finished { return }
                await withCheckedContinuation { cont in waiter = cont }
            }
        }
        struct ConcurrentMockEngine: AnalysisEngine {
            let barrier: SecondChunkBarrier
            var chunkChars: Int { 20 }
            var maxConcurrency: Int { 8 }
            func analyzeChunk(system: String, user: String) async throws -> RawChunk {
                if user.contains("第一段内容。") {
                    await barrier.waitUntilSecondFinished()
                    return RawChunk(summary: "第一段摘要", todos: [.init(title: "事项一", due: "", category: "work", evidenceId: 1)])
                }
                await barrier.markSecondFinished()
                return RawChunk(summary: "第二段摘要", todos: [.init(title: "事项二", due: "", category: "work", evidenceId: 1)])
            }
        }
        let source = "今天讨论第一段内容。明天安排第二段内容。"
        var streamed: [String] = []
        let res = try await Analysis.analyze(text: source, date: "2026-11-07", engine: ConcurrentMockEngine(barrier: SecondChunkBarrier()), onStream: { streamed.append($0) })
        XCTAssertEqual(res.summary, "第一段摘要\n\n第二段摘要")
        XCTAssertEqual(res.todos.map(\.title), ["事项一", "事项二"])
        XCTAssertTrue(streamed.first?.contains("第 1/2 段") == true)
    }

    func testOnlineConcurrencyGateEnforcesLoweredCapAndCancelsWaiters() async throws {
        let gate = OnlineConcurrencyGate()
        await gate.configure(limit: 4)
        let (enteredStream, enteredCont) = AsyncStream<Int>.makeStream()
        var enteredIter = enteredStream.makeAsyncIterator()
        let (release1Stream, release1Cont) = AsyncStream<Void>.makeStream()
        let (release2Stream, release2Cont) = AsyncStream<Void>.makeStream()
        let (release3Stream, release3Cont) = AsyncStream<Void>.makeStream()
        let t1 = Task {
            try await gate.withPermit(limit: 256) {
                enteredCont.yield(1)
                var it = release1Stream.makeAsyncIterator()
                _ = await it.next()
            }
        }
        let t2 = Task {
            try await gate.withPermit(limit: 256) {
                enteredCont.yield(2)
                var it = release2Stream.makeAsyncIterator()
                _ = await it.next()
            }
        }
        let t3 = Task {
            try await gate.withPermit(limit: 256) {
                enteredCont.yield(3)
                var it = release3Stream.makeAsyncIterator()
                _ = await it.next()
            }
        }
        for _ in 0..<3 { _ = await enteredIter.next() }
        await gate.configure(limit: 2)
        let (fourthEnteredStream, fourthEnteredCont) = AsyncStream<Bool>.makeStream()
        let t4 = Task {
            try await gate.withPermit(limit: 256) {
                fourthEnteredCont.yield(true)
            }
        }
        while await gate.counts().waiting < 1 { await Task.yield() }
        let canceledWaiter = Task {
            try await gate.withPermit(limit: 256) { XCTFail("Canceled waiter must not enter") }
        }
        while await gate.counts().waiting < 2 { await Task.yield() }
        canceledWaiter.cancel()
        do { _ = try await canceledWaiter.value; XCTFail("Expected CancellationError") } catch is CancellationError {}
        release1Cont.yield(())
        try await t1.value
        let midCounts = await gate.counts()
        XCTAssertEqual(midCounts.inFlight, 2)
        XCTAssertEqual(midCounts.waiting, 1)
        release2Cont.yield(())
        try await t2.value
        var fourthIt = fourthEnteredStream.makeAsyncIterator()
        let fourthAdmitted = await fourthIt.next()
        XCTAssertEqual(fourthAdmitted, true)
        try await t4.value
        release3Cont.yield(())
        try await t3.value
        let finalCounts = await gate.counts()
        XCTAssertEqual(finalCounts.inFlight, 0)
        XCTAssertEqual(finalCounts.waiting, 0)
    }

    func testFastISODateParseMatchesFormatterAcrossFormats() {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        let samples = [
            "1970-01-01T00:00:00Z",
            "2024-02-29T23:59:59Z",
            "2026-11-30T10:36:12Z",
            "2026-11-30T10:36:12.456Z",
            "2026-11-30T18:36:12+08:00",
            "2026-11-30T03:36:12.75-07:00",
            "2026-11-30T18:36:12+0800"
        ]
        for s in samples {
            let expected = isoFrac.date(from: s) ?? isoPlain.date(from: s)
            let actual = Dates.parse(s)
            XCTAssertNotNil(expected, "reference parser failed for \(s)")
            XCTAssertNotNil(actual, "Dates.parse failed for \(s)")
            if let expected, let actual {
                XCTAssertEqual(actual.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.001, "mismatch for \(s)")
            }
        }
        XCTAssertNil(Dates.parse(""))
        XCTAssertNil(Dates.parse("2024-02-30T00:00:00Z"))
        XCTAssertNil(Dates.parse("not-a-date"))
    }

    @MainActor
    func testStoreDerivedCacheHandlesLargeDatasetAndInvalidates() {
        let store = makeStore()
        for i in 0..<1600 {
            let rid = String(format: "rec-%08d", i)
            let day = (i % 28) + 1
            let hour = i % 24
            let minute = (i / 24) % 60
            let occurred = String(format: "2026-11-%02dT%02d:%02d:00Z", day, hour, minute)
            let r = Recording(
                id: rid, title: "录音 \(i)", text: "内容 \(i)", polished: nil, summary: "",
                occurredAt: occurred, status: .ready, error: "", createdAt: Double(i),
                ownerDevice: "ios-test", deleted: nil
            )
            store.put(.recording(r))
            let t = Todo(
                id: String(format: "todo-%08d", i), title: "待办 \(i)", due: nil, evidence: nil,
                recordingId: rid, done: false, reviewed: true, createdAt: Double(i), deleted: nil, category: nil
            )
            store.put(.todo(t))
        }

        let t0 = Date()
        for _ in 0..<10 {
            XCTAssertEqual(store.recordings.count, 1600)
            XCTAssertEqual(store.todos.count, 1600)
            XCTAssertEqual(store.todos(for: "rec-00000042").count, 1)
        }
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 1.0, "10x cached Store reads on 1600 items should stay well under 1s, got \(elapsed)s")

        // Verify cache invalidates when a recording is deleted (tombstone also hides its todos)
        store.update(recording: "rec-00000042") { $0.deleted = true }
        XCTAssertEqual(store.recordings.count, 1599)
        XCTAssertEqual(store.todos.count, 1599)
        XCTAssertTrue(store.todos(for: "rec-00000042").isEmpty)
    }
}

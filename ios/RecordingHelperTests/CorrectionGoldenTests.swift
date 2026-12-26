import XCTest
@testable import RecordingHelper

final class CorrectionGoldenTests: XCTestCase {
    private struct Fixture: Decodable { let cases: [Case] }
    private struct Case: Codable {
        let id: String; let source: String; let sourceHash: String
        let before: String; let after: String; let kind: String; let personId: String; let segment: Int
        let start: Int?; let status: String?; let error: Bool?
    }
    func testSharedSourceSpansTrustAndReviewSemantics() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "correction-golden", withExtension: "json"))
        let data = try Data(contentsOf: url); let catalog = try PeopleCatalog.decode(data)
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        for item in fixture.cases {
            XCTAssertEqual(TranscriptCorrections.hash(item.source), item.sourceHash, item.id)
            let segment = try XCTUnwrap(TranscriptCorrections.segments(item.source).first { $0.id == item.segment })
            let row: [String: Any] = ["segment": item.segment, "before": item.before, "after": item.after, "kind": item.kind, "personId": item.personId, "reason": "fixture"]
            let response = String(decoding: try JSONSerialization.data(withJSONObject: ["edits": [row]]), as: UTF8.self)
            if item.error == true {
                XCTAssertThrowsError(try TranscriptCorrections.proposals(response, segment: segment, source: item.source, catalog: catalog, candidates: catalog.people), item.id)
                continue
            }
            let edit = try XCTUnwrap(TranscriptCorrections.proposals(response, segment: segment, source: item.source, catalog: catalog, candidates: catalog.people).first)
            XCTAssertEqual(edit.start, item.start, item.id); XCTAssertEqual(edit.status, item.status, item.id)
            XCTAssertEqual((item.source as NSString).substring(with: NSRange(location: edit.start, length: edit.before.utf16.count)), edit.before, item.id)
            let document = TranscriptCorrections.Document(sourceHash: item.sourceHash, model: "golden", edits: [edit])
            let replacement = NSMutableString(string: item.source)
            replacement.replaceCharacters(in: NSRange(location: edit.start, length: edit.before.utf16.count), with: edit.after)
            XCTAssertEqual(try document.rendered(item.source), edit.applied ? replacement as String : item.source, item.id)
            XCTAssertEqual(document, try TranscriptCorrections.decode(document.encode(), source: item.source), item.id)
            if edit.status != "blocked" {
                XCTAssertEqual(try document.review(edit.id, accept: true).rendered(item.source), replacement as String, item.id)
                XCTAssertEqual(try document.review(edit.id, accept: false).rendered(item.source), item.source, item.id)
            } else {
                XCTAssertThrowsError(try document.review(edit.id, accept: true), item.id)
            }
        }
    }
    func testInvalidIdentityMetadataIsBlockedWithoutChangingOrAcceptingNames() throws {
        let source = "请陈小宁提交汇抱。"
        let segment = try XCTUnwrap(TranscriptCorrections.segments(source).first)
        let catalog = try PeopleCatalog(people: [KnownPerson(id: "p", name: "陈晓宁")])
        for (kind, personId, after) in [
            ("person", "", "陈晓宁"),
            ("person", "invented", "陈晓宁"),
            ("person", "p", "陈小凝"),
            ("word", "p", "陈晓宁")
        ] {
            let response = TranscriptCorrections.Response(edits: [
                .init(segment: 1, before: "陈小宁", after: after, kind: kind, personId: personId, reason: "模型猜测")
            ])
            let candidates = personId == "p" ? catalog.people : []
            let edits = try TranscriptCorrections.proposals(response, segments: [segment], source: source, catalog: catalog, candidates: candidates)
            let document = try TranscriptCorrections.finalized(source: source, model: "fixture", edits: edits, catalog: catalog)
            let edit = try XCTUnwrap(document.edits.first)
            XCTAssertEqual(edit.status, "blocked")
            XCTAssertEqual(edit.kind, kind)
            XCTAssertEqual(edit.personId, personId)
            XCTAssertEqual(try document.rendered(source), source)
            XCTAssertThrowsError(try document.review(edit.id, accept: true))
            XCTAssertEqual(try TranscriptCorrections.decode(document.encode(), source: source), document)
        }
    }

    func testBlockedIdentityKeepsValidWordsAndDropsWholeOverlappingCluster() throws {
        let source = "请陈小宁提交汇抱。"
        let segment = try XCTUnwrap(TranscriptCorrections.segments(source).first)
        let name = TranscriptCorrections.Proposal(segment: 1, before: "陈小宁", after: "陈晓宁", kind: "person", personId: "", reason: "未入库")
        let word = TranscriptCorrections.Proposal(segment: 1, before: "汇抱", after: "汇报", kind: "word", personId: "", reason: "同音错字")
        let edits = try TranscriptCorrections.proposals(.init(edits: [name, word]), segments: [segment], source: source, catalog: .empty, candidates: [])
        let document = try TranscriptCorrections.finalized(source: source, model: "fixture", edits: edits, catalog: .empty)
        XCTAssertEqual(document.edits.map(\.status), ["blocked", "automatic"])
        XCTAssertEqual(try document.rendered(source), "请陈小宁提交汇报。")
        XCTAssertEqual(try document.corrected(segment), "请陈小宁提交汇报。")
        // The inner word fix would otherwise bypass the identity gate that blocked the outer name edit.
        let overlapping = TranscriptCorrections.Proposal(segment: 1, before: "小", after: "晓", kind: "word", personId: "", reason: "与被禁提案重叠")
        var drops: [(Int, String)] = []
        let kept = try TranscriptCorrections.proposals(.init(edits: [name, overlapping, word, word]), segments: [segment], source: source,
                                                       catalog: .empty, candidates: []) { drops.append(($0, $1)) }
        XCTAssertEqual(kept.map(\.before), ["汇抱"])
        XCTAssertEqual(drops.map(\.0), [2])
        XCTAssertTrue(drops[0].1.contains("陈小宁 → 陈晓宁") && drops[0].1.contains("小 → 晓"))
        let nested = TranscriptCorrections.Proposal(segment: 1, before: "提交汇抱", after: "提交汇报", kind: "word", personId: "", reason: "整词")
        let adjacent = TranscriptCorrections.Proposal(segment: 1, before: "陈小宁", after: "陈小宁先生", kind: "style", personId: "", reason: "相邻不重叠")
        let nestedAndTouching = try TranscriptCorrections.proposals(.init(edits: [nested, word, adjacent]), segments: [segment], source: source,
                                                                    catalog: .empty, candidates: [])
        XCTAssertEqual(nestedAndTouching.map(\.before), ["陈小宁"])
        // "交汇" overlaps only the long first edit, not its neighbour "小": the cluster must use the running maximum end.
        let long = TranscriptCorrections.Proposal(segment: 1, before: "陈小宁提交", after: "陈晓宁提交", kind: "word", personId: "", reason: "长片段")
        let tail = TranscriptCorrections.Proposal(segment: 1, before: "交汇", after: "交会", kind: "word", personId: "", reason: "跨越")
        var transitive: [Int] = []
        let none = try TranscriptCorrections.proposals(.init(edits: [long, overlapping, tail]), segments: [segment], source: source,
                                                       catalog: .empty, candidates: []) { count, _ in transitive.append(count) }
        XCTAssertEqual(none.count, 0)
        XCTAssertEqual(transitive, [3])
        // The persisted ledger still rejects overlap for every status, even when one side is blocked.
        let blockedName = TranscriptCorrections.Edit(id: "a", segment: 1, start: 1, before: "陈小宁", after: "陈晓宁", kind: "person",
                                                     personId: "", reason: "未入库", status: "blocked")
        let innerWord = TranscriptCorrections.Edit(id: "b", segment: 1, start: 2, before: "小", after: "晓", kind: "word",
                                                   personId: "", reason: "内部", status: "automatic")
        XCTAssertThrowsError(try TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture",
            edits: [blockedName, innerWord]).validate(source))
    }

    func testIdentityMetadataBoundSurvivesLedgerReload() throws {
        let source = "请陈小宁提交报告。"
        let segment = try XCTUnwrap(TranscriptCorrections.segments(source).first)
        let id = String(repeating: "x", count: 101)
        let response = TranscriptCorrections.Response(edits: [
            .init(segment: 1, before: "陈小宁", after: "陈晓宁", kind: "person", personId: id, reason: "超限编号")
        ])
        XCTAssertThrowsError(try TranscriptCorrections.proposals(response, segments: [segment], source: source, catalog: .empty, candidates: []))
        let edit = TranscriptCorrections.Edit(id: "oversized", segment: 1, start: 1, before: "陈小宁", after: "陈晓宁",
                                              kind: "person", personId: id, reason: "超限编号", status: "blocked")
        let document = TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture", edits: [edit])
        XCTAssertThrowsError(try TranscriptCorrections.decode(document.encode(), source: source))
    }

    func testLegacyAliasesDoNotAcquireTrustAndConflictDoesNotRename() throws {
        let legacy = Data("""
        {"entities":[{"id":1,"name":"林铭","type":"person","aliases":["林明"],"notes":null},{"id":2,"name":"小林","aliases":[],"merged_into":1}]}
        """.utf8)
        let catalog = try PeopleCatalog.decode(legacy); let person = try XCTUnwrap(catalog.people.first)
        XCTAssertEqual(person.id, "legacy-1")
        XCTAssertEqual(Set(person.aliases.map(\.value)), ["林明", "小林"])
        XCTAssertFalse(person.aliases.contains(where: \.confirmed))
        XCTAssertFalse(try catalog.prompt([person]).contains("小林"))
        XCTAssertFalse(catalog.automaticPerson(person, before: "林明"))
        let conflict = try PeopleCatalog(people: [KnownPerson(id: person.id, name: "林敏")])
        XCTAssertThrowsError(try catalog.merging(conflict))
    }
    func testReimportKeepsConfirmedAliasAndPhoneticsOnlyFindCandidates() throws {
        let person = KnownPerson(id: "p", name: "林铭", aliases: [PersonAlias("林明", confirmed: true)])
        let catalog = try PeopleCatalog(people: [person])
        let incoming = try PeopleCatalog(people: [KnownPerson(id: "p", name: "林铭", aliases: [PersonAlias("林明"), PersonAlias("小林")])])
        let result = try catalog.merging(incoming).merging(incoming)
        XCTAssertEqual(result.people[0].aliases.count, 2)
        XCTAssertTrue(result.people[0].aliases.first { $0.value == "林明" }!.confirmed)
        XCTAssertFalse(result.people[0].aliases.first { $0.value == "小林" }!.confirmed)
        let unknown = try PeopleCatalog(people: [KnownPerson(id: "p", name: "林铭")])
        XCTAssertEqual(unknown.candidates(text: "请林明提交报告。", title: "").map(\.id), ["p"])
        XCTAssertFalse(unknown.automaticPerson(unknown.people[0], before: "林明"))
    }
    func testNearHomophonesAndDictationHintsDoNotGrantIdentityTrust() throws {
        let person = KnownPerson(id: "p", name: "林铭", aliases: [PersonAlias("林老师", confirmed: true), PersonAlias("未经核实")])
        let catalog = try PeopleCatalog(people: [person])
        XCTAssertEqual(catalog.candidates(text: "请林民提交报告。", title: "").map(\.id), ["p"])
        XCTAssertEqual(catalog.candidates(text: "请林老实提交报告。", title: "").map(\.id), ["p"])
        XCTAssertFalse(catalog.automaticPerson(person, before: "林民"))
        XCTAssertEqual(catalog.speechHints(), ["林铭", "林老师"])
        let many = try PeopleCatalog(people: (0..<120).map { KnownPerson(id: "p\($0)", name: "术语\($0)", type: "term") })
        XCTAssertEqual(many.speechHints().count, 100)
    }

    func testConfirmedAliasCannotSliceLongerNameOrIgnoreUnconfirmedConflict() throws {
        let person = KnownPerson(id: "p", name: "林铭", aliases: [PersonAlias("林明", confirmed: true)])
        let response = #"{"edits":[{"segment":1,"before":"林明","after":"林铭","kind":"person","personId":"p","reason":"候选"}]}"#
        let examples = [
            ("请林明远提交报告。", KnownPerson(id: "long", name: "林明远")),
            ("请林明提交报告。", KnownPerson(id: "other", name: "林敏", aliases: [PersonAlias("林明")]))
        ]
        for (source, other) in examples {
            let catalog = try PeopleCatalog(people: [person, other])
            let segment = try XCTUnwrap(TranscriptCorrections.segments(source).first)
            let edits = try TranscriptCorrections.proposals(response, segment: segment, source: source, catalog: catalog, candidates: catalog.people)
            XCTAssertEqual(edits.map(\.status), ["pending"])
        }
    }

    func testCombinedEditsCannotAssembleIdentityOrAmount() throws {
        let catalog = try PeopleCatalog(people: [KnownPerson(id: "p", name: "林铭")])
        let examples = [
            ("请木茗提交报告。", #"{"edits":[{"segment":1,"before":"木","after":"林","kind":"word","personId":"","reason":"候选"},{"segment":1,"before":"茗","after":"铭","kind":"word","personId":"","reason":"候选"}]}"#),
            ("预算是圆。", #"{"edits":[{"segment":1,"before":"是","after":"十","kind":"word","personId":"","reason":"候选"},{"segment":1,"before":"圆","after":"元","kind":"word","personId":"","reason":"候选"}]}"#)
        ]
        for (source, response) in examples {
            let segment = try XCTUnwrap(TranscriptCorrections.segments(source).first)
            let edits = try TranscriptCorrections.proposals(response, segment: segment, source: source, catalog: catalog, candidates: catalog.people)
            XCTAssertEqual(edits.map(\.status), ["pending", "pending"])
            let document = TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture", edits: edits)
            XCTAssertEqual(try document.rendered(source), source)
        }
    }

    func testBatchRoutesOriginalIdsAndRejectsInvalidEditsAsAWhole() throws {
        let source = "请提交汇抱。请发送汇抱。"
        let group = try XCTUnwrap(TranscriptCorrections.batches(source).first)
        let response = TranscriptCorrections.Response(edits: [
            .init(segment: 1, before: "汇抱", after: "汇报", kind: "word", personId: "", reason: "错字"),
            .init(segment: 2, before: "汇抱", after: "汇报", kind: "word", personId: "", reason: "错字")
        ])
        let edits = try TranscriptCorrections.proposals(response, segments: group, source: source, catalog: .empty, candidates: [])
        let document = TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture", edits: edits)
        XCTAssertEqual(try document.rendered(source), "请提交汇报。请发送汇报。")
        let invalid = TranscriptCorrections.Response(edits: [response.edits[0], .init(segment: 2, before: "不存在", after: "汇报", kind: "word", personId: "", reason: "错误定位")])
        XCTAssertThrowsError(try TranscriptCorrections.proposals(invalid, segments: group, source: source, catalog: .empty, candidates: []))
        let foreign = TranscriptCorrections.Response(edits: [.init(segment: 3, before: "汇抱", after: "汇报", kind: "word", personId: "", reason: "错误片段")])
        XCTAssertThrowsError(try TranscriptCorrections.proposals(foreign, segments: group, source: source, catalog: .empty, candidates: []))
        let long = String(repeating: String(repeating: "甲", count: 279) + "😀" + String(repeating: "乙", count: 290) + "。", count: 5)
        let groups = TranscriptCorrections.batches(long)
        XCTAssertTrue(groups.allSatisfy { $0.count <= 16 && $0.reduce(0, { $0 + $1.raw.utf16.count + 1 }) <= 600 })
        XCTAssertEqual(groups.flatMap { $0 }, TranscriptCorrections.segments(long))
    }

    func testWholeProjectionHoldsIdentityAndAmountChangesAcrossHardSplit() throws {
        let catalog = try PeopleCatalog(people: [KnownPerson(id: "p", name: "林铭")])
        for (tail, beforeA, afterA, beforeB, afterB) in [
            ("木茗提交报告。", "木", "林", "茗", "铭"),
            ("是圆预算。", "是", "十", "圆", "元")
        ] {
            let source = String(repeating: "甲", count: 279) + tail
            let proposals = TranscriptCorrections.Response(edits: [
                .init(segment: 1, before: beforeA, after: afterA, kind: "word", personId: "", reason: "候选"),
                .init(segment: 2, before: beforeB, after: afterB, kind: "word", personId: "", reason: "候选")
            ])
            let edits = try TranscriptCorrections.proposals(proposals, segments: TranscriptCorrections.segments(source), source: source, catalog: catalog, candidates: [])
            let document = try TranscriptCorrections.finalized(source: source, model: "fixture", edits: edits, catalog: catalog)
            XCTAssertEqual(document.edits.map(\.status), ["pending", "pending"])
            XCTAssertEqual(try document.rendered(source), source)
        }
    }

    func testStaleOverlappingAndWrongSourceEditsAreRejected() throws {
        let source = "请林明提交报告。"
        let a = TranscriptCorrections.Edit(id: "a", segment: 1, start: 1, before: "林明", after: "林铭", kind: "person", personId: "p", reason: "confirmed", status: "automatic")
        let document = TranscriptCorrections.Document(sourceHash: TranscriptCorrections.hash(source), model: "fixture", edits: [a])
        XCTAssertThrowsError(try document.rendered(source + "新内容"))
        let b = TranscriptCorrections.Edit(id: "b", segment: 1, start: 2, before: "明", after: "铭", kind: "word", personId: "", reason: "overlap", status: "automatic")
        XCTAssertThrowsError(try TranscriptCorrections.Document(sourceHash: document.sourceHash, model: "fixture", edits: [a, b]).rendered(source))
        let unknown = TranscriptCorrections.Edit(id: "c", segment: 1, start: 1, before: "别人", after: "林铭", kind: "person", personId: "p", reason: "wrong", status: "automatic")
        XCTAssertThrowsError(try TranscriptCorrections.Document(sourceHash: document.sourceHash, model: "fixture", edits: [unknown]).rendered(source))
    }
}

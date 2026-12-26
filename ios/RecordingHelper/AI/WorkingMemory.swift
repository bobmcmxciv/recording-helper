import Foundation

/// L3 Cross-Recording Working Memory & L4 Formatted Deliverable Exporter (aligned 1:1 with Android `WorkingMemory.kt`).
///
/// Provides:
/// 1. Contact & Entity Disambiguation (with owner anchor)
/// 2. Project Attribution & Event Instruction Timeline (`supersede` tracking where new instructions override old ones)
/// 3. Cross-Recording Commitment Ledger with verbatim source evidence
/// 4. Pre-Call / Pre-Meeting Brief (`buildPreCallBrief`)
/// 5. Weekly Project Report & Formatted Deliverable Export (Markdown)
enum WorkingMemory {

    struct InstructionUpdate: Identifiable, Equatable {
        var id: String { "\(recordingId)-\(occurredAt)" }
        let recordingId: String
        let recordingTitle: String
        let occurredAt: String
        let content: String
        var superseded: Bool
        var supersededByRecordingTitle: String?
        var overrideNote: String?
    }

    struct EventTimeline: Identifiable, Equatable {
        let id: String
        let title: String
        let project: String
        let entities: [String]
        let latestInstruction: String
        let updates: [InstructionUpdate]
        let openCommitments: [CommitmentItem]
        let doneCount: Int

        var supersededCount: Int { updates.filter(\.superseded).count }
    }

    struct CommitmentItem: Identifiable, Equatable {
        var id: String { todoId }
        let todoId: String
        let title: String
        let due: String
        let category: String
        let done: Bool
        let overdue: Bool
        let evidence: String
        let recordingId: String
        let recordingTitle: String
        let occurredAt: String
        let contact: String?
        let project: String
    }

    struct EntitySummary: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let aliases: [String]
        let recordingCount: Int
        let openCommitmentCount: Int
        let latestOccurredAt: String
        let projects: [String]
    }

    struct Snapshot: Equatable {
        let generatedAt: Date
        let ownerName: String
        let entities: [EntitySummary]
        let events: [EventTimeline]
        let openCommitments: [CommitmentItem]
        let overdueCommitments: [CommitmentItem]
    }

    private static let changeKeywords = ["改期", "改为", "改成", "调整为", "推迟", "延后", "取消", "不再", "最新口径", "重新", "变更", "替换"]

    /// Extracts contact name from a call recording title or filename when present.
    static func contactFromTitle(_ title: String, ownerName: String = "", ownerAliases: Set<String> = []) -> String? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        var candidates: [String] = []

        if let m = firstMatch(pattern: #"^([^(（_\-:：]{1,20})[（(](\d{5,})[)）]"#, in: clean) {
            candidates.append(m)
        }
        if let m = firstMatch(pattern: #"^微信录音[ _]([^_]{1,20})_\d{6,}"#, in: clean), m != "语音通话" {
            candidates.append(m)
        }
        if let m = firstMatch(pattern: #"^(?:通话录音|长通话|录音|会谈)[：:\s]+([^\s(（_\-]{2,12})"#, in: clean) {
            candidates.append(m)
        }

        let ownerSet = Set((Array(ownerAliases) + [ownerName]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        for c in candidates {
            let trimmed = c.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.allSatisfy({ $0.isNumber || $0 == "+" || $0 == "-" || $0 == " " }) { continue }
            if ownerSet.contains(trimmed.lowercased()) { continue }
            return trimmed
        }
        return nil
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let r = match.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
    }

    static func inferProject(title: String, summary: String, todoTitles: [String] = []) -> String {
        let combined = "\(title) \(summary) \(todoTitles.joined(separator: " "))"
        if ["孪生", "一张图", "撒点", "大屏", "矢量", "三维"].contains(where: combined.contains) {
            return "数字孪生与一张图"
        }
        if ["政策AI", "政策", "企服", "一企一档", "企业走访", "诉求"].contains(where: combined.contains) {
            return "政策AI与企服平台"
        }
        if ["二期", "工程建设", "工可", "详设", "需规", "监理", "验收"].contains(where: combined.contains) {
            return "二期工程与项目交付"
        }
        if ["漏洞", "安全", "病毒", "天擎", "备案", "通管局", "用印", "合同", "报价", "算力", "SLA"].contains(where: combined.contains) {
            return "安全合规与商务运维"
        }
        if ["职称", "评审", "论文", "学时", "公需课"].contains(where: combined.contains) {
            return "个人职称与资质申报"
        }
        if ["家里", "妈妈", "孩子", "上课", "快递", "外卖", "洗碗机", "海尔", "途虎", "轮胎", "医院", "出院", "拆线", "看牙"].contains(where: combined.contains) {
            return "家庭与个人生活"
        }
        return "日常沟通与综合协作"
    }

    static func buildSnapshot(
        recordings: [Recording],
        todos: [Todo],
        ownerName: String = "",
        ownerAliases: Set<String> = [],
        now: Date = Date()
    ) -> Snapshot {
        let liveRecs = recordings.filter { !$0.isDeleted }.sorted { ($0.occurredAt ?? "") < ($1.occurredAt ?? "") }
        let recById = Dictionary(uniqueKeysWithValues: liveRecs.map { ($0.id, $0) })
        var todosByRec: [String: [Todo]] = [:]
        for t in todos where !t.isDeleted {
            if let rid = t.recordingId {
                todosByRec[rid, default: []].append(t)
            }
        }

        var entityRecCount: [String: Int] = [:]
        var entityLatest: [String: String] = [:]
        var entityProjects: [String: Set<String>] = [:]
        var recContact: [String: String] = [:]
        var recProject: [String: String] = [:]

        for r in liveRecs {
            let rTodos = (todosByRec[r.id] ?? []).map(\.title)
            let proj = inferProject(title: r.title, summary: r.summary ?? "", todoTitles: rTodos)
            recProject[r.id] = proj
            if let contact = contactFromTitle(r.title, ownerName: ownerName, ownerAliases: ownerAliases) {
                recContact[r.id] = contact
                entityRecCount[contact, default: 0] += 1
                let occ = r.occurredAt ?? ""
                if occ >= (entityLatest[contact] ?? "") {
                    entityLatest[contact] = occ
                }
                entityProjects[contact, default: []].insert(proj)
            }
        }

        let todayStr = String(Dates.string(now).prefix(10))
        var allCommitments: [CommitmentItem] = []
        for t in todos where !t.isDeleted {
            let title = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty { continue }
            let rid = t.recordingId ?? ""
            let rec = recById[rid]
            let recTitle = rec?.title.isEmpty == false ? rec!.title : "手动待办"
            let occ = rec?.occurredAt ?? ""
            let due = (t.due ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let overdue = !t.done && due.count == 10 && due < todayStr
            let contact = recContact[rid]
            let proj = recProject[rid] ?? inferProject(title: title, summary: t.evidence ?? "")
            allCommitments.append(
                CommitmentItem(
                    todoId: t.id,
                    title: title,
                    due: due,
                    category: t.category ?? "",
                    done: t.done,
                    overdue: overdue,
                    evidence: t.evidence ?? "",
                    recordingId: rid,
                    recordingTitle: recTitle,
                    occurredAt: occ,
                    contact: contact,
                    project: proj
                )
            )
        }

        struct Bucket {
            let key: String
            let title: String
            let project: String
            var entities: Set<String> = []
            var updates: [InstructionUpdate] = []
            var commitments: [CommitmentItem] = []
        }

        var buckets: [String: Bucket] = [:]
        var bucketOrder: [String] = []

        for r in liveRecs {
            let summary = (r.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rTodos = todosByRec[r.id] ?? []
            if summary.isEmpty && rTodos.isEmpty { continue }
            let proj = recProject[r.id] ?? "日常沟通与综合协作"
            let contact = recContact[r.id]
            let key = (contact != nil && proj == "日常沟通与综合协作") ? "contact:\(contact!)" : "project:\(proj)"
            let bTitle = (contact != nil && proj == "日常沟通与综合协作") ? "与\(contact!)的协作事项" : proj
            if buckets[key] == nil {
                buckets[key] = Bucket(key: key, title: bTitle, project: proj)
                bucketOrder.append(key)
            }
            if let contact { buckets[key]?.entities.insert(contact) }
            if !summary.isEmpty {
                let hasOverride = !(buckets[key]?.updates.isEmpty ?? true) &&
                    changeKeywords.contains(where: { summary.contains($0) || r.title.contains($0) })
                if hasOverride, let lastIdx = buckets[key]?.updates.indices.last {
                    if buckets[key]?.updates[lastIdx].superseded == false {
                        buckets[key]?.updates[lastIdx].superseded = true
                        buckets[key]?.updates[lastIdx].supersededByRecordingTitle = r.title
                        buckets[key]?.updates[lastIdx].overrideNote = "被后续沟通「\(r.title)」更新口径"
                    }
                }
                buckets[key]?.updates.append(
                    InstructionUpdate(
                        recordingId: r.id,
                        recordingTitle: r.title.isEmpty ? "录音记录" : r.title,
                        occurredAt: r.occurredAt ?? "",
                        content: summary,
                        superseded: false,
                        supersededByRecordingTitle: nil,
                        overrideNote: nil
                    )
                )
            }
        }

        for c in allCommitments {
            let key = (c.contact != nil && c.project == "日常沟通与综合协作") ? "contact:\(c.contact!)" : "project:\(c.project)"
            let bTitle = (c.contact != nil && c.project == "日常沟通与综合协作") ? "与\(c.contact!)的协作事项" : c.project
            if buckets[key] == nil {
                buckets[key] = Bucket(key: key, title: bTitle, project: c.project)
                bucketOrder.append(key)
            }
            if let contact = c.contact { buckets[key]?.entities.insert(contact) }
            buckets[key]?.commitments.append(c)
        }

        let events: [EventTimeline] = bucketOrder.compactMap { key in
            guard let b = buckets[key] else { return nil }
            let openList = b.commitments.filter { !$0.done }
            let doneCnt = b.commitments.filter(\.done).count
            let latest = b.updates.last(where: { !$0.superseded })?.content ?? openList.first?.title ?? "暂无摘要"
            return EventTimeline(
                id: b.key,
                title: b.title,
                project: b.project,
                entities: b.entities.sorted(),
                latestInstruction: latest,
                updates: b.updates,
                openCommitments: openList,
                doneCount: doneCnt
            )
        }.sorted { a, b in
            if a.openCommitments.count != b.openCommitments.count {
                return a.openCommitments.count > b.openCommitments.count
            }
            return a.updates.count > b.updates.count
        }

        var openByEntity: [String: Int] = [:]
        for c in allCommitments where !c.done {
            if let contact = c.contact { openByEntity[contact, default: 0] += 1 }
        }

        let entities: [EntitySummary] = entityRecCount.map { name, count in
            EntitySummary(
                name: name,
                aliases: [],
                recordingCount: count,
                openCommitmentCount: openByEntity[name, default: 0],
                latestOccurredAt: entityLatest[name] ?? "",
                projects: (entityProjects[name] ?? []).sorted()
            )
        }.sorted { a, b in
            if a.openCommitmentCount != b.openCommitmentCount { return a.openCommitmentCount > b.openCommitmentCount }
            return a.recordingCount > b.recordingCount
        }

        let openCommitments = allCommitments.filter { !$0.done }
        let overdueCommitments = openCommitments.filter(\.overdue)

        return Snapshot(
            generatedAt: now,
            ownerName: ownerName,
            entities: entities,
            events: events,
            openCommitments: openCommitments,
            overdueCommitments: overdueCommitments
        )
    }

    static func buildPreCallBrief(snapshot: Snapshot, query: String = "") -> String {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchedEvents = q.isEmpty ? Array(snapshot.events.prefix(5)) : snapshot.events.filter {
            $0.title.localizedCaseInsensitiveContains(q) ||
            $0.project.localizedCaseInsensitiveContains(q) ||
            $0.entities.contains(where: { $0.localizedCaseInsensitiveContains(q) })
        }
        let matchedCommitments = q.isEmpty ? Array(snapshot.openCommitments.prefix(10)) : snapshot.openCommitments.filter {
            ($0.contact?.localizedCaseInsensitiveContains(q) ?? false) ||
            $0.project.localizedCaseInsensitiveContains(q) ||
            $0.title.localizedCaseInsensitiveContains(q) ||
            $0.recordingTitle.localizedCaseInsensitiveContains(q)
        }
        var lines: [String] = []
        lines.append("# 会前/通话前回顾：\(q.isEmpty ? "全局重点" : q)")
        lines.append("")
        lines.append("## 一、未闭环承诺与待办（\(matchedCommitments.count) 项）")
        if matchedCommitments.isEmpty {
            lines.append("- 当前无未完成承诺事项。")
        } else {
            for c in matchedCommitments.prefix(12) {
                let tag = c.overdue ? "【已逾期 \(c.due)】" : (!c.due.isEmpty ? "（截止 \(c.due)）" : "")
                lines.append("- [ ] **\(c.title)** \(tag) — 来源：《\(c.recordingTitle)》")
                if !c.evidence.isEmpty { lines.append("  - 原文依据：「\(c.evidence)」") }
            }
        }
        lines.append("")
        lines.append("## 二、事件口径演进与最新指示")
        if matchedEvents.isEmpty {
            lines.append("- 暂无匹配的事件时间线。")
        } else {
            for ev in matchedEvents.prefix(6) {
                let who = ev.entities.isEmpty ? "未标注" : ev.entities.joined(separator: "、")
                lines.append("### \(ev.title)（涉及：\(who)）")
                lines.append("- **当前口径**：\(ev.latestInstruction)")
                for u in ev.updates.suffix(4) {
                    let d = String(u.occurredAt.prefix(10))
                    if u.superseded {
                        lines.append("  - ~~[\(d) 《\(u.recordingTitle)》] \(u.content)~~ （\(u.overrideNote ?? "已被新口径覆盖")）")
                    } else {
                        lines.append("  - [\(d) 《\(u.recordingTitle)》] \(u.content)")
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func exportPortfolioMarkdown(snapshot: Snapshot, includeAttribution: Bool = false) -> String {
        let dateStr = String(Dates.string(snapshot.generatedAt).prefix(10))
        var lines: [String] = []
        lines.append("# 跨录音工作记忆与项目周报（\(dateStr)）")
        lines.append("")
        lines.append("- **未闭环待办总数**：\(snapshot.openCommitments.count) 项（其中逾期 \(snapshot.overdueCommitments.count) 项）")
        lines.append("- **活跃项目/事件流**：\(snapshot.events.count) 个")
        lines.append("- **识别高频协作联系人**：\(snapshot.entities.count) 人")
        lines.append("")

        if !snapshot.entities.isEmpty {
            lines.append("## 一、关键协作人物台账")
            for e in snapshot.entities.prefix(15) {
                lines.append("- **\(e.name)**：共 \(e.recordingCount) 段录音 · 待推进 \(e.openCommitmentCount) 项 · 关联项目：\(e.projects.joined(separator: "、"))")
            }
            lines.append("")
        }

        lines.append("## 二、按项目汇总事件与口径演进（新指示覆盖旧口径）")
        for ev in snapshot.events {
            lines.append("### \(ev.title)")
            if !ev.entities.isEmpty {
                lines.append("- **关联联系人**：\(ev.entities.joined(separator: "、"))")
            }
            lines.append("- **最新指示/进展**：\(ev.latestInstruction)")
            if ev.updates.count > 1 {
                lines.append("- **口径时间线**：")
                for u in ev.updates.suffix(5) {
                    let d = String(u.occurredAt.prefix(10))
                    if u.superseded {
                        lines.append("  - ~~[\(d)] \(u.content)~~ *（\(u.overrideNote ?? "旧口径已覆盖")）*")
                    } else {
                        lines.append("  - [\(d)] \(u.content)")
                    }
                }
            }
            if !ev.openCommitments.isEmpty {
                lines.append("- **待办承诺（\(ev.openCommitments.count) 项未完 / \(ev.doneCount) 项已完）**：")
                for c in ev.openCommitments.prefix(10) {
                    let dueTag = c.due.isEmpty ? "" : "（截止：\(c.due)）"
                    lines.append("  - [ ] \(c.title)\(dueTag) — *来源：《\(c.recordingTitle)》*")
                }
            }
            lines.append("")
        }
        if includeAttribution {
            lines.append("---")
            lines.append("*由录音助手生成（含原文依据）*")
        }
        return lines.joined(separator: "\n")
    }
}

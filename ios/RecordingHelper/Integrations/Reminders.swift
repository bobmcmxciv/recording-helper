import EventKit
import Foundation

/// Adds a confirmed todo to Apple Reminders. Parses common Chinese relative dates into calendar
/// dueDateComponents when possible, and preserves the raw due text + source quotation in notes.
enum Reminders {
    static func add(_ todo: Todo, recordingTitle: String?) async throws {
        let store = EKEventStore()
        guard try await store.requestFullAccessToReminders() else {
            throw AnalysisError.message("没有“提醒事项”权限，请在“设置 > 隐私与安全性 > 提醒事项”中允许录音助手")
        }
        let r = EKReminder(eventStore: store)
        r.title = todo.title
        if let dueComps = parseDueDateComponents(todo.due) {
            r.dueDateComponents = dueComps
        }
        var notes: [String] = []
        if let due = todo.due, !due.isEmpty { notes.append("期限：\(due)") }
        if let e = todo.evidence, !e.isEmpty { notes.append("原文：\(e)") }
        if let t = recordingTitle { notes.append("来自录音：\(t)") }
        notes.append("[RH:\(todo.id)]")
        r.notes = notes.joined(separator: "\n")
        guard let calendar = store.defaultCalendarForNewReminders() else { throw AnalysisError.message("没有可用的提醒事项列表") }
        r.calendar = calendar
        try store.save(r, commit: true)
    }

    /// Bidirectional status sync between RecordingHelper `Store` and system Apple Reminders.
    /// Matches reminders by `[RH:<todo.id>]` tag in notes or exact title, syncing completion state both ways.
    @MainActor
    static func syncBidirectional(with appStore: Store) async throws -> Int {
        let ekStore = EKEventStore()
        guard try await ekStore.requestFullAccessToReminders() else {
            throw AnalysisError.message("没有“提醒事项”权限，请在“设置 > 隐私与安全性 > 提醒事项”中允许录音助手")
        }
        let predicate = ekStore.predicateForReminders(in: nil)
        let reminders: [EKReminder] = await withCheckedContinuation { cont in
            ekStore.fetchReminders(matching: predicate) { list in
                cont.resume(returning: list ?? [])
            }
        }
        var syncedCount = 0
        var byTodoId: [String: EKReminder] = [:]
        var byTitle: [String: EKReminder] = [:]
        for r in reminders {
            if let notes = r.notes,
               let range = notes.range(of: #"\[RH:(todo-[^\]]+)\]"#, options: .regularExpression) {
                let tag = String(notes[range])
                let tid = String(tag.dropFirst(4).dropLast(1))
                byTodoId[tid] = r
            }
            if let title = r.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                byTitle[title] = r
            }
        }
        for todo in appStore.todos {
            guard let reminder = byTodoId[todo.id] ?? byTitle[todo.title.trimmingCharacters(in: .whitespacesAndNewlines)] else {
                continue
            }
            if reminder.isCompleted && !todo.done {
                appStore.setDone(todo.id, true)
                syncedCount += 1
            } else if todo.done && !reminder.isCompleted {
                reminder.isCompleted = true
                reminder.completionDate = Date()
                try? ekStore.save(reminder, commit: false)
                syncedCount += 1
            }
        }
        try? ekStore.commit()
        return syncedCount
    }

    static func parseDueDateComponents(_ raw: String?) -> DateComponents? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let cal = Calendar.current
        let now = Date()
        var targetDate: Date?

        if text.contains("今天") || text.contains("今日") {
            targetDate = now
        } else if text.contains("明天") || text.contains("明日") {
            targetDate = cal.date(byAdding: .day, value: 1, to: now)
        } else if text.contains("后天") {
            targetDate = cal.date(byAdding: .day, value: 2, to: now)
        } else {
            let weekdayMap: [(String, Int)] = [
                ("周一", 2), ("星期一", 2),
                ("周二", 3), ("星期二", 3),
                ("周三", 4), ("星期三", 4),
                ("周四", 5), ("星期四", 5),
                ("周五", 6), ("星期五", 6),
                ("周六", 7), ("星期六", 7),
                ("周日", 1), ("周天", 1), ("星期日", 1), ("星期天", 1)
            ]
            for (token, wd) in weekdayMap where text.contains(token) {
                let isNextWeek = text.contains("下周") || text.contains("下星期")
                let curWd = cal.component(.weekday, from: now)
                var delta = (wd - curWd + 7) % 7
                if delta == 0 || isNextWeek { delta += 7 }
                targetDate = cal.date(byAdding: .day, value: delta, to: now)
                break
            }
        }

        guard let date = targetDate else { return nil }
        var comps = cal.dateComponents([.year, .month, .day], from: date)
        comps.hour = 9
        comps.minute = 0
        return comps
    }
}

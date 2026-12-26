import SwiftUI

struct TodosView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case open = "未完成"
        case review = "待核对"
        case done = "已完成"
        var id: String { rawValue }
    }

    enum Category: String, CaseIterable, Identifiable {
        case all = "全部"
        case work = "公事"
        case personal = "私事"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @State private var filter: Filter = .open
    @State private var category: Category = .all
    @State private var editing: Todo?
    @State private var adding = false
    @State private var showAdvisor = false
    @State private var isMultiSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var postponeTargetIds: [String] = []
    @State private var showCustomPostpone = false
    @State private var customPostponeDate: Date = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var advisorCache = AdvisorCountsCache()

    var body: some View {
        let allTodos = store.todos
        let openTodos = allTodos.filter { !$0.done }
        let advisorCounts = advisorCache.counts(store: store)
        let recordingFiltered = app.filterRecordingIdInTodos.map { rid in
            allTodos.filter { $0.recordingId == rid }
        } ?? allTodos
        let filterCounts = recordingFiltered.reduce(into: (open: 0, review: 0, done: 0)) { totals, t in
            if !t.done { totals.open += 1 }
            if t.needsReview { totals.review += 1 }
            if t.done { totals.done += 1 }
        }
        let statusFiltered = recordingFiltered.filter { t in
            switch filter {
            case .open: !t.done
            case .review: t.needsReview
            case .done: t.done
            }
        }
        let list = statusFiltered.filter { t in
            switch category {
            case .all: true
            case .work: t.category == "work"
            case .personal: t.category == "personal"
            }
        }

        List {
            if let rid = app.filterRecordingIdInTodos, let rec = store.recording(rid) {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在筛选录音关联待办")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.blue)
                            Text(rec.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("返回录音") {
                            app.openRecordingDetail(rid)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.glass)
                        Button("显示全部") {
                            Haptics.selection()
                            app.filterRecordingIdInTodos = nil
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.glassProminent)
                    }
                    .padding(.vertical, 4)
                }
            }

            if !openTodos.isEmpty && app.filterRecordingIdInTodos == nil {
                Section {
                    Button {
                        Haptics.medium()
                        showAdvisor = true
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(LinearGradient(colors: [.purple, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 40, height: 40)
                                Image(systemName: "sparkles")
                                    .font(.headline.weight(.bold))
                                    .foregroundStyle(.white)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("AI 智能梳理与过期诊断")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("共 \(openTodos.count) 项")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.purple)
                                }
                                Text("发现 \(advisorCounts.stale) 项久远/无所谓、\(advisorCounts.likelyDone) 项疑似已做完 · 点此分类清理")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .glassEffect(.regular.tint(.purple.opacity(0.10)).interactive(), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 2, trailing: 4))
            }

            Section {
                VStack(spacing: 10) {
                    Picker("状态", selection: $filter) {
                        ForEach(Filter.allCases) { item in
                            Text("\(item.rawValue) (\(count(for: item, using: filterCounts)))").tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 8) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(Category.allCases) { cat in
                                    let selected = (category == cat)
                                    Button {
                                        withAnimation(.snappy(duration: 0.22)) { category = cat }
                                    } label: {
                                        Text(cat.rawValue)
                                            .font(.caption.weight(selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? .blue : .primary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 6)
                                            .glassEffect(
                                                selected ? .regular.tint(.blue.opacity(0.22)).interactive() : .regular.interactive(),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        Spacer()

                        if filter == .review && !list.isEmpty {
                            Button("全部确认") {
                                Haptics.success()
                                for item in list where item.needsReview {
                                    store.markReviewed(item.id)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.glass)
                        }
                    }
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4))

            ForEach(list) { t in
                HStack(spacing: 10) {
                    if isMultiSelecting {
                        Image(systemName: selectedIds.contains(t.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(selectedIds.contains(t.id) ? .blue : .secondary)
                    }
                    TodoRow(todo: t, showEvidence: true, showSourceLink: !isMultiSelecting)
                }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Haptics.selection()
                        if isMultiSelecting {
                            if selectedIds.contains(t.id) { selectedIds.remove(t.id) }
                            else { selectedIds.insert(t.id) }
                        } else {
                            editing = t
                        }
                    }
                    .contextMenu {
                        Button {
                            postpone([t.id], daysFromNow: 1)
                        } label: {
                            Label("推迟到明天", systemImage: "calendar.badge.clock")
                        }
                        Button {
                            postpone([t.id], daysFromNow: 7)
                        } label: {
                            Label("推迟到下周", systemImage: "calendar")
                        }
                        Button {
                            postponeTargetIds = [t.id]
                            showCustomPostpone = true
                        } label: {
                            Label("推迟到指定日期…", systemImage: "calendar.badge.plus")
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button(t.done ? "未完成" : "完成") {
                            Haptics.success()
                            store.setDone(t.id, !t.done)
                        }
                        .tint(.green)
                        Button("推迟明天") {
                            postpone([t.id], daysFromNow: 1)
                        }
                        .tint(.indigo)
                        Button("提醒事项") {
                            Task {
                                do {
                                    try await Reminders.add(t, recordingTitle: t.recordingId.flatMap { store.recording($0)?.title })
                                    Haptics.success()
                                    AppModel.shared.banner = "已添加到系统提醒事项"
                                } catch {
                                    Haptics.warning()
                                    AppModel.shared.banner = error.localizedDescription
                                }
                            }
                        }
                        .tint(.orange)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("删除", role: .destructive) {
                            Haptics.warning()
                            store.delete(t.id)
                        }
                        if t.needsReview {
                            Button("确认") {
                                Haptics.success()
                                store.markReviewed(t.id)
                            }
                            .tint(.blue)
                        }
                    }
            }
        }
        .sensoryFeedback(.selection, trigger: filter)
        .sensoryFeedback(.selection, trigger: category)
        .safeAreaInset(edge: .bottom) {
            if isMultiSelecting {
                VStack(spacing: 10) {
                    HStack {
                        Text("已选 \(selectedIds.count) 项")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(selectedIds.count == list.count && !list.isEmpty ? "取消全选" : "全选当前列表") {
                            Haptics.selection()
                            if selectedIds.count == list.count {
                                selectedIds.removeAll()
                            } else {
                                selectedIds = Set(list.map(\.id))
                            }
                        }
                        .font(.caption.weight(.semibold))
                    }

                    HStack(spacing: 10) {
                        Button {
                            batchMarkDone()
                        } label: {
                            Label("完成", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(selectedIds.isEmpty)

                        Menu {
                            Button("明天") { postpone(Array(selectedIds), daysFromNow: 1) }
                            Button("下周") { postpone(Array(selectedIds), daysFromNow: 7) }
                            Button("自定义日期…") {
                                postponeTargetIds = Array(selectedIds)
                                showCustomPostpone = true
                            }
                        } label: {
                            Label("推迟", systemImage: "calendar.badge.clock")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .disabled(selectedIds.isEmpty)

                        Menu {
                            Button("公事") { batchSetCategory("work") }
                            Button("私事") { batchSetCategory("personal") }
                            Button("未分类") { batchSetCategory("") }
                        } label: {
                            Label("分类", systemImage: "tag")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .disabled(selectedIds.isEmpty)

                        Button(role: .destructive) {
                            batchIgnore()
                        } label: {
                            Label("忽略", systemImage: "trash")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .disabled(selectedIds.isEmpty)
                    }
                }
                .padding(14)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }
        }
        .overlay {
            if list.isEmpty {
                ContentUnavailableView(
                    filter == .review ? "没有待核对的 AI 待办" : "没有待办事项",
                    systemImage: "checklist",
                    description: Text("你可以从录音自动提取待办，或点右上角“+”手动新建。")
                )
            }
        }
        .navigationTitle("待办")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if !openTodos.isEmpty {
                    Button {
                        Haptics.medium()
                        showAdvisor = true
                    } label: {
                        Label("AI 梳理", systemImage: "sparkles")
                    }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if !list.isEmpty || isMultiSelecting {
                    Button(isMultiSelecting ? "退出多选" : "多选") {
                        Haptics.selection()
                        withAnimation(.snappy(duration: 0.22)) {
                            isMultiSelecting.toggle()
                            selectedIds.removeAll()
                        }
                    }
                }
                Button {
                    Haptics.light()
                    adding = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(item: $editing) { TodoEditSheet(todo: $0) }
        .sheet(isPresented: $adding) { TodoEditSheet(todo: nil) }
        .sheet(isPresented: $showAdvisor) { TodoAdvisorSheet() }
        .sheet(isPresented: $showCustomPostpone) {
            NavigationStack {
                Form {
                    DatePicker("推迟到日期", selection: $customPostponeDate, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                }
                .navigationTitle("选择推迟日期")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showCustomPostpone = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("确定") {
                            applyPostponeDate(postponeTargetIds, date: customPostponeDate)
                            showCustomPostpone = false
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private static let dueDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func postpone(_ ids: [String], daysFromNow: Int) {
        let target = Calendar.current.date(byAdding: .day, value: daysFromNow, to: Date()) ?? Date()
        applyPostponeDate(ids, date: target)
    }

    private func applyPostponeDate(_ ids: [String], date: Date) {
        guard !ids.isEmpty else { return }
        let dueStr = Self.dueDayFormatter.string(from: date)
        for id in ids {
            store.update(todo: id) { $0.due = dueStr; $0.reviewed = true }
        }
        Haptics.success()
        app.banner = "已推迟 \(ids.count) 项至 \(dueStr)（原录音时间不变）"
        selectedIds.removeAll()
        isMultiSelecting = false
    }

    private func batchMarkDone() {
        let ids = Array(selectedIds)
        guard !ids.isEmpty else { return }
        for id in ids { store.setDone(id, true) }
        Haptics.success()
        app.banner = "已完成 \(ids.count) 项待办"
        selectedIds.removeAll()
        isMultiSelecting = false
    }

    private func batchSetCategory(_ cat: String) {
        let ids = Array(selectedIds)
        guard !ids.isEmpty else { return }
        for id in ids { store.update(todo: id) { $0.category = cat; $0.reviewed = true } }
        Haptics.success()
        app.banner = "已更新 \(ids.count) 项分类"
        selectedIds.removeAll()
        isMultiSelecting = false
    }

    private func batchIgnore() {
        let ids = Array(selectedIds)
        guard !ids.isEmpty else { return }
        for id in ids { store.delete(id) }
        Haptics.warning()
        app.banner = "已忽略 \(ids.count) 项待办"
        selectedIds.removeAll()
        isMultiSelecting = false
    }

    private func count(for item: Filter, using totals: (open: Int, review: Int, done: Int)) -> Int {
        switch item {
        case .open: return totals.open
        case .review: return totals.review
        case .done: return totals.done
        }
    }
}

/// Reuses the advisor report across filter, selection and animation body passes; recomputes once per store mutation.
@MainActor
private final class AdvisorCountsCache {
    private var revision: UInt64 = .max
    private var stale = 0
    private var likelyDone = 0

    func counts(store: Store) -> (stale: Int, likelyDone: Int) {
        let current = store.revision
        if revision != current {
            let report = TodoAdvisor.buildInstantReport(store: store, staleThresholdDays: 2)
            stale = report.staleItems.count
            likelyDone = report.likelyDoneItems.count
            revision = current
        }
        return (stale, likelyDone)
    }
}

struct TodoRow: View {
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    let todo: Todo
    var showEvidence = false
    var showSourceLink = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                Haptics.success()
                store.setDone(todo.id, !todo.done)
            } label: {
                Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(todo.done ? .green : .secondary)
                    .padding(.top, 1)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 6) {
                Text(todo.title)
                    .font(.body.weight(.medium))
                    .strikethrough(todo.done)
                    .foregroundStyle(todo.done ? .secondary : .primary)

                HStack(spacing: 6) {
                    if todo.needsReview {
                        tag("待核对", icon: "sparkles", color: .orange)
                    }
                    if todo.category == "work" {
                        tag("公事", icon: "briefcase.fill", color: .blue)
                    } else if todo.category == "personal" {
                        tag("私事", icon: "person.fill", color: .purple)
                    }
                    if let due = todo.due, !due.isEmpty {
                        Label(due, systemImage: "calendar")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if showSourceLink, let rid = todo.recordingId, let rec = store.recording(rid) {
                    Button {
                        app.openRecordingDetail(rid)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10, weight: .semibold))
                            Text(rec.title)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8, weight: .bold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.teal.opacity(0.12), in: Capsule())
                        .foregroundStyle(.teal)
                    }
                    .buttonStyle(.plain)
                }

                if showEvidence, let e = todo.evidence, !e.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: 3)
                        Text("“\(e)”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 4)

            Button {
                Task {
                    do {
                        try await Reminders.add(todo, recordingTitle: todo.recordingId.flatMap { store.recording($0)?.title })
                        Haptics.success()
                        AppModel.shared.banner = "已添加到系统提醒事项"
                    } catch {
                        Haptics.warning()
                        AppModel.shared.banner = error.localizedDescription
                    }
                }
            } label: {
                Image(systemName: "bell.badge")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.blue)
                    .padding(7)
                    .background(Color.blue.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("添加到系统提醒事项")
        }
        .padding(.vertical, 3)
    }

    private func tag(_ s: String, icon: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(s)
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }
}

struct TodoEditSheet: View {
    @EnvironmentObject var store: Store
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var player = Player()
    let todo: Todo?
    @State private var title = ""
    @State private var due = ""
    @State private var category = ""
    @State private var reminderBusy = false

    private let dueSuggestions = ["今天", "明天", "本周五", "下周一"]

    var body: some View {
        NavigationStack {
            Form {
                Section("事项内容") {
                    TextField("需要做什么？", text: $title, axis: .vertical)
                        .lineLimit(2...5)
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("期限（可选，如“周五前”）", text: $due)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(dueSuggestions, id: \.self) { chip in
                                    Button {
                                        Haptics.selection()
                                        due = chip
                                    } label: {
                                        Text(chip)
                                            .font(.caption.weight(.medium))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 4)
                                            .background(
                                                due == chip ? Color.blue.opacity(0.18) : Color.secondary.opacity(0.12),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(due == chip ? .blue : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    Picker("分类", selection: $category) {
                        Text("未分类").tag("")
                        Text("公事").tag("work")
                        Text("私事").tag("personal")
                    }
                }

                if let t = todo {
                    if let e = t.evidence, !e.isEmpty {
                        Section("原文依据") {
                            Text("“\(e)”")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    if let rid = t.recordingId, let r = store.recording(rid) {
                        let local = store.local(rid)
                        Section("来源录音（可直接播放或跳转全文）") {
                            LabeledContent("标题", value: r.title)
                            LabeledContent("时间", value: Dates.long(r.date))

                            if let file = local?.audioFile,
                               FileManager.default.fileExists(atPath: AudioFiles.url(file).path) {
                                PlayerRow(player: player)
                                    .padding(.vertical, 4)
                                    .onAppear { player.load(AudioFiles.url(file)) }
                            }

                            Button {
                                player.stop()
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                    app.openRecordingDetail(rid)
                                }
                            } label: {
                                HStack {
                                    Label("跳转到该录音查看全文与详情", systemImage: "waveform.badge.magnifyingglass")
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Image(systemName: "arrow.up.right")
                                        .font(.caption.weight(.bold))
                                }
                            }
                        }
                    }
                    Section {
                        Button {
                            reminderBusy = true
                            Task {
                                do {
                                    try await Reminders.add(t, recordingTitle: t.recordingId.flatMap { store.recording($0)?.title })
                                    Haptics.success()
                                    app.banner = "已添加到系统提醒事项"
                                } catch {
                                    Haptics.warning()
                                    app.banner = error.localizedDescription
                                }
                                reminderBusy = false
                            }
                        } label: {
                            Label("添加到系统“提醒事项”", systemImage: "bell.badge.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(reminderBusy)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
            }
            .navigationTitle(todo == nil ? "新建待办" : "编辑待办")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                title = todo?.title ?? ""
                due = todo?.due ?? ""
                category = todo?.category ?? ""
            }
            .onDisappear {
                player.stop()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Haptics.success()
                        save()
                        dismiss()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save() {
        let t = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        let d = String(due.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        if let todo {
            store.update(todo: todo.id) {
                $0.title = t
                $0.due = d
                $0.category = category
                $0.reviewed = true
            }
        } else {
            store.addTodo(title: t, due: d, category: category)
        }
    }
}

struct TodoAdvisorSheet: View {
    @EnvironmentObject var store: Store
    @Environment(AppModel.self) private var app
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss
    @State private var thresholdDays = 2
    @State private var report: TodoPortfolioReport?
    @State private var aiRunning = false
    @State private var selectedTodoForAudio: Todo?
    @State private var aiError = ""
    @State private var aiTask: Task<Void, Never>?
    @State private var pendingDeletes: [Todo] = []
    @State private var confirmDelete = false
    @State private var workingMemory: WorkingMemory.Snapshot?
    @State private var weeklyMarkdown = ""

    private let thresholds = [1, 2, 7, 14, 30]

    var body: some View {
        let current = report ?? TodoAdvisor.buildInstantReport(store: store, staleThresholdDays: thresholdDays)
        let wm = workingMemory ?? WorkingMemory.buildSnapshot(recordings: store.recordings, todos: store.todos)
        let weeklyMd = weeklyMarkdown.isEmpty ? WorkingMemory.exportPortfolioMarkdown(snapshot: wm) : weeklyMarkdown
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label(current.sourceModel.map { "\($0) 已生成建议" } ?? "本机规则分类与过期提示", systemImage: "sparkles")
                                .font(.headline)
                                .foregroundStyle(.purple)
                            Spacer()
                            if aiRunning {
                                ProgressView().controlSize(.small)
                            }
                        }

                        Text(current.overallGuidance)
                            .font(.subheadline)
                            .lineSpacing(3)
                            .foregroundStyle(.primary)
                        if !aiError.isEmpty { Text(aiError).font(.footnote).foregroundStyle(.red) }

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            Text("“日期过于久远（做不做无所谓）”判定阈值：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                ForEach(thresholds, id: \.self) { days in
                                    let active = (thresholdDays == days)
                                    Button {
                                        Haptics.selection()
                                        thresholdDays = days
                                        refreshReport()
                                    } label: {
                                        Text("≥\(days)天前")
                                            .font(.caption.weight(active ? .semibold : .medium))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(active ? Color.purple.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                                            .foregroundStyle(active ? .purple : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                if !current.staleItems.isEmpty {
                    Section {
                        ForEach(current.staleItems) { item in
                            advisorRow(item: item, badgeColor: .orange)
                        }
                    } header: {
                        HStack {
                            Label("久远或无所谓 · 建议直接清理 (\(current.staleItems.count))", systemImage: "clock.badge.xmark")
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("一键全部忽略") {
                                Haptics.warning()
                                pendingDeletes = current.staleItems.map(\.todo)
                                confirmDelete = true
                            }
                            .font(.caption.weight(.bold))
                        }
                    } footer: {
                        Text("这些事项的录音发生日期较早，或对话中已表示无需处理，现在做不做都无所谓。")
                    }
                }

                if !current.likelyDoneItems.isEmpty {
                    Section {
                        ForEach(current.likelyDoneItems) { item in
                            advisorRow(item: item, badgeColor: .green)
                        }
                    } header: {
                        HStack {
                            Label("疑似已做完 · 建议确认勾掉 (\(current.likelyDoneItems.count))", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            Spacer()
                            Button("一键全部标为已做完") {
                                Haptics.success()
                                for item in current.likelyDoneItems {
                                    store.setDone(item.todo.id, true)
                                }
                                app.banner = "已将 \(current.likelyDoneItems.count) 条事项标为已完成"
                                refreshReport()
                            }
                            .font(.caption.weight(.bold))
                        }
                    } footer: {
                        Text("这些多为通话中顺手核查的即时小事（如查密码、看一眼信息），通常已经办妥。")
                    }
                }

                if !current.themes.isEmpty {
                    ForEach(current.themes, id: \.theme) { group in
                        Section(group.theme + " (\(group.items.count))") {
                            ForEach(group.items) { item in
                                advisorRow(item: item, badgeColor: .blue)
                            }
                        }
                    }
                }

                Section("跨录音工作记忆（\(wm.events.count) 个项目 · \(wm.entities.count) 位联系人）") {
                    ForEach(wm.events.prefix(6)) { ev in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(ev.title)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("待推进 \(ev.openCommitments.count)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.blue)
                            }
                            if !ev.entities.isEmpty {
                                Text("关联联系人：\(ev.entities.joined(separator: "、"))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text("最新口径：\(ev.latestInstruction)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            if ev.supersededCount > 0 {
                                Text("含 \(ev.supersededCount) 条旧口径覆盖")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    ShareLink(item: weeklyMd, subject: Text("跨录音工作记忆与项目周报")) {
                        Label("导出跨录音项目周报 (Markdown)", systemImage: "doc.richtext")
                    }
                    Button {
                        Task {
                            do {
                                let count = try await Reminders.syncBidirectional(with: store)
                                app.banner = "已与系统提醒事项双向同步 \(count) 条状态"
                            } catch {
                                app.banner = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("与系统「提醒事项」双向同步完成状态", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
            .navigationTitle("AI 智能梳理指导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Haptics.light()
                        runDeepAI()
                    } label: {
                        Label("深度诊断", systemImage: "wand.and.stars")
                    }
                    .disabled(aiRunning)
                }
            }
            .sheet(item: $selectedTodoForAudio) { TodoEditSheet(todo: $0) }
            .confirmationDialog("删除所选 \(pendingDeletes.count) 项待办？模型建议并不代表事项已经失效。删除会同步，当前页面没有一键撤销。", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("确认删除", role: .destructive) {
                    let ids = pendingDeletes.compactMap { store.todo($0.id)?.isDeleted == false ? $0.id : nil }
                    for id in ids { store.delete(id) }
                    pendingDeletes = []
                    app.banner = "已清理 \(ids.count) 条事项"
                    refreshReport()
                }
            }
            .task {
                refreshWorkingMemory()
                refreshReport()
                runDeepAI()
            }
            .task(id: store.revision) {
                refreshWorkingMemory()
            }
            .onDisappear { aiTask?.cancel() }
        }
    }

    @ViewBuilder
    private func advisorRow(item: TodoAdviceItem, badgeColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.todo.title)
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 6) {
                        Text(item.theme)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(badgeColor)
                        if let recTitle = item.recordingTitle {
                            Text("来自《\(recTitle)》· \(item.ageDays == 0 ? "今天" : "\(item.ageDays)天前")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer()
            }

            Text(item.reason)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    Haptics.success()
                    store.setDone(item.todo.id, true)
                    refreshReport()
                } label: {
                    Label("已做完", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.glass)
                .tint(.green)

                Button(role: .destructive) {
                    Haptics.warning()
                    pendingDeletes = [item.todo]
                    confirmDelete = true
                } label: {
                    Label("无所谓·忽略", systemImage: "xmark.bin.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.glass)
                .tint(.orange)

                if item.todo.recordingId != nil {
                    Button {
                        Haptics.selection()
                        selectedTodoForAudio = item.todo
                    } label: {
                        Label("听录音/详情", systemImage: "play.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.glass)
                }
                Spacer()
            }
        }
        .padding(.vertical, 4)
    }

    private func refreshWorkingMemory() {
        let snapshot = WorkingMemory.buildSnapshot(recordings: store.recordings, todos: store.todos)
        workingMemory = snapshot
        weeklyMarkdown = WorkingMemory.exportPortfolioMarkdown(snapshot: snapshot)
    }

    private func refreshReport() {
        aiTask?.cancel()
        report = TodoAdvisor.buildInstantReport(store: store, staleThresholdDays: thresholdDays)
    }

    private func runDeepAI() {
        let base = TodoAdvisor.buildInstantReport(store: store, staleThresholdDays: thresholdDays)
        report = base
        guard !base.items.isEmpty else { return }
        guard DeviceWork.canAnalyzeVoice else { aiError = "请先结束录音、转写、声纹分析或模型安装"; return }
        aiError = ""; aiRunning = true; DeviceWork.inference = true
        aiTask = Task {
            defer { aiRunning = false; DeviceWork.inference = false }
            do {
                guard let engine = try processor.analysisEngine() as? PortfolioEngine else {
                    throw AnalysisError.message("当前选择规则快筛；如需深度复核，请先在设置中明确选择模型")
                }
                let refined = try await TodoAdvisor.refineWithAI(base: base, engine: engine)
                try Task.checkCancellation()
                report = refined
            } catch is CancellationError { aiError = "已取消复核，原报告保留" }
            catch { aiError = error.localizedDescription }
        }
    }
}

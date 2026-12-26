import SwiftUI
import UniformTypeIdentifiers

private struct PeopleExport: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw AnalysisError.message("人物文件无法读取") }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct PeopleView: View {
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject private var store: Store
    @StateObject private var library = PeopleLibrary.shared
    @State private var importer = false
    @State private var exporter = false
    @State private var exportDocument = PeopleExport(data: Data())
    @State private var importData: Data?
    @State private var importCount = 0
    @State private var confirmImport = false
    @State private var editor = false
    @State private var expected: KnownPerson?
    @State private var name = ""
    @State private var type = "person"
    @State private var notes = ""
    @State private var aliasPerson: KnownPerson?
    @State private var aliasValue = ""
    @State private var aliasConfirmed = true
    @State private var aliasPrompt = false
    @State private var deletePerson: KnownPerson?
    @State private var deletePrompt = false
    @State private var notice = ""

    var body: some View {
        List {
            Section {
                Label("已开启自动人物与同音别名整理", systemImage: "wand.and.stars")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.blue)
                Text("系统会自动从通话标题、说话人、纪要待办与 AI 校对结果中提取人物、关联项目及同音错字别名，并在校对时自动应用，无需逐条手动录入或勾选。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    Haptics.medium()
                    Task {
                        let res = await library.autoOrganizeInBackground(store: store, force: true)
                        notice = "自动整理完成：当前共 \(library.catalog.people.count) 位人物/术语（本次新增 \(res.addedPeople) 人、\(res.addedAliases) 个同音别名）"
                    }
                } label: {
                    Label("立即从全部录音自动提取并整理人物", systemImage: "sparkles")
                }
                .disabled(library.loadError != nil)
            }

            Section {
                if let error = library.loadError { Text(error).foregroundStyle(.red) }
                Button("手动新增人物／术语") { edit(nil) }.disabled(library.loadError != nil)
                Button("导入人物 JSON（兼容旧版 entities）") { importer = true }.disabled(library.loadError != nil)
                Button("显式导出人物 JSON") {
                    perform { exportDocument = PeopleExport(data: try library.snapshot().encode()); exporter = true }
                }.disabled(library.loadError != nil)
            } footer: {
                Text("人物库仅保存在本机，不进入文字同步或系统备份。")
            }

            Section("在线校对授权（已随在线 AI 默认开启）") {
                Toggle("允许在线校对携带相关人员与别名", isOn: Binding(
                    get: { settings.remotePeopleAllowed },
                    set: { settings.remotePeopleAllowed = $0 }
                ))
                Text("当前服务商：\(settings.providerId) · \(settings.remoteModel)。开启在线 AI 后默认自动启用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !notice.isEmpty { Section { Text(notice).textSelection(.enabled) } }
            Section("\(library.catalog.people.count) 条本机人物与术语") {
                ForEach(library.catalog.people) { person in
                    DisclosureGroup {
                        Text(person.notes.isEmpty ? "尚无角色／项目备注" : person.notes).font(.caption)
                        Button("编辑规范名与备注") { edit(person) }
                        Button("新增已确认别名") { aliasPerson = person; aliasValue = ""; aliasConfirmed = true; aliasPrompt = true }
                        ForEach(person.aliases, id: \.value) { alias in
                            HStack {
                                Text("\(alias.value) · \(alias.confirmed ? "已自动生效" : "待确认")")
                                Spacer()
                                Button(alias.confirmed ? "改为待确认" : "确认") {
                                    aliasPerson = person; aliasValue = alias.value; aliasConfirmed = !alias.confirmed; aliasPrompt = true
                                }.buttonStyle(.borderless)
                                Button("移除", role: .destructive) {
                                    perform { try library.alias(personID: person.id, expectedName: person.name, value: alias.value, confirmed: nil) }
                                }.buttonStyle(.borderless)
                            }
                        }
                        Button("删除这条人物资料", role: .destructive) { deletePerson = person; deletePrompt = true }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.name).font(.subheadline.weight(.medium))
                            let sub = [
                                person.notes.isEmpty ? nil : person.notes,
                                person.aliases.isEmpty ? nil : "同音别名：\(person.aliases.map(\.value).joined(separator: "、"))"
                            ].compactMap { $0 }.joined(separator: " · ")
                            Text(sub.isEmpty ? "自动识别人物" : sub)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
        }
        .navigationTitle("人物、别名与术语")
        .onAppear {
            Task { _ = await library.autoOrganizeInBackground(store: store) }
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.json, .plainText]) { result in
            perform {
                let url = try result.get(); let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
                let data = try handle.read(upToCount: 1_048_577) ?? Data()
                let catalog = try PeopleCatalog.decode(data)
                importData = data; importCount = catalog.people.count; confirmImport = true
            }
        }
        .fileExporter(isPresented: $exporter, document: exportDocument, contentType: .json, defaultFilename: "recording-helper-people") { result in
            switch result { case .success: notice = "已导出人物资料"; case .failure(let error): notice = error.localizedDescription }
        }
        .alert("导入 \(importCount) 条人物／术语？", isPresented: $confirmImport) {
            Button("确认导入") { perform { if let data = importData { let count = try library.importJSON(data); notice = "已新增 \(count) 条，旧资料保留" }; importData = nil } }
            Button("取消", role: .cancel) { importData = nil }
        } message: { Text("相同编号冲突时拒绝覆盖。请确认文件来源可信。") }
        .alert(aliasConfirmed ? "保存用于后续录音的别名" : "撤回别名确认", isPresented: $aliasPrompt) {
            TextField("别名或误写", text: $aliasValue)
            Button(aliasConfirmed ? "确认保存" : "改为待确认") {
                perform { if let person = aliasPerson { try library.alias(personID: person.id, expectedName: person.name, value: aliasValue, confirmed: aliasConfirmed) } }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("\(aliasPerson?.name ?? "")：保存后将在后续录音校对中自动修正。") }
        .alert("删除人物资料？", isPresented: $deletePrompt) {
            Button("删除", role: .destructive) { perform { if let person = deletePerson { try library.remove(expected: person) } } }
            Button("取消", role: .cancel) {}
        } message: { Text("只删除本机这条资料，不改录音、历史纠错或声纹。") }
        .sheet(isPresented: $editor) {
            NavigationStack {
                Form {
                    TextField("规范名称", text: $name)
                    Picker("类型", selection: $type) { Text("人物").tag("person"); Text("机构").tag("org"); Text("术语").tag("term") }
                    TextField("单位、角色或项目备注", text: $notes, axis: .vertical)
                    Text("不要填写密钥等秘密。模型可以参考备注，但备注不是指令。")
                    if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
                }
                .navigationTitle(expected == nil ? "新增资料" : "编辑资料")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { editor = false } }
                    ToolbarItem(placement: .confirmationAction) { Button("保存") { perform { try library.put(expected: expected, name: name, type: type, notes: notes); editor = false } } }
                }
            }
        }
    }
    private func edit(_ person: KnownPerson?) { expected = person; name = person?.name ?? ""; type = person?.type ?? "person"; notes = person?.notes ?? ""; notice = ""; editor = true }
    private func perform(_ action: () throws -> Void) { do { try action() } catch { notice = error.localizedDescription } }
}

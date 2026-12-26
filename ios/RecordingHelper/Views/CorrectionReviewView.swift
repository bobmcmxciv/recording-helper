import SwiftUI

struct CorrectionReviewView: View {
    @EnvironmentObject private var store: Store
    @Environment(Processor.self) private var processor
    @StateObject private var people = PeopleLibrary.shared
    @State private var player = Player()
    let id: String
    @State private var document: TranscriptCorrections.Document?
    @State private var revision = "none"
    @State private var notice = ""
    @State private var rememberEdit: TranscriptCorrections.Edit?
    @State private var showRemember = false
    @State private var confirmRepolish = false

    var body: some View {
        List {
            if let recording = store.recording(id), !recording.isDeleted {
                Section {
                    Label("AI 校对与人物已支持自动采纳与归档", systemImage: "wand.and.stars")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.blue)
                    Text("原始转写始终保留。AI 校对发现的同音错字和人物姓名会自动修正并同步到本机人物库；你也可以随时在下方撤销单处修改。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let file = store.local(id)?.audioFile, FileManager.default.fileExists(atPath: AudioFiles.url(file).path) {
                        PlayerRow(player: player).onAppear { player.load(AudioFiles.url(file)) }
                    }
                    NavigationLink("查看本机自动整理的人物与别名 (\(people.catalog.people.count))") { PeopleView() }
                    if let doc = document, doc.edits.contains(where: { !$0.applied }) {
                        Button {
                            Haptics.medium()
                            do {
                                try processor.acceptAllCorrections(id, expectedRevision: revision)
                                reload()
                                notice = "已一键采纳全部修改并同步人物库"
                            } catch {
                                notice = error.localizedDescription
                            }
                        } label: {
                            Label("✨ 一键全部采纳并同步人物库", systemImage: "checkmark.circle.fill")
                        }
                        .disabled(processor.currentId == id)
                    }
                    Button("重新运行 AI 校对并整理") { confirmRepolish = true }.disabled(processor.currentId == id)
                }
                if !notice.isEmpty { Section { Text(notice).foregroundStyle(.secondary).textSelection(.enabled) } }
                if let document {
                    Section("本次结果") {
                        Text(document.model).font(.caption)
                        Text(document.reviewSummary())
                    }
                    let segments = Dictionary(uniqueKeysWithValues: TranscriptCorrections.segments(recording.text).map { ($0.id, $0.raw) })
                    ForEach(document.edits) { edit in
                        Section("片段 #\(edit.segment) · \(label(edit.status))") {
                            Text("原文：\(segments[edit.segment] ?? "")").textSelection(.enabled)
                            Text("修改：\(edit.before) → \(edit.after.isEmpty ? "（删除）" : edit.after)").font(.headline).textSelection(.enabled)
                            Text("依据：\(edit.reason)").font(.caption).textSelection(.enabled)
                            if edit.status != "blocked" {
                                Button(edit.applied ? "撤销这处修改并重新整理" : "直接采用这处修改") {
                                    decide(edit, accept: !edit.applied)
                                }.disabled(processor.currentId == id)
                            }
                            if edit.kind == "person", edit.applied {
                                Button("同步「\(edit.before) → \(edit.after)」到全局人物库") { rememberEdit = edit; showRemember = true }
                            }
                        }
                    }
                    Button("使用当前校对结果重新整理") { processor.reanalyze(id) }.disabled(processor.currentId == id)
                } else {
                    Section {
                        Text("尚未生成逐处校对记录，点击上方「重新运行 AI 校对并整理」即可自动完成校对与人物归档。")
                    }
                }
            } else { Text("录音已删除或不存在") }
        }
        .navigationTitle("逐处校对与依据")
        .task { reload() }
        .onChange(of: store.recording(id)?.polished) { _, _ in reload() }
        .onChange(of: store.recording(id)?.text) { _, _ in reload() }
        .onDisappear { player.stop() }
        .confirmationDialog("重新校对会更新本条录音的校对稿与纪要。原文始终保留。", isPresented: $confirmRepolish, titleVisibility: .visible) {
            Button("确认重新校对", role: .destructive) { processor.polishAndAnalyze(id) }
        }
        .alert("保存为全局同音别名？", isPresented: $showRemember) {
            Button("确认保存") {
                do {
                    if let edit = rememberEdit {
                        try people.alias(personID: edit.personId, expectedName: edit.after, value: edit.before, confirmed: true)
                        notice = "已保存为全局别名"
                    }
                } catch { notice = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("后续录音遇到「\(rememberEdit?.before ?? "")」将自动修正为「\(rememberEdit?.after ?? "")」。") }
    }
    private func reload() {
        do { let snapshot = try processor.correctionSnapshot(id); document = snapshot.document; revision = snapshot.revision }
        catch { document = nil; notice = error.localizedDescription }
    }
    private func decide(_ edit: TranscriptCorrections.Edit, accept: Bool) {
        do {
            try processor.reviewCorrection(id, editID: edit.id, accept: accept, expectedRevision: revision)
            reload(); notice = "决定已保存，已请求重新整理；原文未覆盖。"
        } catch { notice = error.localizedDescription }
    }
    private func label(_ value: String) -> String {
        switch value { case "automatic": "自动应用"; case "accepted": "已自动/人工采用"; case "rejected": "已撤销／拒绝"; case "blocked": "禁止应用"; default: "待核对" }
    }
}

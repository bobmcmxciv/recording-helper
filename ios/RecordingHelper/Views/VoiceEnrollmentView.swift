import SwiftUI

struct VoiceEnrollmentView: View {
    @ObservedObject var library: VoiceLibrary
    @Environment(Processor.self) private var processor
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = Recorder()
    @StateObject private var preview = VoicePreview()
    @State private var consent = false
    @State private var name = "我的声音"
    @State private var url: URL?
    @State private var sample: VoiceSample?
    @State private var busy = false
    @State private var notice = "请在安静环境自然说话约 20 秒，系统自动结束。不会生成转写或上传声音。"
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section("本人采样") {
                TextField("声纹名称", text: $name)
                Toggle("确认录入的是我本人的声音", isOn: $consent)
                Text("可以介绍今天的安排，使用自然语速。只由一个人讲话，不播放他人的录音。")
                    .font(.footnote).foregroundStyle(.secondary)
                if processor.running {
                    Button("停止当前处理，为采样让出资源") { processor.stop() }
                }
                if recorder.isRecording {
                    ProgressView(value: min(1, recorder.elapsed / 20))
                    Text("\(Int(recorder.elapsed)) / 20 秒")
                    Button("取消采样", role: .cancel) { recorder.discard(); notice = "已取消，已有声纹未更改" }
                } else {
                    Button(sample == nil ? "开始采样，20 秒后自动结束" : "重新采样") {
                        cleanup()
                        work = Task { await recorder.start(locale: Locale(identifier: "zh-CN"), captions: false) }
                    }.accessibilityIdentifier("voice.captureSelf")
                        .disabled(!consent || busy || processor.running || library.loadError != nil)
                }
                if let error = recorder.lastError { Text(error).foregroundStyle(.red) }
            }.disabled(busy)
            if let sample, let url {
                Section("试听后确认") {
                    Button(preview.playing ? "停止试听" : "试听本人样本") {
                        if preview.playing { preview.stop() }
                        else { preview.play(url: url, start: sample.start, duration: min(6, sample.duration), evidenceID: url.absoluteString) }
                    }
                    Button(library.profiles.contains(where: { $0.isSelf == true }) ? "确认并更新本人的声纹" : "确认保存本人的声纹") {
                        do {
                            _ = try library.enroll(name: name, modelID: sample.modelID, vectors: sample.vectors, selfVoice: true)
                            cleanup(); dismiss()
                        } catch { notice = error.localizedDescription }
                    }.accessibilityIdentifier("voice.saveSelf")
                        .disabled(!consent || preview.completedID != url.absoluteString || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Section {
                if busy { ProgressView() }
                Text(notice).accessibilityIdentifier("voice.selfResult")
                if let error = preview.error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("只有确认保存才更新本人声纹。采样原音在保存、重录或离开页面时删除；已有录音不受影响。")
            }
        }
        .navigationTitle("录入我的声音")
        .onChange(of: recorder.elapsed) { _, seconds in
            if recorder.isRecording && !recorder.isFinishing && seconds >= 20 { finish() }
        }
        .onDisappear { work?.cancel(); recorder.discard(); cleanup() }
    }

    private func finish() {
        guard !busy else { return }
        busy = true
        work = Task {
            var ownsVoice = false
            defer {
                busy = false
                if ownsVoice { DeviceWork.voice = false }
                if Task.isCancelled { cleanup() }
            }
            guard let recording = await recorder.stop() else { notice = recorder.lastError ?? "采样保存失败"; return }
            let source = AudioFiles.url(recording.file)
            url = source
            guard DeviceWork.canAnalyzeVoice else { notice = "设备正在处理其他任务，请稍后重新采样"; return }
            DeviceWork.voice = true; ownsVoice = true
            do {
                let engine = try await Task.detached { try VoiceprintEngine() }.value
                let result = try await engine.extract(url: source, start: 0, duration: min(recording.duration, 45))
                try Task.checkCancellation()
                sample = result; notice = "样本质量检查通过。请试听确认，再保存声纹。"
            } catch { notice = error.localizedDescription }
        }
    }

    private func cleanup() {
        preview.stop(); sample = nil
        if let url { try? FileManager.default.removeItem(at: url) }
        url = nil
    }
}

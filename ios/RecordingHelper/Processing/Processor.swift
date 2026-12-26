import Foundation
import AVFoundation
import UIKit
import Combine
import Observation

/// Coalesces high-frequency token/progress callbacks from background work into one UI update per window.
private final class StreamPump: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""
    private var flushScheduled = false
    private let deliver: @MainActor @Sendable (String) -> Void

    init(deliver: @escaping @MainActor @Sendable (String) -> Void) {
        self.deliver = deliver
    }

    func push(_ piece: String) {
        lock.lock()
        pending.append(piece)
        if pending.count > 4096 { pending = String(pending.suffix(4096)) }
        let schedule = !flushScheduled
        if schedule { flushScheduled = true }
        lock.unlock()
        guard schedule else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            self?.flush()
        }
    }

    @MainActor
    func flush() {
        lock.lock()
        let text = pending
        pending.removeAll(keepingCapacity: true)
        flushScheduled = false
        lock.unlock()
        guard !text.isEmpty else { return }
        deliver(text)
    }
}

/// Sequential queue with priority lane: transcribe recordings waiting for text, then organize/rewrite them with the chosen model.
/// Supports one-click rewrite (from audio or text, with/without polish), item-level queue management, and automatic people/alias organization.
@MainActor
@Observable
final class Processor {
    private(set) var running = false
    private(set) var status = ""
    private(set) var progress: Double = 0
    private(set) var currentId: String?
    private(set) var activeModelLabel = ""
    private(set) var liveStreamText = ""
    private(set) var startedAt: Date?
    private(set) var lastTrace = ""
    private(set) var lastTraceTitle = ""
    private(set) var lastTraceModel = ""
    private(set) var priorityQueue: [String] = []
    private(set) var queuePaused = false

    private let store: Store
    private let settings: AppSettings
    private let people: PeopleLibrary
    private let correctionStore: CorrectionStore
    private var loop: Task<Void, Never>?
    private var stopRequested = false
    private var cancelCurrentOnly = false
    private var skipped = Set<String>()
    private var polishRequestedIds = Set<String>()
    private var activeIds = Set<String>()
    private var cancelledIds = Set<String>()
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var activeRemoteStamp: String?
    private var activeRemoteCount = 0
    private var activeRemoteCorrectionCount = 0
    private var activeRemoteCorrection: Bool { activeRemoteCorrectionCount > 0 }
    private var remoteAuthorized: Bool {
        guard let stamp = activeRemoteStamp else { return true }
        return settings.aiMode == .remote && settings.remoteReady && settings.remoteConnectionStamp == stamp &&
            (!activeRemoteCorrection || settings.remoteCorrectionAllowed && settings.remotePeopleAllowed)
    }

    init(store: Store, settings: AppSettings, people: PeopleLibrary? = nil, correctionStore: CorrectionStore? = nil) {
        self.store = store
        self.settings = settings
        self.people = people ?? .shared
        self.correctionStore = correctionStore ?? .shared
        // Automatically organize people from existing recordings/todos and auto-recover any recording that previously
        // failed due to the old manual correction/people consent gate or budget truncation.
        let pLib = self.people
        Task { @MainActor [weak self] in
            guard let self else { return }
            let autoRecoverable = self.store.recordings.filter { r in
                guard r.status == .error, let err = r.error else { return false }
                return err.contains("逐处校对") || err.contains("人物") || err.contains("授权") ||
                    err.contains("推理占满") || err.contains("被截断") || err.contains("达到上限") ||
                    err.contains("无法定位原文") || err.contains("模型修改") || err.contains("原文编号") ||
                    err.contains("中断") || err.contains("连接")
            }
            if !autoRecoverable.isEmpty {
                self.store.batch {
                    for r in autoRecoverable {
                        self.polishRequestedIds.insert(r.id)
                        self.store.setStatus(r.id, .pending)
                        self.enqueuePriority(r.id, atFront: false)
                    }
                }
                self.kick(force: true)
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            _ = await pLib.autoOrganizeInBackground(store: self.store)
        }
        observeSettings()
    }

    private func observeSettings() {
        withObservationTracking {
            _ = settings.aiMode
            _ = settings.remoteReady
            _ = settings.remoteConnectionStamp
            _ = settings.remoteCorrectionAllowed
            _ = settings.remotePeopleAllowed
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.remoteAuthorized { self.stop() }
                self.observeSettings()
            }
        }
    }

    // MARK: Imports

    /// Copies an audio file into the app container and queues it. Returns the recording id.
    @discardableResult
    func importAudio(from url: URL, source: String) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
        let occurred = values?.creationDate ?? values?.contentModificationDate ?? Date()
        let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension.lowercased()
        let name = "imp-\(UUID().uuidString.prefix(12)).\(ext)"
        let dest = AudioFiles.url(name)
        try FileManager.default.copyItem(at: url, to: dest)
        let title = String(url.deletingPathExtension().lastPathComponent.prefix(200))
        let key = "file|\(url.lastPathComponent)|\(values?.fileSize ?? 0)|\(Int(occurred.timeIntervalSince1970))"
        let id = Ids.recording(key: key)
        if let existing = store.recording(id), !existing.isDeleted {
            try? FileManager.default.removeItem(at: dest)
            return id
        }
        store.addAudioRecording(key: key, title: title, occurredAt: occurred, audioFile: name, duration: Self.duration(of: dest), source: source)
        PrivateVaultUploader.enqueueAudio(fileName: name, displayTitle: title, source: source, recordedAt: occurred)
        skipped.remove(id)
        if !PrivateVaultUploader.shouldOffloadLocalProcessing {
            enqueuePriority(id, atFront: false)
            kick()
        }
        return id
    }

    @discardableResult
    func importAudio(data: Data, fileName: String, source: String) throws -> String {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + fileName)
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try importAudio(from: tmp, source: source)
    }

    func addMicrophoneRecording(file: String, duration: TimeInterval, startedAt: Date, liveDraft: String) {
        let title = "录音 " + startedAt.formatted(.dateTime.month().day().hour().minute())
        let id = store.addAudioRecording(key: "mic|\(file)", title: title, occurredAt: startedAt, audioFile: file, duration: duration, source: "microphone")
        PrivateVaultUploader.enqueueAudio(fileName: file, displayTitle: title, source: "microphone", recordedAt: startedAt)
        if !liveDraft.isEmpty { store.setLocal(id) { $0.liveDraft = liveDraft } }
        if !PrivateVaultUploader.shouldOffloadLocalProcessing {
            enqueuePriority(id, atFront: true)
            kick()
        }
    }

    @discardableResult
    func importText(_ text: String, title: String?, source: String) -> String? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let t = !trimmedTitle.isEmpty ? String(trimmedTitle.prefix(200)) : String(clean.prefix(18))
        let id = store.addTextRecording(key: "text|" + Ids.sha256(clean), title: t, text: clean, occurredAt: Date(), source: source)
        skipped.remove(id)
        enqueuePriority(id, atFront: true)
        kick()
        return id
    }

    static func duration(of url: URL) -> Double? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        return Double(f.length) / f.processingFormat.sampleRate
    }

    // MARK: One-click Rewrite & Queue Control

    func isPriorityQueued(_ id: String) -> Bool { priorityQueue.contains(id) }
    func priorityPosition(_ id: String) -> Int? { priorityQueue.firstIndex(of: id).map { $0 + 1 } }
    func isPolishQueued(_ id: String) -> Bool { polishRequestedIds.contains(id) }
    func isSkipped(_ id: String) -> Bool { skipped.contains(id) }
    func isActive(_ id: String) -> Bool { currentId == id || activeIds.contains(id) }

    private func enqueuePriority(_ id: String, atFront: Bool) {
        priorityQueue.removeAll { $0 == id }
        guard currentId != id && !activeIds.contains(id) else { return }
        if atFront {
            priorityQueue.insert(id, at: 0)
        } else {
            priorityQueue.append(id)
        }
    }

    func retranscribe(_ id: String) {
        store.setLocal(id) { $0.needsTranscription = true; $0.transcribeError = nil }
        skipped.remove(id)
        queuePaused = false
        enqueuePriority(id, atFront: true)
        kick(force: true)
    }

    func reanalyze(_ id: String, forcePolish: Bool = false) {
        if forcePolish {
            if settings.aiMode == .remote && settings.remoteReady {
                settings.remoteCorrectionAllowed = true
                settings.remotePeopleAllowed = true
            }
            polishRequestedIds.insert(id)
        } else {
            polishRequestedIds.remove(id)
        }
        store.setStatus(id, .pending)
        skipped.remove(id)
        queuePaused = false
        enqueuePriority(id, atFront: true)
        kick(force: true)
    }

    func polishAndAnalyze(_ id: String) {
        reanalyze(id, forcePolish: true)
    }

    /// Unified one-click rewrite: supports full audio re-transcription + polish + summary, or text polish + summary.
    func rewrite(_ id: String, fromAudio: Bool = false, includePolish: Bool = true) {
        guard let rec = store.recording(id), !rec.isDeleted else { return }
        if includePolish && settings.aiMode == .remote && settings.remoteReady {
            settings.remoteCorrectionAllowed = true
            settings.remotePeopleAllowed = true
        }
        let canPolish = includePolish && settings.aiMode != .off &&
            (settings.aiMode != .remote || (settings.remoteCorrectionAllowed && settings.remotePeopleAllowed))
        if canPolish { polishRequestedIds.insert(id) } else { polishRequestedIds.remove(id) }
        if fromAudio, store.local(id)?.audioFile != nil {
            store.setLocal(id) { $0.needsTranscription = true; $0.transcribeError = nil }
        }
        store.setStatus(id, .pending)
        skipped.remove(id)
        queuePaused = false
        enqueuePriority(id, atFront: true)
        kick(force: true)
    }

    /// Batch one-click rewrite for multiple recordings (e.g. recent N or failed recordings).
    func rewriteBatch(_ ids: [String], includePolish: Bool = true) {
        let valid = ids.filter { store.recording($0)?.isDeleted == false }
        guard !valid.isEmpty else { return }
        if includePolish && settings.aiMode == .remote && settings.remoteReady {
            settings.remoteCorrectionAllowed = true
            settings.remotePeopleAllowed = true
        }
        let canPolish = includePolish && settings.aiMode != .off &&
            (settings.aiMode != .remote || (settings.remoteCorrectionAllowed && settings.remotePeopleAllowed))
        store.batch {
            for id in valid.reversed() {
                if canPolish { polishRequestedIds.insert(id) } else { polishRequestedIds.remove(id) }
                if store.recording(id)?.text.isEmpty == true, store.local(id)?.audioFile != nil {
                    store.setLocal(id) { $0.needsTranscription = true; $0.transcribeError = nil }
                }
                store.setStatus(id, .pending)
                skipped.remove(id)
                enqueuePriority(id, atFront: true)
            }
        }
        queuePaused = false
        kick(force: true)
    }

    func prioritize(_ id: String) {
        guard let rec = store.recording(id), !rec.isDeleted else { return }
        if rec.status != .pending && store.local(id)?.needsTranscription != true {
            store.setStatus(id, .pending)
        }
        skipped.remove(id)
        queuePaused = false
        enqueuePriority(id, atFront: true)
        kick(force: true)
    }

    func removeFromQueue(_ id: String) {
        priorityQueue.removeAll { $0 == id }
        polishRequestedIds.remove(id)
        skipped.insert(id)
        if (currentId == id || activeIds.contains(id)) && running {
            cancelledIds.insert(id)
            activeTasks[id]?.cancel()
            if activeIds == [id] {
                cancelCurrentOnly = true
                loop?.cancel()
            }
        }
    }

    func clearPriorityQueue() {
        for id in priorityQueue { skipped.insert(id) }
        priorityQueue.removeAll()
        polishRequestedIds.removeAll()
    }

    @discardableResult
    func retryAllFailed(includePolish: Bool = false) -> Int {
        let failed = store.recordings.filter { r in
            let local = store.local(r.id)
            return local?.transcribeError != nil || r.status == .error
        }
        guard !failed.isEmpty else { return 0 }
        if includePolish && settings.aiMode == .remote && settings.remoteReady {
            settings.remoteCorrectionAllowed = true
            settings.remotePeopleAllowed = true
        }
        let canPolish = includePolish && settings.aiMode != .off &&
            (settings.aiMode != .remote || (settings.remoteCorrectionAllowed && settings.remotePeopleAllowed))
        store.batch {
            for r in failed {
                if store.local(r.id)?.transcribeError != nil {
                    store.setLocal(r.id) { $0.needsTranscription = true; $0.transcribeError = nil }
                }
                if r.status == .error {
                    store.setStatus(r.id, .pending)
                }
                if canPolish { polishRequestedIds.insert(r.id) }
                skipped.remove(r.id)
                enqueuePriority(r.id, atFront: false)
            }
        }
        queuePaused = false
        kick(force: true)
        return failed.count
    }

    @discardableResult
    func skipAllPendingBacklog() -> Int {
        let backlog = store.recordings.filter { r in
            r.status == .pending && !priorityQueue.contains(r.id) && currentId != r.id && !activeIds.contains(r.id) &&
                store.local(r.id)?.needsTranscription != true && !r.text.isEmpty
        }
        store.batch {
            for r in backlog {
                skipped.insert(r.id)
                store.update(recording: r.id) {
                    $0.status = .ready
                    if ($0.summary ?? "").isEmpty {
                        $0.summary = "（已保留转写原文，可点击“一键重写”生成纪要与待办）"
                    }
                    $0.error = ""
                }
            }
        }
        return backlog.count
    }

    func pauseQueue() {
        queuePaused = true
        stop()
    }

    func resumeQueue() {
        queuePaused = false
        skipped.removeAll()
        kick(force: !priorityQueue.isEmpty)
    }

    func correctionSnapshot(_ id: String) throws -> CorrectionStore.Snapshot {
        guard let recording = store.recording(id), !recording.isDeleted else { throw AnalysisError.message("录音不存在或已删除") }
        let snapshot = try correctionStore.snapshot(id, source: recording.text)
        if let document = snapshot.document {
            guard try document.rendered(recording.text) == (recording.polished?.isEmpty == false ? recording.polished! : recording.text) else {
                throw AnalysisError.message("另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对")
            }
        }
        return snapshot
    }

    func reviewCorrection(_ id: String, editID: String, accept: Bool, expectedRevision: String) throws {
        guard currentId != id && !activeIds.contains(id), let recording = store.recording(id), !recording.isDeleted else { throw AnalysisError.message("本条录音正在处理或已删除，请先结束") }
        let snapshot = try correctionStore.snapshot(id, source: recording.text)
        guard snapshot.revision == expectedRevision, let document = snapshot.document else { throw AnalysisError.message("校对记录已改变，请刷新后核对") }
        guard try document.rendered(recording.text) == (recording.polished?.isEmpty == false ? recording.polished! : recording.text) else {
            throw AnalysisError.message("另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对")
        }
        let updated = try document.review(editID, accept: accept)
        let rendered = try updated.rendered(recording.text)
        try correctionStore.save(id, source: recording.text, document: updated, expectedRevision: expectedRevision)
        store.update(recording: id) { $0.polished = rendered }
        reanalyze(id)
    }

    /// One-click accept all pending edits in a recording's correction ledger and auto-sync person aliases into `PeopleLibrary`.
    func acceptAllCorrections(_ id: String, expectedRevision: String) throws {
        guard currentId != id && !activeIds.contains(id), let recording = store.recording(id), !recording.isDeleted else { throw AnalysisError.message("本条录音正在处理或已删除，请先结束") }
        let snapshot = try correctionStore.snapshot(id, source: recording.text)
        guard snapshot.revision == expectedRevision, let document = snapshot.document else { throw AnalysisError.message("校对记录已改变，请刷新后核对") }
        let updated = people.autoLearnAndAccept(document: document, source: recording.text, contextNote: recording.title)
        let rendered = try updated.rendered(recording.text)
        try correctionStore.save(id, source: recording.text, document: updated, expectedRevision: expectedRevision)
        store.update(recording: id) { $0.polished = rendered }
        reanalyze(id)
    }

    private func verifyCorrectionSource(_ id: String, sourceHash: String, revision: String, polished: String) throws {
        guard remoteAuthorized && !stopRequested && !cancelledIds.contains(id) else { throw CancellationError() }
        guard let current = store.recording(id), !current.isDeleted, TranscriptCorrections.hash(current.text) == sourceHash,
              (current.polished?.isEmpty == false ? current.polished! : current.text) == polished,
              try correctionStore.revision(id) == revision else { throw AnalysisError.message("原文、同步校对稿或核对决定已改变，本次结果未覆盖；请重新整理") }
    }

    func stop() { stopRequested = true; activeTasks.values.forEach { $0.cancel() }; loop?.cancel() }

    // MARK: Queue

    private var forceAnalyze = false

    func kick(force: Bool = false) {
        if force { forceAnalyze = true; queuePaused = false }
        guard !queuePaused else { return }
        guard loop == nil else { return }
        stopRequested = false
        cancelCurrentOnly = false
        loop = Task { [weak self] in
            await self?.drain()
            self?.loop = nil
        }
    }

    private func nextJob() -> (id: String, transcribe: Bool)? {
        guard !queuePaused, DeviceWork.canProcess else { return nil }
        // 1. Drain priorityQueue first in exact user-specified order
        while let firstId = priorityQueue.first {
            guard let r = store.recording(firstId), !r.isDeleted else {
                priorityQueue.removeFirst()
                continue
            }
            if store.local(firstId)?.needsTranscription == true {
                return (firstId, true)
            }
            if r.status == .pending && !r.text.isEmpty {
                return (firstId, false)
            }
            priorityQueue.removeFirst()
        }
        let recs = store.recordings
        // 2. Pending transcriptions
        if let r = recs.first(where: { store.local($0.id)?.needsTranscription == true && !skipped.contains($0.id) }) {
            return (r.id, true)
        }
        // 3. Background pending analyses
        guard settings.autoAnalyze || forceAnalyze else { return nil }
        if let r = recs.first(where: { $0.status == .pending && !$0.text.isEmpty && store.local($0.id)?.needsTranscription != true && !skipped.contains($0.id) && !activeIds.contains($0.id) && $0.ownerDevice == store.ownerDevice }) {
            return (r.id, false)
        }
        return nil
    }

    private func nextAnalysisWave(firstId: String, maxCount: Int) -> [String] {
        let cap = min(max(maxCount, 1), 32)
        var wave = [firstId]
        priorityQueue.removeAll { $0 == firstId }
        guard cap > 1 else { return wave }
        var idx = 0
        while idx < priorityQueue.count && wave.count < cap {
            let cand = priorityQueue[idx]
            guard let r = store.recording(cand), !r.isDeleted else {
                priorityQueue.remove(at: idx)
                continue
            }
            if store.local(cand)?.needsTranscription == true {
                break
            }
            if r.status == .pending && !r.text.isEmpty && !wave.contains(cand) && !activeIds.contains(cand) {
                wave.append(cand)
                priorityQueue.remove(at: idx)
                continue
            }
            idx += 1
        }
        if (settings.autoAnalyze || forceAnalyze) && wave.count < cap {
            for r in store.recordings {
                if wave.count >= cap { break }
                if r.status == .pending && !r.text.isEmpty && store.local(r.id)?.needsTranscription != true &&
                    !skipped.contains(r.id) && !activeIds.contains(r.id) && r.ownerDevice == store.ownerDevice && !wave.contains(r.id) {
                    wave.append(r.id)
                    priorityQueue.removeAll { $0 == r.id }
                }
            }
        }
        return wave
    }

    func analysisEngine() throws -> AnalysisEngine? {
        switch settings.aiMode {
        case .off: return nil
        case .onDevice:
            guard OnDeviceEngine.availability.ok else { throw AnalysisError.message(OnDeviceEngine.availability.reason + "；请选择规则快筛、独立离线模型或已授权的在线模型") }
            return OnDeviceEngine()
        case .localGGUF:
            return try LocalGGUFEngine(package: ModelPackages.installed(.qwen))
        case .remote:
            guard settings.remoteReady else { throw AnalysisError.message("在线模型配置或文字发送授权不完整，未自动改用其他模型") }
            return RemoteEngine(api: settings.remoteApi, baseUrl: settings.remoteBaseUrl, apiKey: settings.apiKey, model: settings.remoteModel, maxConcurrency: settings.remoteConcurrency)
        }
    }

    private func drain() async {
        running = true
        startedAt = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            running = false; status = ""; progress = 0; currentId = nil; forceAnalyze = false
            activeModelLabel = ""; liveStreamText = ""; startedAt = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        while !stopRequested, !queuePaused, !Task.isCancelled, let job = nextJob() {
            currentId = job.id
            if !job.transcribe {
                priorityQueue.removeAll { $0 == job.id }
            }
            startedAt = Date()
            DeviceWork.inference = true
            let backgroundTask = BackgroundTaskLease.process { [weak self] in self?.stop() }
            defer {
                backgroundTask.end()
                DeviceWork.inference = false
            }
            guard !stopRequested, !queuePaused else { break }
            if job.transcribe {
                await transcribe(job.id)
                if store.local(job.id)?.needsTranscription != true && store.recording(job.id)?.status != .pending {
                    priorityQueue.removeAll { $0 == job.id }
                }
            } else {
                let waveLimit = settings.aiMode == .remote ? min(max(settings.remoteConcurrency, 1), 256) : 1
                let wave = nextAnalysisWave(firstId: job.id, maxCount: min(waveLimit, 32))
                if wave.count <= 1 {
                    await analyze(job.id)
                } else {
                    await withTaskGroup(of: Void.self) { group in
                        for item in wave {
                            let task: Task<Void, Never> = Task { @MainActor [weak self] in
                                guard let self else { return }
                                await self.analyze(item)
                            }
                            activeTasks[item] = task
                            group.addTask { await task.value }
                        }
                    }
                }
            }
            if cancelCurrentOnly {
                cancelCurrentOnly = false
                stopRequested = false
            }
        }
    }

    private func transcribe(_ id: String) async {
        guard let file = store.local(id)?.audioFile else {
            store.setLocal(id) { $0.needsTranscription = false; $0.transcribeError = "找不到音频文件" }
            priorityQueue.removeAll { $0 == id }
            return
        }
        let title = store.recording(id)?.title ?? ""
        status = "正在转写：\(title)"
        activeModelLabel = settings.speechEngine.label
        liveStreamText = "正在使用 \(settings.speechEngine.label) 本机转写音频：\(title)…"
        progress = 0
        do {
            _ = await people.autoOrganizeInBackground(store: store)
            let hints = try (settings.speechEngine == .dictation ? people.snapshot().speechHints(title: title) : [])
            let text = try await SpeechService.transcribe(url: AudioFiles.url(file), locale: settings.locale, engine: settings.speechEngine, hints: hints) { [weak self] p in
                Task { @MainActor [weak self] in self?.setProgress(p, for: id) }
            }
            try Task.checkCancellation()
            store.batch {
                store.update(recording: id) { r in
                    r.text = text
                    r.status = text.isEmpty ? .silent : .pending
                    r.ownerDevice = store.ownerDevice
                }
                store.setLocal(id) {
                    $0.needsTranscription = false
                    $0.transcribeError = nil
                    if !text.isEmpty { $0.liveDraft = nil }
                }
                if text.isEmpty {
                    store.update(recording: id) { $0.summary = ""; $0.error = "" }
                    priorityQueue.removeAll { $0 == id }
                } else if !settings.autoAnalyze && !forceAnalyze && !priorityQueue.contains(id) {
                    store.update(recording: id) { $0.status = .ready; $0.summary = ""; $0.error = "" }
                    store.setLocal(id) {
                        $0.analysisTrace = nil; $0.analysisModel = nil; $0.analysisStats = nil; $0.quickExtracted = nil
                    }
                }
            }
        } catch is CancellationError {
            store.setLocal(id) { $0.transcribeError = "已暂停转写；原音保留，可继续处理" }
        } catch {
            if Task.isCancelled || stopRequested || cancelCurrentOnly {
                store.setLocal(id) { $0.transcribeError = "已暂停转写；原音保留，可继续处理" }
            } else {
                skipped.insert(id)
                priorityQueue.removeAll { $0 == id }
                store.setLocal(id) { $0.transcribeError = error.localizedDescription }
            }
        }
    }

    private func setProgress(_ value: Double, for id: String) {
        guard currentId == id else { return }
        let clamped = min(max(value, 0), 1)
        if clamped < 1 && abs(clamped - progress) < 0.001 { return }
        progress = clamped
    }

    private func appendLiveStream(_ piece: String, for id: String) {
        guard currentId == id else { return }
        var next = liveStreamText + piece
        if next.count > 2400 { next = String(next.suffix(2400)) }
        liveStreamText = next
    }

    private func analyze(_ id: String) async {
        guard let rec = store.recording(id), !rec.isDeleted else { return }
        let streamPump = StreamPump { [weak self] piece in
            guard let self else { return }
            self.appendLiveStream(piece, for: id)
        }
        activeIds.insert(id)
        cancelledIds.remove(id)
        if currentId == nil || activeIds.count <= 1 { currentId = id }
        defer {
            activeTasks.removeValue(forKey: id)
            activeIds.remove(id)
            cancelledIds.remove(id)
            if currentId == id { currentId = activeIds.sorted().first }
        }
        // Registered after the task cleanup so it flushes while currentId still points at this job.
        defer { streamPump.flush() }
        let forcedPolish = polishRequestedIds.contains(id)
        let sourceHash = TranscriptCorrections.hash(rec.text)
        var expectedProjection = rec.polished?.isEmpty == false ? rec.polished! : rec.text
        do {
            // Keep PeopleLibrary automatically populated before polishing/analysis
            _ = await people.autoOrganizeInBackground(store: store)

            let snapshot: CorrectionStore.Snapshot?
            if forcedPolish { snapshot = nil } else { snapshot = try correctionStore.snapshot(id, source: rec.text) }
            var revision: String
            if let snapshot { revision = snapshot.revision } else { revision = try correctionStore.revision(id) }
            var corrections = snapshot?.document
            if let corrections {
                guard try corrections.rendered(rec.text) == (rec.polished?.isEmpty == false ? rec.polished! : rec.text) else {
                    throw AnalysisError.message("另一设备已更新校对稿，本机旧决定不能覆盖；请明确重新校对")
                }
            }
            let automaticAllowed = settings.aiMode != .remote || (settings.remoteCorrectionAllowed && settings.remotePeopleAllowed)
            let wantPolish = (forcedPolish || (settings.autoCorrection && settings.aiMode != .off && corrections == nil)) && automaticAllowed
            if !wantPolish && corrections == nil && rec.polished?.isEmpty == false && rec.polished != rec.text {
                // If an old unverified polished draft exists without a ledger and correction is disabled, reset polished to raw text so analysis can proceed smoothly
                store.update(recording: id) { $0.polished = nil }
                expectedProjection = rec.text
            }
            guard let engine = try analysisEngine() else {
                var quick = try Analysis.quickExtract(text: rec.text, corrections: corrections)
                if let corrections { quick.rawTrace = "【逐处校对：\(corrections.reviewSummary())】\n" + quick.rawTrace }
                try verifyCorrectionSource(id, sourceHash: sourceHash, revision: revision, polished: expectedProjection)
                lastTraceTitle = rec.title; lastTraceModel = quick.modelLabel; lastTrace = quick.rawTrace
                store.applyAnalysis(id, result: quick)
                _ = await people.autoOrganizeInBackground(store: store)
                return
            }
            if engine is RemoteEngine {
                activeRemoteStamp = settings.remoteConnectionStamp
                activeRemoteCount += 1
            }
            var countedRemoteCorrection = false
            defer {
                if countedRemoteCorrection {
                    activeRemoteCorrectionCount = max(0, activeRemoteCorrectionCount - 1)
                }
                if engine is RemoteEngine {
                    activeRemoteCount = max(0, activeRemoteCount - 1)
                    if activeRemoteCount == 0 { activeRemoteStamp = nil }
                }
            }
            activeModelLabel = engine.modelLabel
            if currentId == id {
                liveStreamText = ""
                lastTraceTitle = rec.title; lastTraceModel = engine.modelLabel; progress = 0
            }
            store.setStatus(id, .analyzing)
            var tracePrefix = corrections.map { "【逐处校对：\($0.reviewSummary())】\n" } ?? ""
            if wantPolish {
                if engine is RemoteEngine {
                    activeRemoteCorrectionCount += 1
                    countedRemoteCorrection = true
                }
                status = "正在自动校对与整理人物：\(rec.title)"
                let catalog = try people.snapshot()
                let remote = engine is RemoteEngine
                let connection = remote ? settings.remoteConnectionStamp : ""
                let result = try await Analysis.polish(
                    text: rec.text, title: rec.title, engine: engine, people: catalog,
                    peopleAuthorized: { [weak self] in
                        guard let self else { return false }
                        return !remote || (self.settings.aiMode == .remote && self.settings.remoteReady &&
                            self.settings.remotePeopleAllowed && self.settings.remoteConnectionStamp == connection)
                    },
                    isCancelled: { [weak self] in guard let self else { return true }; return self.stopRequested || self.cancelCurrentOnly || self.cancelledIds.contains(id) || !self.remoteAuthorized },
                    onStream: { piece in streamPump.push(piece) },
                    progress: { [weak self] i, n in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.setProgress(n > 0 ? Double(i) / Double(n * 2) : 0, for: id)
                        }
                    }
                )
                try Task.checkCancellation()
                try verifyCorrectionSource(id, sourceHash: sourceHash, revision: revision, polished: expectedProjection)
                // Automatically learn person names/aliases into PeopleLibrary and auto-accept non-conflicting edits
                let autoAcceptedDoc = people.autoLearnAndAccept(document: result.document, source: rec.text, contextNote: rec.title)
                let finalRendered = (try? autoAcceptedDoc.rendered(rec.text)) ?? result.text
                revision = try correctionStore.save(id, source: rec.text, document: autoAcceptedDoc, expectedRevision: revision)
                corrections = autoAcceptedDoc
                polishRequestedIds.remove(id)
                store.update(recording: id) { $0.polished = finalRendered }
                expectedProjection = finalRendered
                tracePrefix = result.trace + "\n"
            } else {
                polishRequestedIds.remove(id)
            }
            if countedRemoteCorrection {
                activeRemoteCorrectionCount = max(0, activeRemoteCorrectionCount - 1)
                countedRemoteCorrection = false
            }
            status = "正在整理：\(rec.title)"
            var result = try await Analysis.analyze(
                text: rec.text, date: Dates.long(rec.date), engine: engine, corrections: corrections,
                isCancelled: { [weak self] in guard let self else { return true }; return self.stopRequested || self.cancelCurrentOnly || self.cancelledIds.contains(id) || !self.remoteAuthorized },
                onStream: { piece in streamPump.push(piece) },
                progress: { [weak self] i, n in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.setProgress((wantPolish ? 0.5 : 0) + (n > 0 ? Double(i) / Double(n) * (wantPolish ? 0.5 : 1) : 0), for: id)
                    }
                }
            )
            try Task.checkCancellation()
            try verifyCorrectionSource(id, sourceHash: sourceHash, revision: revision, polished: expectedProjection)
            result.rawTrace = tracePrefix + result.rawTrace
            lastTrace = result.rawTrace
            store.applyAnalysis(id, result: result)
            // Extract any newly mentioned people from the fresh summary & todos into PeopleLibrary
            _ = await people.autoOrganizeInBackground(store: store)
        } catch is CancellationError {
            if store.recording(id)?.isDeleted == false { store.setStatus(id, .pending) }
        } catch let failure as TranscriptCorrections.SourceMismatchFailure {
            if Task.isCancelled || stopRequested || cancelCurrentOnly || cancelledIds.contains(id) {
                if store.recording(id)?.isDeleted == false { store.setStatus(id, .pending) }
            } else {
                skipped.insert(id)
                if store.recording(id)?.isDeleted == false {
                    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                    let diagnostic = failure.localDiagnostic(model: activeModelLabel, build: build)
                    store.batch {
                        store.setLocal(id) { $0.analysisTrace = diagnostic; $0.analysisModel = activeModelLabel }
                        store.setStatus(id, .error, error: failure.reason)
                    }
                    lastTraceTitle = rec.title; lastTraceModel = activeModelLabel; lastTrace = diagnostic
                }
            }
        } catch {
            if Task.isCancelled || stopRequested || cancelCurrentOnly || cancelledIds.contains(id) {
                if store.recording(id)?.isDeleted == false { store.setStatus(id, .pending) }
            } else if RemoteEngine.isTransientNetworkError(error) {
                if store.recording(id)?.isDeleted == false {
                    store.setStatus(id, .pending)
                    enqueuePriority(id, atFront: false)
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            } else {
                skipped.insert(id)
                if store.recording(id)?.isDeleted == false { store.setStatus(id, .error, error: error.localizedDescription) }
            }
        }
    }
}

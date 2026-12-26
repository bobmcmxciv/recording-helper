import Foundation
import AVFoundation
import Observation

/// Original audio and live captions share one microphone capture. The closed file remains authoritative.
@MainActor
@Observable
final class Recorder {
    private(set) var isRecording = false
    private(set) var isPaused = false
    private(set) var isFinishing = false
    private(set) var canResume = true
    private(set) var elapsed: TimeInterval = 0
    private(set) var level: Float = 0
    private(set) var liveText = ""
    private(set) var liveStatus = "准备本机实时识别…"
    var lastError: String?

    private var engine: AVAudioEngine?
    private var capture: AudioCapture?
    private var timer: Timer?
    private var preparing = false
    private var sessionGeneration = 0
    private var manuallyPaused = false
    private var resumeAfterInterruption = false
    private var transcript = LiveTranscript()
    private var liveSession: LiveSpeechSession?
    private var preparationTask: Task<Void, Never>?
    private(set) var startedAt = Date()
    private(set) var fileName = ""
    private var observers: [NSObjectProtocol] = []
    private var speechLabel = ""

    func start(locale: Locale, speechEngine: SpeechEngineChoice = .system, captions: Bool = true) async {
        guard !isRecording, !preparing, !DeviceWork.capturing else { return }
        DeviceWork.cancelInstallation?()
        preparing = true
        defer { preparing = false }
        lastError = nil
        transcript.reset()
        liveText = ""
        speechLabel = speechEngine.label
        liveStatus = captions ? "准备所选转写引擎；录音会先保存" : "仅采集声纹样本，不进行文字转写"
        canResume = true
        manuallyPaused = false
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-preview") {
            isRecording = true; isPaused = false; elapsed = 86; level = 0.72
            return
        }
        #endif
        guard await AVAudioApplication.requestRecordPermission() else {
            lastError = "没有麦克风权限，请在“设置 > 录音助手”中允许"
            return
        }
        guard !Task.isCancelled else { return }
        var createdURL: URL?
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            startedAt = Date()
            fileName = "mic-\(Int(startedAt.timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).m4a"
            let engine = AVAudioEngine()
            let url = AudioFiles.url(fileName)
            createdURL = url
            let capture = try AudioCapture(url: url, inputFormat: engine.inputNode.outputFormat(forBus: 0))
            self.engine = engine
            self.capture = capture
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in capture.consume(buffer) }
            engine.prepare()
            try engine.start()
            isRecording = true; isPaused = false; elapsed = 0; level = 0
            DeviceWork.capturing = true
            sessionGeneration &+= 1
            let generation = sessionGeneration
            observeInterruptions()
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            // Asset download and analyzer warm-up must not delay or interrupt durable recording.
            preparationTask = Task { [weak self] in
                guard let self else { return }
                guard captions else { return }
                if speechEngine == .senseVoice {
                    let capability = await SpeechService.capability(speechEngine, locale: locale)
                    self.liveStatus = capability.detail + "；原音持续保存，不提供实时字幕"
                    return
                }
                do {
                    let hints = try (speechEngine == .dictation ? PeopleLibrary.shared.snapshot().speechHints() : [])
                    let session = try await LiveSpeechSession.prepare(locale: locale, engine: speechEngine, hints: hints) { [weak self] text, start, end, final in
                        guard let self, self.isRecording, generation == self.sessionGeneration else { return }
                        if self.transcript.update(text, start: start, end: end, final: final, generation: self.transcript.generation) {
                            self.liveText = self.transcript.text
                        }
                    } onFailure: { [weak self] message in
                        self?.liveFailed(message, generation: generation)
                    }
                    guard !Task.isCancelled, self.isRecording, self.canResume, !self.isFinishing, generation == self.sessionGeneration else { session.cancel(); return }
                    self.liveSession = session
                    let feed = session.feed
                    self.capture?.setConsumer { feed.consume($0) }
                    self.liveStatus = self.isPaused ? "已暂停，实时草稿已保留" : "本机实时识别 · \(self.speechLabel) · 草稿会随语音修订"
                } catch {
                    if !Task.isCancelled { self.liveFailed(error.localizedDescription, generation: generation) }
                }
            }
        } catch {
            endCapture(cancelLive: true)
            lastError = error.localizedDescription
            if let createdURL { try? FileManager.default.removeItem(at: createdURL) }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func togglePause() {
        guard isRecording, !isFinishing, let engine, let capture else { return }
        resumeAfterInterruption = false
        if isPaused {
            guard canResume else { return }
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                guard capture.matches(engine.inputNode.outputFormat(forBus: 0)) else {
                    pauseForSave("音频输入格式已变化，请完成保存后重新录音")
                    return
                }
                try engine.start()
                capture.setPaused(false)
                manuallyPaused = false
                isPaused = false
                if liveSession != nil { liveStatus = "本机实时识别 · \(speechLabel) · 草稿会随语音修订" }
            } catch { pauseForSave(error.localizedDescription) }
        } else {
            manuallyPaused = true
            capture.setPaused(true)
            engine.pause()
            isPaused = true
            liveStatus = "已暂停，实时草稿已保留"
            tick()
        }
    }

    /// Close AAC first, then briefly drain live tail results. Final ASR still uses the complete file.
    func stop() async -> (file: String, duration: TimeInterval, startedAt: Date, draft: String)? {
        guard isRecording, !isFinishing else { return nil }
        isFinishing = true
        defer { isFinishing = false }
        isPaused = true
        liveStatus = "正在保存原音并收尾实时草稿…"
        let snapshot = endCapture(cancelLive: false)
        let live = liveSession
        liveSession = nil
        await live?.finish()
        sessionGeneration &+= 1
        isRecording = false; isPaused = false; level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        do {
            let file = try AVAudioFile(forReading: AudioFiles.url(fileName))
            guard file.length > 0, file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1 else {
                throw NSError(domain: "Recorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "录音过短或音频文件未能正确保存，请重新录音"])
            }
            elapsed = Double(file.length) / file.processingFormat.sampleRate
            if let error = snapshot?.error { lastError = error }
            liveStatus = "实时草稿已保存，正在生成最终转写"
            return (fileName, elapsed, startedAt, liveText)
        } catch {
            lastError = "无法读取录音文件：\(error.localizedDescription)"
            return nil
        }
    }

    func discard() {
        guard !isFinishing else { return }
        let name = fileName
        endCapture(cancelLive: true)
        isRecording = false; isPaused = false; level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if !name.isEmpty { try? FileManager.default.removeItem(at: AudioFiles.url(name)) }
        transcript.reset(); liveText = ""
    }

    @discardableResult
    private func endCapture(cancelLive: Bool) -> AudioCapture.Snapshot? {
        if cancelLive { sessionGeneration &+= 1 }
        preparationTask?.cancel(); preparationTask = nil
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        timer?.invalidate(); timer = nil
        capture?.setPaused(true)
        // Do not hold the capture lock across engine calls or analyzer shutdown.
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        if cancelLive { stopLive() }
        let snapshot = capture?.finish()
        capture = nil; engine = nil
        resumeAfterInterruption = false
        DeviceWork.capturing = false
        return snapshot
    }

    private func stopLive() {
        capture?.setConsumer(nil)
        liveSession?.cancel()
        liveSession = nil
    }

    private func liveFailed(_ message: String, generation: Int) {
        guard isRecording, generation == sessionGeneration else { return }
        preparationTask?.cancel(); preparationTask = nil
        stopLive()
        liveStatus = isFinishing ? "实时草稿收尾未完成；原音已保存，随后完整转写" : "实时转写不可用：\(message)。录音继续，停止后完整转写"
    }

    private func pauseForSave(_ message: String) {
        preparationTask?.cancel(); preparationTask = nil
        capture?.setPaused(true)
        engine?.pause()
        stopLive()
        isPaused = true; canResume = false; level = 0
        lastError = message
        liveStatus = "录音已暂停，请完成保存后重新录音"
    }

    private func tick() {
        guard isRecording, let capture else { return }
        let snapshot = capture.snapshot()
        elapsed = snapshot.duration
        level = snapshot.level
        if let error = snapshot.error, canResume { pauseForSave(error); return }
        if !isPaused, engine?.isRunning == false {
            // Normal system interruptions also stop the engine; do not classify them as corruption.
            capture.setPaused(true)
            isPaused = true
            liveStatus = "音频输入已暂停，可点继续恢复"
        }
    }

    private func observeInterruptions() {
        let generation = sessionGeneration
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.isRecording, !self.isFinishing, generation == self.sessionGeneration,
                      let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                switch type {
                case .began:
                    self.resumeAfterInterruption = !self.manuallyPaused && self.canResume
                    if !self.isPaused {
                        self.capture?.setPaused(true)
                        self.engine?.pause()
                        self.isPaused = true
                    }
                    self.liveStatus = "系统音频中断，录音与实时转写已暂停"
                case .ended:
                    let shouldResume = self.resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    self.resumeAfterInterruption = false
                    if shouldResume { self.togglePause() }
                @unknown default: break
                }
            }
        })
    }
}

/// Simple playback for the detail screen.
@MainActor
@Observable
final class Player: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private(set) var current: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func load(_ url: URL) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-preview") {
            duration = 845
            current = 218
            return
        }
        #endif
        guard player?.url != url else { return }
        stop()
        player = try? AVAudioPlayer(contentsOf: url)
        player?.delegate = self
        duration = player?.duration ?? 0
    }

    func toggle() {
        guard let p = player else { return }
        if p.isPlaying { p.pause(); isPlaying = false; return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        p.play(); isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.current = self?.player?.currentTime ?? 0 }
        }
    }

    func seek(_ t: TimeInterval) { player?.currentTime = t; current = t }

    func stop() {
        player?.stop(); isPlaying = false; timer?.invalidate(); timer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.isPlaying = false; self.timer?.invalidate() }
    }
}

extension TimeInterval {
    var clock: String {
        let s = Int(self.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

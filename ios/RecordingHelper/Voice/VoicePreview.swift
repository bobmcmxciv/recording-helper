import Foundation
import AVFoundation
import Combine

@MainActor
final class VoicePreview: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing = false
    @Published private(set) var completedID: String?
    @Published private(set) var error: String?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var accessedURL: URL?
    private var evidenceID: String?
    private var generation = UUID()

    func play(url: URL, start: Double, duration: Double, evidenceID: String) {
        stop(); completedID = nil; error = nil
        do {
            if url.startAccessingSecurityScopedResource() { accessedURL = url }
            let player = try AVAudioPlayer(contentsOf: url)
            guard start.isFinite, start >= 0, duration.isFinite, duration > 0, start + duration <= player.duration + 0.1 else { throw VoiceprintError.audio("试听时间范围无效") }
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            player.currentTime = start; player.delegate = self
            guard player.play() else { throw VoiceprintError.audio("无法播放此片段") }
            self.player = player; self.evidenceID = evidenceID; playing = true
            let id = generation
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == id, let player = self.player else { return }
                    if player.currentTime >= start + duration { self.complete() }
                }
            }
        } catch { self.error = error.localizedDescription; stop() }
    }
    private func complete() { let id = evidenceID; stop(); completedID = id }
    func stop() {
        generation = UUID()
        player?.stop(); player = nil; timer?.invalidate(); timer = nil
        accessedURL?.stopAccessingSecurityScopedResource(); accessedURL = nil
        playing = false; evidenceID = nil
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.player === player else { return }
            if flag { self.complete() } else { self.error = "音频播放未完成"; self.stop() }
        }
    }
}

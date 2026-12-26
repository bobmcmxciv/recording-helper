import XCTest
import AVFoundation
@testable import RecordingHelper

final class VoiceAudioIdentityTests: XCTestCase {
    func testContainerChangesDoNotCreateIndependentEvidenceButAudioChangesDo() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wave = directory.appendingPathComponent("sample.wav")
        let aiff = directory.appendingPathComponent("sample.aiff")
        let changed = directory.appendingPathComponent("changed.wav")
        try write(wave, changed: false)
        try write(aiff, changed: false)
        try write(changed, changed: true)
        XCTAssertNotEqual(try ModelPackages.hash(wave), try ModelPackages.hash(aiff))
        XCTAssertEqual(try VoiceAudioIdentity.fingerprint(wave), try VoiceAudioIdentity.fingerprint(aiff))
        XCTAssertNotEqual(try VoiceAudioIdentity.fingerprint(wave), try VoiceAudioIdentity.fingerprint(changed))
    }

    func testNonfiniteSamplesCannotAcquireAnEvidenceIdentity() {
        var identity = VoiceAudioIdentity()
        XCTAssertThrowsError(try identity.append([0, .nan, 0]))
    }

    private func write(_ url: URL, changed: Bool) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128000))
        buffer.frameLength = 128000
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        for i in 0..<128000 { samples[i] = i % 80 < 40 ? 8192 : -8192 }
        if changed { samples[64000] = 1000 }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: url.pathExtension == "aiff", AVLinearPCMIsNonInterleaved: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        try file.write(from: buffer)
    }
}

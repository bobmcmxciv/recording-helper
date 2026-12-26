import Foundation

/// Main-actor admission control. Capturing audio may preempt a cancelling inference, never vice versa.
@MainActor
enum DeviceWork {
    static var capturing = false
    static var inference = false
    static var installing = false
    static var voice = false
    static var cancelInstallation: (() -> Void)?
    static var canProcess: Bool { !capturing && !inference && !installing && !voice }
    static var canInstall: Bool { !capturing && !inference && !voice && !installing }
    static var canAnalyzeVoice: Bool { !capturing && !inference && !installing && !voice }
}

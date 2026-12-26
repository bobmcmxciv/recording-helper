#if canImport(UIKit)
import UIKit
#endif

/// Owns only the system execution lease, not the work or its native resources.
@MainActor
final class BackgroundTaskLease {
    private var identifier: Int?
    private var finished = false
    private let endTask: (Int) -> Void

    init(begin: (_ expiration: @escaping @MainActor @Sendable () -> Void) -> Int?,
         end: @escaping (Int) -> Void,
         onExpiration: @escaping @MainActor @Sendable () -> Void) {
        endTask = end
        let identifier = begin { [weak self] in self?.expire(onExpiration) }
        if finished {
            // An expiration during registration must not lose the returned identifier.
            if let identifier { endTask(identifier) }
        } else if let identifier {
            self.identifier = identifier
        } else {
            finished = true
        }
    }

    func end() {
        guard !finished else { return }
        finished = true
        let identifier = self.identifier
        self.identifier = nil
        if let identifier { endTask(identifier) }
    }

    private func expire(_ onExpiration: @MainActor () -> Void) {
        guard !finished else { return }
        finished = true
        let identifier = self.identifier
        self.identifier = nil
        defer { if let identifier { endTask(identifier) } }
        onExpiration()
    }
}

#if canImport(UIKit)
extension BackgroundTaskLease {
    static func process(onExpiration: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskLease {
        BackgroundTaskLease(begin: { expiration in
            let identifier = UIApplication.shared.beginBackgroundTask(withName: "process", expirationHandler: expiration)
            return identifier == .invalid ? nil : identifier.rawValue
        }, end: { identifier in
            UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: identifier))
        }, onExpiration: onExpiration)
    }
}
#endif

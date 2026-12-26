import XCTest
@testable import RecordingHelper

@MainActor
final class BackgroundTaskLeaseTests: XCTestCase {
    func testNormalCompletionIgnoresLateExpiration() throws {
        var expiration: (@MainActor @Sendable () -> Void)?
        var ended: [Int] = []
        var cancellations = 0
        let lease = BackgroundTaskLease(begin: { expiration = $0; return 7 },
            end: { ended.append($0) }, onExpiration: { cancellations += 1 })
        lease.end()
        lease.end()
        try XCTUnwrap(expiration)()
        XCTAssertEqual(ended, [7])
        XCTAssertEqual(cancellations, 0)
    }

    func testExpirationCancelsHeldWorkAndEndsBeforeItReturns() async throws {
        let started = expectation(description: "Work is held across expiration")
        var resumeWork: CheckedContinuation<Void, Never>?
        var completed = false
        let work = Task { @MainActor in
            await withCheckedContinuation { continuation in
                resumeWork = continuation
                started.fulfill()
            }
            completed = true
        }
        await fulfillment(of: [started], timeout: 5)
        let resume = try XCTUnwrap(resumeWork)
        var expiration: (@MainActor @Sendable () -> Void)?
        var ended: [Int] = []
        let lease = BackgroundTaskLease(begin: { expiration = $0; return 8 },
            end: { ended.append($0) }, onExpiration: { work.cancel() })
        try XCTUnwrap(expiration)()
        XCTAssertTrue(work.isCancelled)
        XCTAssertFalse(completed)
        XCTAssertEqual(ended, [8], "Ending the lease must not wait for work to unwind")
        try XCTUnwrap(expiration)()
        resume.resume()
        await work.value
        lease.end()
        XCTAssertTrue(completed)
        XCTAssertEqual(ended, [8])
    }

    func testInvalidRegistrationDisarmsExpiration() throws {
        var expiration: (@MainActor @Sendable () -> Void)?
        var ended: [Int] = []
        var cancellations = 0
        let lease = BackgroundTaskLease(begin: { expiration = $0; return nil },
            end: { ended.append($0) }, onExpiration: { cancellations += 1 })
        try XCTUnwrap(expiration)()
        lease.end()
        XCTAssertEqual(ended, [])
        XCTAssertEqual(cancellations, 0)
    }

    func testExpirationDuringRegistrationEndsReturnedIdentifier() {
        var events: [String] = []
        let lease = BackgroundTaskLease(begin: { expiration in
            expiration()
            expiration()
            events.append("registered")
            return 9
        }, end: { events.append("end:\($0)") }, onExpiration: { events.append("cancel") })
        lease.end()
        XCTAssertEqual(events, ["cancel", "registered", "end:9"])
    }

    func testExpirationCanReenterEndWithoutEndingTwice() throws {
        var expiration: (@MainActor @Sendable () -> Void)?
        var events: [String] = []
        var lease: BackgroundTaskLease?
        lease = BackgroundTaskLease(begin: { expiration = $0; return 10 }, end: { identifier in
            events.append("end:\(identifier)")
            lease?.end()
        }, onExpiration: {
            events.append("cancel")
            lease?.end()
        })
        try XCTUnwrap(expiration)()
        try XCTUnwrap(expiration)()
        lease?.end()
        XCTAssertEqual(events, ["cancel", "end:10"])
        lease = nil
    }

    func testOldCallbackCannotCancelNewLeaseWithReusedIdentifier() throws {
        var oldExpiration: (@MainActor @Sendable () -> Void)?
        var newExpiration: (@MainActor @Sendable () -> Void)?
        var ended: [String] = []
        var cancelled: [String] = []
        let old = BackgroundTaskLease(begin: { oldExpiration = $0; return 11 },
            end: { ended.append("old:\($0)") }, onExpiration: { cancelled.append("old") })
        old.end()
        let current = BackgroundTaskLease(begin: { newExpiration = $0; return 11 },
            end: { ended.append("current:\($0)") }, onExpiration: { cancelled.append("current") })
        try XCTUnwrap(oldExpiration)()
        XCTAssertEqual(ended, ["old:11"])
        XCTAssertEqual(cancelled, [])
        try XCTUnwrap(newExpiration)()
        current.end()
        XCTAssertEqual(ended, ["old:11", "current:11"])
        XCTAssertEqual(cancelled, ["current"])
    }
}

import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("Revocation epoch")
struct RevocationEpochTests {
    @Test func tokenTakenBeforeRevokeIsStale() {
        let epoch = RevocationEpoch()
        let token = epoch.current()
        #expect(epoch.isCurrent(token))

        epoch.revoke()

        #expect(!epoch.isCurrent(token))
    }

    @Test func tokenTakenAfterRevokeIsCurrent() {
        let epoch = RevocationEpoch()
        epoch.revoke()

        #expect(epoch.isCurrent(epoch.current()))
    }

    @Test func concurrentRevocationsStayMonotonic() async {
        let epoch = RevocationEpoch()
        let start = epoch.current()

        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<200 {
                group.addTask {
                    let before = epoch.current()
                    epoch.revoke()
                    return epoch.current() > before
                }
            }
            for await advanced in group {
                #expect(advanced)
            }
        }

        #expect(epoch.current() == start + 200)
    }
}

@Suite("Revocation epoch app wiring")
@MainActor
struct RevocationEpochAppDelegateTests {
    private func withDelegate(
        lockoutEnabled: Bool,
        _ body: (AppDelegate) throws -> Void
    ) throws {
        let suite = "revocation-epoch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(lockoutEnabled, forKey: DefaultsKey.lockoutEnabled)
        defaults.set(LockoutTimeout.fifteenMinutes.seconds, forKey: DefaultsKey.lockoutTimeout)
        let delegate = AppDelegate()
        delegate.testDefaults = defaults
        try body(delegate)
    }

    @Test func revokingTransientSecretAccessAdvancesTheEpoch() throws {
        try withDelegate(lockoutEnabled: false) { delegate in
            let token = delegate.revocationEpoch.current()

            delegate.revokeTransientSecretAccess()

            #expect(!delegate.revocationEpoch.isCurrent(token))
        }
    }

    @Test func observingAnExpiredInactivityLockAdvancesTheEpoch() throws {
        try withDelegate(lockoutEnabled: true) { delegate in
            delegate.lastActivityAt = Date().addingTimeInterval(-1000)
            let token = delegate.revocationEpoch.current()

            #expect(delegate.isLocked)

            #expect(!delegate.revocationEpoch.isCurrent(token))
        }
    }

    @Test(arguments: [true, false])
    func anUnexpiredSessionKeepsTheEpoch(lockoutEnabled: Bool) throws {
        try withDelegate(lockoutEnabled: lockoutEnabled) { delegate in
            delegate.lastActivityAt = Date()
            let token = delegate.revocationEpoch.current()

            #expect(!delegate.isLocked)
            delegate.recordActivity()
            delegate.resetAuthTimestamp()

            #expect(delegate.revocationEpoch.isCurrent(token))
        }
    }

    @Test func repeatedReadsOfOneExpiredWindowRevokeOnce() throws {
        try withDelegate(lockoutEnabled: true) { delegate in
            delegate.lastActivityAt = Date().addingTimeInterval(-1000)
            let start = delegate.revocationEpoch.current()

            #expect(delegate.isLocked)
            let afterFirst = delegate.revocationEpoch.current()
            #expect(delegate.isLocked)

            #expect(afterFirst == start + 1)
            #expect(delegate.revocationEpoch.isCurrent(afterFirst))
        }
    }

    @Test func aNewExpiredWindowRevokesAgain() throws {
        try withDelegate(lockoutEnabled: true) { delegate in
            delegate.lastActivityAt = Date().addingTimeInterval(-1000)
            #expect(delegate.isLocked)
            let token = delegate.revocationEpoch.current()

            delegate.lastActivityAt = Date().addingTimeInterval(-2000)
            #expect(delegate.isLocked)

            #expect(!delegate.revocationEpoch.isCurrent(token))
        }
    }

    @Test func touchIDSuccessAfterExpiryRecordsOnlyTheInactivityRevocation() throws {
        try withDelegate(lockoutEnabled: true) { delegate in
            delegate.lastActivityAt = Date().addingTimeInterval(-1000)
            #expect(delegate.inactivityRevocationEpoch == nil)

            delegate.resetAuthTimestamp()

            #expect(!delegate.isLocked)
            #expect(delegate.inactivityRevocationEpoch == delegate.revocationEpoch.current())

            delegate.forceLock()
            #expect(delegate.inactivityRevocationEpoch != delegate.revocationEpoch.current())
        }
    }

    @Test func activityAfterExpiryRevokesBeforeRefreshingTheWindow() throws {
        try withDelegate(lockoutEnabled: true) { delegate in
            delegate.lastActivityAt = Date().addingTimeInterval(-1000)
            let token = delegate.revocationEpoch.current()

            delegate.recordActivity()

            #expect(!delegate.revocationEpoch.isCurrent(token))
        }
    }

    @Test func unlockingAfterExpiryRevokesBeforeRefreshingTheWindow() throws {
        try withDelegate(lockoutEnabled: true) { delegate in
            delegate.lastActivityAt = Date().addingTimeInterval(-1000)
            let token = delegate.revocationEpoch.current()

            delegate.resetAuthTimestamp()

            #expect(!delegate.revocationEpoch.isCurrent(token))
        }
    }
}

import os

/// Synchronous invalidation counter for secrets cached in memory.
///
/// A cache stamps each entry with `current()` and checks `isCurrent(_:)` at
/// every use. `revoke()` invalidates all earlier tokens immediately, so entries
/// stay unusable even while their asynchronous cleanup is still pending.
nonisolated final class RevocationEpoch: Sendable {
    private let epoch = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    func current() -> UInt64 {
        epoch.withLock { $0 }
    }

    /// Returns the new epoch, so a caller can tell later whether a revocation was its own.
    @discardableResult
    func revoke() -> UInt64 {
        epoch.withLock { epoch in
            epoch += 1
            return epoch
        }
    }

    func isCurrent(_ token: UInt64) -> Bool {
        current() == token
    }
}

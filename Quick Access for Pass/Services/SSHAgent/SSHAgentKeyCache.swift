import Foundation

/// Memory-only private keys for the built-in SSH agent, one per item. Key material never leaves
/// the actor: callers get signatures only. Every entry is stamped with a `RevocationEpoch` token
/// and checked again at each use, so a revoke makes entries unusable at once, before cleanup.
///
/// Wiping is best effort: entries are zeroed when evicted, but copies made by CryptoKit, `SecKey`
/// or Swift itself cannot be guaranteed zeroed.
actor SSHAgentKeyCache {
    nonisolated private struct Entry: Sendable {
        var key: SSHPrivateKey
        let identity: SSHAgentKeyIdentity
        let modifyTime: Date
        let epoch: UInt64
        /// Set for keys from an Offline Mode copy: each signature then needs a fresh release of a
        /// usable copy, so removing the copy stops the cached key too.
        let requiresOfflineRelease: Bool
    }

    nonisolated private struct LoadKey: Hashable, Sendable {
        let identity: SSHAgentKeyIdentity
        let epoch: UInt64
    }

    private let revocation: RevocationEpoch
    private let onJoin: (@Sendable () -> Void)?
    private var entries: [String: Entry] = [:]
    private var loads: [LoadKey: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// `onJoin` observes a request joining another's in-flight load; tests use it for ordering.
    init(epoch: RevocationEpoch, onJoin: (@Sendable () -> Void)? = nil) {
        revocation = epoch
        self.onJoin = onJoin
    }

    var entryCount: Int { entries.count }

    func hasEntry(itemID: String) -> Bool { entries[itemID] != nil }

    /// Whether a current key for this identity can sign without an Offline Mode release.
    func hasKey(for identity: SSHAgentKeyIdentity, modifyTime: Date) -> Bool {
        guard let entry = entries[identity.itemID] else { return false }
        return entry.identity == identity && entry.modifyTime == modifyTime
            && revocation.isCurrent(entry.epoch) && !entry.requiresOfflineRelease
    }

    // The briefed interface takes each request value separately.
    // swiftlint:disable function_parameter_count
    /// Signs with the cached key, or returns nil on a miss. An entry for another identity or modify
    /// time, from a revoked epoch, or from an offline copy without a `release` is evicted. With a
    /// `release`, the signature is produced inside it, so a removal that commits first blocks it.
    func sign(
        _ identity: SSHAgentKeyIdentity, modifyTime: Date, data: [UInt8], flags: UInt32, epoch token: UInt64,
        release: ResolvedSecret<CLIItem>?
    ) throws -> [UInt8]? {
        guard let entry = entries[identity.itemID] else { return nil }
        guard entry.identity == identity, entry.modifyTime == modifyTime, revocation.isCurrent(entry.epoch),
              !entry.requiresOfflineRelease || release != nil else {
            evict(identity.itemID)
            return nil
        }
        guard revocation.isCurrent(token) else { return nil }
        let revocation = revocation
        let validate = {
            guard revocation.isCurrent(entry.epoch), revocation.isCurrent(token) else {
                throw SSHAgentKeyError.unavailable
            }
            try Task.checkCancellation()
        }
        guard let release else {
            try validate()
            return try entry.key.sign(data, flags: flags)
        }
        return try release.release(validating: validate, effect: { _ in try entry.key.sign(data, flags: flags) })
    }
    // swiftlint:enable function_parameter_count

    /// Keeps `key` for `identity`. A key from a revoked epoch is wiped instead.
    func store(
        _ key: consuming SSHPrivateKey, for identity: SSHAgentKeyIdentity, modifyTime: Date, epoch token: UInt64,
        requiresOfflineRelease: Bool
    ) {
        guard revocation.isCurrent(token) else {
            key.wipe()
            return
        }
        evict(identity.itemID)
        entries[identity.itemID] = Entry(
            key: key, identity: identity, modifyTime: modifyTime, epoch: token,
            requiresOfflineRelease: requiresOfflineRelease
        )
    }

    func remove(itemID: String) {
        evict(itemID)
    }

    func removeAll() {
        for itemID in Array(entries.keys) { evict(itemID) }
    }

    /// Evicts every entry whose item is no longer among `listings`, or whose listed identity or
    /// modify time differs from the one it was stored for. Such entries could no longer sign.
    func prune(keeping listings: [SSHKeyListing]) {
        let current = Dictionary(listings.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        for (itemID, entry) in entries {
            let isCurrent = current[itemID].map { listing in
                listing.isSupported && listing.modifyTime == entry.modifyTime
                    && listing.publicKey.map { SSHAgentKeyIdentity(listing: listing, keyBlob: $0) } == entry.identity
            } ?? false
            if !isCurrent { evict(itemID) }
        }
    }

    /// Evicts every entry that came from an Offline Mode copy.
    func removeOfflineEntries() {
        for (itemID, entry) in entries where entry.requiresOfflineRelease { evict(itemID) }
    }

    /// Runs `make` unless a load for the same identity and epoch is already running; then waits
    /// for that load instead and returns without running `make`, whatever its outcome. Callers
    /// look in the cache again afterwards. Throws only `make`'s errors or cancellation.
    func inFlight(
        _ identity: SSHAgentKeyIdentity, epoch token: UInt64, make: @Sendable () async throws -> Void
    ) async throws {
        let key = LoadKey(identity: identity, epoch: token)
        guard loads[key] == nil else {
            onJoin?()
            try await join(key)
            return
        }
        loads[key] = [:]
        defer { finish(key) }
        try await make()
    }

    private func join(_ key: LoadKey) async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || loads[key] == nil {
                    continuation.resume()
                } else {
                    loads[key]?[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.leave(key, id: id) }
        }
        try Task.checkCancellation()
    }

    private func leave(_ key: LoadKey, id: UUID) {
        loads[key]?.removeValue(forKey: id)?.resume()
    }

    private func finish(_ key: LoadKey) {
        let waiters = loads.removeValue(forKey: key) ?? [:]
        for waiter in waiters.values { waiter.resume() }
    }

    private func evict(_ itemID: String) {
        guard var entry = entries.removeValue(forKey: itemID) else { return }
        entry.key.wipe()
    }
}

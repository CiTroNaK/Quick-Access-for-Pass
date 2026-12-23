import Foundation
import os

/// One SSH key item the built-in agent lists. Metadata only: the public key is not secret.
nonisolated struct SSHAgentKeyIdentity: Sendable, Hashable {
    let itemID: String
    let vaultID: String
    let shareID: String
    let title: String
    /// SSH wire-format public key.
    let keyBlob: Data
}

nonisolated enum SSHAgentKeyError: Error, Equatable, Sendable {
    /// The item behind a listed identity is no longer an SSH key holding that public key.
    case keyChanged
    /// The key cannot be used now: unlisted, filtered out, revoked, or with neither a usable
    /// Offline Mode copy nor Pass CLI.
    case unavailable
}

/// Supplies the agent's identities and signs with their private keys.
nonisolated protocol SSHAgentKeyProviding: Sendable {
    func identities() async throws -> [SSHAgentKeyIdentity]
    /// Whether a sign request for `keyBlob` could be served: the key is listed and passes the vault
    /// filter, and a cached key, a usable Offline Mode copy or Pass CLI is available.
    func canSign(_ keyBlob: Data) async -> Bool
    /// Returns an SSH `signature` blob.
    func signature(for identity: SSHAgentKeyIdentity, data: [UInt8], flags: UInt32) async throws -> [UInt8]
}

/// Lists supported SSH key items from synced metadata and signs with their private keys. A usable
/// Offline Mode copy is preferred and never contacts Pass CLI; without one the item is read from
/// Pass CLI. Keys read from Pass CLI, and passphrase-protected keys from an offline copy, stay in
/// `SSHAgentKeyCache` so key derivation is not repeated; unencrypted offline keys are parsed for
/// each signature. Every signature re-checks the listing and vault filter first, and is produced
/// inside exactly one release of the resolved item, so offline removal and revocation block it.
nonisolated struct LiveSSHAgentKeyProvider: SSHAgentKeyProviding {
    /// Bound on waiting for key parsing (bcrypt-pbkdf), which runs off the cooperative pool.
    static let parseTimeoutNanoseconds: UInt64 = 60_000_000_000

    let databaseManager: DatabaseManager
    let resolver: any SecretItemResolving
    let cachedResolver: any CachedSecretItemResolving
    let cache: SSHAgentKeyCache
    let epoch: RevocationEpoch
    /// Vault names to limit keys to; empty means every vault.
    let vaultNames: Set<String>
    let isPassCLIAvailable: @Sendable () async -> Bool
    let parse: @Sendable (String, [String]) throws -> SSHPrivateKey

    init(
        databaseManager: DatabaseManager,
        resolver: any SecretItemResolving,
        cachedResolver: any CachedSecretItemResolving,
        cache: SSHAgentKeyCache,
        epoch: RevocationEpoch,
        vaultNames: Set<String>,
        isPassCLIAvailable: @escaping @Sendable () async -> Bool,
        parse: @escaping @Sendable (String, [String]) throws -> SSHPrivateKey = { try SSHPrivateKey.parse($0, passphrases: $1) }
    ) {
        self.databaseManager = databaseManager
        self.resolver = resolver
        self.cachedResolver = cachedResolver
        self.cache = cache
        self.epoch = epoch
        self.vaultNames = vaultNames
        self.isPassCLIAvailable = isPassCLIAvailable
        self.parse = parse
    }

    // `@concurrent`: the listing read is a blocking database read, kept off the caller's actor.
    @concurrent func identities() async throws -> [SSHAgentKeyIdentity] {
        try databaseManager.sshKeyListings(vaultNames: vaultNames).compactMap { listing in
            guard listing.isSupported, let keyBlob = listing.publicKey else { return nil }
            return SSHAgentKeyIdentity(listing: listing, keyBlob: keyBlob)
        }
    }

    @concurrent func canSign(_ keyBlob: Data) async -> Bool {
        guard let listing = try? databaseManager.sshKeyListings(vaultNames: vaultNames)
            .first(where: { $0.isSupported && $0.publicKey == keyBlob }) else { return false }
        let identity = SSHAgentKeyIdentity(listing: listing, keyBlob: keyBlob)
        if await cache.hasKey(for: identity, modifyTime: listing.modifyTime) { return true }
        if await cachedResolver.hasUsableCachedItem(itemId: listing.itemID, vaultId: listing.vaultID) { return true }
        return await isPassCLIAvailable()
    }

    func signature(for identity: SSHAgentKeyIdentity, data: [UInt8], flags: UInt32) async throws -> [UInt8] {
        let token = epoch.current()
        let listing = try await currentListing(for: identity)
        let request = SignRequest(identity: identity, modifyTime: listing.modifyTime, data: data, flags: flags, token: token)
        // A fresh, single-use offline capability for this signature; never contacts Pass CLI.
        let offline = try await usableOfflineCopy(of: identity)
        if let signature = try await cachedSignature(request, release: offline) { return signature }

        let produced = OSAllocatedUnfairLock<[UInt8]?>(initialState: nil)
        try await cache.inFlight(identity, epoch: token) {
            let signature = try await load(request, offline: offline)
            produced.withLock { $0 = signature }
        }
        if let signature = produced.withLock({ $0 }) { return signature }
        // Another request loaded this key meanwhile; it is cached unless it was not cacheable.
        if let signature = try await cachedSignature(request, release: offline) { return signature }
        return try await load(request, offline: offline)
    }

    nonisolated private struct SignRequest: Sendable {
        let identity: SSHAgentKeyIdentity
        let modifyTime: Date
        let data: [UInt8]
        let flags: UInt32
        let token: UInt64
    }

    /// A failed lookup counts as no usable copy, so Pass CLI can still serve the key. Cancellation
    /// propagates.
    private func usableOfflineCopy(of identity: SSHAgentKeyIdentity) async throws -> ResolvedSecret<CLIItem>? {
        do {
            return try await cachedResolver.resolveCachedItem(itemId: identity.itemID, vaultId: identity.vaultID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func currentListing(for identity: SSHAgentKeyIdentity) async throws -> SSHKeyListing {
        guard let listing = try databaseManager.sshKeyListing(itemID: identity.itemID, vaultNames: vaultNames) else {
            await cache.remove(itemID: identity.itemID)
            throw SSHAgentKeyError.unavailable
        }
        guard listing.isSupported, listing.publicKey == identity.keyBlob else {
            await cache.remove(itemID: identity.itemID)
            throw SSHAgentKeyError.keyChanged
        }
        return listing
    }

    private func cachedSignature(_ request: SignRequest, release: ResolvedSecret<CLIItem>?) async throws -> [UInt8]? {
        try await cache.sign(
            request.identity, modifyTime: request.modifyTime, data: request.data, flags: request.flags,
            epoch: request.token, release: release
        )
    }

    /// Reads, parses and signs with the key, then caches it when allowed. `offline` is released at
    /// most once, here; the item resolver is asked only when there is no offline copy.
    private func load(_ request: SignRequest, offline: ResolvedSecret<CLIItem>?) async throws -> [UInt8] {
        let identity = request.identity
        // A request revoked meanwhile (for example a joiner of a revoked load) reads nothing.
        guard epoch.isCurrent(request.token) else { throw SSHAgentKeyError.unavailable }
        let source: ResolvedSecret<CLIItem>
        if let offline {
            source = offline
        } else {
            guard await isPassCLIAvailable() else { throw SSHAgentKeyError.unavailable }
            source = try await resolver.resolveItem(
                itemId: identity.itemID, vaultId: identity.vaultID, shareId: identity.shareID, context: .ordinary
            )
        }
        // The item resolver itself prefers a copy that became usable after `resolveCachedItem`, so
        // the value actually used decides whether the key came from Offline Mode.
        let fromOffline = source.offlineCapability != nil
        guard epoch.isCurrent(request.token) else { throw SSHAgentKeyError.unavailable }
        guard case .sshKey(let content) = source.value.content.content else {
            await cache.remove(itemID: identity.itemID)
            throw SSHAgentKeyError.keyChanged
        }
        var key = try await parseOffPool(content.privateKey, SSHKeyItemPassphrases.candidates(for: source.value))
        guard Data(key.publicKeyBlob) == identity.keyBlob else {
            key.wipe()
            await cache.remove(itemID: identity.itemID)
            throw SSHAgentKeyError.keyChanged
        }
        let signature: [UInt8]
        do {
            // The signature is what leaves the app, so producing it is the release.
            signature = try source.release(validating: {
                guard epoch.isCurrent(request.token) else { throw SSHAgentKeyError.unavailable }
                try Task.checkCancellation()
            }, effect: { _ in try key.sign(request.data, flags: request.flags) })
        } catch {
            key.wipe()
            throw error
        }
        if !fromOffline || key.isEncryptedSource {
            await cache.store(
                consume key, for: identity, modifyTime: request.modifyTime, epoch: request.token,
                requiresOfflineRelease: fromOffline
            )
        } else {
            key.wipe()
        }
        return signature
    }

    /// Parses on a global queue. Gives up after `parseTimeoutNanoseconds` or on cancellation; a key
    /// that finishes parsing after that is wiped by the handoff.
    private func parseOffPool(_ text: String, _ passphrases: [String]) async throws -> SSHPrivateKey {
        let handoff = SSHKeyHandoff()
        let parse = parse
        let work = BoundedBlockingWork<SSHKeyHandoff.Outcome> {
            do {
                handoff.deliver(try parse(text, passphrases))
                return .parsed
            } catch let error as SSHKeyError {
                return .failed(error)
            } catch {
                return .failedOther
            }
        }
        let outcome = await work.value(within: Self.parseTimeoutNanoseconds) { try await Task.sleep(nanoseconds: $0) }
        switch outcome {
        case .parsed?:
            guard let key = handoff.take() else { throw SSHAgentKeyError.unavailable }
            return key
        case .failed(let error)?:
            throw error
        case .failedOther?:
            throw SSHAgentKeyError.unavailable
        case nil:
            handoff.abandon()
            throw SSHAgentKeyError.unavailable
        }
    }
}

nonisolated extension SSHAgentKeyIdentity {
    init(listing: SSHKeyListing, keyBlob: Data) {
        self.init(
            itemID: listing.itemID, vaultID: listing.vaultID, shareID: listing.shareID, title: listing.title,
            keyBlob: keyBlob
        )
    }
}

/// Hands a parsed key from the blocking parse to its waiter. A key delivered after the waiter gave
/// up, or still waiting when it gives up, is wiped instead.
nonisolated private final class SSHKeyHandoff: Sendable {
    nonisolated enum Outcome: Sendable {
        case parsed
        case failed(SSHKeyError)
        case failedOther
    }

    nonisolated private enum State: Sendable {
        case waiting
        case ready(SSHPrivateKey)
        case abandoned
        case taken
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: .waiting)

    func deliver(_ key: consuming SSHPrivateKey) {
        var pending: SSHPrivateKey? = consume key
        state.withLockUnchecked { state in
            guard case .waiting = state, let key = pending.take() else { return }
            state = .ready(key)
        }
        pending?.wipe()
    }

    func take() -> SSHPrivateKey? {
        state.withLockUnchecked { state in
            guard case .ready(let key) = state else { return nil }
            state = .taken
            return key
        }
    }

    func abandon() {
        var rejected: SSHPrivateKey?
        state.withLockUnchecked { state in
            if case .ready(let key) = state { rejected = key }
            state = .abandoned
        }
        rejected?.wipe()
    }
}

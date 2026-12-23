import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("SSH agent key provider")
struct SSHAgentKeyProviderTests {
    private static let data: [UInt8] = Array("session".utf8)

    /// One provider setup: an in-memory listing for item `key` in vault `Work`, the fakes and
    /// a shared cache and epoch.
    private struct Harness {
        let keyBlob: Data
        let database: DatabaseManager
        let live: FakeLiveSSHResolver
        let cached: FakeCachedSSHResolver
        let epoch = RevocationEpoch()
        let cache: SSHAgentKeyCache
        let parses = SSHParseCounter()
        let cliAvailable: SSHTestFlag

        init(
            privateKey: String, publicBase64: String, passphrase: String? = nil, offline: Bool,
            cliAvailable: Bool = true, liveGate: OfflineTestGate? = nil, liveServesOfflineCopy: Bool = false,
            onJoin: (@Sendable () -> Void)? = nil
        ) throws {
            keyBlob = try SSHAgentTestItems.blob(publicBase64)
            database = try SSHAgentTestItems.database(keyBlob: keyBlob)
            let item = try SSHAgentTestItems.item(privateKey: privateKey, passphrase: passphrase)
            live = FakeLiveSSHResolver(item: item, gate: liveGate, servesOfflineCopy: liveServesOfflineCopy)
            cached = FakeCachedSSHResolver(item: offline ? item : nil)
            cache = SSHAgentKeyCache(epoch: epoch, onJoin: onJoin)
            self.cliAvailable = SSHTestFlag(cliAvailable)
        }

        var identity: SSHAgentKeyIdentity { SSHAgentTestItems.identity(keyBlob: keyBlob) }

        func provider(vaultNames: Set<String> = []) -> LiveSSHAgentKeyProvider {
            let flag = cliAvailable
            return LiveSSHAgentKeyProvider(
                databaseManager: database, resolver: live, cachedResolver: cached, cache: cache, epoch: epoch,
                vaultNames: vaultNames, isPassCLIAvailable: { flag.value }, parse: parses.parse
            )
        }

        func sign() async throws -> [UInt8] {
            try await provider().signature(for: identity, data: SSHAgentKeyProviderTests.data, flags: 0)
        }
    }

    private static func ed25519(offline: Bool, cliAvailable: Bool = true) throws -> Harness {
        try Harness(
            privateKey: SSHKeyFixtures.ed25519Private, publicBase64: SSHKeyFixtures.ed25519PublicBase64,
            offline: offline, cliAvailable: cliAvailable
        )
    }

    @Test("identities list supported keys with a public key, filtered by vault")
    func identities() async throws {
        let harness = try Self.ed25519(offline: false)
        try harness.database.upsertItems([
            PassItem(id: "nokey", vaultId: "vault", title: "No key", itemType: .sshKey, subtitle: "", url: nil,
                     hasTOTP: false, state: "Active", createTime: .now, modifyTime: .now, useCount: 0,
                     lastUsedAt: nil, sshPublicKey: nil, sshKeySupported: false)
        ])
        #expect(try await harness.provider().identities() == [harness.identity])
        #expect(try await harness.provider(vaultNames: ["Home"]).identities().isEmpty)
    }

    // (a)
    @Test("an unencrypted offline copy signs, parses again next time and is never cached")
    func unencryptedOfflineCopy() async throws {
        let harness = try Self.ed25519(offline: true)
        #expect(try await !harness.sign().isEmpty)
        #expect(try await !harness.sign().isEmpty)
        #expect(harness.parses.value == 2)
        #expect(harness.live.calls == 0)
        #expect(await harness.cache.entryCount == 0)
    }

    // (b)
    @Test("a key read from Pass CLI is cached: the next signature needs no resolver call or parse")
    func liveKeyIsCached() async throws {
        let harness = try Self.ed25519(offline: false)
        _ = try await harness.sign()
        _ = try await harness.sign()
        #expect(harness.live.calls == 1)
        #expect(harness.parses.value == 1)
        #expect(await harness.cache.entryCount == 1)
    }

    // (c)
    @Test("an encrypted offline copy is cached but needs a usable copy for every signature")
    func encryptedOfflineCopy() async throws {
        let harness = try Harness(
            privateKey: SSHKeyFixtures.encCtrPrivate, publicBase64: SSHKeyFixtures.encCtrPublicBase64,
            passphrase: SSHAgentTestItems.passphrase, offline: true, cliAvailable: false
        )
        _ = try await harness.sign()
        _ = try await harness.sign()
        #expect(harness.parses.value == 1)
        #expect(harness.cached.calls == 2)

        harness.cached.setItem(nil)
        await #expect(throws: SSHAgentKeyError.unavailable) { try await harness.sign() }
        #expect(await harness.cache.entryCount == 0)
        #expect(harness.live.calls == 0)
    }

    @Test("an unencrypted key the item resolver served from an offline copy is never cached")
    func unencryptedCopyFromItemResolver() async throws {
        let harness = try Harness(
            privateKey: SSHKeyFixtures.ed25519Private, publicBase64: SSHKeyFixtures.ed25519PublicBase64,
            offline: false, liveServesOfflineCopy: true
        )
        _ = try await harness.sign()
        _ = try await harness.sign()
        #expect(harness.parses.value == 2)
        #expect(harness.live.calls == 2)
        #expect(await harness.cache.entryCount == 0)
    }

    @Test("an encrypted key the item resolver served from an offline copy needs a release for every signature")
    func encryptedCopyFromItemResolver() async throws {
        let harness = try Harness(
            privateKey: SSHKeyFixtures.encCtrPrivate, publicBase64: SSHKeyFixtures.encCtrPublicBase64,
            passphrase: SSHAgentTestItems.passphrase, offline: false, liveServesOfflineCopy: true
        )
        _ = try await harness.sign()
        #expect(await harness.cache.hasEntry(itemID: "key"))
        #expect(await !harness.cache.hasKey(for: harness.identity, modifyTime: SSHAgentTestItems.modifyTime))

        // The copy is gone and Pass CLI is down: the cached key must not sign without a release.
        harness.cliAvailable.value = false
        await #expect(throws: SSHAgentKeyError.unavailable) { try await harness.sign() }
        #expect(await harness.cache.entryCount == 0)
    }

    nonisolated enum OfflineKeyKind: String, CaseIterable, Sendable { case unencrypted, cachedPassphraseProtected }

    @Test("a copy invalidated between resolving it and signing fails the signature and signs nothing",
          arguments: OfflineKeyKind.allCases)
    func invalidatedCapabilitySignsNothing(_ kind: OfflineKeyKind) async throws {
        let encrypted = kind == .cachedPassphraseProtected
        let harness = try Harness(
            privateKey: encrypted ? SSHKeyFixtures.encCtrPrivate : SSHKeyFixtures.ed25519Private,
            publicBase64: encrypted ? SSHKeyFixtures.encCtrPublicBase64 : SSHKeyFixtures.ed25519PublicBase64,
            passphrase: encrypted ? SSHAgentTestItems.passphrase : nil, offline: true, cliAvailable: true
        )
        let item = try SSHAgentTestItems.item(
            privateKey: encrypted ? SSHKeyFixtures.encCtrPrivate : SSHKeyFixtures.ed25519Private,
            passphrase: encrypted ? SSHAgentTestItems.passphrase : nil
        )
        if encrypted {
            // A first signature leaves the unlocked key cached, needing a release for each use.
            _ = try await harness.sign()
            #expect(await harness.cache.hasEntry(itemID: "key"))
        }
        let parsesBefore = harness.parses.value
        let authority = OfflineReleaseAuthority()
        let invalidating = FakeCachedSSHResolver(item: item, authority: authority, afterIssue: {
            // The copy is removed after the capability was issued, before the signature.
            _ = authority.beginMutation(.itemID("key"))
        })
        let provider = LiveSSHAgentKeyProvider(
            databaseManager: harness.database, resolver: harness.live, cachedResolver: invalidating,
            cache: harness.cache, epoch: harness.epoch, vaultNames: [], isPassCLIAvailable: { true },
            parse: harness.parses.parse
        )

        await #expect(throws: OfflineReleaseError.revoked) {
            try await provider.signature(for: harness.identity, data: Self.data, flags: 0)
        }
        #expect(invalidating.calls == 1)
        // Pass CLI is never asked instead, and no key is parsed again or newly cached.
        #expect(harness.live.calls == 0)
        #expect(harness.parses.value == parsesBefore + (encrypted ? 0 : 1))
        #expect(await harness.cache.entryCount == (encrypted ? 1 : 0))
    }

    @Test("a failing offline lookup falls back to Pass CLI; cancellation still propagates", arguments: [false, true])
    func offlineLookupFailure(cancelled: Bool) async throws {
        let harness = try Self.ed25519(offline: false)
        let error: any Error = cancelled ? CancellationError() : ThrowingCachedSecretResolver.ReadFailure()
        let provider = LiveSSHAgentKeyProvider(
            databaseManager: harness.database, resolver: harness.live,
            cachedResolver: ThrowingCachedSecretResolver(error: error), cache: harness.cache, epoch: harness.epoch,
            vaultNames: [], isPassCLIAvailable: { true }, parse: harness.parses.parse
        )
        if cancelled {
            await #expect(throws: CancellationError.self) {
                try await provider.signature(for: harness.identity, data: Self.data, flags: 0)
            }
            #expect(harness.live.calls == 0)
        } else {
            #expect(try await !provider.signature(for: harness.identity, data: Self.data, flags: 0).isEmpty)
            #expect(harness.live.calls == 1)
        }
    }

    @Test("a request whose epoch was revoked never reads the item")
    func staleRequestSkipsItemRead() async throws {
        let gate = OfflineTestGate()
        let cached = FakeCachedSSHResolver(item: nil, gate: gate)
        let harness = try Self.ed25519(offline: false)
        let provider = LiveSSHAgentKeyProvider(
            databaseManager: harness.database, resolver: harness.live, cachedResolver: cached, cache: harness.cache,
            epoch: harness.epoch, vaultNames: [], isPassCLIAvailable: { true }, parse: harness.parses.parse
        )
        let signing = Task { try await provider.signature(for: harness.identity, data: Self.data, flags: 0) }
        try await gate.waitUntilEntered()
        harness.epoch.revoke()
        await gate.open()
        await #expect(throws: SSHAgentKeyError.unavailable) { try await signing.value }
        #expect(harness.live.calls == 0)
        #expect(harness.parses.value == 0)
    }

    // (d)
    @Test("a newer modify time evicts the cached key and parses again")
    func newerModifyTimeEvicts() async throws {
        let harness = try Self.ed25519(offline: false)
        _ = try await harness.sign()
        try harness.database.upsertItems([
            SSHAgentTestItems.listing(keyBlob: harness.keyBlob, modifyTime: SSHAgentTestItems.modifyTime + 60)
        ])
        _ = try await harness.sign()
        #expect(harness.parses.value == 2)
        #expect(harness.live.calls == 2)
    }

    // (e)
    @Test("a revoke during a suspended resolve stores nothing; the next signature parses again", .timeLimit(.minutes(1)))
    func revokeDuringResolve() async throws {
        let gate = OfflineTestGate()
        let harness = try Harness(
            privateKey: SSHKeyFixtures.ed25519Private, publicBase64: SSHKeyFixtures.ed25519PublicBase64,
            offline: false, liveGate: gate
        )
        let first = Task { try await harness.sign() }
        try await gate.waitUntilEntered()
        harness.epoch.revoke()
        await gate.open()
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(await harness.cache.entryCount == 0)
        let parsesBefore = harness.parses.value

        _ = try await harness.sign()
        #expect(harness.parses.value == parsesBefore + 1)
        #expect(harness.live.calls == 2)
        #expect(await harness.cache.entryCount == 1)
    }

    // (f)
    @Test("a listing whose public key changed throws keyChanged and evicts")
    func listingMismatch() async throws {
        let harness = try Self.ed25519(offline: false)
        _ = try await harness.sign()
        let other = try SSHAgentTestItems.blob(SSHKeyFixtures.otherP256PublicBase64)
        try harness.database.upsertItems([SSHAgentTestItems.listing(keyBlob: other)])
        await #expect(throws: SSHAgentKeyError.keyChanged) { try await harness.sign() }
        #expect(await harness.cache.entryCount == 0)
    }

    @Test("a key whose private key no longer matches the listing throws keyChanged")
    func privateKeyMismatch() async throws {
        let harness = try Harness(
            privateKey: SSHKeyFixtures.p256Private, publicBase64: SSHKeyFixtures.ed25519PublicBase64, offline: false
        )
        await #expect(throws: SSHAgentKeyError.keyChanged) { try await harness.sign() }
        #expect(await harness.cache.entryCount == 0)
    }

    nonisolated enum ListingLoss: String, CaseIterable, Sendable { case missing, trashed, filtered }

    @Test("a missing, trashed or filtered-out listing throws unavailable and evicts a cached key",
          arguments: ListingLoss.allCases)
    func listingLoss(_ loss: ListingLoss) async throws {
        let harness = try Self.ed25519(offline: false)
        _ = try await harness.sign()
        #expect(await harness.cache.entryCount == 1)
        var identity = harness.identity
        var vaultNames: Set<String> = []
        switch loss {
        case .missing:
            identity = SSHAgentTestItems.identity(keyBlob: harness.keyBlob, itemID: "gone")
            let key = try SSHPrivateKey.parse(SSHKeyFixtures.ed25519Private)
            await harness.cache.store(key, for: identity, modifyTime: SSHAgentTestItems.modifyTime,
                                      epoch: harness.epoch.current(), requiresOfflineRelease: false)
        case .trashed:
            try harness.database.upsertItems([SSHAgentTestItems.listing(keyBlob: harness.keyBlob, state: "Trashed")])
        case .filtered:
            vaultNames = ["Home"]
        }
        await #expect(throws: SSHAgentKeyError.unavailable) {
            try await harness.provider(vaultNames: vaultNames).signature(for: identity, data: Self.data, flags: 0)
        }
        #expect(await !harness.cache.hasEntry(itemID: identity.itemID))
    }

    // (g)
    @Test("canSign needs a cached key, a usable copy or Pass CLI, and a listing that passes the filter")
    func canSign() async throws {
        let harness = try Self.ed25519(offline: false, cliAvailable: false)
        #expect(await !harness.provider().canSign(harness.keyBlob))

        harness.cached.setItem(try SSHAgentTestItems.item(privateKey: SSHKeyFixtures.ed25519Private))
        #expect(await harness.provider().canSign(harness.keyBlob))
        #expect(await !harness.provider(vaultNames: ["Home"]).canSign(harness.keyBlob))

        harness.cached.setItem(nil)
        harness.cliAvailable.value = true
        #expect(await harness.provider().canSign(harness.keyBlob))
        _ = try await harness.sign()
        harness.cliAvailable.value = false
        #expect(await harness.provider().canSign(harness.keyBlob))
        #expect(await !harness.provider().canSign(Data([0x01])))
    }

    // (h)
    @Test("two concurrent first signatures for one identity parse once", .timeLimit(.minutes(1)))
    func concurrentFirstSignatures() async throws {
        let gate = OfflineTestGate()
        let joined = SSHJoinSignal()
        let harness = try Harness(
            privateKey: SSHKeyFixtures.ed25519Private, publicBase64: SSHKeyFixtures.ed25519PublicBase64,
            offline: false, liveGate: gate, onJoin: { Task { await joined.record() } }
        )
        let first = Task { try await harness.sign() }
        try await gate.waitUntilEntered()
        let second = Task { try await harness.sign() }
        await joined.waitForJoin()
        await gate.open()
        _ = try await first.value
        _ = try await second.value
        #expect(harness.parses.value == 1)
        #expect(harness.live.calls == 1)
    }
}

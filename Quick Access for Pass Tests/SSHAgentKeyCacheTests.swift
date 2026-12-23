import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("SSH agent key cache")
struct SSHAgentKeyCacheTests {
    private static let data: [UInt8] = Array("session".utf8)
    private static let time = SSHAgentTestItems.modifyTime

    private struct Fixture {
        let cache: SSHAgentKeyCache
        let epoch: RevocationEpoch
        let identity: SSHAgentKeyIdentity
        let key: SSHPrivateKey
    }

    private static func setup() throws -> Fixture {
        let epoch = RevocationEpoch()
        let identity = SSHAgentTestItems.identity(keyBlob: try SSHAgentTestItems.blob(SSHKeyFixtures.ed25519PublicBase64))
        return Fixture(cache: SSHAgentKeyCache(epoch: epoch), epoch: epoch, identity: identity,
                       key: try SSHPrivateKey.parse(SSHKeyFixtures.ed25519Private))
    }

    @Test("a stored key signs on a hit and misses for another modify time, evicting it")
    func hitAndModifyTimeMiss() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        await cache.store(key, for: identity, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: false)
        let signature = try await cache.sign(identity, modifyTime: Self.time, data: Self.data, flags: 0,
                                             epoch: epoch.current(), release: nil)
        #expect(signature?.isEmpty == false)
        #expect(try await cache.sign(identity, modifyTime: Self.time + 1, data: Self.data, flags: 0,
                                     epoch: epoch.current(), release: nil) == nil)
        #expect(await cache.entryCount == 0)
    }

    @Test("a revoke makes the entry miss and evicts it; a store with a stale epoch is rejected")
    func staleEpoch() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        let token = epoch.current()
        await cache.store(key, for: identity, modifyTime: Self.time, epoch: token, requiresOfflineRelease: false)
        epoch.revoke()
        #expect(try await cache.sign(identity, modifyTime: Self.time, data: Self.data, flags: 0,
                                     epoch: epoch.current(), release: nil) == nil)
        #expect(await cache.entryCount == 0)

        await cache.store(key, for: identity, modifyTime: Self.time, epoch: token, requiresOfflineRelease: false)
        #expect(await cache.entryCount == 0)
    }

    @Test("an entry from an offline copy misses without a release and is evicted")
    func offlineEntryNeedsRelease() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        await cache.store(key, for: identity, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: true)
        let item = try SSHAgentTestItems.item(privateKey: "")
        let release = ResolvedSecret(value: item, offlineCapability: nil)
        #expect(try await cache.sign(identity, modifyTime: Self.time, data: Self.data, flags: 0,
                                     epoch: epoch.current(), release: release) != nil)
        #expect(try await cache.sign(identity, modifyTime: Self.time, data: Self.data, flags: 0,
                                     epoch: epoch.current(), release: nil) == nil)
        #expect(await cache.entryCount == 0)
    }

    @Test("another identity for the same item misses and evicts the entry")
    func identityMismatch() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        let token = epoch.current()
        await cache.store(key, for: identity, modifyTime: Self.time, epoch: token, requiresOfflineRelease: false)
        let other = SSHAgentTestItems.identity(keyBlob: Data([0x01]))
        #expect(try await cache.sign(other, modifyTime: Self.time, data: Self.data, flags: 0,
                                     epoch: token, release: nil) == nil)
        #expect(await cache.entryCount == 0)
    }

    @Test("remove and removeAll evict entries")
    func removal() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        let second = SSHAgentKeyIdentity(itemID: "two", vaultID: "vault", shareID: "share", title: "Two",
                                         keyBlob: identity.keyBlob)
        await cache.store(key, for: identity, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: false)
        await cache.store(key, for: second, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: false)
        await cache.remove(itemID: "key")
        #expect(await !cache.hasEntry(itemID: "key"))
        #expect(await cache.hasEntry(itemID: "two"))
        await cache.removeAll()
        #expect(await cache.entryCount == 0)
    }

    private static func listing(
        for identity: SSHAgentKeyIdentity, modifyTime: Date = time, keyBlob: Data? = nil
    ) -> SSHKeyListing {
        SSHKeyListing(itemID: identity.itemID, vaultID: identity.vaultID, shareID: identity.shareID, vaultName: "Work",
                      title: identity.title, modifyTime: modifyTime, publicKey: keyBlob ?? identity.keyBlob,
                      isSupported: true)
    }

    @Test("prune keeps entries still listed unchanged and evicts changed, re-keyed or unlisted ones")
    func pruneEvictsChangedItems() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        let ids = ["same", "newer", "rekeyed", "gone"]
        let identities = ids.map {
            SSHAgentKeyIdentity(itemID: $0, vaultID: "vault", shareID: "share", title: "Deploy key", keyBlob: identity.keyBlob)
        }
        for each in identities {
            await cache.store(key, for: each, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: false)
        }
        await cache.prune(keeping: [
            Self.listing(for: identities[0]),
            Self.listing(for: identities[1], modifyTime: Self.time + 60),
            Self.listing(for: identities[2], keyBlob: Data([0x01]))
        ])
        #expect(await cache.hasEntry(itemID: "same"))
        for itemID in ids.dropFirst() { #expect(await !cache.hasEntry(itemID: itemID)) }
        // The kept entry still signs.
        #expect(try await cache.sign(identities[0], modifyTime: Self.time, data: Self.data, flags: 0,
                                     epoch: epoch.current(), release: nil) != nil)
    }

    @Test("removeOfflineEntries evicts keys from offline copies and keeps keys read from Pass CLI")
    func removeOfflineEntries() async throws {
        let fixture = try Self.setup()
        let (cache, epoch, identity, key) = (fixture.cache, fixture.epoch, fixture.identity, fixture.key)
        let live = SSHAgentKeyIdentity(itemID: "live", vaultID: "vault", shareID: "share", title: "Live",
                                       keyBlob: identity.keyBlob)
        await cache.store(key, for: identity, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: true)
        await cache.store(key, for: live, modifyTime: Self.time, epoch: epoch.current(), requiresOfflineRelease: false)
        await cache.removeOfflineEntries()
        #expect(await !cache.hasEntry(itemID: identity.itemID))
        #expect(await cache.hasKey(for: live, modifyTime: Self.time))
    }

    @Test("a concurrent load for the same identity and epoch joins the first instead of running", .timeLimit(.minutes(1)))
    func inFlightDedupes() async throws {
        let joined = SSHJoinSignal()
        let epoch = RevocationEpoch()
        let cache = SSHAgentKeyCache(epoch: epoch, onJoin: { Task { await joined.record() } })
        let identity = SSHAgentTestItems.identity(keyBlob: Data([0x01]))
        let gate = OfflineTestGate()
        let runs = SSHParseCounter()
        let count: @Sendable () -> Void = { _ = try? runs.parse("", []) }
        let first = Task {
            try await cache.inFlight(identity, epoch: 0) {
                count()
                try await gate.wait()
            }
        }
        try await gate.waitUntilEntered()
        let second = Task { try await cache.inFlight(identity, epoch: 0) { count() } }
        await joined.waitForJoin()
        // Another epoch never joins an older load.
        try await cache.inFlight(identity, epoch: 1) { count() }
        await gate.open()
        try await first.value
        try await second.value
        #expect(runs.value == 2)
    }
}

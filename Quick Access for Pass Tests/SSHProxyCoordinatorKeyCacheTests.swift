import Foundation
import Testing
@testable import Quick_Access_for_Pass

@MainActor
@Suite("SSHProxyCoordinator — in-app agent keys and health")
struct SSHProxyCoordinatorKeyCacheTests {
    private let suiteName: String
    private let defaults: UserDefaults
    private let epoch = RevocationEpoch()
    private let keyCache: SSHAgentKeyCache
    private let healthStore = ProxyHealthStore()

    init() throws {
        let name = "test-ssh-keys-\(UUID().uuidString)"
        suiteName = name
        defaults = try #require(UserDefaults(suiteName: name))
        keyCache = SSHAgentKeyCache(epoch: epoch)
    }

    private func cleanup() {
        UserDefaults().removePersistentDomain(forName: suiteName)
    }

    private func makeCoordinator(
        listenPath: String = SSHProxyCoordinatorTests.unbindableListenPath,
        passCLIStatusStore: PassCLIStatusStore = PassCLIStatusStore(),
        databaseManager: DatabaseManager? = nil
    ) throws -> SSHProxyCoordinator {
        SSHProxyCoordinator(
            cliService: PassCLIService(cliPath: "/bin/false"),
            databaseManager: try databaseManager ?? DatabaseManager(inMemory: true, passphrase: Data("test".utf8)),
            keyCache: keyCache,
            revocationEpoch: epoch,
            listenPath: listenPath,
            onError: { _ in },
            healthStore: healthStore,
            keychainService: FakeBiometricAuthorizer(outcome: .success(())),
            passCLIStatusStore: passCLIStatusStore,
            defaults: defaults
        )
    }

    private func makeAuthController() throws -> SSHAuthWindowController {
        SSHAuthWindowController(
            databaseManager: try DatabaseManager(inMemory: true, passphrase: Data("test".utf8)),
            keychainService: FakeBiometricAuthorizer(outcome: .success(())),
            callbacks: .noop
        )
    }

    /// Caches one synthetic key and returns the epoch it was stored under.
    private func seedCachedKey() async throws -> UInt64 {
        let identity = SSHAgentTestItems.identity(keyBlob: try SSHAgentTestItems.blob(SSHKeyFixtures.ed25519PublicBase64))
        let token = epoch.current()
        await keyCache.store(try SSHPrivateKey.parse(SSHKeyFixtures.ed25519Private), for: identity,
                             modifyTime: SSHAgentTestItems.modifyTime, epoch: token, requiresOfflineRelease: false)
        #expect(await keyCache.entryCount == 1)
        return token
    }

    // MARK: - Key cache revocation

    @Test("stopProxy empties the key cache and advances the epoch")
    func stopProxyWipes() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        let token = try await seedCachedKey()

        await coordinator.stopProxy()

        #expect(await keyCache.entryCount == 0)
        #expect(!epoch.isCurrent(token))
    }

    @Test("teardown empties the key cache and advances the epoch")
    func teardownWipes() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        let token = try await seedCachedKey()

        await coordinator.teardown()

        #expect(await keyCache.entryCount == 0)
        #expect(!epoch.isCurrent(token))
    }

    @Test("a vault filter change empties the key cache and advances the epoch")
    func vaultFilterChangeWipes() async throws {
        defer { cleanup() }
        defaults.set(true, forKey: DefaultsKey.sshProxyEnabled)
        let coordinator = try makeCoordinator()
        coordinator.lastEnabled = true
        let token = try await seedCachedKey()
        defaults.set(#"["Work"]"#, forKey: DefaultsKey.sshVaultFilter)

        await coordinator.reconcile()

        #expect(await keyCache.entryCount == 0)
        #expect(!epoch.isCurrent(token))
    }

    @Test("Pass CLI losing its session empties the key cache and advances the epoch",
          arguments: [PassCLIHealth.notLoggedIn, .localSessionUnreadable])
    func cliLoggedOutWipes(health: PassCLIHealth) async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        coordinator.lastEnabled = true
        let token = try await seedCachedKey()

        await coordinator.handleCLIHealthTransition(to: health)

        #expect(await keyCache.entryCount == 0)
        #expect(!epoch.isCurrent(token))
    }

    @Test("other Pass CLI failures keep cached keys")
    func cliFailureKeepsKeys() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        coordinator.lastEnabled = true
        let token = try await seedCachedKey()

        await coordinator.handleCLIHealthTransition(to: .failed(reason: "timeout"))

        #expect(await keyCache.entryCount == 1)
        #expect(epoch.isCurrent(token))
    }

    @Test("wipeKeyCache empties the key cache asynchronously")
    func wipeKeyCacheEmptiesCache() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        _ = try await seedCachedKey()

        await coordinator.wipeKeyCache().value

        #expect(await keyCache.entryCount == 0)
    }

    // MARK: - Eager eviction

    nonisolated enum SyncChange: String, CaseIterable, Sendable { case unchanged, newerModifyTime, deleted, filteredOut }

    @Test("pruning after a sync evicts a changed, deleted or filtered-out key and keeps an unchanged one",
          arguments: SyncChange.allCases)
    func pruneAfterSync(_ change: SyncChange) async throws {
        defer { cleanup() }
        let keyBlob = try SSHAgentTestItems.blob(SSHKeyFixtures.ed25519PublicBase64)
        let database = try SSHAgentTestItems.database(keyBlob: keyBlob)
        let coordinator = try makeCoordinator(databaseManager: database)
        let token = try await seedCachedKey()
        switch change {
        case .unchanged:
            break
        case .newerModifyTime:
            try database.upsertItems([
                SSHAgentTestItems.listing(keyBlob: keyBlob, modifyTime: SSHAgentTestItems.modifyTime + 60)
            ])
        case .deleted:
            try database.syncItems([])
        case .filteredOut:
            defaults.set(#"["Home"]"#, forKey: DefaultsKey.sshVaultFilter)
        }

        await coordinator.pruneKeyCache()

        #expect(await keyCache.hasEntry(itemID: "key") == (change == .unchanged))
        // Eviction is not a revocation: other keys stay usable.
        #expect(epoch.isCurrent(token))
    }

    @Test("offline copy removal evicts a passphrase-protected offline key; a Pass CLI key stays")
    func removeOfflineKeysKeepsLiveKeys() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        let token = try await seedCachedKey()
        let offline = SSHAgentKeyIdentity(
            itemID: "offline", vaultID: "vault", shareID: "share", title: "Offline key",
            keyBlob: try SSHAgentTestItems.blob(SSHKeyFixtures.encCtrPublicBase64)
        )
        let unlocked = try SSHPrivateKey.parse(SSHKeyFixtures.encCtrPrivate, passphrases: [SSHAgentTestItems.passphrase])
        await keyCache.store(unlocked, for: offline, modifyTime: SSHAgentTestItems.modifyTime, epoch: token,
                             requiresOfflineRelease: true)
        #expect(await keyCache.entryCount == 2)

        await coordinator.removeOfflineKeys()

        #expect(await !keyCache.hasEntry(itemID: "offline"))
        #expect(await keyCache.hasEntry(itemID: "key"))
        #expect(epoch.isCurrent(token))
    }

    // MARK: - Lock observation at release

    @Test("a sign request reads the lock state before the key is used")
    func signRequestObservesLockBeforeSigning() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        let log = OrderedEventLog()
        coordinator.isAppLocked = {
            log.append("isAppLocked")
            return true
        }
        let responder = SSHAgentResponder(keys: FakeSSHAgentKeyProvider(record: log.append))

        let response = await coordinator.respond(to: FakeSSHAgentKeyProvider.signRequest(), with: responder)

        #expect(response.type == .signResponse)
        #expect(log.snapshot == ["isAppLocked", "signature"])
    }

    @Test("an identities request does not need the lock state")
    func identitiesRequestSkipsLockRead() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        let log = OrderedEventLog()
        coordinator.isAppLocked = {
            log.append("isAppLocked")
            return false
        }
        let responder = SSHAgentResponder(keys: FakeSSHAgentKeyProvider(record: log.append))

        let response = await coordinator.respond(
            to: SSHAgentMessage(type: .requestIdentities, payload: Data()), with: responder
        )

        #expect(response.type == .identitiesAnswer)
        #expect(log.snapshot.isEmpty)
    }

    // MARK: - Health

    @Test("empty identities degrade SSH health without consuming auto-heal or restarting")
    func emptyIdentitiesDegradeWithoutRestart() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        coordinator.lastEnabled = true
        healthStore.sshHealth = .ok(detail: "1 key")

        for _ in 0..<3 {
            await coordinator.applySSHProbeResult(.emptyIdentities)
        }

        #expect(healthStore.sshHealth == .degraded(.emptyIdentities))
        #expect(coordinator.autoHeal.consecutiveFailures == 0)
        #expect(coordinator.autoHeal.lastRestartAt == nil)
    }

    @Test("empty identities keep a Pass CLI-derived state")
    func emptyIdentitiesKeepCLIState() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        coordinator.lastEnabled = true
        healthStore.sshHealth = .degraded(.passCLINotLoggedIn)

        await coordinator.applySSHProbeResult(.emptyIdentities)

        #expect(healthStore.sshHealth == .degraded(.passCLINotLoggedIn))
    }

    @Test("a healthy probe keeps a Pass CLI-derived degraded state")
    func healthyProbeKeepsCLIDegradedState() async throws {
        defer { cleanup() }
        let coordinator = try makeCoordinator()
        coordinator.lastEnabled = true
        healthStore.sshHealth = .degraded(.passCLINotLoggedIn)

        await coordinator.applySSHProbeResult(.healthy(identityCount: 2))

        #expect(healthStore.sshHealth == .degraded(.passCLINotLoggedIn))
    }

    @Test("an agent restart while Pass CLI is logged out keeps the degraded state")
    func restartKeepsCLIDegradedState() async throws {
        defer { cleanup() }
        let listenPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let cliStore = PassCLIStatusStore()
        let coordinator = try makeCoordinator(listenPath: listenPath, passCLIStatusStore: cliStore)
        let controller = try makeAuthController()
        coordinator.authWindowController = controller
        defaults.set(true, forKey: DefaultsKey.sshProxyEnabled)
        await coordinator.reconcile()
        #expect(coordinator.proxy != nil)

        cliStore.health = .notLoggedIn
        await coordinator.handleCLIHealthTransition(to: .notLoggedIn)
        defaults.set(#"["Work"]"#, forKey: DefaultsKey.sshVaultFilter)
        await coordinator.reconcile()

        #expect(coordinator.proxy != nil)
        #expect(healthStore.sshHealth == .degraded(.passCLINotLoggedIn))

        await coordinator.teardown()
        controller.cancelAll()
    }

    @Test("an agent started during a deliberate idle sign-out is not degraded")
    func startDuringIdleSignOutIsOk() async throws {
        defer { cleanup() }
        let listenPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let cliStore = PassCLIStatusStore()
        cliStore.health = .notLoggedIn
        cliStore.isSignedOutWhileIdle = true
        let coordinator = try makeCoordinator(listenPath: listenPath, passCLIStatusStore: cliStore)
        let controller = try makeAuthController()
        coordinator.authWindowController = controller

        await coordinator.startProxy()

        #expect(coordinator.proxy != nil)
        #expect(healthStore.sshHealth == .ok())
        await coordinator.teardown()
        controller.cancelAll()
    }

    @Test("the setup snapshot treats a saved vault filter as already applied")
    func setupSeedsSavedVaultFilter() async throws {
        defer { cleanup() }
        defaults.set(#"["Work"]"#, forKey: DefaultsKey.sshVaultFilter)
        let coordinator = try makeCoordinator()
        // `setup()` takes this snapshot; calling it here avoids its notification prompt.
        coordinator.resetReconcileSnapshot()
        let token = epoch.current()

        await coordinator.reconcile()

        #expect(epoch.isCurrent(token))
    }

    @Test("Pass CLI recovery returns a running agent to ok")
    func cliRecoveryRestoresOk() async throws {
        defer { cleanup() }
        let listenPath = NSTemporaryDirectory() + UUID().uuidString + ".sock"
        let coordinator = try makeCoordinator(listenPath: listenPath)
        let controller = try makeAuthController()
        coordinator.authWindowController = controller
        coordinator.lastEnabled = true
        await coordinator.startProxy()
        #expect(coordinator.proxy != nil)

        await coordinator.handleCLIHealthTransition(to: .notLoggedIn)
        #expect(healthStore.sshHealth == .degraded(.passCLINotLoggedIn))

        await coordinator.handleCLIHealthTransition(to: .ok)
        #expect(healthStore.sshHealth == .ok())

        await coordinator.teardown()
        controller.cancelAll()
        #expect(FileManager.default.fileExists(atPath: listenPath) == false)
    }
}

@Suite("ProxyHealthState Pass CLI mapping")
struct ProxyHealthStatePassCLITests {
    @Test(arguments: [
        (PassCLIHealth.ok, ProxyHealthState?.none),
        (.notLoggedIn, .degraded(.passCLINotLoggedIn)),
        (.localSessionUnreadable, .degraded(.passCLINotLoggedIn)),
        (.notInstalled, .degraded(.passCLIFailed("pass-cli not found"))),
        (.failed(reason: "timeout"), .degraded(.passCLIFailed("timeout")))
    ])
    func mapsPassCLIHealth(health: PassCLIHealth, expected: ProxyHealthState?) {
        let state = ProxyHealthState.passCLIUnavailable(health)
        #expect(state == expected)
        #expect(state?.isPassCLIDerived ?? true)
    }

    @Test(arguments: [
        ProxyHealthState.ok(), .disabled, .degraded(.emptyIdentities), .degraded(.probeFailed),
        .unreachable(.cooldown), .unreachable(.probeFailed)
    ])
    func otherStatesAreNotCLIDerived(state: ProxyHealthState) {
        #expect(!state.isPassCLIDerived)
    }
}

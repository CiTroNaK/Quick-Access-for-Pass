import Foundation
import os
import Testing
@testable import Quick_Access_for_Pass

@Suite("Run coordinator in-app resolution")
@MainActor
struct RunProxyCoordinatorResolutionTests {
    @MainActor
    private struct Harness {
        let database: DatabaseManager
        let cached: FakeRunCachedResolver
        let live: FakeRunLiveResolver
        let epoch = RevocationEpoch()
        let statusStore = PassCLIStatusStore()
        let coordinator: RunProxyCoordinator
        let prompts = AsyncStream.makeStream(of: RunAuthRequest.self)
        let controller: RunAuthWindowController
        /// The moment one-time codes are computed for.
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_790_000_000))

        init(
            mappings: [RunProfileEnvMapping], offline: [String: CLIItem] = [:], live: [String: CLIItem] = [:],
            liveGate: OfflineTestGate? = nil, cacheDuration: RememberDuration = .doNotRemember,
            revokeOnLiveCall: Int? = nil
        ) throws {
            database = try RunTestItems.database()
            let profile = try database.saveRunProfile(
                RunProfile(id: nil, name: "Profile", slug: "profile", cacheDuration: cacheDuration.rawValue, createdAt: Date()),
                mappings: []
            )
            let profileId = try #require(profile.id)
            _ = try database.saveRunProfile(profile, mappings: mappings.map {
                RunProfileEnvMapping(
                    id: nil, profileId: profileId, envVariable: $0.envVariable, secretReference: $0.secretReference,
                    state: $0.state, vaultId: $0.vaultId, itemId: $0.itemId, field: $0.field, totpOutput: $0.totpOutput
                )
            })
            cached = FakeRunCachedResolver(items: offline)
            let epoch = epoch
            self.live = FakeRunLiveResolver(items: live, gate: liveGate) { call in
                if call == revokeOnLiveCall { epoch.revoke() }
            }
            coordinator = RunProxyCoordinator(
                cliService: PassCLIService(cliPath: nil), databaseManager: database,
                secretResolver: self.live, cachedResolver: cached, revocationEpoch: epoch,
                onError: { _ in }, healthStore: ProxyHealthStore(), passCLIStatusStore: statusStore,
                keychainService: FakeBiometricAuthorizer(outcome: .success(())),
                now: { [clock] in clock.withLock { $0 } }
            )
            let continuation = prompts.continuation
            controller = RunAuthWindowController(
                databaseManager: database, keychainService: FakeBiometricAuthorizer(outcome: .success(())),
                callbacks: .noop, dialogPresenter: { continuation.yield($0) }
            )
        }

        func authorize(_ command: [String] = ["deploy", "now"]) async -> RunProxyResponse {
            await coordinator.authorizeRunRequest(
                RunProxyRequest(profile: "profile", command: command, pid: ProcessInfo.processInfo.processIdentifier),
                connection: VerifiedConnection(fd: -1, identity: .trustedHelper, pid: ProcessInfo.processInfo.processIdentifier),
                authController: controller
            )
        }

        /// Answers the next prompt with `allowed` after running `beforeAnswer`.
        func answerNextPrompt(_ allowed: Bool, beforeAnswer: @MainActor () -> Void = {}) async throws {
            var iterator = prompts.stream.makeAsyncIterator()
            let prompt = try #require(await iterator.next())
            beforeAnswer()
            prompt.onResult(allowed, .doNotRemember, prompt.scopeOptions.first?.identity)
        }

        /// Authorizes one request, approving its prompt.
        func authorizeApproving(_ command: [String] = ["deploy", "now"], beforeAnswer: @MainActor () -> Void = {}) async throws
            -> RunProxyResponse {
            let request = Task { await authorize(command) }
            try await answerNextPrompt(true, beforeAnswer: beforeAnswer)
            return await request.value
        }
    }

    @Test("an approved request receives offline and literal values")
    func approvedRelease() async throws {
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN"), RunTestItems.literal("MODE", value: "plain")],
            offline: ["item": try RunTestItems.login()]
        )
        let response = try await harness.authorizeApproving()
        #expect(response.decision == .allow)
        #expect(response.env == ["TOKEN": RunTestItems.password, "MODE": "plain"])
        #expect(response.message == nil)
        #expect(harness.live.calls == 0)
    }

    @Test("a preparation failure denies with a message and shows no prompt")
    func failureDeniesWithoutPrompt() async throws {
        let pending = RunProfileEnvMapping(id: nil, profileId: 1, envVariable: "SECOND", secretReference: "pass://v/i/f")
        let harness = try Harness(mappings: [RunTestItems.bound("FIRST"), pending], offline: ["item": try RunTestItems.login()])
        let response = await harness.authorize()
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        let message = try #require(response.message)
        #expect(message == RunProxyCoordinator.clientMessage(for: RunResolutionError(variable: "SECOND", failure: .needsRepicking)))
        #expect(!message.contains("FIRST"))
        harness.prompts.continuation.finish()
        var iterator = harness.prompts.stream.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }

    /// Mimics `AppDelegate`'s lock: an expired inactivity window revokes once when read and
    /// records that epoch; a force lock revokes; Touch ID success observes, then unlocks.
    @MainActor
    private final class FakeAppLock {
        let epoch: RevocationEpoch
        var isForceLocked = false
        var isWindowExpired = false
        private var revokedThisWindow = false
        private(set) var inactivityRevocationEpoch: UInt64?

        init(_ harness: Harness) {
            epoch = harness.epoch
            harness.coordinator.isAppLocked = { [self] in isLocked }
            harness.coordinator.inactivityRevocationEpoch = { [self] in inactivityRevocationEpoch }
        }

        var isLocked: Bool {
            if isForceLocked { return true }
            guard isWindowExpired else { return false }
            if !revokedThisWindow {
                revokedThisWindow = true
                inactivityRevocationEpoch = epoch.revoke()
            }
            return true
        }

        func forceLock() {
            epoch.revoke()
            isForceLocked = true
        }

        /// Like `resetAuthTimestamp()`, which the approval's Touch ID success calls.
        func authSuccess() {
            _ = isLocked
            isWindowExpired = false
            revokedThisWindow = false
            isForceLocked = false
        }
    }

    @Test("an inactivity expiry observed by the approval itself prepares again and releases, without a second prompt",
          arguments: [true, false])
    func inactivityObservedByApproval(offline: Bool) async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN"), RunTestItems.literal("MODE", value: "plain")],
            offline: offline ? ["item": item] : [:], live: ["item": item]
        )
        let lock = FakeAppLock(harness)
        let response = try await harness.authorizeApproving {
            lock.isWindowExpired = true
            lock.authSuccess()
        }
        #expect(response.decision == .allow)
        #expect(response.env == ["TOKEN": RunTestItems.password, "MODE": "plain"])
        #expect(response.message == nil)
        #expect(harness.cached.calls == 2)
        #expect(harness.live.calls == (offline ? 0 : 2))
        harness.prompts.continuation.finish()
        var iterator = harness.prompts.stream.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }

    nonisolated enum PromptRevocation: String, CaseIterable, Sendable {
        case forceLock, systemLockOrLogout, inactivityThenOther, otherThenInactivity
    }

    @Test("any other revocation during the prompt denies, even when the app reads unlocked after Touch ID",
          arguments: PromptRevocation.allCases)
    func otherRevocationDuringPromptDenies(revocation: PromptRevocation) async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()])
        let lock = FakeAppLock(harness)
        let response = try await harness.authorizeApproving {
            switch revocation {
            case .forceLock:
                lock.forceLock()
            case .systemLockOrLogout:
                harness.epoch.revoke()
            case .inactivityThenOther:
                lock.isWindowExpired = true
                _ = lock.isLocked
                harness.epoch.revoke()
            case .otherThenInactivity:
                harness.epoch.revoke()
                lock.isWindowExpired = true
            }
            lock.authSuccess()
        }
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        #expect(harness.live.calls == 1)
    }

    @Test("an auto-lock during the prompt that leaves the app locked denies with no values, preparing nothing again")
    func lockDuringPrompt() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()])
        let lock = FakeAppLock(harness)
        let response = try await harness.authorizeApproving { lock.isWindowExpired = true }
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        #expect(harness.live.calls == 1)
    }

    @Test("a revocation during the second preparation denies with no values")
    func revokedDuringSecondPreparation() async throws {
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()], revokeOnLiveCall: 2
        )
        let lock = FakeAppLock(harness)
        let response = try await harness.authorizeApproving {
            lock.isWindowExpired = true
            lock.authSuccess()
        }
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        #expect(harness.live.calls == 2)
    }

    @Test("a profile changed during the prompt denies with no values")
    func profileChangedDuringPrompt() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()])
        let lock = FakeAppLock(harness)
        let response = try await harness.authorizeApproving {
            let profile = try? harness.database.findRunProfile(slug: "profile")
            if let profile, let id = profile.id {
                _ = try? harness.database.saveRunProfile(profile, mappings: [
                    RunProfileEnvMapping(id: nil, profileId: id, envVariable: "TOKEN", secretReference: "x", state: .literal),
                ])
            }
            lock.isWindowExpired = true
            lock.authSuccess()
        }
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        #expect(harness.live.calls == 1)
    }

    @Test("a cached value whose item was then trashed needs re-picking, drops the cache and releases nothing",
          arguments: ["trashed", "moved"])
    func cachedValueOfInactiveItem(change: String) async throws {
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN"), RunTestItems.bound("OTHER", item: "other")],
            live: ["item": try RunTestItems.login(), "other": try RunTestItems.login(id: "other")],
            cacheDuration: .forever
        )
        #expect(try await harness.authorizeApproving().env?.count == 2)
        #expect(harness.coordinator.resolvedSecrets["profile"] != nil)

        try harness.database.upsertItems([
            change == "trashed"
                ? RunTestItems.metadata(id: "item", state: "Trashed")
                : RunTestItems.metadata(id: "item", vaultId: "elsewhere"),
        ])
        let response = await harness.authorize()
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        #expect(response.message == RunProxyCoordinator.clientMessage(
            for: RunResolutionError(variable: "TOKEN", failure: .needsRepicking)
        ))
        #expect(harness.coordinator.resolvedSecrets["profile"] == nil)
        #expect(harness.live.calls == 2)
    }

    @Test("stopping the proxy dismisses a pending prompt: deny with no values", .timeLimit(.minutes(1)))
    func stopProxyCancelsPendingPrompt() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()])
        harness.coordinator.authWindowController = harness.controller
        let request = Task { await harness.authorize() }
        var iterator = harness.prompts.stream.makeAsyncIterator()
        _ = try #require(await iterator.next())
        await harness.coordinator.stopProxy()
        let response = await request.value
        #expect(response.decision == .deny)
        #expect(response.env == nil)
    }

    @Test("an offline copy removed before release denies with no values")
    func copyRemovedBeforeRelease() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], offline: ["item": try RunTestItems.login()])
        let response = try await harness.authorizeApproving { harness.cached.revokeAll() }
        #expect(response.decision == .deny)
        #expect(response.env == nil)
    }

    @Test("a denied prompt releases nothing")
    func deniedPrompt() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], offline: ["item": try RunTestItems.login()])
        let request = Task { await harness.authorize() }
        try await harness.answerNextPrompt(false)
        let response = await request.value
        #expect(response.decision == .deny)
        #expect(response.env == nil)
    }

    @Test("cached Pass CLI values are reused while the epoch is current and re-read after revocation")
    func cachedLiveValuesFollowEpoch() async throws {
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()], cacheDuration: .forever
        )
        #expect(try await harness.authorizeApproving().env == ["TOKEN": RunTestItems.password])
        // The 10-second session approval answers the next requests without a prompt.
        #expect(await harness.authorize().env == ["TOKEN": RunTestItems.password])
        #expect(harness.live.calls == 1)

        harness.epoch.revoke()
        #expect(await harness.authorize().env == ["TOKEN": RunTestItems.password])
        #expect(harness.live.calls == 2)
    }

    @Test("items without an offline copy are read live during a deliberate idle sign-out, but not after a lost session")
    func liveReadDuringIdleSignOut() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()])
        harness.statusStore.health = .notLoggedIn
        #expect(await harness.authorize().decision == .deny)
        #expect(harness.live.calls == 0)

        harness.statusStore.isSignedOutWhileIdle = true
        #expect(try await harness.authorizeApproving().env == ["TOKEN": RunTestItems.password])
        #expect(harness.live.calls == 1)
    }

    @Test("a cached profile computes a fresh one-time code for every request")
    func oneTimeCodeIsNotCached() async throws {
        let harness = try Harness(
            mappings: [RunTestItems.bound("CODE", field: .standard(.totp), totp: .code), RunTestItems.bound("PASS")],
            live: ["item": try RunTestItems.totpLogin()], cacheDuration: .forever
        )
        let first = harness.clock.withLock { $0 }
        let firstCode = try TOTPGenerator.code(from: RunTestItems.totpURI, at: first)
        #expect(try await harness.authorizeApproving().env == ["CODE": firstCode, "PASS": RunTestItems.password])

        let later = first.addingTimeInterval(90)
        harness.clock.withLock { $0 = later }
        let laterCode = try TOTPGenerator.code(from: RunTestItems.totpURI, at: later)
        #expect(laterCode != firstCode)
        // The 10-second session approval answers without a prompt; the code is computed again.
        #expect(await harness.authorize().env == ["CODE": laterCode, "PASS": RunTestItems.password])
        #expect(harness.live.calls == 2)
        #expect(harness.coordinator.resolvedSecrets["profile"]?.values.keys.sorted() == ["PASS"])
    }

    @Test("offline-sourced values are prepared again for every request")
    func offlineValuesAreNotCached() async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN"), RunTestItems.bound("OTHER", item: "other")],
            offline: ["item": item], live: ["item": item, "other": try RunTestItems.login(id: "other")],
            cacheDuration: .forever
        )
        _ = try await harness.authorizeApproving()
        #expect(await harness.authorize().env?.count == 2)
        #expect(harness.cached.calls == 3)
        #expect(harness.live.calls == 1)

        harness.cached.setItems([:])
        // Without a copy the item is read from Pass CLI.
        #expect(await harness.authorize().env?["TOKEN"] == RunTestItems.password)
        #expect(harness.live.calls == 2)
    }

    @Test("clearing resolved secrets while a preparation is suspended caches nothing")
    func clearDuringPreparation() async throws {
        let gate = OfflineTestGate()
        let harness = try Harness(
            mappings: [RunTestItems.bound("TOKEN")], live: ["item": try RunTestItems.login()], liveGate: gate,
            cacheDuration: .forever
        )
        let request = Task { await harness.authorize() }
        try await gate.waitUntilEntered()
        harness.coordinator.clearResolvedSecrets()
        await gate.open()
        let response = await request.value
        #expect(response.decision == .deny)
        #expect(response.env == nil)
        #expect(harness.coordinator.resolvedSecrets.isEmpty)
    }

    @Test("a cached denial prepares nothing")
    func cachedDenialPreparesNothing() async throws {
        let harness = try Harness(mappings: [RunTestItems.bound("TOKEN")], offline: ["item": try RunTestItems.login()])
        let first = Task { await harness.authorize() }
        try await harness.answerNextPrompt(false)
        _ = await first.value
        let calls = harness.cached.calls
        #expect(await harness.authorize().decision == .deny)
        #expect(harness.cached.calls == calls)
    }
}

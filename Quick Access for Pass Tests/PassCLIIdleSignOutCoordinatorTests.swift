import Foundation
import Testing
@testable import Quick_Access_for_Pass

@MainActor
private final class IdleInnerHandler: PassCLIHealthTransitionHandling {
    var transitions: [PassCLIHealth] = []
    func handleCLIHealthTransition(to health: PassCLIHealth) { transitions.append(health) }
}

/// Mutable world the coordinator observes, with recorded effects.
@MainActor
private final class IdleWorld {
    var enabled = true
    var hasToken: Result<Bool, Error> = .success(true)
    var health: PassCLIHealth = .ok
    var isPATSession = true
    var syncing = false
    var logoutError: Error?
    var logoutCount = 0
    var refreshCount = 0
    var reportCount = 0
    var waitCount = 0
    var healthAfterLogin: PassCLIHealth = .ok
    var stateChanges: [Bool] = []
    /// Lets a test run code while the demand login is in flight.
    var duringLogin: (@MainActor () -> Void)?
    /// Lets a test run code while logout is in flight.
    var duringLogout: (@MainActor () -> Void)?
    /// Suspends logout until the test opens it.
    var logoutGate: OfflineTestGate?

    func dependencies(sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in })
        -> PassCLIIdleSignOutCoordinator.Dependencies {
        PassCLIIdleSignOutCoordinator.Dependencies(
            isEnabled: { self.enabled },
            hasSavedToken: { try self.hasToken.get() },
            currentHealth: { self.health },
            isPersonalAccessTokenSession: { self.isPATSession },
            isSyncInProgress: { self.syncing },
            logout: {
                self.logoutCount += 1
                self.duringLogout?()
                try await self.logoutGate?.wait()
                if let error = self.logoutError { throw error }
                self.health = .notLoggedIn
            },
            refreshHealth: { self.refreshCount += 1 },
            reportAuthenticationRequired: { self.reportCount += 1 },
            waitForAutomaticLogin: {
                self.waitCount += 1
                self.duringLogin?()
                self.health = self.healthAfterLogin
            },
            sleep: sleep
        )
    }
}

private struct FakeError: Error {}

@MainActor
private func makeCoordinator(
    _ world: IdleWorld,
    inner: IdleInnerHandler = IdleInnerHandler(),
    gate: PassCLISessionMutationGate = PassCLISessionMutationGate(),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
) -> PassCLIIdleSignOutCoordinator {
    PassCLIIdleSignOutCoordinator(
        gate: gate,
        inner: inner,
        dependencies: world.dependencies(sleep: sleep),
        onStateChange: { world.stateChanges.append($0) }
    )
}

@MainActor
struct PassCLIIdleSignOutCoordinatorTests {
    // MARK: Sign-out conditions

    @Test func signsOutSavedTokenSessionWhenIdle() async {
        let world = IdleWorld()
        let gate = PassCLISessionMutationGate()
        let coordinator = makeCoordinator(world, gate: gate)

        let didSignOut = await coordinator.signOutIfIdle()

        #expect(didSignOut)
        #expect(world.logoutCount == 1)
        #expect(world.refreshCount == 1)
        #expect(coordinator.isSignedOutWhileIdle)
        #expect(world.stateChanges == [true])
        #expect(gate.isBusy == false)
    }

    @Test func doesNothingWhenSettingIsOff() async {
        let world = IdleWorld()
        world.enabled = false
        let coordinator = makeCoordinator(world)

        #expect(await coordinator.signOutIfIdle() == false)
        #expect(world.logoutCount == 0)
    }

    @Test func neverSignsOutBrowserSession() async {
        let world = IdleWorld()
        world.isPATSession = false
        let coordinator = makeCoordinator(world)

        #expect(await coordinator.signOutIfIdle() == false)
        #expect(world.logoutCount == 0)
    }

    @Test func waitsForRunningSync() async {
        let world = IdleWorld()
        world.syncing = true
        let coordinator = makeCoordinator(world)

        #expect(await coordinator.signOutIfIdle() == false)
        #expect(world.logoutCount == 0)
    }

    @Test func requiresConfirmedSavedToken() async {
        let world = IdleWorld()
        world.hasToken = .success(false)
        let coordinator = makeCoordinator(world)
        #expect(await coordinator.signOutIfIdle() == false)

        world.hasToken = .failure(FakeError())
        #expect(await coordinator.signOutIfIdle() == false)
        #expect(world.logoutCount == 0)
    }

    @Test func onlySignsOutHealthySession() async {
        let world = IdleWorld()
        world.health = .notLoggedIn
        let coordinator = makeCoordinator(world)

        #expect(await coordinator.signOutIfIdle() == false)
        #expect(world.logoutCount == 0)
    }

    @Test func skipsWhenGateIsBusy() async {
        let world = IdleWorld()
        let gate = PassCLISessionMutationGate()
        let other = gate.tryAcquire(.browserLogin)
        let coordinator = makeCoordinator(world, gate: gate)

        #expect(await coordinator.signOutIfIdle() == false)
        #expect(world.logoutCount == 0)
        #expect(other.map(gate.owns) == true)
    }

    @Test func failedLogoutLeavesOrdinaryState() async {
        let world = IdleWorld()
        world.logoutError = FakeError()
        let gate = PassCLISessionMutationGate()
        let coordinator = makeCoordinator(world, gate: gate)

        #expect(await coordinator.signOutIfIdle() == false)
        #expect(coordinator.isSignedOutWhileIdle == false)
        #expect(world.stateChanges == [true, false])
        #expect(gate.isBusy == false)
    }

    @Test func holdsLogoutLeaseWhileLoggingOut() async {
        let world = IdleWorld()
        let gate = PassCLISessionMutationGate()
        var competingLease: PassCLISessionMutationGate.Lease?
        world.duringLogout = { competingLease = gate.tryAcquire(.savedTokenLogin) }
        let coordinator = makeCoordinator(world, gate: gate)

        #expect(await coordinator.signOutIfIdle())
        #expect(competingLease == nil)
    }

    // MARK: Health filter

    @Test func swallowsLoggedOutOnlyAfterDeliberateSignOut() async {
        let world = IdleWorld()
        let inner = IdleInnerHandler()
        let coordinator = makeCoordinator(world, inner: inner)

        coordinator.handleCLIHealthTransition(to: .notLoggedIn)
        #expect(inner.transitions == [.notLoggedIn])

        world.health = .ok
        #expect(await coordinator.signOutIfIdle())
        coordinator.handleCLIHealthTransition(to: .notLoggedIn)
        coordinator.handleCLIHealthTransition(to: .notLoggedIn)
        #expect(inner.transitions == [.notLoggedIn])
    }

    @Test func otherHealthEndsDeliberateState() async {
        for health in [PassCLIHealth.ok, .localSessionUnreadable, .notInstalled, .failed(reason: "x")] {
            let world = IdleWorld()
            let inner = IdleInnerHandler()
            let coordinator = makeCoordinator(world, inner: inner)
            #expect(await coordinator.signOutIfIdle())

            coordinator.handleCLIHealthTransition(to: health)

            #expect(coordinator.isSignedOutWhileIdle == false)
            #expect(inner.transitions == [health])
        }
    }

    // MARK: Demand

    @Test func demandSignsBackInThroughOrdinaryRecovery() async {
        let world = IdleWorld()
        let coordinator = makeCoordinator(world)
        #expect(await coordinator.signOutIfIdle())

        let usable = await coordinator.resumeForDemand()

        #expect(usable)
        #expect(world.reportCount == 1)
        #expect(world.waitCount == 1)
        #expect(coordinator.isSignedOutWhileIdle == false)
    }

    @Test func demandReportsFailureWhenLoginDoesNotRestoreHealth() async {
        let world = IdleWorld()
        world.healthAfterLogin = .notLoggedIn
        let coordinator = makeCoordinator(world)
        #expect(await coordinator.signOutIfIdle())

        #expect(await coordinator.resumeForDemand() == false)
        #expect(coordinator.isSignedOutWhileIdle == false)
        #expect(world.stateChanges == [true, false])
        // One refresh after the sign-out, one that lets the proxies learn of the lost session.
        #expect(world.refreshCount == 2)
    }

    @Test func signOutStaysExpectedUntilDemandSettles() async {
        let world = IdleWorld()
        var changesDuringLogin: [Bool] = []
        world.duringLogin = { changesDuringLogin = world.stateChanges }
        let coordinator = makeCoordinator(world)
        #expect(await coordinator.signOutIfIdle())

        #expect(await coordinator.resumeForDemand())

        #expect(changesDuringLogin == [true])
        #expect(world.stateChanges == [true, false])
    }

    @Test func demandDuringSignOutWaitsForItAndSignsBackIn() async {
        let world = IdleWorld()
        let logoutGate = OfflineTestGate()
        world.logoutGate = logoutGate
        let gate = PassCLISessionMutationGate()
        var wasBusyDuringLogin: Bool?
        world.duringLogin = { wasBusyDuringLogin = gate.isBusy }
        let coordinator = makeCoordinator(world, gate: gate)

        let signOut = Task { await coordinator.signOutIfIdle() }
        await waitUntil { world.logoutCount == 1 }
        let demand = Task { await coordinator.resumeForDemand() }
        for _ in 0..<10 { await Task.yield() }
        #expect(world.reportCount == 0)
        await logoutGate.open()

        #expect(await signOut.value)
        #expect(await demand.value)
        #expect(world.reportCount == 1)
        #expect(wasBusyDuringLogin == false)
    }

    @Test func demandDuringFailedSignOutRetriesWithoutLogin() async {
        let world = IdleWorld()
        let logoutGate = OfflineTestGate()
        world.logoutGate = logoutGate
        world.logoutError = FakeError()
        let coordinator = makeCoordinator(world)

        let signOut = Task { await coordinator.signOutIfIdle() }
        await waitUntil { world.logoutCount == 1 }
        let demand = Task { await coordinator.resumeForDemand() }
        for _ in 0..<10 { await Task.yield() }
        await logoutGate.open()

        #expect(await signOut.value == false)
        #expect(await demand.value)
        #expect(world.reportCount == 0)
    }

    @Test func demandWithoutDeliberateSignOutDoesNothing() async {
        let world = IdleWorld()
        let coordinator = makeCoordinator(world)

        #expect(await coordinator.resumeForDemand() == false)
        #expect(world.reportCount == 0)
    }

    @Test func syncSignsBackInOnlyAfterDeliberateSignOut() async {
        let world = IdleWorld()
        let coordinator = makeCoordinator(world)
        #expect(await coordinator.resumeForSync() == false)
        #expect(world.reportCount == 0)

        #expect(await coordinator.signOutIfIdle())
        #expect(await coordinator.resumeForSync())
        #expect(world.reportCount == 1)
        #expect(coordinator.isSignedOutWhileIdle == false)
    }

    // MARK: Scheduling and settings

    @Test func activitySchedulesSignOutAfterIdleDelay() async {
        let world = IdleWorld()
        let slept = SleepRecorder()
        let coordinator = makeCoordinator(world, sleep: { duration in await slept.record(duration) })

        coordinator.noteActivity()
        #expect(coordinator.debugHasPendingSignOut)
        await waitUntil { world.logoutCount == 1 }

        #expect(await slept.durations == [PassCLIIdleSignOutCoordinator.defaultIdleDelay])
        #expect(coordinator.isSignedOutWhileIdle)
    }

    @Test func activityDoesNothingWhenDisabled() {
        let world = IdleWorld()
        world.enabled = false
        let coordinator = makeCoordinator(world)

        coordinator.noteActivity()

        #expect(coordinator.debugHasPendingSignOut == false)
    }

    @Test func turningSettingOffRestoresOrdinaryRecovery() async {
        let world = IdleWorld()
        let coordinator = makeCoordinator(world)
        #expect(await coordinator.signOutIfIdle())

        world.enabled = false
        coordinator.settingDidChange()
        await waitUntil { world.waitCount == 1 }

        #expect(coordinator.isSignedOutWhileIdle == false)
        #expect(world.reportCount == 1)
        #expect(world.health == .ok)
    }

    @Test func terminationSignsOutEvenDuringSync() async {
        let world = IdleWorld()
        world.syncing = true
        let coordinator = makeCoordinator(world, sleep: { _ in try await Task.sleep(for: .seconds(60)) })

        await coordinator.signOutForTermination()

        #expect(world.logoutCount == 1)
    }

    // MARK: Live reads

    @Test func liveReadRetriesOnceAfterDemandSignIn() async throws {
        let base = FlakyLive(failuresBeforeSuccess: 1)
        let demand = DemandRecorder(result: true)
        let live = IdleSignOutAwareLiveSecrets(
            base: base,
            resumeForDemand: { await demand.resume() },
            noteActivity: { await demand.activity() }
        )

        let totp = try await live.getTotp(itemId: "i", shareId: "s")

        #expect(totp == "123456")
        #expect(await base.calls == 2)
        #expect(await demand.resumeCount == 1)
        #expect(await demand.activityCount == 1)
    }

    @Test func liveReadRethrowsWhenNotSignedOutOnPurpose() async {
        let base = FlakyLive(failuresBeforeSuccess: 1)
        let demand = DemandRecorder(result: false)
        let live = IdleSignOutAwareLiveSecrets(
            base: base,
            resumeForDemand: { await demand.resume() },
            noteActivity: { await demand.activity() }
        )

        await #expect(throws: CLIError.self) {
            _ = try await live.getTotp(itemId: "i", shareId: "s")
        }
        #expect(await base.calls == 1)
    }
}

private actor SleepRecorder {
    var durations: [Duration] = []
    func record(_ duration: Duration) { durations.append(duration) }
}

private actor DemandRecorder {
    let result: Bool
    var resumeCount = 0
    var activityCount = 0
    init(result: Bool) { self.result = result }
    func resume() -> Bool { resumeCount += 1; return result }
    func activity() { activityCount += 1 }
}

private actor FlakyLive: OfflineSecretResolvingLive {
    var failuresBeforeSuccess: Int
    var calls = 0
    init(failuresBeforeSuccess: Int) { self.failuresBeforeSuccess = failuresBeforeSuccess }

    private func attempt() throws {
        calls += 1
        if failuresBeforeSuccess > 0 {
            failuresBeforeSuccess -= 1
            throw CLIError.notLoggedIn
        }
    }

    func viewItem(itemId: String, shareId: String) async throws -> CLIItem {
        try attempt()
        throw FakeError()
    }
    func getTotp(itemId: String, shareId: String) async throws -> String {
        try attempt()
        return "123456"
    }
    func viewItem(itemId: String, shareId: String, timeout: TimeInterval) async throws -> CLIItem {
        try await viewItem(itemId: itemId, shareId: shareId)
    }
    func getTotp(itemId: String, shareId: String, timeout: TimeInterval) async throws -> String {
        try await getTotp(itemId: itemId, shareId: shareId)
    }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<200 where !condition() {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(5))
    }
}

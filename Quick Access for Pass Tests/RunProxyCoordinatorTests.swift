import Testing
import Foundation
@testable import Quick_Access_for_Pass

@MainActor
@Suite("RunProxyCoordinator — thin")
struct RunProxyCoordinatorTests {

    private let suiteName: String
    private let defaults: UserDefaults

    init() throws {
        let name = "test-run-\(UUID().uuidString)"
        self.suiteName = name
        self.defaults = try #require(UserDefaults(suiteName: name))
    }

    private func cleanup() {
        UserDefaults().removePersistentDomain(forName: suiteName)
    }

    private func makeCoordinator() throws -> (RunProxyCoordinator, ErrorBox) {
        let db = try DatabaseManager(inMemory: true, passphrase: Data("test".utf8))
        let errors = ErrorBox()
        let coordinator = RunProxyCoordinator(
            cliService: PassCLIService(cliPath: "/bin/false"),
            databaseManager: db,
            revocationEpoch: RevocationEpoch(),
            onError: { [errors] message in errors.messages.append(message) },
            healthStore: ProxyHealthStore(),
            passCLIStatusStore: PassCLIStatusStore(),
            keychainService: FakeBiometricAuthorizer(outcome: .success(())),
            defaults: defaults
        )
        return (coordinator, errors)
    }

    @Test("coordinator constructs without error")
    func initDoesNotCrash() throws {
        defer { cleanup() }
        let (_, errors) = try makeCoordinator()
        #expect(errors.messages.isEmpty)
    }

    @Test("reconcile with runProxyEnabled=false is a no-op on fresh state")
    func reconcileDisabledIsNoop() async throws {
        defer { cleanup() }
        defaults.set(false, forKey: DefaultsKey.runProxyEnabled)
        let (coordinator, errors) = try makeCoordinator()
        await coordinator.reconcile()
        #expect(errors.messages.isEmpty)
    }

    @Test("teardown on fresh coordinator is idempotent")
    func teardownOnFreshCoordinatorDoesNotCrash() async throws {
        defer { cleanup() }
        let (coordinator, errors) = try makeCoordinator()
        await coordinator.teardown()
        await coordinator.teardown()
        #expect(errors.messages.isEmpty)
    }

    @Test("handleWake restarts proxy when proxy is nil but toggle is enabled")
    func handleWakeRestartsWhenNilProxy() async throws {
        defer { cleanup() }
        defaults.set(true, forKey: DefaultsKey.runProxyEnabled)
        let (coordinator, _) = try makeCoordinator()

        // Simulate: toggle was enabled, proxy started, then proxy died.
        coordinator.lastEnabled = true

        // Seed autoHeal with stale failure state to verify reset.
        _ = coordinator.autoHeal.recordFailure(now: Date())

        await coordinator.handleWake()

        // startProxy() will fail (cliPath is /bin/false) but auto-heal
        // should be reset.
        #expect(coordinator.autoHeal.consecutiveFailures == 0)
        #expect(coordinator.autoHeal.lastRestartAt == nil)
    }

    @Test("handleWake does nothing when proxy is nil and toggle is disabled")
    func handleWakeNoopWhenDisabled() async throws {
        defer { cleanup() }
        let (coordinator, errors) = try makeCoordinator()

        // lastEnabled is false (default), proxy is nil — should return silently.
        await coordinator.handleWake()
        #expect(errors.messages.isEmpty)
    }

    // MARK: - CLI health propagation

    private func makeHealthCoordinator(
        enabled: Bool = true
    ) throws -> (RunProxyCoordinator, ProxyHealthStore, RevocationEpoch) {
        let db = try DatabaseManager(inMemory: true, passphrase: Data("test".utf8))
        let healthStore = ProxyHealthStore()
        let epoch = RevocationEpoch()
        let coordinator = RunProxyCoordinator(
            cliService: PassCLIService(cliPath: "/fake/pass-cli"),
            databaseManager: db,
            revocationEpoch: epoch,
            onError: { _ in },
            healthStore: healthStore,
            passCLIStatusStore: PassCLIStatusStore(),
            keychainService: FakeBiometricAuthorizer(outcome: .success(())),
            defaults: defaults
        )
        coordinator.lastEnabled = enabled
        return (coordinator, healthStore, epoch)
    }

    @Test("an unavailable Pass CLI degrades Run, which still serves offline copies", arguments: [
        (PassCLIHealth.notLoggedIn, ProxyHealthState.degraded(.passCLINotLoggedIn)),
        (PassCLIHealth.localSessionUnreadable, ProxyHealthState.degraded(.passCLINotLoggedIn)),
        (PassCLIHealth.notInstalled, ProxyHealthState.degraded(.passCLIFailed("pass-cli not found"))),
        (PassCLIHealth.failed(reason: "disk full"), ProxyHealthState.degraded(.passCLIFailed("disk full"))),
    ])
    func cliUnavailableDegrades(health: PassCLIHealth, expected: ProxyHealthState) throws {
        defer { cleanup() }
        let (coordinator, healthStore, _) = try makeHealthCoordinator()
        healthStore.runHealth = .ok()

        coordinator.handleCLIHealthTransition(to: health)

        #expect(healthStore.runHealth == expected)
    }

    @Test("a disabled Run proxy keeps its health on CLI transitions")
    func disabledIgnoresCLIHealth() throws {
        defer { cleanup() }
        let (coordinator, healthStore, _) = try makeHealthCoordinator(enabled: false)
        healthStore.runHealth = .disabled

        coordinator.handleCLIHealthTransition(to: .notLoggedIn)

        #expect(healthStore.runHealth == .disabled)
    }

    @Test("a lost Pass CLI session revokes cached Run values", arguments: [
        PassCLIHealth.notLoggedIn, .localSessionUnreadable,
    ])
    func loggedOutRevokes(health: PassCLIHealth) throws {
        defer { cleanup() }
        let (coordinator, _, epoch) = try makeHealthCoordinator(enabled: false)
        let token = epoch.current()

        coordinator.handleCLIHealthTransition(to: health)

        #expect(!epoch.isCurrent(token))
    }

    @Test("CLI ok clears CLI-derived states", arguments: [
        ProxyHealthState.degraded(.passCLINotLoggedIn), .degraded(.passCLIFailed("x")),
        .unreachable(.passCLINotLoggedIn), .unreachable(.passCLIFailed("x")),
    ])
    func cliOkClearsCLICausedState(current: ProxyHealthState) throws {
        defer { cleanup() }
        let (coordinator, healthStore, _) = try makeHealthCoordinator()
        healthStore.runHealth = current

        coordinator.handleCLIHealthTransition(to: .ok)

        #expect(healthStore.runHealth == .ok())
    }

    @Test("CLI ok does not override probe-based failure")
    func cliOkPreservesProbeFailure() throws {
        defer { cleanup() }
        let (coordinator, healthStore, _) = try makeHealthCoordinator()
        healthStore.runHealth = .unreachable(.cooldown)

        coordinator.handleCLIHealthTransition(to: .ok)

        #expect(healthStore.runHealth == .unreachable(.cooldown),
                "CLI ok should not override probe-based failure")
    }

    @Test("a healthy probe keeps the CLI-derived degraded state")
    func healthyProbeKeepsDegraded() async throws {
        defer { cleanup() }
        let (coordinator, healthStore, _) = try makeHealthCoordinator()
        coordinator.handleCLIHealthTransition(to: .notLoggedIn)

        await coordinator.applyRunProbeResult(.healthy)

        #expect(healthStore.runHealth == .degraded(.passCLINotLoggedIn))
    }

    @Test("a started proxy keeps the CLI-derived state, otherwise reports ok", arguments: [
        (PassCLIHealth.ok, ProxyHealthState.ok()),
        (PassCLIHealth.notLoggedIn, ProxyHealthState.degraded(.passCLINotLoggedIn)),
        (PassCLIHealth.failed(reason: "x"), ProxyHealthState.degraded(.passCLIFailed("x"))),
    ])
    func healthAfterStart(cli: PassCLIHealth, expected: ProxyHealthState) {
        #expect(RunProxyCoordinator.healthAfterStart(cliHealth: cli) == expected)
    }
}

@Suite("RunProxyCoordinator.nextRunHealth")
struct RunProxyCoordinatorNextHealthTests {
    @Test("healthy probe preserves unreachable(.passCLINotLoggedIn)")
    func preservesPassCLINotLoggedIn() {
        let current = ProxyHealthState.unreachable(.passCLINotLoggedIn)
        #expect(RunProxyCoordinator.nextRunHealth(onHealthyProbeGiven: current) == current)
    }

    @Test("healthy probe preserves unreachable(.passCLIFailed)")
    func preservesPassCLIFailed() {
        let current = ProxyHealthState.unreachable(.passCLIFailed("Command is not logout there is no session"))
        #expect(RunProxyCoordinator.nextRunHealth(onHealthyProbeGiven: current) == current)
    }

    @Test("healthy probe preserves CLI-derived degraded states", arguments: [
        ProxyHealthState.degraded(.passCLINotLoggedIn), .degraded(.passCLIFailed("x")),
    ])
    func preservesDegradedCLIStates(current: ProxyHealthState) {
        #expect(RunProxyCoordinator.nextRunHealth(onHealthyProbeGiven: current) == current)
    }

    @Test(arguments: [
        ProxyHealthState.ok(),
        ProxyHealthState.disabled,
        ProxyHealthState.degraded(.probeFailed),
        ProxyHealthState.degraded(.clientLoopFailure),
        ProxyHealthState.degraded(.emptyIdentities),
        ProxyHealthState.unreachable(.cooldown),
        ProxyHealthState.unreachable(.probeFailed),
        ProxyHealthState.unreachable(.clientLoopFailure),
        ProxyHealthState.unreachable(.emptyIdentities),
    ])
    func clearsRecoverableState(current: ProxyHealthState) {
        #expect(RunProxyCoordinator.nextRunHealth(onHealthyProbeGiven: current) == .ok(),
                "probe success should flip \(current) to .ok()")
    }
}

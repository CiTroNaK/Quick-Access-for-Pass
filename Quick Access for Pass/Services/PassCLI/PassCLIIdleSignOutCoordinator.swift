import Foundation
import os

/// Optional "Signed in only while in use" policy for saved-token sessions.
///
/// A logged-in `pass-cli` session can be used by any process running as the same
/// user. With this setting on, Quick Access logs the CLI out after a short idle
/// period and signs back in with the saved personal access token only when work
/// actually needs the CLI (a sync, or a live secret read without a usable offline
/// copy). It sits in front of the saved-token auto-login handler so that health
/// ticks do not immediately undo a deliberate sign-out.
///
/// Boundaries:
/// - Only a saved-token session is ever signed out; a browser session cannot be
///   restored without the user, so it is left alone.
/// - The SSH Agent and Run proxy keep working: they use offline copies first, and a
///   live item read signs back in like any other demand. Both see the sign-out as
///   expected (`PassCLIStatusStore.effectiveHealth`), not as a lost session.
/// - Uses plain `pass-cli logout`. It does not purge offline data, does not touch
///   the saved token, and does not revoke transient secret access (which would
///   clear a value the user just copied).
/// - Ownership goes through the shared `PassCLISessionMutationGate`; a busy gate
///   skips this round instead of queuing.
@MainActor
final class PassCLIIdleSignOutCoordinator: PassCLIHealthTransitionHandling {
    nonisolated static let defaultIdleDelay: Duration = .seconds(30)
    nonisolated static let terminationLogoutBudget: Duration = .seconds(5)

    /// Environment probes and effects, injected for tests.
    struct Dependencies {
        var isEnabled: @MainActor () -> Bool
        var hasSavedToken: @MainActor () async throws -> Bool
        var currentHealth: @MainActor () -> PassCLIHealth
        var isPersonalAccessTokenSession: @MainActor () -> Bool
        var isSyncInProgress: @MainActor () -> Bool
        /// Plain CLI logout. Must not purge offline data or saved credentials.
        var logout: @MainActor () async throws -> Void
        var refreshHealth: @MainActor () async -> Void
        /// Re-publishes the logged-out state so saved-token recovery starts.
        var reportAuthenticationRequired: @MainActor () async -> Void
        var waitForAutomaticLogin: @MainActor () async -> Void
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    private let gate: PassCLISessionMutationGate
    private let inner: any PassCLIHealthTransitionHandling
    private let dependencies: Dependencies
    private let idleDelay: Duration
    private let onStateChange: @MainActor (Bool) -> Void

    /// True only after this coordinator logged the CLI out on purpose and until
    /// demand, a healthy session, or a different failure ends that state.
    private(set) var isSignedOutWhileIdle = false {
        didSet { publishExpectedSignOut() }
    }

    /// True while a demand sign-in is running. The sign-out stays expected until it settles, so
    /// SSH and Run do not treat the seconds before the login completes as a lost session.
    private var isResuming = false {
        didSet { publishExpectedSignOut() }
    }

    private var publishedExpectedSignOut = false
    private var signOutTask: Task<Void, Never>?
    private var signOutAttempt: Task<Bool, Never>?
    private var resumeTask: Task<Bool, Never>?

    init(
        gate: PassCLISessionMutationGate,
        inner: any PassCLIHealthTransitionHandling,
        dependencies: Dependencies,
        idleDelay: Duration = PassCLIIdleSignOutCoordinator.defaultIdleDelay,
        onStateChange: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.gate = gate
        self.inner = inner
        self.dependencies = dependencies
        self.idleDelay = idleDelay
        self.onStateChange = onStateChange
    }

    // MARK: - Health filter

    func handleCLIHealthTransition(to health: PassCLIHealth) {
        switch health {
        case .notLoggedIn where isSignedOutWhileIdle:
            // Expected: this coordinator signed out on purpose. No auto-login, no prompts.
            return
        case .notLoggedIn:
            break
        case .ok, .localSessionUnreadable, .notInstalled, .failed:
            // Someone signed in (or something else is wrong): ordinary handling resumes.
            isSignedOutWhileIdle = false
        }
        inner.handleCLIHealthTransition(to: health)
    }

    // MARK: - Activity and demand

    /// Restarts the idle countdown. Call after a successful sync or live CLI read.
    func noteActivity() {
        signOutTask?.cancel()
        signOutTask = nil
        guard dependencies.isEnabled(), !isSignedOutWhileIdle else { return }
        let delay = idleDelay
        let sleep = dependencies.sleep
        signOutTask = Task { @MainActor [weak self] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.signOutTask = nil
            _ = await self.signOutIfIdle()
        }
    }

    /// Signs back in because a sync found the CLI logged out. Returns false when the sign-out was
    /// not deliberate; the caller then reports the auth failure through the normal path.
    func resumeForSync() async -> Bool {
        _ = await signOutAttempt?.value
        guard isSignedOutWhileIdle || resumeTask != nil else { return false }
        _ = await resumeForDemand()
        return true
    }

    /// Signs back in with the saved token when the CLI was signed out on purpose.
    /// Returns true only when the CLI is healthy afterwards. Concurrent callers share one attempt.
    func resumeForDemand() async -> Bool {
        // A sign-out in progress holds the session lease, so a login has to wait for it.
        let interruptedSignOut = signOutAttempt
        _ = await interruptedSignOut?.value
        if let resumeTask { return await resumeTask.value }
        guard isSignedOutWhileIdle else {
            // The sign-out failed, or another caller already signed back in: worth one retry.
            return interruptedSignOut != nil && dependencies.currentHealth() == .ok
        }
        isResuming = true
        isSignedOutWhileIdle = false
        let task = Task { @MainActor in
            await dependencies.reportAuthenticationRequired()
            await dependencies.waitForAutomaticLogin()
            let isUsable = dependencies.currentHealth() == .ok
            isResuming = false
            resumeTask = nil
            // Still signed out: no longer expected, so SSH and Run now learn of a lost session.
            if !isUsable { await dependencies.refreshHealth() }
            return isUsable
        }
        resumeTask = task
        return await task.value
    }

    // MARK: - Sign-out

    /// Logs the CLI out when every condition holds. Returns whether it did. Concurrent callers
    /// share one attempt.
    @discardableResult
    func signOutIfIdle(ignoringSync: Bool = false) async -> Bool {
        let attempt = signOutAttempt ?? Task { @MainActor in
            defer { signOutAttempt = nil }
            return await performSignOut(ignoringSync: ignoringSync)
        }
        signOutAttempt = attempt
        return await withTaskCancellationHandler {
            await attempt.value
        } onCancel: {
            attempt.cancel()
        }
    }

    private func performSignOut(ignoringSync: Bool) async -> Bool {
        guard !isSignedOutWhileIdle, !isResuming else { return false }
        guard isEligibleNow(ignoringSync: ignoringSync) else { return false }
        // Only sign out when the saved token can sign back in. Unavailable is not present.
        guard (try? await dependencies.hasSavedToken()) == true else { return false }
        guard !Task.isCancelled, isEligibleNow(ignoringSync: ignoringSync) else { return false }
        guard let lease = gate.tryAcquire(.logout) else { return false }
        defer { gate.release(lease) }

        // Set first so the logged-out health transition caused by this logout is expected.
        isSignedOutWhileIdle = true
        do {
            try await dependencies.logout()
        } catch {
            isSignedOutWhileIdle = false
            AppLogger.coordinator.notice("idle sign-out skipped: logout failed")
            return false
        }
        guard gate.owns(lease) else { return true }
        await dependencies.refreshHealth()
        AppLogger.coordinator.info("Pass CLI signed out until needed")
        return true
    }

    /// Best-effort sign-out when the app quits, bounded so termination cannot hang.
    func signOutForTermination() async {
        signOutTask?.cancel()
        signOutTask = nil
        let budget = Self.terminationLogoutBudget
        let sleep = dependencies.sleep
        let work = Task { @MainActor [weak self] in
            _ = await self?.signOutIfIdle(ignoringSync: true)
        }
        // Cancellation stops the CLI child process; termination never waits past the budget.
        let deadline = Task {
            try? await sleep(budget)
            work.cancel()
        }
        await work.value
        deadline.cancel()
    }

    /// Stops pending work and clears the deliberate state, e.g. when the setting is turned off.
    func settingDidChange() {
        if dependencies.isEnabled() {
            noteActivity()
        } else {
            signOutTask?.cancel()
            signOutTask = nil
            if isSignedOutWhileIdle || signOutAttempt != nil {
                // Let ordinary saved-token recovery restore the session.
                Task { _ = await self.resumeForDemand() }
            }
        }
    }

    private func isEligibleNow(ignoringSync: Bool) -> Bool {
        dependencies.isEnabled()
            && dependencies.currentHealth() == .ok
            && dependencies.isPersonalAccessTokenSession()
            && (ignoringSync || !dependencies.isSyncInProgress())
    }

    private func publishExpectedSignOut() {
        let isExpected = isSignedOutWhileIdle || isResuming
        guard isExpected != publishedExpectedSignOut else { return }
        publishedExpectedSignOut = isExpected
        onStateChange(isExpected)
    }

    #if DEBUG
    var debugHasPendingSignOut: Bool { signOutTask != nil }
    #endif
}

/// Live CLI reads that sign back in once when the CLI was signed out on purpose.
nonisolated struct IdleSignOutAwareLiveSecrets: OfflineSecretResolvingLive {
    let base: any OfflineSecretResolvingLive
    /// Returns true when the CLI is usable again after a deliberate idle sign-out.
    let resumeForDemand: @Sendable () async -> Bool
    let noteActivity: @Sendable () async -> Void

    func viewItem(itemId: String, shareId: String) async throws -> CLIItem {
        try await withResume { try await base.viewItem(itemId: itemId, shareId: shareId) }
    }

    func getTotp(itemId: String, shareId: String) async throws -> String {
        try await withResume { try await base.getTotp(itemId: itemId, shareId: shareId) }
    }

    func viewItem(itemId: String, shareId: String, timeout: TimeInterval) async throws -> CLIItem {
        try await withResume { try await base.viewItem(itemId: itemId, shareId: shareId, timeout: timeout) }
    }

    func getTotp(itemId: String, shareId: String, timeout: TimeInterval) async throws -> String {
        try await withResume { try await base.getTotp(itemId: itemId, shareId: shareId, timeout: timeout) }
    }

    func viewItem(itemId: String, shareId: String, deadline: CLIExecutionDeadline) async throws -> CLIItem {
        try await withResume { try await base.viewItem(itemId: itemId, shareId: shareId, deadline: deadline) }
    }

    func getTotp(itemId: String, shareId: String, deadline: CLIExecutionDeadline) async throws -> String {
        try await withResume { try await base.getTotp(itemId: itemId, shareId: shareId, deadline: deadline) }
    }

    private func withResume<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        do {
            let value = try await operation()
            await noteActivity()
            return value
        } catch let error as CLIError where error.isAuthError {
            try Task.checkCancellation()
            guard await resumeForDemand() else { throw error }
            try Task.checkCancellation()
            let value = try await operation()
            await noteActivity()
            return value
        }
    }
}

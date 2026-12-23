import AppKit
import Darwin
import os

/// Callback invoked by proxy coordinators to surface user-facing
/// error messages to the presentation layer. Injected at coordinator
/// construction so coordinators never hold a reference to the
/// ViewModel directly. The callback is `@MainActor` because it
/// mutates MainActor-isolated state (`QuickAccessViewModel.errorMessage`).
/// `@MainActor`-isolated closures are implicitly `Sendable`, so no
/// explicit `@Sendable` annotation is needed.
typealias ProxyErrorHandler = @MainActor (String) -> Void

@MainActor
final class SSHProxyCoordinator {
    private let cliService: PassCLIService
    private let databaseManager: DatabaseManager
    /// Reads SSH key items for signing: an authorized usable Offline Mode copy first, else Pass CLI.
    private let secretResolver: any SecretItemResolving
    /// Reads only authorized usable Offline Mode copies; never contacts Pass CLI.
    private let cachedResolver: any CachedSecretItemResolving
    /// Memory-only private keys of the built-in agent.
    let keyCache: SSHAgentKeyCache
    /// The app-wide revocation epoch; bumping it makes every cached key unusable at once.
    let revocationEpoch: RevocationEpoch
    /// The agent socket clients reach through `SSH_AUTH_SOCK`.
    let listenPath: String
    private let onError: ProxyErrorHandler
    let healthStore: ProxyHealthStore
    private let keychainService: any BiometricAuthorizing
    let passCLIStatusStore: PassCLIStatusStore
    private let terminalHostStore: TerminalHostStore?
    private let paneDetailsProvider: any HerdrPaneDetailsProviding
    private let coreDetailsProvider: any HerdrCoreTerminalDetailsProviding
    private let coreSettings: HerdrCoreSettings?
    private let authCallbacks: AuthDialogHelper.Callbacks
    private weak var notificationRouter: UserNotificationRouter?
    let defaults: UserDefaults
    var isAppLocked: @MainActor @Sendable () -> Bool = { false }
    var showLockedPanel: (@MainActor @Sendable () async -> Bool)?
    var setPendingLockContext: @MainActor @Sendable (PendingLockContext) -> UUID = { _ in UUID() }
    var clearPendingLockContext: @MainActor @Sendable (UUID) -> Void = { _ in }

    private(set) var proxy: SSHAgentProxy?
    var authWindowController: SSHAuthWindowController?
    private var batchModeNotifier: SSHBatchModeNotifier?
    var lastEnabled = false
    private var lastVaultFilter: Set<String> = []

    var autoHeal = AutoHealStateMachine()
    var guardState = ProxyGuardState()

    init(
        cliService: PassCLIService,
        databaseManager: DatabaseManager,
        secretResolver: (any SecretItemResolving)? = nil,
        cachedResolver: (any CachedSecretItemResolving)? = nil,
        keyCache: SSHAgentKeyCache? = nil,
        revocationEpoch: RevocationEpoch,
        listenPath: String? = nil,
        onError: @escaping ProxyErrorHandler,
        healthStore: ProxyHealthStore,
        keychainService: any BiometricAuthorizing,
        passCLIStatusStore: PassCLIStatusStore,
        defaults: UserDefaults = .standard,
        terminalHostStore: TerminalHostStore? = nil,
        paneDetailsProvider: any HerdrPaneDetailsProviding = LiveHerdrPaneDetailsProvider(),
        coreDetailsProvider: (any HerdrCoreTerminalDetailsProviding)? = nil,
        coreSettings: HerdrCoreSettings? = nil,
        authCallbacks: AuthDialogHelper.Callbacks = .noop,
        notificationRouter: UserNotificationRouter? = nil
    ) {
        self.cliService = cliService
        self.databaseManager = databaseManager
        self.secretResolver = secretResolver ?? LiveSecretItemResolver(cliService: cliService)
        self.cachedResolver = cachedResolver ?? NoCachedSecretItemResolver()
        self.keyCache = keyCache ?? SSHAgentKeyCache(epoch: revocationEpoch)
        self.revocationEpoch = revocationEpoch
        self.listenPath = listenPath ?? NSString(string: SSHAgentConstants.defaultProxySocketPath).expandingTildeInPath
        self.onError = onError
        self.healthStore = healthStore
        self.keychainService = keychainService
        self.passCLIStatusStore = passCLIStatusStore
        self.defaults = defaults
        self.terminalHostStore = terminalHostStore
        self.paneDetailsProvider = paneDetailsProvider
        self.coreDetailsProvider = coreDetailsProvider ?? UnavailableHerdrCoreDetailsProvider()
        self.coreSettings = coreSettings
        self.authCallbacks = authCallbacks
        self.notificationRouter = notificationRouter
    }

    // MARK: - Public

    func setup() {
        // Cleanup expired decisions on launch
        try? databaseManager.cleanupExpiredDecisions()

        authWindowController = SSHAuthWindowController(
            databaseManager: databaseManager, keychainService: keychainService, callbacks: authCallbacks,
            headerFactory: { [terminalHostStore, paneDetailsProvider, coreDetailsProvider, coreSettings] clientInfo in
                guard let terminalHostStore else { return nil }
                return RequesterHeaderModel(clientInfo: clientInfo, snapshot: clientInfo.requesterSnapshot,
                                            store: terminalHostStore, detailsProvider: paneDetailsProvider,
                                            coreDetailsProvider: coreDetailsProvider, coreSettings: coreSettings)
            }
        )

        let notifier = SSHBatchModeNotifier(databaseManager: databaseManager, notificationRouter: notificationRouter)
        notifier.requestAuthorizationIfNeeded()
        authWindowController?.batchModeNotifier = notifier
        batchModeNotifier = notifier

        resetReconcileSnapshot()

        // Start if already enabled
        Task {
            await reconcile()
        }
    }

    /// Snapshot so the first `reconcile` starts an enabled agent, while a saved vault filter counts
    /// as already applied and does not revoke cached keys at launch.
    func resetReconcileSnapshot() {
        lastEnabled = false
        lastVaultFilter = Set(currentVaultFilter())
    }

    func reconcile() async {
        let enabled = defaults.bool(forKey: DefaultsKey.sshProxyEnabled)
        let vaultFilterJSON = defaults.string(forKey: DefaultsKey.sshVaultFilter) ?? "[]"
        let vaultFilter = Set((try? JSONDecoder().decode([String].self, from: Data(vaultFilterJSON.utf8))) ?? [])

        let enabledChanged = enabled != lastEnabled
        let vaultFilterChanged = vaultFilter != lastVaultFilter

        guard enabledChanged || vaultFilterChanged else { return }

        lastEnabled = enabled
        lastVaultFilter = vaultFilter

        // Keys cached under the old filter may now be out of scope.
        if vaultFilterChanged { await revokeCachedKeys() }

        if enabled {
            // The agent captures the vault filter when it starts.
            if vaultFilterChanged && proxy != nil {
                await stopProxy()
            }
            await startProxy()
        } else {
            await stopProxy()
            autoHeal = AutoHealStateMachine()
        }
    }

    func teardown() async {
        authWindowController?.cancelAll()
        if let proxy {
            await proxy.stop()
            self.proxy = nil
        }
        await revokeCachedKeys()
        SSHKeyNameCache.shared.clear()
        autoHeal = AutoHealStateMachine()
    }

    /// Synchronous shutdown for applicationWillTerminate. Cancels MainActor-bound
    /// resources and unlinks the listen socket. Does not stop the actor proxy —
    /// Task.detached from an application-will-terminate delegate does not reliably
    /// run before exit(). The OS closes file descriptors on process termination.
    func shutdown() {
        authWindowController?.cancelAll()
        unlink(listenPath)
        proxy = nil
        wipeKeyCache()
        SSHKeyNameCache.shared.clear()
    }

    /// Schedules removing every cached key. Callers revoke the epoch first, which already makes
    /// the keys unusable; this only releases them.
    @discardableResult
    func wipeKeyCache() -> Task<Void, Never> {
        Task { [keyCache] in await keyCache.removeAll() }
    }

    /// Makes every cached key unusable at once, then removes them.
    func revokeCachedKeys() async {
        revocationEpoch.revoke()
        await keyCache.removeAll()
    }

    /// Evicts cached keys whose item a sync changed or deleted, or that the vault filter excludes.
    /// A failed read keeps every key: the epoch and per-use checks still apply.
    func pruneKeyCache() async {
        let listings: [SSHKeyListing]
        do {
            listings = try databaseManager.sshKeyListings(vaultNames: Set(currentVaultFilter()))
        } catch {
            AppLogger.sshProxy.error("ssh key cache prune skipped: listing read failed")
            return
        }
        await keyCache.prune(keeping: listings)
    }

    /// Evicts every key read from an Offline Mode copy, after a copy was removed or purged.
    func removeOfflineKeys() async {
        await keyCache.removeOfflineEntries()
    }

    /// Answers one agent request. Auto-lock is observed lazily, so a sign request reads the lock
    /// state first: an expired inactivity window then revokes keys cached before the lock. This
    /// does not deny the request by itself; authorization already decided that.
    /// Only the lock read hops to the main actor; the response itself runs on the caller's executor.
    nonisolated func respond(to message: SSHAgentMessage, with responder: SSHAgentResponder) async -> SSHAgentMessage {
        if message.type == .signRequest { await observeLockState() }
        return await responder.respond(to: message)
    }

    private func observeLockState() {
        _ = isAppLocked()
    }

    // MARK: - Private

    /// Starts the built-in agent on the Quick Access socket. It lists SSH key items from synced
    /// metadata and signs with keys read per request, so it needs neither Pass CLI's daemon nor
    /// connectivity when an authorized Offline Mode copy of the key exists.
    func startProxy() async {
        guard proxy == nil else { return }
        guard let authWindowController else { return }

        let passCLIStatusStore = passCLIStatusStore
        let keys = LiveSSHAgentKeyProvider(
            databaseManager: databaseManager,
            resolver: secretResolver,
            cachedResolver: cachedResolver,
            cache: keyCache,
            epoch: revocationEpoch,
            vaultNames: Set(currentVaultFilter()),
            // Read live at each use, so a recovered Pass CLI is used again at once.
            isPassCLIAvailable: { @MainActor in passCLIStatusStore.effectiveHealth == .ok }
        )
        let responder = SSHAgentResponder(keys: keys)
        let authController = authWindowController
        let newProxy = SSHAgentProxy(
            listenPath: listenPath,
            responder: { [weak self] message in
                guard let self else { return SSHAgentMessage(type: .failure, payload: Data()) }
                return await self.respond(to: message, with: responder)
            },
            authorizationHandler: { [weak self] keyBlob, connection in
                guard let self else { return .deny }
                return await self.authorizeProxyRequest(
                    keyBlob: keyBlob,
                    connection: connection,
                    authController: authController,
                    keys: keys
                )
            }
        )
        proxy = newProxy

        do {
            try await newProxy.start()
        } catch {
            onError(String(localized: "Failed to start SSH agent: \(error.localizedDescription)"))
            proxy = nil
            return
        }

        // A restart while Pass CLI is unavailable keeps the CLI-derived state; only the CLI sanity
        // check clears it.
        updateSSHHealth(ProxyHealthState.passCLIUnavailable(passCLIStatusStore.effectiveHealth) ?? .ok())
    }

    func stopProxy() async {
        if let proxy {
            await proxy.stop()
            self.proxy = nil
        }
        await revokeCachedKeys()
        updateSSHHealth(.disabled)
    }

    /// Restarts the SSH proxy if it is enabled but not currently running.
    ///
    /// Used by the CLI-login recovery path to heal a proxy whose earlier
    /// start failed (for example because the socket could not be bound). Safe to call
    /// concurrently with another restart attempt — the `ProxyGuardState`
    /// check returns `false` immediately if a restart is already in flight.
    ///
    /// - Returns: `true` if a restart was attempted (success or failure),
    ///   `false` if skipped (SSH disabled, proxy already running, or a
    ///   concurrent restart is in flight).
    @discardableResult
    func recoverProxyIfNeeded() async -> Bool {
        guard lastEnabled else { return false }
        guard proxy == nil else { return false }
        guard guardState.beginRestart() else {
            AppLogger.coordinator.debug("ssh recoverProxyIfNeeded: restart already in flight")
            return false
        }
        defer { guardState.endRestart() }
        AppLogger.coordinator.notice("ssh recoverProxyIfNeeded: proxy nil, restarting")
        autoHeal = AutoHealStateMachine()
        await startProxy()
        return true
    }

}

/// Offline Mode is unavailable: no cached copy is ever usable.
nonisolated struct NoCachedSecretItemResolver: CachedSecretItemResolving {
    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? { nil }
    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool { false }
}

import Foundation
import os

@MainActor
private struct AppPassCLIHealthRefresher: PassCLIHealthRefreshing {
    weak var appDelegate: AppDelegate?

    func refreshPassCLIHealth() async -> PassCLIHealth {
        await appDelegate?.healthCoordinator?.refreshPassCLI()
            ?? .failed(reason: "Health refresh unavailable")
    }
}

extension AppDelegate {
    func setupCoordinators() {
        notificationRouter = UserNotificationRouter()

        // Before the launch sync starts, so references to already-synced items bind right away.
        migrateRunMappings()
        syncCoordinator = SyncCoordinator(
            cliService: cliService!,
            databaseManager: databaseManager!,
            viewModel: viewModel!,
            identitySynchronizer: AutoFillIdentitySynchronizer(
                adapter: ASCredentialIdentityStoreAdapter()
            ),
            offlineModeService: offlineModeService,
            maintenance: offlineStorageMaintenance,
            onResetInitiated: { [weak self] in self?.revokeTransientSecretAccess() },
            onSyncIssueChanged: { [weak self] presentation in
                self?.syncIssueDidChange(presentation)
            },
            onAuthenticationRequired: { [weak self] health in
                // A sync that finds the CLI signed out on purpose is demand: sign back in.
                if health == .notLoggedIn, await self?.passCLIIdleSignOutCoordinator?.resumeForSync() == true { return }
                await self?.healthCoordinator?.reportAuthenticationFailure(health: health)
            },
            onSyncSucceeded: { [weak self] in
                self?.migrateRunMappings()
                // Drops keys whose item the sync changed or deleted, before their next use.
                await self?.sshCoordinator?.pruneKeyCache()
                self?.passCLIIdleSignOutCoordinator?.noteActivity()
            }
        )
        syncCoordinator?.start()

        if let cliService {
            setupPassCLIAuthenticationCoordinators(cliService: cliService)
        }

        let authCallbacks = AuthDialogHelper.Callbacks(
            onAuthSuccess: { [weak self] in self?.resetAuthTimestamp() },
            onBiometryLockout: { [weak self] in self?.forceLock() }
        )

        sshCoordinator = makeSSHCoordinator(authCallbacks: authCallbacks)
        wireLockClosures(on: sshCoordinator)
        stopLegacySSHDaemonOnce(cliPath: cliService?.cliPath)

        runCoordinator = makeRunCoordinator(authCallbacks: authCallbacks)
        wireLockClosures(on: runCoordinator)

        setupAutoFillBroker()

        if let cliService, let runCoordinator, let sshCoordinator {
            healthCoordinator = HealthCheckCoordinator(
                cliStore: passCLIStatusStore,
                cliService: cliService,
                cliChecker: LivePassCLIHealthChecker(),
                runChecker: LiveRunProbeChecker(),
                sshChecker: LiveSSHProbeChecker(),
                runCoordinator: runCoordinator,
                sshCoordinator: sshCoordinator,
                passCLITransitionHandler: passCLIIdleSignOutCoordinator
                    ?? passCLIPATAutoLoginCoordinator ?? passCLILoginNotifier
            )
        }
    }

    func setupPassCLIAuthenticationCoordinators(
        cliService: PassCLIService,
        notificationPoster: any PassCLILoginNotificationPosting = LivePassCLILoginNotificationPoster(),
        requestsAuthorization: Bool = true
    ) {
        let loginCoordinator = PassCLILoginCoordinator(
            sessionMutationGate: passCLISessionMutationGate,
            cliService: cliService,
            currentHealth: { [weak self] in self?.passCLIStatusStore.health ?? .notInstalled },
            healthRefresher: AppPassCLIHealthRefresher(appDelegate: self),
            syncTrigger: { [weak self] in self?.syncCoordinator?.refreshNow() },
            resultHandler: { [weak self] result in self?.handlePassCLIBrowserLoginResult(result) },
            revokeTransientSecretAccess: { [weak self] in self?.revokeTransientSecretAccess() }
        )
        passCLILoginCoordinator = loginCoordinator

        let loginNotifier = PassCLILoginNotifier(
            notificationRouter: notificationRouter,
            poster: notificationPoster,
            startLogin: { [weak self] in self?.requestPassCLILogin() },
            showLoginRequired: { [weak self] in
                self?.showLoginRequiredSyncIssue()
            },
            clearLoginRequired: { [weak self] in
                self?.clearLoginRequiredSyncIssue()
            },
            showPATLoginFailure: { [weak self] message in
                self?.showPATLoginFailureSyncIssue(userFacingMessage: message)
            }
        )
        if requestsAuthorization {
            loginNotifier.requestAuthorizationIfNeeded()
        }
        passCLILoginNotifier = loginNotifier
        passCLIRecommendedVersionNotifier = PassCLIRecommendedVersionNotifier()

        setupPassCLIPATCoordinators(
            cliService: cliService,
            loginNotifier: loginNotifier
        )
    }

    private func setupPassCLIPATCoordinators(
        cliService: PassCLIService,
        loginNotifier: PassCLILoginNotifier
    ) {
        let patCredentialStore = KeychainPassCLIPATCredentialStore()
        passCLIPATCredentialStore = patCredentialStore

        let patLoginService = PassCLIPATLoginService(
            sessionMutationGate: passCLISessionMutationGate,
            credentialStore: patCredentialStore,
            cliService: cliService,
            healthRefresher: AppPassCLIHealthRefresher(appDelegate: self),
            syncTrigger: { [weak self] in self?.syncCoordinator?.refreshNow() },
            revokeTransientSecretAccess: { [weak self] in self?.revokeTransientSecretAccess() }
        )
        passCLIPATLoginService = patLoginService

        passCLIPATSettingsModel = PassCLIPATSettingsModel(
            sessionMutationGate: passCLISessionMutationGate,
            credentialStore: patCredentialStore,
            loginWithSavedToken: { [weak patLoginService] lease in
                await patLoginService?.loginWithSavedToken(lease: lease)
                    ?? .failed(String(localized: "Personal access token login is unavailable."))
            },
            invalidPATHandler: { [weak self] message in
                self?.showInvalidPATSyncIssue(userFacingMessage: message)
            },
            isCurrentSessionPersonalAccessToken: { [weak self] in
                self?.passCLIStatusStore.identity?.isPersonalAccessTokenSession == true
            },
            logoutFromPassCLI: { [weak self] lease in
                guard let self else { return }
                try await self.logoutFromPassCLI(
                    cliService: cliService,
                    offlineModeService: self.offlineModeService,
                    lease: lease
                )
            }
        )

        passCLIPATAutoLoginCoordinator = PassCLIPATAutoLoginCoordinator(
            credentialStore: patCredentialStore,
            sessionMutationGate: passCLISessionMutationGate,
            currentHealth: { [weak self] in self?.passCLIStatusStore.health ?? .notInstalled },
            loginWithSavedToken: { [weak patLoginService] lease in
                await patLoginService?.loginWithSavedToken(lease: lease)
                    ?? .failed(String(localized: "Personal access token login is unavailable."))
            },
            fallbackHandler: loginNotifier,
            patFailureHandler: { [weak loginNotifier] message in
                loginNotifier?.handlePATLoginFailure(message)
            },
            invalidPATHandler: { [weak self] message in
                self?.showInvalidPATSyncIssue(userFacingMessage: message)
            },
            autoLoginStartedHandler: { [weak self] in
                self?.showPATAutoLoginSyncProgress()
            }
        )

        if let autoLogin = passCLIPATAutoLoginCoordinator {
            passCLIIdleSignOutCoordinator = makeIdleSignOutCoordinator(
                cliService: cliService,
                credentialStore: patCredentialStore,
                autoLogin: autoLogin
            )
        }
    }

    /// Optional "Signed in only while in use": plain CLI logout between uses, saved-token sign-in on demand.
    /// Never purges offline data and never revokes transient secret access.
    private func makeIdleSignOutCoordinator(
        cliService: PassCLIService,
        credentialStore: any PassCLIPATCredentialStoring,
        autoLogin: PassCLIPATAutoLoginCoordinator
    ) -> PassCLIIdleSignOutCoordinator {
        let defaults = UserDefaults.standard
        let dependencies = PassCLIIdleSignOutCoordinator.Dependencies(
            isEnabled: { defaults.bool(forKey: DefaultsKey.passCLIIdleSignOutEnabled) },
            hasSavedToken: { try await credentialStore.hasToken() },
            currentHealth: { [weak self] in self?.passCLIStatusStore.health ?? .notInstalled },
            isPersonalAccessTokenSession: { [weak self] in
                self?.passCLIStatusStore.identity?.isPersonalAccessTokenSession == true
            },
            isSyncInProgress: { [weak self] in self?.viewModel?.isLoading ?? false },
            logout: { try await cliService.logout() },
            refreshHealth: { [weak self] in _ = await self?.healthCoordinator?.refreshPassCLI() },
            reportAuthenticationRequired: { [weak self] in
                await self?.healthCoordinator?.reportAuthenticationFailure(health: .notLoggedIn)
            },
            waitForAutomaticLogin: { [weak autoLogin] in await autoLogin?.waitForCurrentAttempt() }
        )
        return PassCLIIdleSignOutCoordinator(
            gate: passCLISessionMutationGate,
            inner: autoLogin,
            dependencies: dependencies,
            onStateChange: { [weak self] signedOut in
                self?.passCLIStatusStore.isSignedOutWhileIdle = signedOut
            }
        )
    }

    /// Revokes transient presentation before the logout process can suspend.
    func logoutFromPassCLI(
        cliService: PassCLIService,
        offlineModeService: OfflineModeService?,
        lease callerLease: PassCLISessionMutationGate.Lease? = nil
    ) async throws {
        guard let lease = callerLease ?? passCLISessionMutationGate.tryAcquire(.logout),
              lease.operation == .logout, passCLISessionMutationGate.owns(lease) else {
            throw PassCLISessionMutationGate.AdmissionError.busy
        }
        defer { if callerLease == nil { passCLISessionMutationGate.release(lease) } }
        try Task.checkCancellation()
        revokeTransientSecretAccess()
        try await Self.logoutFromPassCLI(cliService: cliService, offlineModeService: offlineModeService)
    }

    /// Purges host-only offline data only after Pass CLI confirms logout.
    static func logoutFromPassCLI(
        cliService: PassCLIService,
        offlineModeService: OfflineModeService?
    ) async throws {
        try await cliService.logout()
        try await offlineModeService?.removeAllOfflineData()
    }

    func setupWakeObserver() {
        wakeObserver = WakeObserver { [weak self] in
            await self?.healthCoordinator?.handleSystemWake()
        }
        wakeObserver?.start()
    }

    func setupSystemLockObserver() {
        systemLockObserver = SystemLockObserver { [weak self] in
            self?.handleSystemLockEvent()
        }
        systemLockObserver?.start()
    }

    /// Binds typed `pass://` Run mappings to synced items. Logs counts only, never references.
    func migrateRunMappings() {
        guard let databaseManager else { return }
        do {
            let counts = try RunMappingMigrator(databaseManager: databaseManager).migratePending()
            guard counts.bound + counts.needsRepick > 0 else { return }
            AppLogger.runProxy.notice(
                """
                run mappings migrated: \(counts.bound, privacy: .public) bound, \
                \(counts.needsRepick, privacy: .public) need re-picking, \(counts.pending, privacy: .public) pending
                """
            )
        } catch {
            AppLogger.runProxy.error("run mapping migration failed: \(error.localizedDescription, privacy: .private(mask: .hash))")
        }
    }

    func runLaunchTimeSanityCheck() {
        Task { [weak self] in
            await self?.healthCoordinator?.start()
            self?.passCLIRecommendedVersionNotifier?.postStartupWarningIfNeeded(
                self?.passCLIStatusStore.recommendedVersionWarning
            )
        }
    }

    func makeSSHCoordinator(authCallbacks: AuthDialogHelper.Callbacks) -> SSHProxyCoordinator {
        let coordinator = SSHProxyCoordinator(
            cliService: cliService!,
            databaseManager: databaseManager!,
            secretResolver: offlineSecretResolver,
            cachedResolver: offlineSecretResolver,
            revocationEpoch: revocationEpoch,
            onError: { [weak self] message in self?.viewModel?.errorMessage = message },
            healthStore: healthStore,
            keychainService: keychainService!,
            passCLIStatusStore: passCLIStatusStore,
            terminalHostStore: terminalHostStore,
            paneDetailsProvider: herdrPaneDetailsProvider,
            coreDetailsProvider: herdrCoreTerminalDetailsProvider,
            coreSettings: herdrCoreSettings,
            authCallbacks: authCallbacks,
            notificationRouter: notificationRouter
        )
        coordinator.setup()
        return coordinator
    }

    /// Stops the `pass-cli ssh-agent` daemon earlier versions started, once, through Pass CLI.
    func stopLegacySSHDaemonOnce(cliPath: String?) {
        guard let cliPath else { return }
        Task {
            await LegacySSHDaemonCleanup.runOnce(defaults: .standard) {
                _ = try? await LiveCLIRunner().run(
                    executablePath: cliPath, arguments: ["ssh-agent", "daemon", "stop"], timeout: 30
                )
            }
        }
    }

    func setupAutoFillBroker() {
        guard let databaseManager,
              let keychainService,
              let offlineSecretResolver,
              let databaseURL = autoFillDatabaseURL,
              let socketPath = autoFillSocketPath else {
            return
        }

        let registry = autoFillRequestRegistry
        let coordinator = AutoFillBrokerCoordinator(
            descriptorStore: AutoFillDescriptorStore(
                databaseURL: databaseURL,
                keychainService: keychainService
            ),
            associationStore: AutoFillAppAssociationStore(databaseManager: databaseManager),
            secretResolver: OfflineAutoFillSecretResolver(resolver: offlineSecretResolver),
            secretReleaseGuard: secretReleaseGuard,
            isAppLocked: { [weak self] in self?.isLocked ?? false },
            showLockedPanel: { [weak self] remainingSeconds in
                await self?.showPanelAndWaitForUnlock(timeoutSeconds: remainingSeconds) ?? false
            },
            accessibility: LiveAutoFillAccessibilityAdapter(
                recoverFocus: { [weak self] in self?.requestUnlockAccessibilityFocus() }
            )
        )
        let broker = AutoFillBroker(
            listenPath: socketPath,
            registry: registry,
            launchGate: autoFillLaunchGate,
            requestHandler: { request, transition, appAssociationIntent in
                try await coordinator.resolveDelivery(
                    request: request,
                    appAssociationIntent: appAssociationIntent,
                    transition: transition
                )
            },
            candidateHandler: { query in
                try await coordinator.listCandidates(query: query)
            }
        )

        autoFillBrokerCoordinator = coordinator
        autoFillBroker = broker
        let gate = autoFillLaunchGate
        autoFillBrokerStartTask = Task { [weak self] in
            do {
                while gate.beginBrokerStart() == false {
                    for registration in gate.drainStartupRegistrations() {
                        try? await registry.registerWake(
                            handle: registration.handle,
                            deadline: registration.deadline
                        )
                    }
                }
                try await broker.start()
                gate.markListenerReady()
            } catch is CancellationError {
                return
            } catch {
                self?.viewModel?.errorMessage = String(localized: "Failed to start AutoFill broker.")
            }
        }
    }

    func makeRunCoordinator(authCallbacks: AuthDialogHelper.Callbacks) -> RunProxyCoordinator {
        let coordinator = RunProxyCoordinator(
            cliService: cliService!,
            databaseManager: databaseManager!,
            secretResolver: offlineSecretResolver,
            cachedResolver: offlineSecretResolver,
            revocationEpoch: revocationEpoch,
            onError: { [weak self] message in self?.viewModel?.errorMessage = message },
            healthStore: healthStore,
            passCLIStatusStore: passCLIStatusStore,
            keychainService: keychainService!,
            terminalHostStore: terminalHostStore,
            paneDetailsProvider: herdrPaneDetailsProvider,
            coreDetailsProvider: herdrCoreTerminalDetailsProvider,
            coreSettings: herdrCoreSettings,
            authCallbacks: authCallbacks
        )
        coordinator.setup()
        return coordinator
    }

    /// Wires the four lock-lifecycle closures onto an SSH coordinator.
    /// `?? UUID()` is unreachable in practice: AppDelegate lives for the
    /// whole process. It satisfies the non-optional return type when the
    /// compiler cannot prove liveness through `[weak self]`.
    func wireLockClosures(on coordinator: SSHProxyCoordinator?) {
        coordinator?.isAppLocked = { [weak self] in self?.isLocked ?? false }
        coordinator?.showLockedPanel = { [weak self] in
            await self?.showPanelAndWaitForUnlock() ?? false
        }
        coordinator?.setPendingLockContext = { [weak self] context in
            self?.setPendingLockContext(context) ?? UUID()
        }
        coordinator?.clearPendingLockContext = { [weak self] token in
            self?.clearPendingLockContext(token: token)
        }
    }

    func wireLockClosures(on coordinator: RunProxyCoordinator?) {
        coordinator?.isAppLocked = { [weak self] in self?.isLocked ?? false }
        coordinator?.inactivityRevocationEpoch = { [weak self] in self?.inactivityRevocationEpoch }
        coordinator?.showLockedPanel = { [weak self] in
            await self?.showPanelAndWaitForUnlock() ?? false
        }
        coordinator?.setPendingLockContext = { [weak self] context in
            self?.setPendingLockContext(context) ?? UUID()
        }
        coordinator?.clearPendingLockContext = { [weak self] token in
            self?.clearPendingLockContext(token: token)
        }
    }
}

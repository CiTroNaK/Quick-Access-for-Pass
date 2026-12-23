import AppKit
import Foundation

@MainActor
extension RunProxyCoordinator {
    func authorizeRunRequest(
        _ request: RunProxyRequest,
        connection: VerifiedConnection,
        authController: RunAuthWindowController
    ) async -> RunProxyResponse {
        let deny = RunProxyResponse(decision: .deny, env: nil)
        if authController.hasCachedDenial(for: request, connection: connection) {
            return deny
        }

        var lockToken: UUID?
        defer {
            if let token = lockToken {
                clearPendingLockContext(token)
            }
        }

        guard let profile = try? databaseManager.findRunProfile(slug: request.profile) else {
            return deny
        }
        let unlock = await unlockIfNeeded(request: request, connection: connection, profile: profile)
        lockToken = unlock.lockToken
        guard unlock.unlocked else { return deny }

        guard let mappings = try? databaseManager.envMappings(forProfileId: profile.id!), !mappings.isEmpty else {
            return deny
        }

        // Auto-lock is observed lazily: reading it revokes the epoch when the inactivity window
        // expired, so the token below cannot outlive a lock.
        _ = isAppLocked()
        let token = revocationEpoch.current()
        let preparation: RunPreparation
        switch await prepare(request.profile, profile: profile, mappings: mappings, token: token) {
        case .prepared(let prepared): preparation = prepared
        case .denied(let response): return response
        }
        guard revocationEpoch.isCurrent(token) else { return deny }

        // The prompt receives no values; they are released only after approval.
        let decision = await authController.authorize(
            request: request,
            profileName: profile.name,
            connection: connection
        )
        guard decision.decision == .allow else { return deny }
        return await releaseApproved(preparation, token: token, slug: request.profile, profile: profile, mappings: mappings)
    }

    /// Releases an approved request. A lock that leaves the app locked denies. The token may have
    /// been revoked only by the approval's own Touch ID success observing an expired inactivity
    /// window: then the request is prepared again under a fresh token. Any other revocation during
    /// the prompt (force lock, Mac lock or sleep, logout, Pass CLI logged out, profile save, or
    /// more than one revocation) denies, even though Touch ID success leaves the app unlocked.
    private func releaseApproved(
        _ preparation: RunPreparation, token: UInt64, slug: String, profile: RunProfile, mappings: [RunProfileEnvMapping]
    ) async -> RunProxyResponse {
        // Observes an expired auto-lock window, which revokes the token.
        guard !isAppLocked() else { return RunProxyResponse(decision: .deny, env: nil) }
        if revocationEpoch.isCurrent(token) {
            return release(preparation, token: token, slug: slug, profile: profile)
        }
        let onlyInactivity = token &+ 1
        guard revocationEpoch.current() == onlyInactivity, inactivityRevocationEpoch() == onlyInactivity else {
            return RunProxyResponse(decision: .deny, env: nil)
        }
        return await prepareAgainAndRelease(slug, profile: profile, mappings: mappings)
    }

    /// The approval stands, but the epoch was revoked meanwhile by the approval's own observation
    /// of an expired inactivity window, and the app is unlocked now. Prepares the
    /// unchanged profile once more under a fresh token, without a second prompt, so nothing is
    /// released under the stale token. A changed profile, a failure or another revocation denies.
    private func prepareAgainAndRelease(
        _ slug: String, profile: RunProfile, mappings: [RunProfileEnvMapping]
    ) async -> RunProxyResponse {
        let deny = RunProxyResponse(decision: .deny, env: nil)
        guard let current = try? databaseManager.findRunProfile(slug: slug), current.id == profile.id,
              let currentMappings = try? databaseManager.envMappings(forProfileId: profile.id!),
              currentMappings.map(RunMappingIdentity.init) == mappings.map(RunMappingIdentity.init) else {
            return deny
        }
        let token = revocationEpoch.current()
        switch await prepare(slug, profile: current, mappings: currentMappings, token: token) {
        case .prepared(let preparation):
            guard !isAppLocked(), revocationEpoch.isCurrent(token) else { return deny }
            return release(preparation, token: token, slug: slug, profile: current)
        case .denied(let response):
            return response
        }
    }

    private enum PreparationOutcome {
        case prepared(RunPreparation)
        case denied(RunProxyResponse)
    }

    /// A preparation failure denies with the fixed client message for its variable.
    private func prepare(
        _ slug: String, profile: RunProfile, mappings: [RunProfileEnvMapping], token: UInt64
    ) async -> PreparationOutcome {
        do {
            return .prepared(try await prepareEnvironment(
                forProfileSlug: slug, profile: profile, mappings: mappings, token: token
            ))
        } catch let error as RunResolutionError {
            return .denied(RunProxyResponse(decision: .deny, env: nil, message: Self.clientMessage(for: error)))
        } catch {
            return .denied(RunProxyResponse(decision: .deny, env: nil))
        }
    }

    /// Shows the locked panel when the app is locked. A lock token set here is cleared by the
    /// caller once the whole request ends.
    private func unlockIfNeeded(
        request: RunProxyRequest, connection: VerifiedConnection, profile: RunProfile
    ) async -> (unlocked: Bool, lockToken: UUID?) {
        guard isAppLocked() else { return (true, nil) }
        let subcommand = RunAuthWindowController.extractSubcommand(from: request.command)
        let context = PendingLockContext.run(
            appName: resolvedAppName(for: connection),
            profileName: profile.name,
            commandSummary: subcommand.isEmpty ? nil : subcommand
        )
        let lockToken = setPendingLockContext(context)
        guard let showPanel = showLockedPanel else { return (false, lockToken) }
        return (await showPanel(), lockToken)
    }

    /// Releases the approved environment while `token` is still current, then caches its Pass
    /// CLI values. Any failure denies with no values.
    private func release(
        _ preparation: RunPreparation, token: UInt64, slug: String, profile: RunProfile
    ) -> RunProxyResponse {
        // Observes an expired auto-lock window, which revokes the token.
        _ = isAppLocked()
        let epoch = revocationEpoch
        do {
            let released = try preparation.prepared.release(validating: {
                guard epoch.isCurrent(token) else { throw CancellationError() }
                try Task.checkCancellation()
            })
            let environment = preparation.reused.merging(released) { _, new in new }
            cacheLiveValues(preparation, released: released, slug: slug, profile: profile, token: token)
            return RunProxyResponse(decision: .allow, env: environment)
        } catch {
            return RunProxyResponse(decision: .deny, env: nil)
        }
    }

    /// The fixed, localized text `qa-run` prints for a preparation failure. Names only the
    /// variable; never the item, vault, field or reference text.
    nonisolated static func clientMessage(for error: RunResolutionError) -> String {
        let variable = error.variable
        switch error.failure {
        case .needsRepicking:
            return String(
                localized: "Cannot run: \(variable) needs re-picking in Quick Access for Pass.",
                comment: """
                    qa-run error for a Run profile variable whose item or field must be chosen again. \
                    The placeholder is an environment variable name, shown verbatim. Keep the product name.
                    """
            )
        case .unavailable:
            return String(
                localized: "Cannot run: \(variable) is unavailable. Its item has no offline copy and Pass CLI cannot read it.",
                comment: "qa-run error. The placeholder is an environment variable name, shown verbatim. Keep the product name Pass CLI."
            )
        case .fieldMissing:
            return String(
                localized: "Cannot run: the field for \(variable) is missing from its item.",
                comment: """
                    qa-run error for a bound field that no longer exists or is ambiguous. \
                    The placeholder is an environment variable name, shown verbatim.
                    """
            )
        case .duplicateVariable:
            return String(
                localized: "Cannot run: \(variable) is defined more than once in this profile.",
                comment: """
                    qa-run error for a Run profile that maps the same environment variable twice. \
                    The placeholder is an environment variable name, shown verbatim.
                    """
            )
        }
    }

    /// Reuses cached Pass CLI values while their epoch and the profile's mappings are unchanged
    /// and the profile's cache duration allows, and prepares every other mapping, including all
    /// offline-sourced ones, for this request.
    private func prepareEnvironment(
        forProfileSlug slug: String,
        profile: RunProfile,
        mappings: [RunProfileEnvMapping],
        token: UInt64
    ) async throws -> RunPreparation {
        let identity = mappings.map(RunMappingIdentity.init)
        var reused: [String: String] = [:]
        var resolvedAt: Date?
        if let cached = resolvedSecrets[slug] {
            if cached.epoch == token, cached.mappings == identity, cacheIsFresh(profile: profile, resolvedAt: cached.resolvedAt) {
                reused = cached.values
                resolvedAt = cached.resolvedAt
            } else {
                resolvedSecrets[slug] = nil
            }
        }
        let remaining = mappings.filter { reused[$0.envVariable] == nil }
        let reusedMappings = mappings.filter { reused[$0.envVariable] != nil }
        // A new cache entry's lifetime starts when its values are read, not after the prompt.
        let preparedAt = Date()
        let resolver = mappingResolver
        let id = UUID()
        let task = Task { try await resolver.prepare(remaining, reused: reusedMappings) }
        inFlightPreparations[id] = task
        defer { inFlightPreparations[id] = nil }
        let prepared: PreparedRunEnvironment
        do {
            prepared = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let error as RunResolutionError {
            // A reused value whose item is gone must not stay in memory.
            resolvedSecrets[slug] = nil
            throw error
        }
        return RunPreparation(
            prepared: prepared, reused: reused, resolvedAt: resolvedAt ?? preparedAt, mappings: identity
        )
    }

    private func cacheLiveValues(
        _ preparation: RunPreparation, released: [String: String], slug: String, profile: RunProfile, token: UInt64
    ) {
        let values = preparation.reused.merging(preparation.prepared.liveValues(in: released)) { _, new in new }
        let resolvedAt = preparation.resolvedAt
        guard !values.isEmpty, revocationEpoch.isCurrent(token),
              cacheIsFresh(profile: profile, resolvedAt: resolvedAt) else { return }
        resolvedSecrets[slug] = RunResolvedValues(
            values: values, epoch: token, mappings: preparation.mappings, resolvedAt: resolvedAt
        )
    }

    private func cacheIsFresh(profile: RunProfile, resolvedAt: Date) -> Bool {
        guard let ttl = RememberDuration(rawValue: profile.cacheDuration) else {
            return false
        }
        switch ttl.resolved(from: resolvedAt) {
        case .doNotRemember: return false
        case .expires(let expiresAt): return Date() < expiresAt
        case .forever: return true
        }
    }

    private func resolvedAppName(for connection: VerifiedConnection) -> String {
        switch connection.identity {
        case .trustedHelper:
            return ProcessIdentifier.identifyParent(of: connection).name
        case .signedApp(let bundleID, _):
            let runningApp = NSRunningApplication(processIdentifier: connection.pid)
            return runningApp?.localizedName ?? bundleID
        case .unverified:
            return connection.identity.appIdentifier ?? "Unknown App"
        }
    }
}

/// One request's prepared environment plus the cached Pass CLI values it reuses.
struct RunPreparation {
    let prepared: PreparedRunEnvironment
    let reused: [String: String]
    /// When the reused values were read, or when this preparation started.
    let resolvedAt: Date
    let mappings: [RunMappingIdentity]
}

/// Pass CLI-sourced values cached for a profile. Memory only. Usable only while `epoch` is current
/// and the profile's mappings still equal `mappings`; offline-sourced values are never cached.
nonisolated struct RunResolvedValues: Sendable {
    let values: [String: String]
    let epoch: UInt64
    let mappings: [RunMappingIdentity]
    let resolvedAt: Date
}

/// What a cached value was prepared from, so a saved profile change prepares it again.
nonisolated struct RunMappingIdentity: Hashable, Sendable {
    let envVariable: String
    let secretReference: String
    let state: RunMappingState
    let vaultId: String?
    let itemId: String?
    let field: RunItemField?
    let totpOutput: RunTOTPOutput?

    init(_ mapping: RunProfileEnvMapping) {
        envVariable = mapping.envVariable
        secretReference = mapping.secretReference
        state = mapping.state
        vaultId = mapping.vaultId
        itemId = mapping.itemId
        field = mapping.field
        totpOutput = mapping.totpOutput
    }
}

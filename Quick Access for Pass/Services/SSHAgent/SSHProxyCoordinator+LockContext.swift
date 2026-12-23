import Foundation

@MainActor
extension SSHProxyCoordinator {
    func authorizeProxyRequest(
        keyBlob: Data,
        connection: VerifiedConnection,
        authController: SSHAuthWindowController,
        keys: any SSHAgentKeyProviding
    ) async -> SSHAuthorizationResult {
        // A key the agent cannot use now is refused before any prompt or remembered decision,
        // so the user is never asked to approve a signature that would fail anyway.
        guard await keys.canSign(keyBlob) else { return .deny }

        // Cached decisions skip the lock prompt, but an expired inactivity
        // window must still be observed so it revokes cached keys.
        _ = isAppLocked()

        if let cachedResult = authController.cachedAuthorizationResult(
            for: keyBlob,
            connection: connection
        ) {
            return cachedResult
        }

        var lockToken: UUID?
        defer {
            if let token = lockToken {
                clearPendingLockContext(token)
            }
        }

        if isAppLocked() {
            let clientInfo = ProcessIdentifier.identifyRequester(of: connection)
            let host = clientInfo.command.flatMap(ProcessIdentifier.parseHost)
            let keySummary = SSHKeyNameCache.shared.name(for: keyBlob)
            let context = PendingLockContext.ssh(
                appName: clientInfo.name,
                host: host,
                keySummary: keySummary
            )
            lockToken = setPendingLockContext(context)
            guard let showPanel = showLockedPanel else { return .deny }
            let unlocked = await showPanel()
            guard unlocked else { return .deny }
        }

        return await authController.authorize(keyBlob: keyBlob, connection: connection)
    }
}

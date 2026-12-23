import Foundation

/// One-time stop of the `pass-cli ssh-agent` daemon that earlier versions started for the SSH
/// proxy. The built-in agent no longer needs it. The daemon is stopped only when Quick Access
/// managed it: SSH enabled and the legacy upstream socket left at its default. A daemon on a
/// custom socket belongs to the user and is left running. Sockets are never deleted.
nonisolated enum LegacySSHDaemonCleanup {
    static let doneKey = "legacySSHDaemonStopped"
    /// The removed "Upstream socket" preference.
    static let legacyUpstreamSocketPathKey = "sshUpstreamSocketPath"
    /// The socket the managed daemon listened on.
    static let managedSocketPath = "~/.ssh/proton-pass-agent.sock"

    /// Runs at most once per defaults domain. `stop` runs `pass-cli ssh-agent daemon stop`; its
    /// failure still marks the cleanup done, so it is never retried.
    static func runOnce(defaults: UserDefaults, stop: @Sendable () async -> Void) async {
        guard !defaults.bool(forKey: doneKey) else { return }
        let upstreamPath = defaults.string(forKey: legacyUpstreamSocketPathKey) ?? ""
        let managed = upstreamPath.isEmpty || upstreamPath == managedSocketPath
            || upstreamPath == NSString(string: managedSocketPath).expandingTildeInPath
        if defaults.bool(forKey: DefaultsKey.sshProxyEnabled) && managed {
            await stop()
        }
        defaults.set(true, forKey: doneKey)
        defaults.removeObject(forKey: legacyUpstreamSocketPathKey)
    }
}

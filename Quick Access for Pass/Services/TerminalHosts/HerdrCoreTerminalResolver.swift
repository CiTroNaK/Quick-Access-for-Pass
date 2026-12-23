import Foundation

/// A requester whose process chain runs inside a Herdr Core terminal. Display routing only; the provider
/// must still verify the holder's signature and the terminal's ownership before anything is shown.
nonisolated struct HerdrCoreTerminalMatch: Equatable, Sendable {
    let holder: RequesterProcessSnapshot.ProcessNode
    let terminalRoot: RequesterProcessSnapshot.ProcessNode
    /// Requester first, terminal root last.
    let requesterSideNodes: [RequesterProcessSnapshot.ProcessNode]
    let hint: HerdrCoreRoutingHint
    /// Topmost non-shell node below the holder; never the requester itself. Its current folder is shown.
    let programNode: RequesterProcessSnapshot.ProcessNode?
    /// The requester is another identified app running inside the terminal, not Herdr Core itself. Its own name
    /// and icon stay; only Core's context rows are added. Display-only.
    var isHostedClient = false
}

nonisolated enum HerdrCoreTerminalResolver {
    static let coreBundleIdentifier = "dev.herdr.core"

    /// Pure and filesystem-free, so it is safe while a header model is created on the main actor.
    /// The requester is either Herdr Core itself or any other identified app whose own node lies below the holder of
    /// the `hostingCoreBundleURL` recorded at identification. That URL is display-only routing input; the provider
    /// still verifies the holder's signature, the socket peer and terminal ownership.
    static func match(clientInfo: SSHClientInfo, snapshot: RequesterProcessSnapshot?) -> HerdrCoreTerminalMatch? {
        guard let clientBundleURL = clientInfo.bundleURL, let snapshot else { return nil }
        let isHosted = clientInfo.bundleIdentifier != coreBundleIdentifier
        guard let bundleURL = isHosted ? clientInfo.hostingCoreBundleURL : clientBundleURL else { return nil }
        // findAppBundle derived the bundle from one of these executable paths, so a string prefix suffices.
        let bundlePrefix = bundleURL.standardizedFileURL.path + "/"
        let nodes = [snapshot.requester] + snapshot.ancestors.prefix(10)
        guard let holderIndex = nodes.indices.dropFirst().first(where: { nodes[$0].executablePath.hasPrefix(bundlePrefix) })
        else { return nil }
        let holder = nodes[holderIndex]
        let root = nodes[holderIndex - 1]
        guard root.parentPID == holder.pid else { return nil }
        let below = Array(nodes.prefix(holderIndex))
        if isHosted {
            let clientPrefix = clientBundleURL.standardizedFileURL.path + "/"
            guard clientPrefix != bundlePrefix, below.contains(where: { $0.executablePath.hasPrefix(clientPrefix) }) else { return nil }
        }
        let hints = snapshot.coreRoutingHints.filter { hint in
            below.contains { $0.pid == hint.originatingPID && $0.startTimeMicroseconds == hint.originatingStartTimeMicroseconds }
        }
        guard let hint = hints.first,
              hints.allSatisfy({ $0.terminalID == hint.terminalID && $0.socketPath == hint.socketPath }) else { return nil }
        let program = below.dropFirst().reversed().first { !isShell($0) }
        return .init(holder: holder, terminalRoot: root, requesterSideNodes: below, hint: hint, programNode: program,
                     isHostedClient: isHosted)
    }

    private static func isShell(_ node: RequesterProcessSnapshot.ProcessNode) -> Bool {
        let name = (node.executablePath as NSString).lastPathComponent
        return ProcessIdentifier.shellNames.contains(name.hasPrefix("-") ? String(name.dropFirst()) : name)
    }
}

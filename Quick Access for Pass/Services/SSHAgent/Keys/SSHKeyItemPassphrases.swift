import Foundation

/// Passphrase candidates for an encrypted SSH key item, following Pass CLI's `ssh-agent`: text or
/// hidden extra fields whose name mentions a passphrase or password first, then any other hidden
/// field. Pass CLI tries one arbitrary candidate; Quick Access tries each in this order, at most
/// `SSHKeyLimits.maxPassphraseCandidates` of them.
nonisolated enum SSHKeyItemPassphrases: Sendable {
    private static let nameTerms = [
        "passphrase", "password", "pass", "pwd", "key password", "ssh pass", "ssh password", "key pass"
    ]

    static func candidates(for item: CLIItem) -> [String] {
        var named: [String] = []
        var hidden: [String] = []
        for field in item.content.extraFields {
            let value: String? = switch field.content {
            case .text(let text): text
            case .hidden(let text): text
            default: nil
            }
            guard let value, !value.isEmpty else { continue }
            let name = field.name.lowercased()
            if nameTerms.contains(where: name.contains) { named.append(value) }
            if case .hidden = field.content { hidden.append(value) }
        }
        var seen: Set<String> = []
        let unique = (named + hidden).filter { seen.insert($0).inserted }
        return Array(unique.prefix(SSHKeyLimits.maxPassphraseCandidates))
    }
}

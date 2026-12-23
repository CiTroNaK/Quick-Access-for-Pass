import Foundation

extension SSHProxyCoordinator {
    func currentVaultFilter() -> [String] {
        let json = defaults.string(forKey: DefaultsKey.sshVaultFilter) ?? "[]"
        return (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? []
    }
}

import SwiftUI

/// Drops the Run proxy's cached and in-flight resolved values, so a saved or deleted profile is
/// resolved again from its stored mappings.
@MainActor
protocol RunResolvedSecretsClearing: AnyObject {
    func clearResolvedRunSecrets()
}

extension EnvironmentValues {
    /// `nil` outside the Settings window.
    @Entry var runResolvedSecretsClearer: (any RunResolvedSecretsClearing)?
}

extension AppDelegate: RunResolvedSecretsClearing {
    /// Looks the coordinator up at call time, since it may start after Settings opens.
    func clearResolvedRunSecrets() {
        runCoordinator?.clearResolvedSecrets()
    }
}

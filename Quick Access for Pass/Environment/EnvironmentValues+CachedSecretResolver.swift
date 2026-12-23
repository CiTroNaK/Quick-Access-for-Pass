import SwiftUI

extension EnvironmentValues {
    /// Host-only, metadata use: views ask whether a usable offline copy exists.
    @Entry var cachedSecretResolver: (any CachedSecretItemResolving)?
}

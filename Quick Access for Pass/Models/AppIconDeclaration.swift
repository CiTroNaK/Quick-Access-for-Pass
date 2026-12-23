import Foundation

/// Whether an app bundle names an icon. Without one, AppKit returns a blank
/// generic-app placeholder, so views show `fallbackSymbolName` instead.
/// Presentation only.
nonisolated enum AppIconDeclaration {
    static let fallbackSymbolName = "terminal"
    private static let iconKeys = ["CFBundleIconFile", "CFBundleIconName", "CFBundleIcons"]

    static func declaresIcon(infoDictionary: [String: Any]?) -> Bool {
        guard let infoDictionary else { return false }
        return iconKeys.contains { infoDictionary[$0] != nil }
    }

    static func declaresIcon(bundleURL: URL) -> Bool {
        declaresIcon(infoDictionary: Bundle(url: bundleURL)?.infoDictionary)
    }
}

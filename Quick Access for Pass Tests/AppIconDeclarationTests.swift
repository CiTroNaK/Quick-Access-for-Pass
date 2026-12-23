import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("App icon declaration")
struct AppIconDeclarationTests {
    @Test(arguments: ["CFBundleIconFile", "CFBundleIconName", "CFBundleIcons"])
    func iconKeyDeclaresAnIcon(key: String) {
        #expect(AppIconDeclaration.declaresIcon(infoDictionary: [key: "AppIcon"]))
    }

    @Test func emptyDictionaryDeclaresNone() {
        #expect(!AppIconDeclaration.declaresIcon(infoDictionary: [:]))
    }

    @Test func backgroundOnlyBundleDeclaresNone() {
        #expect(!AppIconDeclaration.declaresIcon(infoDictionary: ["LSBackgroundOnly": true]))
    }

    @Test func missingBundleDeclaresNone() {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).app")

        #expect(!AppIconDeclaration.declaresIcon(bundleURL: url))
    }
}

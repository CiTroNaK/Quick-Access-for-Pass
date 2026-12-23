import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("Run pass:// reference parsing")
struct RunSecretReferenceTests {
    private static let shareID = String(repeating: "S", count: 86) + "=="
    private static let itemID = String(repeating: "I", count: 86) + "=="

    @Test("references Pass CLI would read the same way are parsed", arguments: [
        ("pass://Work/API/password", "Work", "API", "password", RunTOTPOutput.code),
        ("pass://My Vault/Item (prod)/api key", "My Vault", "Item (prod)", "api key", .code),
        ("pass://My%20Vault/caf%C3%A9/Sekce.pole", "My Vault", "café", "Sekce.pole", .code),
        ("pass://Work/Item/path/with/slashes", "Work", "Item", "path/with/slashes", .code),
        ("pass://Work/Login/totp?totp=uri", "Work", "Login", "totp", .uri),
        ("pass://Work/Login/totp?other=1&totp=code", "Work", "Login", "totp", .code),
        ("pass://Work/Login/totp?totp=", "Work", "Login", "totp", .code),
        ("pass://Práce/Položka/heslo", "Práce", "Položka", "heslo", .code)
    ])
    func parses(raw: String, vault: String, item: String, field: String, totp: RunTOTPOutput) {
        #expect(RunSecretReference.parse(raw) == RunSecretReference(vault: vault, item: item, field: field, totp: totp))
    }

    @Test("anything unusual is rejected", arguments: [
        "pass://Work/API", "pass://Work/API/", "pass://Work//password", "pass:///API/password",
        " pass://Work/API/password", "\"pass://Work/API/password\"", "pass://Work/API/password#x",
        "pass://Work/API/password?totp=nope", "pass://user@Work/API/password", "pass://Work:1/API/password",
        "pass://Work/API/pass{word}", "pass://vault/item [prod]/password", "pass://Work/API/%zz",
        "prefix pass://Work/API/password", "literal"
    ])
    func rejects(raw: String) {
        #expect(RunSecretReference.parse(raw) == nil)
    }

    @Test("IDs are used only when both parts look like IDs")
    func idDetection() throws {
        #expect(try #require(RunSecretReference.parse("pass://\(Self.shareID)/\(Self.itemID)/password")).usesIDs)
        #expect(try #require(RunSecretReference.parse("pass://Work/\(Self.itemID)/password")).usesIDs == false)
        #expect(try #require(RunSecretReference.parse("pass://\(Self.shareID)/Item/password")).usesIDs == false)
    }
}

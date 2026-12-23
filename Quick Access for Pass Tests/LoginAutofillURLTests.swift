import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("Login autofill_urls")
struct LoginAutofillURLTests {
    private static func rawItem(login: String) -> String {
        """
        {"id":"item","share_id":"share","vault_id":"vault","state":"Active","flags":[],
         "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
         "content":{"title":"Synthetic","note":"","item_uuid":"uuid","content":{"Login":\(login)},"extra_fields":[]}}
        """
    }

    private static func item(login: String) throws -> CLIItem {
        try JSONDecoder().decode(CLIItem.self, from: Data(rawItem(login: login).utf8))
    }

    private static func login(_ item: CLIItem) throws -> CLILoginContent {
        guard case .login(let login) = item.content.content else { throw CancellationError() }
        return login
    }

    private static func loginJSON(urls: [String], autofill: String?) -> String {
        let urlList = urls.map { "\"\($0)\"" }.joined(separator: ",")
        let autofillPart = autofill.map { #","autofill_urls":\#($0)"# } ?? ""
        return #"{"email":"","username":"user","password":"synthetic","urls":[\#(urlList)],"totp_uri":"","passkeys":[]\#(autofillPart)}"#
    }

    @Test("a login whose websites live only in autofill_urls keeps its URL and AutoFill domains")
    func autofillOnlyLogin() throws {
        let cli = try Self.item(login: Self.loginJSON(urls: [], autofill: """
            [{"url":"https://bank.example.test/login","mode":"Default"},{"url":"https://other.example.test","mode":"Exact"}]
            """))
        #expect(PassItem(from: cli, vaultId: "vault").url == "https://bank.example.test/login")
        let metadata = PassItem(from: cli, vaultId: "vault")
        let domains = AutoFillCredentialDescriptor.inputs(from: cli, metadata: metadata, shareID: "share").map(\.serviceIdentifier)
        #expect(domains == ["bank.example.test", "other.example.test"])
    }

    @Test("legacy urls come first and duplicates are merged")
    func legacyFirstAndDeduplicated() throws {
        let login = try Self.login(Self.item(login: Self.loginJSON(urls: ["https://a.example.test"], autofill: """
            [{"url":"https://b.example.test","mode":"Default"},{"url":"https://a.example.test","mode":"Default"}]
            """)))
        #expect(login.websiteURLs == ["https://a.example.test", "https://b.example.test"])
        #expect(login.autoFillWebsiteURLs == ["https://a.example.test", "https://b.example.test"])
    }

    @Test("Never excludes a URL from AutoFill even when legacy urls list it")
    func neverModeOverridesLegacyURL() throws {
        let login = try Self.login(Self.item(login: Self.loginJSON(urls: ["https://a.example.test"], autofill: """
            [{"url":"https://a.example.test","mode":"Never"},{"url":"https://b.example.test","mode":"StartWith"}]
            """)))
        #expect(login.websiteURLs == ["https://a.example.test", "https://b.example.test"])
        #expect(login.autoFillWebsiteURLs == ["https://b.example.test"])
    }

    @Test("patterns, regular expressions and unknown modes are neither shown nor used for AutoFill",
          arguments: ["Pattern", "RegularExpression", "FutureMode"])
    func matchingExpressionsAreNotAddresses(mode: String) throws {
        let login = try Self.login(Self.item(login: Self.loginJSON(urls: [], autofill: """
            [{"url":"*.example.test","mode":"\(mode)"}]
            """)))
        #expect(login.websiteURLs.isEmpty)
        #expect(login.autoFillWebsiteURLs.isEmpty)
    }

    @Test("a missing mode means Proton's default; a malformed list leaves the login decodable")
    func tolerantDecoding() throws {
        let missingMode = try Self.login(Self.item(login: Self.loginJSON(urls: [], autofill: #"[{"url":"https://a.example.test"}]"#)))
        #expect(missingMode.autoFillWebsiteURLs == ["https://a.example.test"])
        let malformed = try Self.login(Self.item(login: Self.loginJSON(urls: ["https://a.example.test"], autofill: #""oops""#)))
        #expect(malformed.autofillUrls == nil)
        #expect(malformed.autoFillWebsiteURLs == ["https://a.example.test"])
    }

    @Test("a null mode means Default; a mode that is present but not text is never used for AutoFill",
          arguments: ["2", "{}", "[]", "true"])
    func unreadableModeFailsClosed(mode: String) throws {
        let login = try Self.login(Self.item(login: Self.loginJSON(urls: ["https://a.example.test"], autofill: """
            [{"url":"https://a.example.test","mode":\(mode)},{"url":"https://b.example.test","mode":null}]
            """)))
        #expect(login.autofillUrls?.first?.mode == .unknown(CLIAutofillURL.unreadableMode))
        #expect(login.websiteURLs == ["https://a.example.test", "https://b.example.test"])
        #expect(login.autoFillWebsiteURLs == ["https://b.example.test"])
    }

    @Test("full-list shape validation holds with and without autofill_urls", arguments: [
        nil, "[]", #"[{"url":"https://a.example.test","mode":"Default"}]"#
    ])
    func shapeValidation(autofill: String?) throws {
        let raw = #"{"items":[\#(Self.rawItem(login: Self.loginJSON(urls: ["https://a.example.test"], autofill: autofill)))]}"#
        let result = try CLIItemListLossyParser.parse(
            Data(raw.utf8), vaultId: "vault", vaultName: "Vault", shareId: "share", contentProvenance: .completeJSONV1
        )
        #expect(result.items.count == 1)
        #expect(result.contentProvenance == .completeJSONV1)
    }

    @Test("autofill_urls round-trip through the snapshot encoding")
    func roundTrip() throws {
        let cli = try Self.item(login: Self.loginJSON(urls: [], autofill: #"[{"url":"https://a.example.test","mode":"ExactPath"}]"#))
        let decoded = try JSONDecoder().decode(CLIItem.self, from: JSONEncoder().encode(cli))
        #expect(try Self.login(decoded).autofillUrls == [CLIAutofillURL(url: "https://a.example.test", rawMode: "ExactPath")])
    }
}

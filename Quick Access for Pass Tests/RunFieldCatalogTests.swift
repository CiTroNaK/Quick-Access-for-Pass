import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("Run field catalog")
struct RunFieldCatalogTests {
    private static let types: [ItemType] = [.login, .creditCard, .note, .identity, .alias, .sshKey, .wifi, .custom]
    private static let otpauth = "otpauth://totp/Synthetic?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    private static let date = Date(timeIntervalSince1970: 1_234_567_890)

    // MARK: - Standard fields

    private static let identityKeys: [(RunStandardField, String)] = [
        (.identityFullName, "full_name"), (.identityEmail, "email"), (.identityPhoneNumber, "phone_number"),
        (.identityFirstName, "first_name"), (.identityMiddleName, "middle_name"), (.identityLastName, "last_name"),
        (.identityBirthdate, "birthdate"), (.identityGender, "gender"), (.identityOrganization, "organization"),
        (.identityStreetAddress, "street_address"), (.identityZipOrPostalCode, "zip_or_postal_code"),
        (.identityCity, "city"), (.identityStateOrProvince, "state_or_province"),
        (.identityCountryOrRegion, "country_or_region"), (.identityFloor, "floor"), (.identityCounty, "county"),
        (.identitySocialSecurityNumber, "social_security_number"), (.identityPassportNumber, "passport_number"),
        (.identityLicenseNumber, "license_number"), (.identityWebsite, "website"), (.identityXHandle, "x_handle"),
        (.identitySecondPhoneNumber, "second_phone_number"), (.identityLinkedin, "linkedin"),
        (.identityReddit, "reddit"), (.identityFacebook, "facebook"), (.identityYahoo, "yahoo"),
        (.identityInstagram, "instagram"), (.identityCompany, "company"), (.identityJobTitle, "job_title"),
        (.identityPersonalWebsite, "personal_website"), (.identityWorkPhoneNumber, "work_phone_number"),
        (.identityWorkEmail, "work_email"),
    ]

    private static func typeContent(_ type: ItemType) -> [String: Any] {
        switch type {
        case .login:
            ["Login": [
                "email": "v-email", "username": "v-username", "password": "v-password",
                "urls": ["https://a.test", "https://b.test"], "totp_uri": otpauth,
            ] as [String: Any]]
        case .creditCard:
            ["CreditCard": [
                "cardholder_name": "v-holder", "card_type": "v-card-type", "number": "v-number",
                "verification_number": "v-cvv", "expiration_date": "v-expiry", "pin": "v-pin",
            ]]
        case .identity:
            ["Identity": Dictionary(uniqueKeysWithValues: identityKeys.map { ($0.1, "v-\($0.1)") })]
        case .sshKey:
            ["SshKey": ["private_key": "v-private", "public_key": "v-public"]]
        case .wifi:
            ["Wifi": ["ssid": "v-ssid", "password": "v-wifi-password", "security": "v-security"]]
        case .note: ["Note": NSNull()]
        case .alias: ["Alias": NSNull()]
        case .custom: ["Custom": ["sections": [Any]()]]
        }
    }

    private static func expectedValues(_ type: ItemType) throws -> [RunStandardField: String] {
        var values: [RunStandardField: String] = [.title: "v-title", .note: "v-note"]
        let specific: [RunStandardField: String]
        switch type {
        case .login:
            specific = [
                .email: "v-email", .username: "v-username", .password: "v-password",
                .totp: try TOTPGenerator.code(from: otpauth, at: date),
                .urls: "https://a.test, https://b.test",
            ]
        case .creditCard:
            specific = [
                .cardholderName: "v-holder", .cardType: "v-card-type", .cardNumber: "v-number",
                .cardVerificationNumber: "v-cvv", .cardExpirationDate: "v-expiry", .cardPIN: "v-pin",
            ]
        case .identity:
            specific = Dictionary(uniqueKeysWithValues: identityKeys.map { ($0.0, "v-\($0.1)") })
        case .sshKey:
            specific = [.sshPrivateKey: "v-private", .sshPublicKey: "v-public"]
        case .wifi:
            specific = [.wifiSSID: "v-ssid", .wifiPassword: "v-wifi-password", .wifiSecurity: "v-security"]
        case .note, .alias, .custom:
            specific = [:]
        }
        values.merge(specific) { _, new in new }
        return values
    }

    private static func item(
        type: ItemType,
        title: String = "v-title",
        note: String = "v-note",
        content: [String: Any]? = nil,
        extras: [[String: Any]] = []
    ) throws -> CLIItem {
        let object: [String: Any] = [
            "id": "item-1", "share_id": "share-1", "vault_id": "vault-1",
            "content": [
                "title": title, "note": note, "content": content ?? typeContent(type), "extra_fields": extras,
            ] as [String: Any],
        ]
        return try JSONDecoder().decode(CLIItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func field(_ name: String, _ kind: String, _ value: Any) -> [String: Any] {
        ["name": name, "content": [kind: value]]
    }

    private static func custom(_ sections: [(String, [[String: Any]])]) -> [String: Any] {
        ["Custom": ["sections": sections.map { ["section_name": $0.0, "section_fields": $0.1] as [String: Any] }]]
    }

    private static func value(
        _ field: RunItemField,
        _ item: CLIItem,
        totp: RunTOTPOutput = .code
    ) throws -> String {
        try RunFieldCatalog.value(of: field, totp: totp, in: item, at: date)
    }

    @Test(arguments: types, RunStandardField.allCases)
    func standardFieldValue(type: ItemType, field: RunStandardField) throws {
        let item = try Self.item(type: type)
        if let expected = try Self.expectedValues(type)[field] {
            #expect(try Self.value(.standard(field), item) == expected)
        } else {
            #expect(throws: RunFieldError.missing) { try Self.value(.standard(field), item) }
        }
    }

    @Test(arguments: types)
    func emptyStandardValuesAreMissing(type: ItemType) throws {
        let empty: [String: Any] = switch type {
        case .login: ["Login": [String: Any]()]
        case .creditCard: ["CreditCard": [String: Any]()]
        case .identity: ["Identity": [String: Any]()]
        case .sshKey: ["SshKey": [String: Any]()]
        case .wifi: ["Wifi": [String: Any]()]
        default: Self.typeContent(type)
        }
        let item = try Self.item(type: type, title: "", note: "", content: empty)
        for field in RunStandardField.allCases {
            #expect(throws: RunFieldError.missing) { try Self.value(.standard(field), item) }
        }
    }

    // MARK: - TOTP

    @Test func totpURIOutputReturnsRawValue() throws {
        let item = try Self.item(type: .login)
        #expect(try Self.value(.standard(.totp), item, totp: .uri) == Self.otpauth)
    }

    @Test(arguments: ["GEZDGNBVGY3TQOJQ", "https://example.test", "otpauth://hotp/x?secret=GEZDGNBV"])
    func totpCodeRequiresOTPAuthURI(raw: String) throws {
        let item = try Self.item(type: .login, content: ["Login": ["totp_uri": raw]])
        #expect(throws: RunFieldError.unsupportedTOTP) { try Self.value(.standard(.totp), item) }
        #expect(try Self.value(.standard(.totp), item, totp: .uri) == raw)
    }

    @Test func totpExtraHonoursOutput() throws {
        let item = try Self.item(type: .note, extras: [Self.field("otp", "Totp", Self.otpauth)])
        let code = try TOTPGenerator.code(from: Self.otpauth, at: Self.date)
        #expect(try Self.value(.extra(name: "otp"), item) == code)
        #expect(try Self.value(.extra(name: "otp"), item, totp: .uri) == Self.otpauth)
    }

    // MARK: - Extra and section fields

    @Test func extraValues() throws {
        let item = try Self.item(type: .login, extras: [
            Self.field("plain", "Text", "v-plain"),
            Self.field("secret", "Hidden", "v-secret"),
            Self.field("when", "Timestamp", 1_700_000_000),
        ])
        #expect(try Self.value(.extra(name: "plain"), item) == "v-plain")
        #expect(try Self.value(.extra(name: "secret"), item) == "v-secret")
        #expect(try Self.value(.extra(name: "when"), item) == "1700000000")
    }

    @Test func emptyUnsetUnsupportedAndAbsentExtrasAreMissing() throws {
        let item = try Self.item(type: .login, extras: [
            Self.field("empty", "Text", ""),
            Self.field("unset", "Timestamp", NSNull()),
            Self.field("unknown", "Future", ["a": "b"]),
        ])
        for name in ["empty", "unset", "unknown", "absent", "Empty"] {
            #expect(throws: RunFieldError.missing) { try Self.value(.extra(name: name), item) }
        }
    }

    @Test func duplicateExtraNameIsAmbiguous() throws {
        let item = try Self.item(type: .login, extras: [
            Self.field("token", "Text", "v-one"), Self.field("token", "Hidden", "v-two"),
        ])
        #expect(throws: RunFieldError.ambiguous) { try Self.value(.extra(name: "token"), item) }
    }

    @Test func sectionValues() throws {
        let item = try Self.item(type: .custom, content: Self.custom([
            ("Prod", [Self.field("key", "Hidden", "v-prod")]),
            ("Dev", [Self.field("key", "Text", "v-dev")]),
        ]))
        #expect(try Self.value(.section(section: "Prod", name: "key"), item) == "v-prod")
        #expect(try Self.value(.section(section: "Dev", name: "key"), item) == "v-dev")
        #expect(throws: RunFieldError.missing) { try Self.value(.section(section: "QA", name: "key"), item) }
        #expect(throws: RunFieldError.missing) { try Self.value(.extra(name: "key"), item) }
    }

    @Test(arguments: [
        [("Prod", ["key", "key"])],
        [("Prod", ["key"]), ("Prod", ["key"])],
    ])
    func duplicateSectionFieldIsAmbiguous(sections: [(String, [String])]) throws {
        let content = Self.custom(sections.map { section in
            (section.0, section.1.map { Self.field($0, "Text", "v") })
        })
        let item = try Self.item(type: .custom, content: content)
        #expect(throws: RunFieldError.ambiguous) { try Self.value(.section(section: "Prod", name: "key"), item) }
    }

    // MARK: - Listing

    private static let listed: [(ItemType, [RunStandardField])] = [
        (.login, [.title, .note, .username, .email, .password, .totp, .urls]),
        (.creditCard, [
            .title, .note, .cardholderName, .cardNumber, .cardVerificationNumber, .cardExpirationDate,
            .cardPIN, .cardType,
        ]),
        (.note, [.title, .note]),
        (.identity, [.title, .note] + identityKeys.map(\.0)),
        (.alias, [.title, .note]),
        (.sshKey, [.title, .note, .sshPrivateKey, .sshPublicKey]),
        (.wifi, [.title, .note, .wifiSSID, .wifiPassword, .wifiSecurity]),
        (.custom, [.title, .note]),
    ]

    private static func passItem(type: ItemType, fieldKeys: [FieldKey] = []) -> PassItem {
        PassItem(
            id: "item-1", vaultId: "vault-1", title: "v-title", itemType: type, subtitle: "", url: nil,
            hasTOTP: false, state: "Active", createTime: date, modifyTime: date, useCount: 0,
            lastUsedAt: nil, fieldKeys: fieldKeys
        )
    }

    @Test(arguments: listed)
    func listsStandardFieldsWithoutValues(type: ItemType, expected: [RunStandardField]) {
        let options = RunFieldCatalog.fields(for: Self.passItem(type: type))
        #expect(options.map(\.field) == expected.map { .standard($0) })
        #expect(options.map(\.display) == expected.map { .standard($0) })
        let sensitive: Set<RunStandardField> = [
            .password, .totp, .cardNumber, .cardVerificationNumber, .cardPIN, .sshPrivateKey, .wifiPassword,
            .identitySocialSecurityNumber, .identityPassportNumber, .identityLicenseNumber,
        ]
        #expect(options.map(\.isSensitive) == expected.map { sensitive.contains($0) })
        #expect(options.map(\.isTOTP) == expected.map { $0 == .totp })
    }

    @Test func listsExtrasThenSectionFieldsKeepingDuplicates() throws {
        let cliItem = try Self.item(
            type: .custom,
            content: Self.custom([
                ("Prod", [Self.field("key", "Hidden", "v"), Self.field("key", "Text", "v")]),
                ("Dev", [Self.field("url", "Text", "v")]),
            ]),
            extras: [Self.field("top", "Text", "v"), Self.field("otp", "Totp", "v")]
        )
        let options = RunFieldCatalog.fields(for: PassItem(from: cliItem, vaultId: "vault-1"))

        #expect(Array(options.dropFirst(2)).map(\.field) == [
            .extra(name: "top"), .extra(name: "otp"),
            .section(section: "Prod", name: "key"), .section(section: "Prod", name: "key"),
            .section(section: "Dev", name: "url"),
        ])
        #expect(Array(options.dropFirst(2)).map(\.display) == [
            .custom(name: "top", section: nil), .custom(name: "otp", section: nil),
            .custom(name: "key", section: "Prod"), .custom(name: "key", section: "Prod"),
            .custom(name: "url", section: "Dev"),
        ])
        #expect(Array(options.dropFirst(2)).map(\.isSensitive) == [false, true, true, false, false])
    }

    // MARK: - Pass CLI names

    private static let names: [(ItemType, RunStandardField, [String])] = [
        (.login, .title, ["title"]), (.note, .note, ["note"]),
        (.login, .email, ["email"]), (.login, .username, ["username"]), (.login, .password, ["password"]),
        (.login, .totp, ["totp", "totp_uri"]), (.login, .urls, ["urls"]),
        (.creditCard, .cardholderName, ["cardholder_name"]), (.creditCard, .cardType, ["card_type"]),
        (.creditCard, .cardNumber, ["number"]),
        (.creditCard, .cardVerificationNumber, ["verification_number", "cvv", "cvc"]),
        (.creditCard, .cardExpirationDate, ["expiration_date"]), (.creditCard, .cardPIN, ["pin"]),
        (.identity, .identityFullName, ["full_name"]), (.identity, .identityEmail, ["email"]),
        (.identity, .identityPhoneNumber, ["phone_number"]), (.identity, .identityFirstName, ["first_name"]),
        (.identity, .identityMiddleName, ["middle_name"]), (.identity, .identityLastName, ["last_name"]),
        (.identity, .identityBirthdate, ["birthdate"]), (.identity, .identityGender, ["gender"]),
        (.identity, .identityOrganization, ["organization"]), (.identity, .identityStreetAddress, ["address"]),
        (.identity, .identityZipOrPostalCode, ["zip_or_postal_code", "zip", "postal_code"]),
        (.identity, .identityCity, ["city"]),
        (.identity, .identityStateOrProvince, ["state_or_province", "state", "province"]),
        (.identity, .identityCountryOrRegion, ["country_or_region", "country", "region"]),
        (.identity, .identitySocialSecurityNumber, ["social_security_number", "ssn"]),
        (.identity, .identityPassportNumber, ["passport_number", "passport"]),
        (.identity, .identityLicenseNumber, ["license_number"]), (.identity, .identityWebsite, ["website"]),
        (.identity, .identityCompany, ["company"]), (.identity, .identityJobTitle, ["job_title"]),
        (.sshKey, .sshPrivateKey, ["private_key", "private key"]),
        (.sshKey, .sshPublicKey, ["public_key", "public key"]),
        (.wifi, .wifiSSID, ["ssid"]), (.wifi, .wifiPassword, ["password"]), (.wifi, .wifiSecurity, ["security"]),
    ]

    @Test(arguments: types, RunStandardField.allCases)
    func passCLINamesForStandardFields(type: ItemType, field: RunStandardField) {
        // Title and note exist on every type; everything else only on its own type.
        let isGeneral = field == .title || field == .note
        let expected = Self.names.first { $0.1 == field && (isGeneral || $0.0 == type) }?.2 ?? []
        #expect(RunFieldCatalog.passCLINames(of: .standard(field), itemType: type) == expected)
    }

    @Test func passCLINamesForCustomFieldsAreLowercased() {
        #expect(RunFieldCatalog.passCLINames(of: .extra(name: "API Token"), itemType: .login) == ["api token"])
        let section = RunItemField.section(section: "Prod", name: "Key")
        #expect(RunFieldCatalog.passCLINames(of: section, itemType: .custom) == ["prod.key"])
    }
}

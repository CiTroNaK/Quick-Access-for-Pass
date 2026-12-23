// swiftlint:disable file_length
import Foundation

// MARK: - Vault List Response

nonisolated struct CLIVaultListResponse: Codable, Sendable {
    let vaults: [CLIVault]
}

nonisolated struct CLIVault: Codable, Sendable {
    let name: String
    let vaultId: String
    let shareId: String

    enum CodingKeys: String, CodingKey {
        case name
        case vaultId = "vault_id"
        case shareId = "share_id"
    }
}

// MARK: - Item List Response

nonisolated struct CLIItemListResponse: Codable, Sendable {
    let items: [CLIItem]
}

nonisolated struct CLIItem: Codable, Sendable {
    let id: String
    let shareId: String
    let vaultId: String
    /// Secret-facing item data supplied by Pass CLI 2.4+; never ordinary cached metadata.
    let aliasEmail: String?
    let content: CLIItemContent
    let state: String
    let flags: [String]
    let createTime: String
    let modifyTime: String
    /// Account-wide last use reported by Pass CLI 2.7.1+, or `nil` when never used or not reported.
    /// Usage metadata only: deliberately absent from `CodingKeys`, so it is never encoded into
    /// offline snapshots, shape validation, or list/view agreement comparisons.
    let lastUseTime: String?

    enum CodingKeys: String, CodingKey {
        case id
        case shareId = "share_id"
        case vaultId = "vault_id"
        case aliasEmail = "alias_email"
        case content, state, flags
        case createTime = "create_time"
        case modifyTime = "modify_time"
    }

    private enum UsageCodingKeys: String, CodingKey {
        case lastUseTime = "last_use_time"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        shareId = try container.decode(String.self, forKey: .shareId)
        vaultId = try container.decode(String.self, forKey: .vaultId)
        aliasEmail = try container.decodeIfPresent(String.self, forKey: .aliasEmail)
        content = try container.decode(CLIItemContent.self, forKey: .content)
        state = try container.decodeIfPresent(String.self, forKey: .state) ?? "Active"
        flags = try container.decodeIfPresent([String].self, forKey: .flags) ?? []
        createTime = try container.decodeIfPresent(String.self, forKey: .createTime) ?? ""
        modifyTime = try container.decodeIfPresent(String.self, forKey: .modifyTime) ?? ""
        // A malformed value must not make the whole item undecodable.
        lastUseTime = try? decoder.container(keyedBy: UsageCodingKeys.self)
            .decodeIfPresent(String.self, forKey: .lastUseTime)
    }
}

nonisolated struct CLIItemContent: Codable, Sendable {
    let title: String
    let note: String
    let itemUuid: String
    let content: CLIItemTypeContent
    let extraFields: [CLIExtraField]

    enum CodingKeys: String, CodingKey {
        case title, note, content
        case itemUuid = "item_uuid"
        case extraFields = "extra_fields"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        itemUuid = try container.decodeIfPresent(String.self, forKey: .itemUuid) ?? ""
        content = try container.decode(CLIItemTypeContent.self, forKey: .content)
        extraFields = try container.decodeIfPresent([CLIExtraField].self, forKey: .extraFields) ?? []
    }
}

nonisolated struct CLIExtraField: Sendable {
    let name: String
    let content: CLIExtraFieldContent

    enum CodingKeys: String, CodingKey {
        case name, content
    }
}

extension CLIExtraField: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        content = try container.decode(CLIExtraFieldContent.self, forKey: .content)
    }
}

nonisolated enum CLIExtraFieldContent: Codable, Sendable {
    case text(String)
    case hidden(String)
    case totp(String)
    /// Date field: Unix seconds at the creator's local midnight, or `nil` when unset.
    case timestamp(Int64?)
    /// Field type or payload shape this app does not model. Keeps the item
    /// decodable; the field is never shown or copied and re-encodes as `null`.
    case unsupported(type: String)

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Missing extra-field content type")
            )
        }
        if key.stringValue == "Timestamp" {
            if try container.decodeNil(forKey: key) {
                self = .timestamp(nil)
                return
            }
            if let seconds = try? container.decode(Int64.self, forKey: key) {
                self = .timestamp(seconds)
                return
            }
        } else if let value = try? container.decode(String.self, forKey: key) {
            switch key.stringValue {
            case "Text": self = .text(value)
            case "Hidden": self = .hidden(value)
            case "Totp": self = .totp(value)
            default: self = .text(value)
            }
            return
        }
        self = .unsupported(type: key.stringValue)
    }

    // short decoder container vars
    // swiftlint:disable identifier_name
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        switch self {
        case .text(let v): try container.encode(v, forKey: DynamicCodingKey(stringValue: "Text")!)
        case .hidden(let v): try container.encode(v, forKey: DynamicCodingKey(stringValue: "Hidden")!)
        case .totp(let v): try container.encode(v, forKey: DynamicCodingKey(stringValue: "Totp")!)
        case .timestamp(let v): try container.encode(v, forKey: DynamicCodingKey(stringValue: "Timestamp")!)
        case .unsupported(let type): try container.encodeNil(forKey: DynamicCodingKey(stringValue: type)!)
        }
    }
    // swiftlint:enable identifier_name

    /// Presence only; never exposes the value.
    var hasValue: Bool {
        switch self {
        case .text(let value), .hidden(let value), .totp(let value): !value.isEmpty
        case .timestamp(let seconds): seconds != nil
        case .unsupported: false
        }
    }

    var isSensitive: Bool {
        switch self {
        case .text, .timestamp, .unsupported: false
        case .hidden, .totp: true
        }
    }
}

// MARK: - Tagged Enum for Item Type Content

nonisolated enum CLIItemTypeContent: Codable, Sendable {
    case login(CLILoginContent)
    case note
    case alias
    case creditCard(CLICreditCardContent)
    case identity(CLIIdentityContent)
    case sshKey(CLISshKeyContent)
    case wifi(CLIWifiContent)
    case custom(CLICustomContent)

    // CodingKey cases match pass-cli JSON keys
    // swiftlint:disable identifier_name
    private enum TypeKey: String, CodingKey {
        case Login, Note, Alias, CreditCard, Identity, SshKey, Wifi, Custom
    }
    // swiftlint:enable identifier_name

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: TypeKey.self)

        if container.contains(.Login) {
            self = .login(try container.decode(CLILoginContent.self, forKey: .Login))
        } else if container.contains(.Note) {
            self = .note
        } else if container.contains(.Alias) {
            self = .alias
        } else if container.contains(.CreditCard) {
            self = .creditCard(try container.decode(CLICreditCardContent.self, forKey: .CreditCard))
        } else if container.contains(.Identity) {
            self = .identity(try container.decode(CLIIdentityContent.self, forKey: .Identity))
        } else if container.contains(.SshKey) {
            self = .sshKey(try container.decode(CLISshKeyContent.self, forKey: .SshKey))
        } else if container.contains(.Wifi) {
            self = .wifi(try container.decode(CLIWifiContent.self, forKey: .Wifi))
        } else if container.contains(.Custom) {
            self = .custom(try container.decode(CLICustomContent.self, forKey: .Custom))
        } else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Unknown item type")
            )
        }
    }

    // short decoder container vars
    // swiftlint:disable identifier_name
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: TypeKey.self)
        switch self {
        case .login(let v): try container.encode(v, forKey: .Login)
        case .note: try container.encodeNil(forKey: .Note)
        case .alias: try container.encodeNil(forKey: .Alias)
        case .creditCard(let v): try container.encode(v, forKey: .CreditCard)
        case .identity(let v): try container.encode(v, forKey: .Identity)
        case .sshKey(let v): try container.encode(v, forKey: .SshKey)
        case .wifi(let v): try container.encode(v, forKey: .Wifi)
        case .custom(let v): try container.encode(v, forKey: .Custom)
        }
    }
    // swiftlint:enable identifier_name

    var itemType: ItemType {
        switch self {
        case .login: .login
        case .note: .note
        case .alias: .alias
        case .creditCard: .creditCard
        case .identity: .identity
        case .sshKey: .sshKey
        case .wifi: .wifi
        case .custom: .custom
        }
    }
}

nonisolated struct CLILoginContent: Sendable {
    let email: String
    let username: String
    let password: String
    let urls: [String]
    let totpUri: String
    let passkeys: [CLIPasskey]
    /// Per-URL autofill settings. Newer Proton clients (and Pass CLI 2.8.2 edits) may keep a login's
    /// websites only here, with `urls` empty. `nil` when the CLI does not report the key, so the
    /// encoded shape still matches older releases that never serialized it.
    let autofillUrls: [CLIAutofillURL]?

    enum CodingKeys: String, CodingKey {
        case email, username, password, urls, passkeys
        case totpUri = "totp_uri"
        case autofillUrls = "autofill_urls"
    }

    /// Websites to show and open: legacy `urls` first, then autofill entries that are real
    /// addresses rather than patterns or regular expressions. Duplicates are removed.
    var websiteURLs: [String] {
        Self.unique(urls + (autofillUrls ?? []).filter(\.mode.isAddress).map(\.url))
    }

    /// Websites AutoFill may offer this login for. An autofill entry's mode overrides a legacy
    /// `urls` entry with the same address, so `Never` excludes it; patterns are never domains.
    var autoFillWebsiteURLs: [String] {
        let entries = autofillUrls ?? []
        var modes: [String: CLIAutofillURL.Mode] = [:]
        for entry in entries where modes[entry.url] == nil { modes[entry.url] = entry.mode }
        return Self.unique(urls + entries.map(\.url)).filter { modes[$0]?.allowsAutoFill ?? true }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// One `autofill_urls` entry: a URL and how clients should match it.
nonisolated struct CLIAutofillURL: Codable, Sendable, Equatable {
    /// Proton's `AutofillUrlMode`. Unknown values stay `.unknown` and are never used for AutoFill.
    enum Mode: Sendable, Equatable {
        case `default`, exact, never, startWith, pattern, regularExpression, exactPath
        case unknown(String)

        init(rawValue: String) {
            switch rawValue {
            case "Default": self = .default
            case "Exact": self = .exact
            case "Never": self = .never
            case "StartWith": self = .startWith
            case "Pattern": self = .pattern
            case "RegularExpression": self = .regularExpression
            case "ExactPath": self = .exactPath
            default: self = .unknown(rawValue)
            }
        }

        var rawValue: String {
            switch self {
            case .default: "Default"
            case .exact: "Exact"
            case .never: "Never"
            case .startWith: "StartWith"
            case .pattern: "Pattern"
            case .regularExpression: "RegularExpression"
            case .exactPath: "ExactPath"
            case .unknown(let value): value
            }
        }

        /// The URL is a concrete address, not a matching expression.
        var isAddress: Bool {
            switch self {
            case .default, .exact, .never, .startWith, .exactPath: true
            case .pattern, .regularExpression, .unknown: false
            }
        }

        var allowsAutoFill: Bool { isAddress && self != .never }
    }

    let url: String
    /// `nil` when the CLI omitted the mode; Proton's protobuf default is `Default`.
    let rawMode: String?

    var mode: Mode { rawMode.map(Mode.init(rawValue:)) ?? .default }

    enum CodingKeys: String, CodingKey {
        case url
        case rawMode = "mode"
    }

    init(url: String, rawMode: String?) {
        self.url = url
        self.rawMode = rawMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        // Only an absent or null mode means Default. A present mode that is not text (for example
        // a protobuf integer) is unreadable, so it becomes unknown and is never used for AutoFill.
        if try !container.contains(.rawMode) || container.decodeNil(forKey: .rawMode) {
            rawMode = nil
        } else {
            rawMode = (try? container.decode(String.self, forKey: .rawMode)) ?? Self.unreadableMode
        }
    }

    /// Stands in for a mode value that is present but not text; it maps to `.unknown`.
    static let unreadableMode = ""
}

extension CLILoginContent: Codable {
    init(from decoder: Decoder) throws {
        // short decoder container var
        // swiftlint:disable:next identifier_name
        let c = try decoder.container(keyedBy: CodingKeys.self)
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        urls = try c.decodeIfPresent([String].self, forKey: .urls) ?? []
        totpUri = try c.decodeIfPresent(String.self, forKey: .totpUri) ?? ""
        passkeys = try c.decodeIfPresent([CLIPasskey].self, forKey: .passkeys) ?? []
        // A malformed list must not make the login undecodable; it then counts as unreported.
        autofillUrls = try? c.decodeIfPresent([CLIAutofillURL].self, forKey: .autofillUrls)
    }
}

nonisolated struct CLIPasskey: Codable, Sendable {
    let keyId: String
    let domain: String
    let rpId: String
    let rpName: String
    let userName: String
    let userDisplayName: String

    enum CodingKeys: String, CodingKey {
        case domain
        case keyId = "key_id"
        case rpId = "rp_id"
        case rpName = "rp_name"
        case userName = "user_name"
        case userDisplayName = "user_display_name"
    }
}

nonisolated struct CLICreditCardContent: Sendable {
    let cardholderName: String
    let cardType: String
    let number: String
    let verificationNumber: String
    let expirationDate: String
    let pin: String

    enum CodingKeys: String, CodingKey {
        case number, pin
        case cardholderName = "cardholder_name"
        case cardType = "card_type"
        case verificationNumber = "verification_number"
        case expirationDate = "expiration_date"
    }
}

extension CLICreditCardContent: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cardholderName = try container.decodeIfPresent(String.self, forKey: .cardholderName) ?? ""
        cardType = try container.decodeIfPresent(String.self, forKey: .cardType) ?? ""
        number = try container.decodeIfPresent(String.self, forKey: .number) ?? ""
        verificationNumber = try container.decodeIfPresent(String.self, forKey: .verificationNumber) ?? ""
        expirationDate = try container.decodeIfPresent(String.self, forKey: .expirationDate) ?? ""
        pin = try container.decodeIfPresent(String.self, forKey: .pin) ?? ""
    }
}

nonisolated struct CLIIdentityContent: Sendable {
    let fullName: String
    let email: String
    let phoneNumber: String
    let firstName: String
    let middleName: String
    let lastName: String
    let birthdate: String
    let gender: String
    let organization: String
    let streetAddress: String
    let zipOrPostalCode: String
    let city: String
    let stateOrProvince: String
    let countryOrRegion: String
    let floor: String
    let county: String
    let socialSecurityNumber: String
    let passportNumber: String
    let licenseNumber: String
    let website: String
    let xHandle: String
    let secondPhoneNumber: String
    let linkedin: String
    let reddit: String
    let facebook: String
    let yahoo: String
    let instagram: String
    let company: String
    let jobTitle: String
    let personalWebsite: String
    let workPhoneNumber: String
    let workEmail: String

    enum CodingKeys: String, CodingKey {
        case email, organization, city, floor, county, website, linkedin, reddit, facebook, yahoo, instagram, company, gender, birthdate
        case fullName = "full_name"
        case phoneNumber = "phone_number"
        case firstName = "first_name"
        case middleName = "middle_name"
        case lastName = "last_name"
        case streetAddress = "street_address"
        case zipOrPostalCode = "zip_or_postal_code"
        case stateOrProvince = "state_or_province"
        case countryOrRegion = "country_or_region"
        case socialSecurityNumber = "social_security_number"
        case passportNumber = "passport_number"
        case licenseNumber = "license_number"
        case xHandle = "x_handle"
        case secondPhoneNumber = "second_phone_number"
        case jobTitle = "job_title"
        case personalWebsite = "personal_website"
        case workPhoneNumber = "work_phone_number"
        case workEmail = "work_email"
    }
}

extension CLIIdentityContent: Codable {
    init(from decoder: Decoder) throws {
        // short decoder container var
        // swiftlint:disable:next identifier_name
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fullName = try c.decodeIfPresent(String.self, forKey: .fullName) ?? ""
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        phoneNumber = try c.decodeIfPresent(String.self, forKey: .phoneNumber) ?? ""
        firstName = try c.decodeIfPresent(String.self, forKey: .firstName) ?? ""
        middleName = try c.decodeIfPresent(String.self, forKey: .middleName) ?? ""
        lastName = try c.decodeIfPresent(String.self, forKey: .lastName) ?? ""
        birthdate = try c.decodeIfPresent(String.self, forKey: .birthdate) ?? ""
        gender = try c.decodeIfPresent(String.self, forKey: .gender) ?? ""
        organization = try c.decodeIfPresent(String.self, forKey: .organization) ?? ""
        streetAddress = try c.decodeIfPresent(String.self, forKey: .streetAddress) ?? ""
        zipOrPostalCode = try c.decodeIfPresent(String.self, forKey: .zipOrPostalCode) ?? ""
        city = try c.decodeIfPresent(String.self, forKey: .city) ?? ""
        stateOrProvince = try c.decodeIfPresent(String.self, forKey: .stateOrProvince) ?? ""
        countryOrRegion = try c.decodeIfPresent(String.self, forKey: .countryOrRegion) ?? ""
        floor = try c.decodeIfPresent(String.self, forKey: .floor) ?? ""
        county = try c.decodeIfPresent(String.self, forKey: .county) ?? ""
        socialSecurityNumber = try c.decodeIfPresent(String.self, forKey: .socialSecurityNumber) ?? ""
        passportNumber = try c.decodeIfPresent(String.self, forKey: .passportNumber) ?? ""
        licenseNumber = try c.decodeIfPresent(String.self, forKey: .licenseNumber) ?? ""
        website = try c.decodeIfPresent(String.self, forKey: .website) ?? ""
        xHandle = try c.decodeIfPresent(String.self, forKey: .xHandle) ?? ""
        secondPhoneNumber = try c.decodeIfPresent(String.self, forKey: .secondPhoneNumber) ?? ""
        linkedin = try c.decodeIfPresent(String.self, forKey: .linkedin) ?? ""
        reddit = try c.decodeIfPresent(String.self, forKey: .reddit) ?? ""
        facebook = try c.decodeIfPresent(String.self, forKey: .facebook) ?? ""
        yahoo = try c.decodeIfPresent(String.self, forKey: .yahoo) ?? ""
        instagram = try c.decodeIfPresent(String.self, forKey: .instagram) ?? ""
        company = try c.decodeIfPresent(String.self, forKey: .company) ?? ""
        jobTitle = try c.decodeIfPresent(String.self, forKey: .jobTitle) ?? ""
        personalWebsite = try c.decodeIfPresent(String.self, forKey: .personalWebsite) ?? ""
        workPhoneNumber = try c.decodeIfPresent(String.self, forKey: .workPhoneNumber) ?? ""
        workEmail = try c.decodeIfPresent(String.self, forKey: .workEmail) ?? ""
    }
}

nonisolated struct CLISshKeyContent: Sendable {
    let privateKey: String
    let publicKey: String

    enum CodingKeys: String, CodingKey {
        case privateKey = "private_key"
        case publicKey = "public_key"
    }
}

extension CLISshKeyContent: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        privateKey = try container.decodeIfPresent(String.self, forKey: .privateKey) ?? ""
        publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey) ?? ""
    }
}

nonisolated struct CLIWifiContent: Sendable {
    let ssid: String
    let password: String
    let security: String
}

extension CLIWifiContent: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ssid = try container.decodeIfPresent(String.self, forKey: .ssid) ?? ""
        password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        security = try container.decodeIfPresent(String.self, forKey: .security) ?? ""
    }
}

nonisolated struct CLICustomContent: Sendable {
    let sections: [CLICustomSection]

    enum CodingKeys: String, CodingKey {
        case sections
    }
}

extension CLICustomContent: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sections = try container.decodeIfPresent([CLICustomSection].self, forKey: .sections) ?? []
    }
}

nonisolated struct CLICustomSection: Sendable {
    let sectionName: String
    let sectionFields: [CLIExtraField]

    enum CodingKeys: String, CodingKey {
        case sectionName = "section_name"
        case sectionFields = "section_fields"
    }
}

extension CLICustomSection: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sectionName = try container.decodeIfPresent(String.self, forKey: .sectionName) ?? ""
        sectionFields = try container.decodeIfPresent([CLIExtraField].self, forKey: .sectionFields) ?? []
    }
}

// MARK: - TOTP Response

nonisolated struct CLITotpResponse: Codable, Sendable {
    let totpUri: String
    let totp: String

    enum CodingKeys: String, CodingKey {
        case totpUri = "totp_uri"
        case totp
    }
}

// MARK: - Item View Response

nonisolated struct CLIItemViewResponse: Codable, Sendable {
    let item: CLIItem
}

// MARK: - Dynamic Coding Key

nonisolated struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.intValue = intValue; self.stringValue = String(intValue) }
}

import Foundation

/// One bindable field of an item, as offered by the Run field picker. Names only, never values.
/// Duplicate-named fields compare equal, so views must not use `\.self` as identity.
nonisolated struct RunFieldOption: Hashable, Sendable {
    /// Views localize `.standard` labels and render `.custom` names verbatim.
    nonisolated enum Display: Hashable, Sendable {
        case standard(RunStandardField)
        case custom(name: String, section: String?)
    }

    let field: RunItemField
    let display: Display
    /// True only for built-in TOTP fields. Extra TOTP fields aren't distinguishable in metadata;
    /// they report false and resolve to a code.
    let isTOTP: Bool
    let isSensitive: Bool
}

nonisolated enum RunFieldError: Error, Sendable {
    case missing
    case ambiguous
    case unsupportedTOTP
}

/// Lists an item's bindable fields, resolves a bound field's value, and names it the way Pass CLI does.
nonisolated enum RunFieldCatalog {

    // MARK: - Listing

    /// Metadata only. Standard fields are listed whether or not the item fills them; custom fields
    /// come from `fieldKeys`, so only those that had a value at the last sync appear. Duplicate
    /// names are all listed.
    static func fields(for item: PassItem) -> [RunFieldOption] {
        var options = standardFields(for: item.itemType).map { field in
            RunFieldOption(
                field: .standard(field),
                display: .standard(field),
                isTOTP: field == .totp,
                isSensitive: isSensitive(field)
            )
        }
        var section = ""
        for key in item.fieldKeys {
            switch key {
            case .sectionHeader(let name):
                section = name
            case .extra(let path, let name, let isSensitive):
                let sectionName: String? = switch path {
                case .topLevel: nil
                case .customSection: section
                }
                options.append(RunFieldOption(
                    field: sectionName.map { .section(section: $0, name: name) } ?? .extra(name: name),
                    display: .custom(name: name, section: sectionName),
                    isTOTP: false,
                    isSensitive: isSensitive
                ))
            default:
                // Built-in fields are already covered by the standard list.
                break
            }
        }
        return options
    }

    private static func standardFields(for type: ItemType) -> [RunStandardField] {
        let specific: [RunStandardField] = switch type {
        case .login:
            [.username, .email, .password, .totp, .urls]
        case .creditCard:
            [.cardholderName, .cardNumber, .cardVerificationNumber, .cardExpirationDate, .cardPIN, .cardType]
        case .identity:
            RunStandardField.allCases.filter { $0.rawValue.hasPrefix("identity") }
        case .sshKey:
            [.sshPrivateKey, .sshPublicKey]
        case .wifi:
            [.wifiSSID, .wifiPassword, .wifiSecurity]
        case .note, .alias, .custom:
            []
        }
        return [.title, .note] + specific
    }

    static func isSensitive(_ field: RunStandardField) -> Bool {
        switch field {
        case .password, .totp, .cardNumber, .cardVerificationNumber, .cardPIN, .sshPrivateKey, .wifiPassword,
             .identitySocialSecurityNumber, .identityPassportNumber, .identityLicenseNumber:
            true
        default:
            false
        }
    }

    // MARK: - Values

    /// The returned string is a secret: never log it, persist it, or put it in an error.
    /// `totp` applies to one-time code fields only, and `date` is the moment a code is computed for.
    static func value(
        of field: RunItemField,
        totp: RunTOTPOutput,
        in item: CLIItem,
        at date: Date
    ) throws -> String {
        switch field {
        case .standard(let standard):
            guard let value = standardValue(standard, in: item), !value.isEmpty else {
                throw RunFieldError.missing
            }
            return standard == .totp ? try oneTimeValue(value, output: totp, at: date) : value
        case .extra(let name):
            return try customValue(of: item.content.extraFields.filter { $0.name == name }, totp: totp, at: date)
        case .section(let section, let name):
            return try customValue(of: sectionFields(named: name, in: section, of: item), totp: totp, at: date)
        }
    }

    /// Whether `field` resolves to a one-time code computed at release, rather than a stored
    /// value. Such a code is valid only briefly, so it must never be cached. Reads no value.
    static func producesOneTimeCode(_ field: RunItemField, totp: RunTOTPOutput, in item: CLIItem) -> Bool {
        guard totp == .code else { return false }
        switch field {
        case .standard(let standard):
            return standard == .totp
        case .extra(let name):
            return item.content.extraFields.contains { $0.name == name && $0.content.isOneTimeCode }
        case .section(let section, let name):
            return sectionFields(named: name, in: section, of: item).contains { $0.content.isOneTimeCode }
        }
    }

    private static func sectionFields(named name: String, in section: String, of item: CLIItem) -> [CLIExtraField] {
        guard case .custom(let custom) = item.content.content else { return [] }
        return custom.sections
            .filter { $0.sectionName == section }
            .flatMap(\.sectionFields)
            .filter { $0.name == name }
    }

    private static func standardValue(_ field: RunStandardField, in item: CLIItem) -> String? {
        if let key = fieldKey(for: field) {
            return FieldExtractor.value(for: key, in: item)
        }
        // What `FieldExtractor` leaves out: the fields item details show as their primary rows.
        switch (field, item.content.content) {
        case (.title, _): return item.content.title
        case (_, .login(let login)): return loginValue(field, in: login)
        case (.cardNumber, .creditCard(let card)): return card.number
        case (.sshPublicKey, .sshKey(let key)): return key.publicKey
        case (.wifiPassword, .wifi(let wifi)): return wifi.password
        case (.identityEmail, .identity(let identity)): return identity.email
        default: return nil
        }
    }

    private static func loginValue(_ field: RunStandardField, in login: CLILoginContent) -> String? {
        switch field {
        case .username: login.username
        case .password: login.password
        case .totp: login.totpUri
        case .urls: login.urls.joined(separator: ", ")
        default: nil
        }
    }

    // One flat arm per field.
    // swiftlint:disable:next cyclomatic_complexity
    private static func fieldKey(for field: RunStandardField) -> FieldKey? {
        switch field {
        case .title, .username, .password, .totp, .urls, .cardNumber, .sshPublicKey, .wifiPassword,
             .identityEmail:
            nil
        case .note: .noteBody
        case .email: .email
        case .cardholderName: .cardholderName
        case .cardVerificationNumber: .cardCVV
        case .cardExpirationDate: .cardExpiration
        case .cardPIN: .cardPIN
        case .cardType: .cardType
        case .sshPrivateKey: .sshPrivateKey
        case .wifiSSID: .wifiSSID
        case .wifiSecurity: .wifiSecurity
        case .identityFullName: .identityFullName
        case .identityPhoneNumber: .identityPhoneNumber
        case .identityFirstName: .identityFirstName
        case .identityMiddleName: .identityMiddleName
        case .identityLastName: .identityLastName
        case .identityBirthdate: .identityBirthdate
        case .identityGender: .identityGender
        case .identityOrganization: .identityOrganization
        case .identityStreetAddress: .identityStreetAddress
        case .identityZipOrPostalCode: .identityZipOrPostalCode
        case .identityCity: .identityCity
        case .identityStateOrProvince: .identityStateOrProvince
        case .identityCountryOrRegion: .identityCountryOrRegion
        case .identityFloor: .identityFloor
        case .identityCounty: .identityCounty
        case .identitySocialSecurityNumber: .identitySocialSecurityNumber
        case .identityPassportNumber: .identityPassportNumber
        case .identityLicenseNumber: .identityLicenseNumber
        case .identityWebsite: .identityWebsite
        case .identityXHandle: .identityXHandle
        case .identitySecondPhoneNumber: .identitySecondPhoneNumber
        case .identityLinkedin: .identityLinkedin
        case .identityReddit: .identityReddit
        case .identityFacebook: .identityFacebook
        case .identityYahoo: .identityYahoo
        case .identityInstagram: .identityInstagram
        case .identityCompany: .identityCompany
        case .identityJobTitle: .identityJobTitle
        case .identityPersonalWebsite: .identityPersonalWebsite
        case .identityWorkPhoneNumber: .identityWorkPhoneNumber
        case .identityWorkEmail: .identityWorkEmail
        }
    }

    private static func customValue(
        of matches: [CLIExtraField],
        totp: RunTOTPOutput,
        at date: Date
    ) throws -> String {
        guard matches.count <= 1 else { throw RunFieldError.ambiguous }
        guard let content = matches.first?.content, content.hasValue else { throw RunFieldError.missing }
        switch content {
        case .text(let value), .hidden(let value):
            return value
        case .totp(let value):
            return try oneTimeValue(value, output: totp, at: date)
        case .timestamp(let seconds?):
            return String(seconds)
        case .timestamp(nil), .unsupported:
            throw RunFieldError.missing
        }
    }

    private static func oneTimeValue(_ raw: String, output: RunTOTPOutput, at date: Date) throws -> String {
        switch output {
        case .uri:
            return raw
        case .code:
            do {
                return try TOTPGenerator.code(from: raw, at: date)
            } catch {
                throw RunFieldError.unsupportedTOTP
            }
        }
    }

    // MARK: - Pass CLI names

    /// The lowercase names Pass CLI 2.8.2 accepts for `field` in a `pass://` reference; empty when it
    /// has none. Matching by the unqualified name after the last `.` is the caller's job.
    static func passCLINames(of field: RunItemField, itemType: ItemType) -> [String] {
        switch field {
        case .standard(let standard):
            standardFields(for: itemType).contains(standard) ? passCLINames(of: standard) : []
        case .extra(let name):
            [name.lowercased()]
        case .section(let section, let name):
            ["\(section).\(name)".lowercased()]
        }
    }

    // One flat arm per field.
    // swiftlint:disable:next cyclomatic_complexity
    private static func passCLINames(of field: RunStandardField) -> [String] {
        switch field {
        case .title: ["title"]
        case .note: ["note"]
        case .username: ["username"]
        case .email, .identityEmail: ["email"]
        case .password, .wifiPassword: ["password"]
        case .totp: ["totp", "totp_uri"]
        case .urls: ["urls"]
        case .cardholderName: ["cardholder_name"]
        case .cardNumber: ["number"]
        case .cardVerificationNumber: ["verification_number", "cvv", "cvc"]
        case .cardExpirationDate: ["expiration_date"]
        case .cardPIN: ["pin"]
        case .cardType: ["card_type"]
        case .sshPrivateKey: ["private_key", "private key"]
        case .sshPublicKey: ["public_key", "public key"]
        case .wifiSSID: ["ssid"]
        case .wifiSecurity: ["security"]
        case .identityFullName: ["full_name"]
        case .identityPhoneNumber: ["phone_number"]
        case .identityFirstName: ["first_name"]
        case .identityMiddleName: ["middle_name"]
        case .identityLastName: ["last_name"]
        case .identityBirthdate: ["birthdate"]
        case .identityGender: ["gender"]
        case .identityOrganization: ["organization"]
        case .identityStreetAddress: ["address"]
        case .identityZipOrPostalCode: ["zip_or_postal_code", "zip", "postal_code"]
        case .identityCity: ["city"]
        case .identityStateOrProvince: ["state_or_province", "state", "province"]
        case .identityCountryOrRegion: ["country_or_region", "country", "region"]
        case .identitySocialSecurityNumber: ["social_security_number", "ssn"]
        case .identityPassportNumber: ["passport_number", "passport"]
        case .identityLicenseNumber: ["license_number"]
        case .identityWebsite: ["website"]
        case .identityCompany: ["company"]
        case .identityJobTitle: ["job_title"]
        case .identityFloor, .identityCounty, .identityXHandle, .identitySecondPhoneNumber, .identityLinkedin,
             .identityReddit, .identityFacebook, .identityYahoo, .identityInstagram, .identityPersonalWebsite,
             .identityWorkPhoneNumber, .identityWorkEmail:
            []
        }
    }
}

private nonisolated extension CLIExtraFieldContent {
    var isOneTimeCode: Bool {
        if case .totp = self { true } else { false }
    }
}

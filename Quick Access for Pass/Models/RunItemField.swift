import Foundation

/// A built-in field of a Pass item that a Run environment variable can be bound to.
/// Raw values are persisted; never rename a case.
nonisolated enum RunStandardField: String, Codable, CaseIterable, Sendable {
    case title
    case note

    case username
    case email
    case password
    case totp
    case urls

    case cardholderName
    case cardNumber
    case cardVerificationNumber
    case cardExpirationDate
    case cardPIN
    case cardType

    case sshPrivateKey
    case sshPublicKey

    case wifiSSID
    case wifiPassword
    case wifiSecurity

    case identityFullName
    case identityEmail
    case identityPhoneNumber
    case identityFirstName
    case identityMiddleName
    case identityLastName
    case identityBirthdate
    case identityGender
    case identityOrganization
    case identityStreetAddress
    case identityZipOrPostalCode
    case identityCity
    case identityStateOrProvince
    case identityCountryOrRegion
    case identityFloor
    case identityCounty
    case identitySocialSecurityNumber
    case identityPassportNumber
    case identityLicenseNumber
    case identityWebsite
    case identityXHandle
    case identitySecondPhoneNumber
    case identityLinkedin
    case identityReddit
    case identityFacebook
    case identityYahoo
    case identityInstagram
    case identityCompany
    case identityJobTitle
    case identityPersonalWebsite
    case identityWorkPhoneNumber
    case identityWorkEmail

    // One flat arm per field; the switch is exhaustive on purpose.
    // swiftlint:disable:next cyclomatic_complexity
    private static func labelResource(for field: Self) -> LocalizedStringResource {
        switch field {
        case .title: "Title"
        case .note: "Note"
        case .username: "Username"
        case .email: "Email"
        case .password: "Password"
        case .totp: "One-Time Code"
        case .urls: "URLs"
        case .cardholderName: "Cardholder Name"
        case .cardNumber: "Card Number"
        case .cardVerificationNumber: "CVV"
        case .cardExpirationDate: "Expiration"
        case .cardPIN: "PIN"
        case .cardType: "Card Type"
        case .sshPrivateKey: "Private Key"
        case .sshPublicKey: "Public Key"
        case .wifiSSID: "SSID"
        case .wifiPassword: "Wi-Fi Password"
        case .wifiSecurity: "Security"
        case .identityFullName: "Full Name"
        case .identityEmail: "Email"
        case .identityPhoneNumber: "Phone Number"
        case .identityFirstName: "First Name"
        case .identityMiddleName: "Middle Name"
        case .identityLastName: "Last Name"
        case .identityBirthdate: "Birthdate"
        case .identityGender: "Gender"
        case .identityOrganization: "Organization"
        case .identityStreetAddress: "Street Address"
        case .identityZipOrPostalCode: "Zip / Postal Code"
        case .identityCity: "City"
        case .identityStateOrProvince: "State / Province"
        case .identityCountryOrRegion: "Country / Region"
        case .identityFloor: "Floor"
        case .identityCounty: "County"
        case .identitySocialSecurityNumber: "Social Security Number"
        case .identityPassportNumber: "Passport Number"
        case .identityLicenseNumber: "License Number"
        case .identityWebsite: "Website"
        case .identityXHandle: "X Handle"
        case .identitySecondPhoneNumber: "Second Phone Number"
        case .identityLinkedin: "LinkedIn"
        case .identityReddit: "Reddit"
        case .identityFacebook: "Facebook"
        case .identityYahoo: "Yahoo"
        case .identityInstagram: "Instagram"
        case .identityCompany: "Company"
        case .identityJobTitle: "Job Title"
        case .identityPersonalWebsite: "Personal Website"
        case .identityWorkPhoneNumber: "Work Phone Number"
        case .identityWorkEmail: "Work Email"
        }
    }

    var label: LocalizedStringResource { Self.labelResource(for: self) }
}

/// The bound field of a Run mapping, persisted as `fieldJSON`.
nonisolated enum RunItemField: Hashable, Sendable {
    case standard(RunStandardField)
    case extra(name: String)
    case section(section: String, name: String)
}

/// Explicit, stable JSON shape so stored bindings don't depend on synthesized enum coding.
nonisolated extension RunItemField: Codable {
    private enum Kind: String, Codable {
        case standard, extra, section
    }

    private enum CodingKeys: String, CodingKey {
        case kind, field, section, name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .standard:
            self = .standard(try container.decode(RunStandardField.self, forKey: .field))
        case .extra:
            self = .extra(name: try container.decode(String.self, forKey: .name))
        case .section:
            self = .section(
                section: try container.decode(String.self, forKey: .section),
                name: try container.decode(String.self, forKey: .name)
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .standard(let field):
            try container.encode(Kind.standard, forKey: .kind)
            try container.encode(field, forKey: .field)
        case .extra(let name):
            try container.encode(Kind.extra, forKey: .kind)
            try container.encode(name, forKey: .name)
        case .section(let section, let name):
            try container.encode(Kind.section, forKey: .kind)
            try container.encode(section, forKey: .section)
            try container.encode(name, forKey: .name)
        }
    }
}

nonisolated enum RunTOTPOutput: String, Codable, Sendable {
    case code, uri
}

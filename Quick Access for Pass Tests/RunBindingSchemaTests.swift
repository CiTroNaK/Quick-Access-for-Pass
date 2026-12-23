import Foundation
import GRDB
import Testing
@testable import Quick_Access_for_Pass

private nonisolated let referenceMatrix: [(String, RunMappingState)] = [
    ("pass://Work/A/b", .pending),
    (" pass://Work/A/b", .pending),
    ("prefix pass://Work/A/b", .pending),
    ("\"pass://Work/A/b\"", .pending),
    ("PASS://Work/A/b", .pending),
    ("literal", .literal),
    ("", .literal),
    ("pass:/Work/A/b", .literal)
]

private nonisolated let fieldJSONGoldens: [(RunItemField, String)] = [
    (.standard(.password), #"{"field":"password","kind":"standard"}"#),
    (.standard(.identityFullName), #"{"field":"identityFullName","kind":"standard"}"#),
    (.extra(name: "API Key/v2"), #"{"kind":"extra","name":"API Key/v2"}"#),
    (.section(section: "Database", name: "host"), #"{"kind":"section","name":"host","section":"Database"}"#)
]

private nonisolated let labelGoldens: [(RunStandardField, String, String)] = [
    (.title, "Title", "Název"),
    (.note, "Note", "Poznámka"),
    (.username, "Username", "Uživatel"),
    (.email, "Email", "E-mail"),
    (.password, "Password", "Heslo"),
    (.totp, "One-Time Code", "Jednorázový kód"),
    (.urls, "URLs", "Adresy URL"),
    (.cardholderName, "Cardholder Name", "Jméno držitele karty"),
    (.cardNumber, "Card Number", "Číslo karty"),
    (.cardVerificationNumber, "CVV", "CVV"),
    (.cardExpirationDate, "Expiration", "Platnost do"),
    (.cardPIN, "PIN", "PIN"),
    (.cardType, "Card Type", "Typ karty"),
    (.sshPrivateKey, "Private Key", "Soukromý klíč"),
    (.sshPublicKey, "Public Key", "Veřejný klíč"),
    (.wifiSSID, "SSID", "SSID"),
    (.wifiPassword, "Wi-Fi Password", "Heslo k Wi-Fi"),
    (.wifiSecurity, "Security", "Zabezpečení"),
    (.identityFullName, "Full Name", "Celé jméno"),
    (.identityEmail, "Email", "E-mail"),
    (.identityPhoneNumber, "Phone Number", "Telefonní číslo"),
    (.identityFirstName, "First Name", "Jméno"),
    (.identityMiddleName, "Middle Name", "Prostřední jméno"),
    (.identityLastName, "Last Name", "Příjmení"),
    (.identityBirthdate, "Birthdate", "Datum narození"),
    (.identityGender, "Gender", "Pohlaví"),
    (.identityOrganization, "Organization", "Organizace"),
    (.identityStreetAddress, "Street Address", "Ulice a číslo"),
    (.identityZipOrPostalCode, "Zip / Postal Code", "PSČ"),
    (.identityCity, "City", "Město"),
    (.identityStateOrProvince, "State / Province", "Stát / provincie"),
    (.identityCountryOrRegion, "Country / Region", "Země / region"),
    (.identityFloor, "Floor", "Patro"),
    (.identityCounty, "County", "Okres"),
    (.identitySocialSecurityNumber, "Social Security Number", "Rodné číslo"),
    (.identityPassportNumber, "Passport Number", "Číslo pasu"),
    (.identityLicenseNumber, "License Number", "Číslo průkazu"),
    (.identityWebsite, "Website", "Webová stránka"),
    (.identityXHandle, "X Handle", "Uživatelské jméno na X"),
    (.identitySecondPhoneNumber, "Second Phone Number", "Druhé telefonní číslo"),
    (.identityLinkedin, "LinkedIn", "LinkedIn"),
    (.identityReddit, "Reddit", "Reddit"),
    (.identityFacebook, "Facebook", "Facebook"),
    (.identityYahoo, "Yahoo", "Yahoo"),
    (.identityInstagram, "Instagram", "Instagram"),
    (.identityCompany, "Company", "Společnost"),
    (.identityJobTitle, "Job Title", "Pracovní pozice"),
    (.identityPersonalWebsite, "Personal Website", "Osobní web"),
    (.identityWorkPhoneNumber, "Work Phone Number", "Pracovní telefonní číslo"),
    (.identityWorkEmail, "Work Email", "Pracovní e-mail")
]

@Suite("Run binding model")
struct RunBindingModelTests {
    @Test("each field has a golden JSON form that round-trips", arguments: fieldJSONGoldens)
    func fieldJSON(field: RunItemField, json: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(String(decoding: try encoder.encode(field), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(RunItemField.self, from: Data(json.utf8)) == field)
    }

    @Test("every standard field round-trips", arguments: RunStandardField.allCases)
    func standardRoundTrip(field: RunStandardField) throws {
        let data = try JSONEncoder().encode(RunItemField.standard(field))
        #expect(try JSONDecoder().decode(RunItemField.self, from: data) == .standard(field))
    }

    @Test("there is one identity case per CLIIdentityContent property")
    func identityCoverage() throws {
        let identity = try JSONDecoder().decode(CLIIdentityContent.self, from: Data("{}".utf8))
        let expected = Mirror(reflecting: identity).children.compactMap(\.label).map {
            "identity" + $0.prefix(1).uppercased() + $0.dropFirst()
        }
        let actual = RunStandardField.allCases.map(\.rawValue).filter { $0.hasPrefix("identity") }
        #expect(Set(actual) == Set(expected))
        #expect(actual.count == expected.count)
    }

    @Test("every field has English and Czech labels")
    func labels() {
        #expect(labelGoldens.map(\.0) == RunStandardField.allCases)
        for (field, english, czech) in labelGoldens {
            #expect(FolderSettingsLocalization.text(field.label, locale: Locale(identifier: "en")) == english)
            #expect(FolderSettingsLocalization.text(field.label, locale: Locale(identifier: "cs")) == czech)
        }
    }
}

@Suite("Run binding schema")
struct RunBindingSchemaTests {
    private func makeDatabase() throws -> (DatabaseManager, Int64) {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("test".utf8))
        let profile = try database.saveRunProfile(Self.profile(), mappings: [])
        return (database, try #require(profile.id))
    }

    private static func profile(id: Int64? = nil, slug: String = "synthetic") -> RunProfile {
        RunProfile(id: id, name: slug, slug: slug, cacheDuration: "5 minutes", createdAt: Date())
    }

    private static func mapping(_ variable: String, _ reference: String) -> RunProfileEnvMapping {
        RunProfileEnvMapping(id: nil, profileId: 0, envVariable: variable, secretReference: reference)
    }

    /// Saves the mappings into the fixture profile and returns the stored rows.
    private func save(
        _ mappings: [RunProfileEnvMapping], profileId: Int64, in database: DatabaseManager
    ) throws -> [RunProfileEnvMapping] {
        _ = try database.saveRunProfile(Self.profile(id: profileId), mappings: mappings)
        return try database.envMappings(forProfileId: profileId)
    }

    @Test("v20 classifies existing rows exactly like the insert default")
    func migration() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE runProfileEnvMappings (
                    id INTEGER PRIMARY KEY, profileId INTEGER NOT NULL,
                    envVariable TEXT NOT NULL, secretReference TEXT NOT NULL
                )
                """)
            for (index, row) in referenceMatrix.enumerated() {
                try db.execute(
                    sql: "INSERT INTO runProfileEnvMappings VALUES (?, 1, 'V', ?)",
                    arguments: [index, row.0]
                )
            }
        }
        var migrator = DatabaseMigrator()
        DatabaseManager.registerRunBindingMigration(&migrator)
        try migrator.migrate(queue)
        let rows = try queue.read { db in
            try RunProfileEnvMapping.order(Column("id")).fetchAll(db)
        }
        #expect(rows.map(\.secretReference) == referenceMatrix.map(\.0))
        #expect(rows.map(\.state) == referenceMatrix.map(\.1))
        #expect(rows.allSatisfy { $0.vaultId == nil && $0.itemId == nil && $0.field == nil && $0.totpOutput == nil })
    }

    @Test("inserted rows get the initial state of their reference", arguments: referenceMatrix)
    func initialState(reference: String, state: RunMappingState) throws {
        #expect(RunMappingState.initial(forReference: reference) == state)
        let (database, profileId) = try makeDatabase()
        let rows = try save([Self.mapping("V", reference)], profileId: profileId, in: database)
        #expect(rows.map(\.state) == [state])
    }

    @Test("a binding is stored and read back")
    func boundRoundTrip() throws {
        let (database, profileId) = try makeDatabase()
        let bound = RunProfileEnvMapping(
            id: nil, profileId: 0, envVariable: "CODE", secretReference: "pass://v/i/totp",
            state: .bound, vaultId: "vault", itemId: "item",
            field: .section(section: "S", name: "n"), totpOutput: .uri
        )
        let row = try #require(try save([bound], profileId: profileId, in: database).first)
        #expect(row.state == .bound)
        #expect(row.vaultId == "vault")
        #expect(row.itemId == "item")
        #expect(row.field == .section(section: "S", name: "n"))
        #expect(row.totpOutput == .uri)
    }

    @Test("saving updates, inserts and deletes rows without touching the others")
    func perRowSave() throws {
        let (database, profileId) = try makeDatabase()
        let initial = try save(
            [Self.mapping("KEPT", "pass://v/i/a"), Self.mapping("EDITED", "old"), Self.mapping("GONE", "x")],
            profileId: profileId, in: database
        )
        let keptId = try #require(initial[0].id)
        #expect(try database.bindPendingRunMapping(
            id: keptId, expectedReference: "pass://v/i/a",
            to: .bound(vaultId: "v", itemId: "i", field: .standard(.password), totpOutput: nil)
        ))
        var rows = try database.envMappings(forProfileId: profileId)
        let kept = rows[0]
        var edited = rows[1]
        edited = RunProfileEnvMapping(
            id: edited.id, profileId: profileId, envVariable: "EDITED", secretReference: "new"
        )

        rows = try save([kept, edited, Self.mapping("ADDED", "pass://v/i/b")], profileId: profileId, in: database)

        #expect(rows.map(\.envVariable) == ["KEPT", "EDITED", "ADDED"])
        #expect(rows[0].id == keptId)
        #expect(rows[0].state == .bound)
        #expect(rows[0].itemId == "i")
        #expect(rows[0].field == .standard(.password))
        #expect(rows[1].id == initial[1].id)
        #expect(rows[1].secretReference == "new")
        #expect(rows[2].state == .pending)
    }

    @Test("saving never rewrites a row that belongs to another profile")
    func foreignRowID() throws {
        let (database, profileId) = try makeDatabase()
        let other = try database.saveRunProfile(
            Self.profile(slug: "other"), mappings: [Self.mapping("OTHER", "x")]
        )
        let otherId = try #require(other.id)
        let foreign = try #require(try database.envMappings(forProfileId: otherId).first)

        let rows = try save([foreign], profileId: profileId, in: database)

        #expect(rows.map(\.profileId) == [profileId])
        #expect(rows.first?.id != foreign.id)
        #expect(try database.envMappings(forProfileId: otherId).map(\.id) == [foreign.id])
    }

    @Test("pending rows are listed across profiles")
    func pendingRows() throws {
        let (database, profileId) = try makeDatabase()
        _ = try save([Self.mapping("A", "pass://v/i/a"), Self.mapping("B", "x")], profileId: profileId, in: database)
        _ = try database.saveRunProfile(Self.profile(slug: "other"), mappings: [Self.mapping("C", "pass://v/i/c")])
        #expect(try database.pendingRunMappings().map(\.envVariable) == ["A", "C"])
    }

    @Test("binding requires a pending row with the expected reference")
    func conditionalBind() throws {
        let (database, profileId) = try makeDatabase()
        let row = try #require(
            try save([Self.mapping("A", "pass://v/i/a")], profileId: profileId, in: database).first
        )
        let id = try #require(row.id)

        #expect(try !database.bindPendingRunMapping(id: id, expectedReference: "pass://v/i/A", to: .needsRepick))
        #expect(try database.envMappings(forProfileId: profileId).first?.state == .pending)

        #expect(try database.bindPendingRunMapping(id: id, expectedReference: "pass://v/i/a", to: .needsRepick))
        #expect(try database.envMappings(forProfileId: profileId).first?.state == .needsRepick)

        #expect(try !database.bindPendingRunMapping(
            id: id, expectedReference: "pass://v/i/a",
            to: .bound(vaultId: "v", itemId: "i", field: .standard(.password), totpOutput: .code)
        ))
        #expect(try database.envMappings(forProfileId: profileId).first?.itemId == nil)
    }

    @Test("unreadable stored values need re-picking instead of failing the profile", arguments: [
        "UPDATE runProfileEnvMappings SET state = 'future'",
        "UPDATE runProfileEnvMappings SET state = 'bound', fieldJSON = '{\"kind\":\"future\"}'",
        "UPDATE runProfileEnvMappings SET state = 'bound', fieldJSON = 'not json'",
        "UPDATE runProfileEnvMappings SET state = 'bound', totpOutput = 'future'"
    ])
    func unreadableValues(sql: String) throws {
        let (database, profileId) = try makeDatabase()
        _ = try save([Self.mapping("A", "pass://v/i/a")], profileId: profileId, in: database)
        try database.writer.write { try $0.execute(sql: sql) }
        let rows = try database.envMappings(forProfileId: profileId)
        #expect(rows.map(\.state) == [.needsRepick])
        #expect(rows.map(\.secretReference) == ["pass://v/i/a"])
    }
}

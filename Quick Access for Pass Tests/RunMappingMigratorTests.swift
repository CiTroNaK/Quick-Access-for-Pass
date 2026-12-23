import Foundation
import GRDB
import Testing
@testable import Quick_Access_for_Pass

private nonisolated let shareID = String(repeating: "S", count: 86) + "=="
private nonisolated let otherShareID = String(repeating: "T", count: 86) + "=="
private nonisolated let unknownShareID = String(repeating: "U", count: 86) + "=="
private nonisolated let itemID = String(repeating: "I", count: 86) + "=="
private nonisolated let elsewhereItemID = String(repeating: "J", count: 86) + "=="
private nonisolated let unknownItemID = String(repeating: "X", count: 86) + "=="

@Suite("Run mapping migration")
struct RunMappingMigratorTests {
    private static let date = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: - Bound

    @Test("references to one item and one field are bound", arguments: [
        ("pass://Work/GitHub/password", "github", RunItemField.standard(.password), RunTOTPOutput.code),
        ("pass://Work/GitHub/PASSWORD", "github", .standard(.password), .code),
        ("pass://Work/GitHub/totp?totp=uri", "github", .standard(.totp), .uri),
        ("pass://Work/GitHub/totp_uri", "github", .standard(.totp), .code),
        ("pass://Work/GitHub/api token", "github", .extra(name: "API Token"), .code),
        ("pass://Work/Server/Database.host", "server", .section(section: "Database", name: "host"), .code),
        ("pass://Work/Server/database.HOST", "server", .section(section: "Database", name: "host"), .code),
        ("pass://Work/Server/host", "server", .section(section: "Database", name: "host"), .code),
        ("pass://Work/Card/cvv", "card", .standard(.cardVerificationNumber), .code),
        ("pass://Work/Card/cvc", "card", .standard(.cardVerificationNumber), .code)
    ])
    func bindsUniqueMatch(reference: String, itemID: String, field: RunItemField, totp: RunTOTPOutput) throws {
        let database = try Self.database()
        let mappingID = try Self.addMapping(reference, to: database)

        let counts = try RunMappingMigrator(databaseManager: database).migratePending()

        #expect(counts == (bound: 1, needsRepick: 0, pending: 0))
        let row = try Self.mapping(mappingID, in: database)
        #expect(row.state == .bound)
        #expect(row.vaultId == "work")
        #expect(row.itemId == itemID)
        #expect(row.field == field)
        #expect(row.totpOutput == totp)
        #expect(row.secretReference == reference)
    }

    @Test("ID references bind by share and item ID")
    func bindsByIDs() throws {
        let database = try Self.database()
        let mappingID = try Self.addMapping("pass://\(shareID)/\(itemID)/token", to: database)

        _ = try RunMappingMigrator(databaseManager: database).migratePending()

        let row = try Self.mapping(mappingID, in: database)
        #expect(row.state == .bound)
        #expect(row.vaultId == "work")
        #expect(row.itemId == itemID)
        #expect(row.field == .extra(name: "token"))
    }

    // MARK: - Pending

    @Test("an item that is not synced yet stays pending and binds after a later sync")
    func pendingThenBound() throws {
        let database = try Self.database()
        let mappingID = try Self.addMapping("pass://Work/Later/password", to: database)
        let migrator = RunMappingMigrator(databaseManager: database)

        #expect(try migrator.migratePending() == (bound: 0, needsRepick: 0, pending: 1))
        #expect(try Self.mapping(mappingID, in: database).state == .pending)

        try database.upsertItems([Self.item("later", "Later", type: .login)])
        #expect(try migrator.migratePending() == (bound: 1, needsRepick: 0, pending: 0))
        let row = try Self.mapping(mappingID, in: database)
        #expect(row.state == .bound)
        #expect(row.itemId == "later")
        #expect(row.field == .standard(.password))
    }

    @Test("names are matched exactly, so a case mismatch stays pending", arguments: [
        "pass://work/GitHub/password", "pass://Work/github/password", "pass://Nowhere/GitHub/password",
        "pass://\(shareID)/\(unknownItemID)/token",
        "pass://\(unknownShareID)/\(itemID)/token"
    ])
    func unresolvedStaysPending(reference: String) throws {
        let database = try Self.database()
        let mappingID = try Self.addMapping(reference, to: database)

        #expect(try RunMappingMigrator(databaseManager: database).migratePending() == (bound: 0, needsRepick: 0, pending: 1))
        #expect(try Self.mapping(mappingID, in: database).state == .pending)
    }

    // MARK: - Needs re-picking

    @Test("ambiguous, inactive, unknown or unparseable references need re-picking", arguments: [
        "pass://Shared/Anything/password",              // two vaults named "Shared"
        "pass://Work/Twin/password",                    // two items titled "Twin"
        "pass://Work/Trashed/password",                 // not Active
        "pass://Work/GitHub/nope",                      // unknown field
        "pass://Work/Duplicate/password",               // login password and extra "Password"
        "pass://Work/Mixed/host",                       // top-level "host" and "Database.host"
        "pass://Work/Identity/Database.host",           // undecoded identity section; top-level "host" exists
        "pass://Work/Server/Missing.host",              // section the item doesn't have
        "pass://Work/GitHub/",                          // unparseable
        "prefix pass://Work/GitHub/password",           // surrounding text
        "pass://\(shareID)/\(elsewhereItemID)/token",   // item lives in another vault
        "pass://\(otherShareID)/\(itemID)/token"        // same, the other way round
    ])
    func flagsForRepick(reference: String) throws {
        let database = try Self.database()
        let mappingID = try Self.addMapping(reference, to: database)

        #expect(try RunMappingMigrator(databaseManager: database).migratePending() == (bound: 0, needsRepick: 1, pending: 0))
        let row = try Self.mapping(mappingID, in: database)
        #expect(row.state == .needsRepick)
        #expect(row.vaultId == nil && row.itemId == nil && row.field == nil)
        #expect(row.secretReference == reference)
    }

    @Test("a flagged mapping is never bound later, even once the reference becomes unique")
    func repickIsFinal() throws {
        let database = try Self.database()
        let mappingID = try Self.addMapping("pass://Work/Twin/password", to: database)
        let migrator = RunMappingMigrator(databaseManager: database)
        _ = try migrator.migratePending()

        try database.syncItems([Self.item("twin-1", "Twin", type: .login)])
        #expect(try migrator.migratePending() == (bound: 0, needsRepick: 0, pending: 0))
        #expect(try Self.mapping(mappingID, in: database).state == .needsRepick)
    }

    // MARK: - Idempotence and concurrency

    @Test("a second run changes nothing")
    func idempotent() throws {
        let database = try Self.database()
        let ids = try [
            Self.addMapping("pass://Work/GitHub/password", to: database, env: "A"),
            Self.addMapping("pass://Work/Twin/password", to: database, env: "B"),
            Self.addMapping("pass://Work/Later/password", to: database, env: "C"),
            Self.addMapping("literal", to: database, env: "D")
        ]
        let migrator = RunMappingMigrator(databaseManager: database)
        #expect(try migrator.migratePending() == (bound: 1, needsRepick: 1, pending: 1))
        let first = try ids.map { try Self.snapshot($0, in: database) }

        #expect(try migrator.migratePending() == (bound: 0, needsRepick: 0, pending: 1))
        #expect(try ids.map { try Self.snapshot($0, in: database) } == first)
        #expect(first[3] == "literal|-|-|-")
    }

    @Test("a reference edited after the migrator read it is not overwritten")
    func concurrentEditWins() throws {
        let database = try Self.database()
        let profile = try database.saveRunProfile(Self.profile(), mappings: [
            RunProfileEnvMapping(id: nil, profileId: 0, envVariable: "TOKEN", secretReference: "pass://Work/GitHub/password")
        ])
        let stale = try #require(try database.pendingRunMappings().first)
        let edited = RunProfileEnvMapping(
            id: stale.id, profileId: stale.profileId, envVariable: "TOKEN", secretReference: "pass://Work/Server/host"
        )
        _ = try database.saveRunProfile(profile, mappings: [edited])

        let migrator = RunMappingMigrator(databaseManager: database)
        let result = try #require(try migrator.binding(for: stale.secretReference))
        #expect(try database.bindPendingRunMapping(
            id: try #require(stale.id), expectedReference: stale.secretReference, to: result
        ) == false)
        let row = try Self.mapping(try #require(stale.id), in: database)
        #expect(row.state == .pending)
        #expect(row.secretReference == "pass://Work/Server/host")

        _ = try migrator.migratePending()
        #expect(try Self.mapping(try #require(stale.id), in: database).field == .section(section: "Database", name: "host"))
    }

    // MARK: - Fixtures

    private static func profile() -> RunProfile {
        RunProfile(id: nil, name: "Synthetic", slug: "synthetic", cacheDuration: "5 minutes", createdAt: date)
    }

    @discardableResult
    private static func addMapping(_ reference: String, to database: DatabaseManager, env: String = "SECRET") throws -> Int64 {
        let existing = try database.findRunProfile(slug: "synthetic")
        let current = try existing.flatMap { profile in try profile.id.map { try database.envMappings(forProfileId: $0) } } ?? []
        let saved = try database.saveRunProfile(
            existing ?? profile(),
            mappings: current + [RunProfileEnvMapping(id: nil, profileId: 0, envVariable: env, secretReference: reference)]
        )
        let rows = try database.envMappings(forProfileId: try #require(saved.id))
        return try #require(rows.first { $0.envVariable == env }?.id)
    }

    private static func mapping(_ id: Int64, in database: DatabaseManager) throws -> RunProfileEnvMapping {
        try #require(try database.reader.read { db in try RunProfileEnvMapping.fetchOne(db, key: id) })
    }

    private static func snapshot(_ id: Int64, in database: DatabaseManager) throws -> String {
        let row = try mapping(id, in: database)
        let field = try row.field.map(RunProfileEnvMapping.fieldJSON) ?? "-"
        return "\(row.state.rawValue)|\(row.vaultId ?? "-")|\(row.itemId ?? "-")|\(field)"
    }

    private static func database() throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([
            PassVault(id: "work", name: "Work", shareId: shareID),
            PassVault(id: "other", name: "Other", shareId: otherShareID),
            PassVault(id: "shared-1", name: "Shared"),
            PassVault(id: "shared-2", name: "Shared")
        ])
        try database.upsertItems([
            item("github", "GitHub", type: .login, fieldKeys: [extra(0, "API Token")]),
            item(itemID, "By ID", type: .note, fieldKeys: [extra(0, "token")]),
            item(elsewhereItemID, "Elsewhere", type: .note, vault: "other",
                 fieldKeys: [extra(0, "token")]),
            item("server", "Server", type: .custom,
                 fieldKeys: [.sectionHeader(name: "Database"), section(0, 0, "host")]),
            item("card", "Card", type: .creditCard),
            item("twin-1", "Twin", type: .login),
            item("twin-2", "Twin", type: .login),
            item("trashed", "Trashed", type: .login, state: "Trashed"),
            item("duplicate", "Duplicate", type: .login, fieldKeys: [extra(0, "Password")]),
            item("mixed", "Mixed", type: .custom,
                 fieldKeys: [extra(0, "host"), .sectionHeader(name: "Database"), section(0, 0, "host")]),
            item("identity", "Identity", type: .identity, fieldKeys: [extra(0, "host")]),
            item("shared-a", "Anything", type: .login, vault: "shared-1")
        ])
        return database
    }

    private static func extra(_ index: Int, _ name: String) -> FieldKey {
        .extra(path: .topLevel(fieldIndex: index), name: name, isSensitive: false)
    }

    private static func section(_ section: Int, _ index: Int, _ name: String) -> FieldKey {
        .extra(path: .customSection(sectionIndex: section, fieldIndex: index), name: name, isSensitive: false)
    }

    private static func item(
        _ id: String,
        _ title: String,
        type: ItemType,
        vault: String = "work",
        state: String = "Active",
        fieldKeys: [FieldKey] = []
    ) -> PassItem {
        PassItem(
            id: id, vaultId: vault, title: title, itemType: type, subtitle: "", url: nil, hasTOTP: false,
            state: state, createTime: date, modifyTime: date, useCount: 0, lastUsedAt: nil, fieldKeys: fieldKeys
        )
    }
}

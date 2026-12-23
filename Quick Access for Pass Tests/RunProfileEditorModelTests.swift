import Foundation
import GRDB
import Testing
@testable import Quick_Access_for_Pass

@MainActor
@Suite("Run profile editor model")
struct RunProfileEditorModelTests {
    private static let profile = RunProfile(
        id: nil, name: "Deploy", slug: "deploy", cacheDuration: RememberDuration.fiveMinutes.rawValue,
        createdAt: Date(timeIntervalSince1970: 1_790_000_000)
    )

    private static func mapping(
        _ name: String,
        reference: String = "",
        state: RunMappingState? = nil,
        item: String? = nil,
        field: RunItemField? = nil,
        totp: RunTOTPOutput? = nil
    ) -> RunProfileEnvMapping {
        RunProfileEnvMapping(
            id: nil, profileId: 0, envVariable: name, secretReference: reference, state: state,
            vaultId: item == nil ? nil : "vault", itemId: item, field: field, totpOutput: totp
        )
    }

    /// Saves the profile and returns a fresh editor for it, as Settings opens one.
    private static func editor(
        _ database: DatabaseManager,
        mappings: [RunProfileEnvMapping],
        resolver: (any CachedSecretItemResolving)? = nil
    ) throws -> (RunProfileEditorModel, Int64) {
        let saved = try database.saveRunProfile(profile, mappings: mappings)
        let profileId = try #require(saved.id)
        let model = RunProfileEditorModel(
            profile: saved,
            mappings: try database.envMappings(forProfileId: profileId),
            database: database,
            resolver: resolver
        )
        return (model, profileId)
    }

    private static func database(_ items: [PassItem] = []) throws -> DatabaseManager {
        try RunItemPickerModelTests.database(items)
    }

    // MARK: - Save

    @Test("an untouched flagged row is saved unchanged")
    func untouchedFlaggedRowUnchanged() throws {
        let database = try Self.database()
        let (model, profileId) = try Self.editor(database, mappings: [
            Self.mapping("TOKEN", reference: "pass://Work/GitHub/token", state: .needsRepick)
        ])
        let before = try database.envMappings(forProfileId: profileId)

        #expect(model.canSave)
        _ = try model.save()

        let after = try database.envMappings(forProfileId: profileId)
        #expect(after.count == 1)
        #expect(after.first?.id == before.first?.id)
        #expect(after.first?.state == .needsRepick)
        #expect(after.first?.secretReference == "pass://Work/GitHub/token")
        #expect(after.first?.itemId == nil)
    }

    @Test("a row the migrator bound after the editor opened keeps that binding")
    func backgroundBindingSurvivesSave() throws {
        let database = try Self.database()
        let (model, profileId) = try Self.editor(database, mappings: [
            Self.mapping("TOKEN", reference: "pass://Work/GitHub/token")
        ])
        let rowID = try #require(try database.envMappings(forProfileId: profileId).first?.id)
        #expect(try database.bindPendingRunMapping(
            id: rowID, expectedReference: "pass://Work/GitHub/token",
            to: .bound(vaultId: "vault", itemId: "github", field: .extra(name: "token"), totpOutput: nil)
        ))

        // Renaming the variable is not a binding change.
        model.mappings[0].envVariable = "GH_TOKEN"
        _ = try model.save()

        let saved = try #require(try database.envMappings(forProfileId: profileId).first)
        #expect(saved.id == rowID)
        #expect(saved.envVariable == "GH_TOKEN")
        #expect(saved.state == .bound)
        #expect(saved.itemId == "github")
        #expect(saved.field == .extra(name: "token"))
    }

    @Test("picking rebinds every binding column together")
    func repickRebinds() throws {
        let database = try Self.database()
        let (model, profileId) = try Self.editor(database, mappings: [
            Self.mapping("SECRET", reference: "literal-value")
        ])
        let row = try #require(model.mappings.first)
        #expect(row.state == .literal)

        model.apply(
            RunPick(vaultId: "other", itemId: "login", field: .standard(.totp), totpOutput: .uri),
            to: .repick(row.id)
        )
        #expect(model.mappings[0].isEdited)
        _ = try model.save()

        let saved = try #require(try database.envMappings(forProfileId: profileId).first)
        #expect(saved.id == row.persistedID)
        #expect(saved.state == .bound)
        #expect(saved.vaultId == "other")
        #expect(saved.itemId == "login")
        #expect(saved.field == .standard(.totp))
        #expect(saved.totpOutput == .uri)
        // The literal value is not kept once the row is bound.
        #expect(saved.secretReference.isEmpty)
    }

    @Test("adding from Pass appends a bound row with its own identity")
    func addAppendsRow() throws {
        let database = try Self.database()
        let (model, profileId) = try Self.editor(database, mappings: [Self.mapping("A", reference: "x")])

        model.apply(RunPick(vaultId: "vault", itemId: "item", field: .standard(.password), totpOutput: nil), to: .add)
        #expect(model.mappings.count == 2)
        #expect(model.mappings[1].persistedID == nil)
        #expect(!model.canSave)
        model.mappings[1].envVariable = "B"
        _ = try model.save()

        let saved = try database.envMappings(forProfileId: profileId)
        #expect(saved.map(\.envVariable) == ["A", "B"])
        #expect(Set(saved.compactMap(\.id)).count == 2)
        #expect(saved[1].state == .bound)
    }

    @Test("removing a row deletes it on save")
    func removeRow() throws {
        let database = try Self.database()
        let (model, profileId) = try Self.editor(database, mappings: [
            Self.mapping("A", reference: "x"), Self.mapping("B", reference: "y")
        ])
        model.remove(model.mappings[0].id)
        _ = try model.save()
        #expect(try database.envMappings(forProfileId: profileId).map(\.envVariable) == ["B"])
    }

    @Test("selecting another field keeps the item and resets the TOTP output")
    func selectField() throws {
        let database = try Self.database()
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("A", state: .bound, item: "item", field: .standard(.password))
        ])
        let rowID = model.mappings[0].id
        let totp = RunFieldOption(field: .standard(.totp), display: .standard(.totp), isTOTP: true, isSensitive: true)

        model.select(totp, for: rowID)
        #expect(model.mappings[0].field == .standard(.totp))
        #expect(model.mappings[0].totpOutput == .code)
        #expect(model.mappings[0].itemId == "item")

        model.setTOTPOutput(.uri, for: rowID)
        #expect(model.mappings[0].totpOutput == .uri)
    }

    // MARK: - Validation

    @Test("duplicate variable names block save", arguments: [
        ["TOKEN", "TOKEN"], ["TOKEN", " TOKEN "]
    ])
    func duplicateNamesBlockSave(names: [String]) throws {
        let database = try Self.database()
        let (model, _) = try Self.editor(database, mappings: names.map { Self.mapping($0, reference: "x") })
        #expect(!model.canSave)
        #expect(model.duplicateVariableNames == ["TOKEN"])
        #expect(model.isDuplicate(model.mappings[0]))

        model.mappings[1].envVariable = "OTHER"
        #expect(model.canSave)
        #expect(model.duplicateVariableNames.isEmpty)
    }

    @Test("empty names, an empty profile name or no mappings block save")
    func emptyValuesBlockSave() throws {
        let database = try Self.database()
        let (model, _) = try Self.editor(database, mappings: [Self.mapping("A", reference: "x")])
        #expect(model.canSave)
        model.mappings[0].envVariable = "  "
        #expect(!model.canSave)
        model.mappings[0].envVariable = "A"
        model.name = ""
        #expect(!model.canSave)
        model.name = "Deploy"
        model.remove(model.mappings[0].id)
        #expect(!model.canSave)
    }

    @Test("rows in any state can be saved")
    func flaggedRowsSavable() throws {
        let database = try Self.database()
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("A", reference: "pass://a/b/c"),
            Self.mapping("B", reference: "pass://a/b/d", state: .needsRepick),
            Self.mapping("C", reference: "literal")
        ])
        #expect(model.canSave)
    }

    // MARK: - Presentation

    @Test("each row case has its presentation")
    func presentations() async throws {
        let item = RunItemPickerModelTests.item("item", title: "GitHub")
        let database = try Self.database([item])
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("BOUND", state: .bound, item: "item", field: .standard(.password)),
            Self.mapping("MISSING", state: .bound, item: "gone", field: .standard(.password)),
            Self.mapping("PENDING", reference: "pass://Work/GitHub/password"),
            Self.mapping("REPICK", reference: "pass://Work/GitHub/x", state: .needsRepick),
            Self.mapping("LITERAL", reference: "plain value")
        ], resolver: FakePickerCachedResolver(usable: ["item"]))

        #expect(model.presentation(for: model.mappings[0]) == .loading)
        await model.loadMetadata()

        let fields = RunFieldCatalog.fields(for: item)
        let password = try #require(fields.firstIndex { $0.field == .standard(.password) })
        #expect(model.presentation(for: model.mappings[0]) == .bound(.init(
            title: "GitHub", vaultName: "Work", isOffline: true, fields: fields, selectedField: password, totpOutput: nil
        )))
        #expect(model.presentation(for: model.mappings[1]) == .itemMissing)
        #expect(model.presentation(for: model.mappings[2]) == .flagged(.pending, reference: "pass://Work/GitHub/password"))
        #expect(model.presentation(for: model.mappings[3]) == .flagged(.needsRepick, reference: "pass://Work/GitHub/x"))
        #expect(model.presentation(for: model.mappings[4]) == .literal(value: "plain value"))
    }

    @Test("a bound field no longer listed by the item is still shown as selected")
    func unlistedFieldStaysSelected() async throws {
        let item = RunItemPickerModelTests.item("item", title: "GitHub")
        let database = try Self.database([item])
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("A", state: .bound, item: "item", field: .extra(name: "removed"))
        ])
        await model.loadMetadata()

        guard case .bound(let bound) = model.presentation(for: model.mappings[0]) else {
            Issue.record("Expected a bound row")
            return
        }
        let selected = try #require(bound.selectedField)
        #expect(bound.fields[selected].field == .extra(name: "removed"))
        #expect(bound.fields.count == RunFieldCatalog.fields(for: item).count + 1)
    }

    @Test("an item moved to another vault or trashed counts as missing")
    func movedOrTrashedIsMissing() async throws {
        let database = try Self.database([
            RunItemPickerModelTests.item("moved", vault: "other"),
            RunItemPickerModelTests.item("trashed", state: "Trashed")
        ])
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("A", state: .bound, item: "moved", field: .standard(.password)),
            Self.mapping("B", state: .bound, item: "trashed", field: .standard(.password))
        ])
        await model.loadMetadata()
        #expect(model.presentation(for: model.mappings[0]) == .itemMissing)
        #expect(model.presentation(for: model.mappings[1]) == .itemMissing)
    }

    @Test("resolved Run values are cleared after a successful save only")
    func clearsResolvedSecretsAfterSave() throws {
        let database = try Self.database()
        let clearer = FakeResolvedSecretsClearer()
        let saved = try database.saveRunProfile(Self.profile, mappings: [Self.mapping("A", reference: "x")])
        let model = RunProfileEditorModel(
            profile: saved, mappings: try database.envMappings(forProfileId: try #require(saved.id)),
            database: database, resolver: nil, resolvedSecretsClearer: clearer
        )

        try model.save()
        #expect(clearer.count == 1)

        // A second profile whose slug is already taken fails to save.
        let duplicate = RunProfileEditorModel(
            profile: RunProfile(id: nil, name: "Deploy", slug: "", cacheDuration: RememberDuration.fiveMinutes.rawValue, createdAt: Date()),
            mappings: [], database: database, resolver: nil, resolvedSecretsClearer: clearer
        )
        duplicate.apply(RunPick(vaultId: "vault", itemId: "item", field: .standard(.password), totpOutput: nil), to: .add)
        duplicate.mappings[0].envVariable = "B"
        #expect(throws: (any Error).self) { try duplicate.save() }
        #expect(clearer.count == 1)
    }

    @Test("a failed metadata read is not reported as a missing item, and is retried")
    func unreadableMetadata() async throws {
        let database = try Self.database([RunItemPickerModelTests.item("item")])
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("A", state: .bound, item: "item", field: .standard(.password))
        ], resolver: FakePickerCachedResolver())
        try await database.writer.write { db in try db.execute(sql: "ALTER TABLE vaults RENAME TO unreadableVaults") }

        await model.loadMetadata()
        #expect(model.presentation(for: model.mappings[0]) == .itemUnreadable)
        #expect(!model.lookedUpItemIDs.contains("item"))
    }

    @Test("an unlisted standard field keeps its sensitivity")
    func unlistedStandardFieldSensitivity() async throws {
        // A note item doesn't list Password, so the stored binding is shown as an unlisted option.
        let database = try Self.database([RunItemPickerModelTests.item("item", type: .note)])
        let (model, _) = try Self.editor(database, mappings: [
            Self.mapping("A", state: .bound, item: "item", field: .standard(.password))
        ])
        await model.loadMetadata()
        guard case .bound(let bound) = model.presentation(for: model.mappings[0]) else {
            Issue.record("Expected a bound row")
            return
        }
        let selected = try #require(bound.selectedField)
        #expect(bound.fields[selected].field == .standard(.password))
        #expect(bound.fields[selected].isSensitive)
    }

    @Test("slug follows the profile name")
    func slug() throws {
        let (model, _) = try Self.editor(try Self.database(), mappings: [])
        model.name = "GitHub CLI!"
        #expect(model.slug == "github-cli")
    }
}

@MainActor
private final class FakeResolvedSecretsClearer: RunResolvedSecretsClearing {
    private(set) var count = 0

    func clearResolvedRunSecrets() {
        count += 1
    }
}

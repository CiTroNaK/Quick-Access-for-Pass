import Foundation
import GRDB
import Observation

/// One mapping row in the Run profile editor.
///
/// The binding (state, vault, item, field, TOTP output and reference text) changes only as a
/// whole, through `bind(to:)`, which marks the row edited. Untouched rows are saved with the
/// binding stored at save time, so a background binding made after the editor opened survives.
nonisolated struct RunEditableMapping: Identifiable, Sendable, Equatable {
    /// Editor-only row identity; never persisted.
    let id: UUID
    /// The stored row's id, or `nil` for a row added in this editor.
    let persistedID: Int64?
    var envVariable: String
    private(set) var secretReference: String
    private(set) var state: RunMappingState
    private(set) var vaultId: String?
    private(set) var itemId: String?
    private(set) var field: RunItemField?
    private(set) var totpOutput: RunTOTPOutput?
    /// True once the user changed the binding in this editor.
    private(set) var isEdited: Bool

    init(_ mapping: RunProfileEnvMapping) {
        id = UUID()
        persistedID = mapping.id
        envVariable = mapping.envVariable
        secretReference = mapping.secretReference
        state = mapping.state
        vaultId = mapping.vaultId
        itemId = mapping.itemId
        field = mapping.field
        totpOutput = mapping.totpOutput
        isEdited = false
    }

    init(pick: RunPick) {
        id = UUID()
        persistedID = nil
        envVariable = ""
        secretReference = ""
        state = .bound
        isEdited = true
        bind(to: pick)
    }

    /// Replaces the whole binding. The old reference text or literal value is dropped.
    mutating func bind(to pick: RunPick) {
        state = .bound
        vaultId = pick.vaultId
        itemId = pick.itemId
        field = pick.field
        totpOutput = pick.totpOutput
        secretReference = ""
        isEdited = true
    }

    /// The row to send to `saveRunProfile`; `stored` is this row as stored at save time.
    func mapping(profileId: Int64, id: Int64?, stored: RunProfileEnvMapping?) -> RunProfileEnvMapping {
        let name = envVariable.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isEdited, let stored {
            return RunProfileEnvMapping(
                id: id, profileId: profileId, envVariable: name, secretReference: stored.secretReference,
                state: stored.state, vaultId: stored.vaultId, itemId: stored.itemId, field: stored.field,
                totpOutput: stored.totpOutput
            )
        }
        return RunProfileEnvMapping(
            id: id, profileId: profileId, envVariable: name, secretReference: secretReference, state: state,
            vaultId: vaultId, itemId: itemId, field: field, totpOutput: totpOutput
        )
    }
}

/// What a mapping row shows. User data is carried verbatim; views localize fixed text.
nonisolated enum RunMappingRowPresentation: Equatable, Sendable {
    nonisolated struct Bound: Equatable, Sendable {
        let title: String
        let vaultName: String
        let isOffline: Bool
        /// Use the index as identity: duplicate-named options compare equal.
        let fields: [RunFieldOption]
        let selectedField: Int?
        let totpOutput: RunTOTPOutput?
    }

    nonisolated enum Flag: Equatable, Sendable {
        case pending, needsRepick

        var label: LocalizedStringResource {
            switch self {
            case .pending: "Waiting for sync"
            case .needsRepick: "Needs re-picking"
            }
        }
    }

    /// Bound, while the item's metadata is still being read.
    case loading
    case bound(Bound)
    case flagged(Flag, reference: String)
    case literal(value: String)
    /// Bound to an item that is no longer active in its vault.
    case itemMissing
    /// Bound, but the item's metadata could not be read; says nothing about the item itself.
    case itemUnreadable
}

/// State and save rules of the Run profile editor sheet.
@MainActor
@Observable
final class RunProfileEditorModel {
    nonisolated enum PickerTarget: Identifiable, Hashable, Sendable {
        case add
        case repick(UUID)

        var id: Self { self }
    }

    nonisolated struct ItemMetadata: Sendable {
        let item: PassItem
        let vaultName: String
        let isOffline: Bool
        let fields: [RunFieldOption]
    }

    let profileId: Int64?
    var name: String
    var cacheDuration: RememberDuration
    var mappings: [RunEditableMapping]

    /// Keyed by item id. An id in `lookedUpItemIDs` without metadata is missing.
    private(set) var itemMetadata: [String: ItemMetadata] = [:]
    private(set) var lookedUpItemIDs: Set<String> = []
    /// Ids whose metadata read failed. Not looked up, so the next load (or reopen) retries them.
    private(set) var unreadableItemIDs: Set<String> = []

    @ObservationIgnored private let profileCreatedAt: Date
    @ObservationIgnored private let database: DatabaseManager
    @ObservationIgnored private let resolver: (any CachedSecretItemResolving)?
    @ObservationIgnored private let resolvedSecretsClearer: (any RunResolvedSecretsClearing)?

    init(
        profile: RunProfile,
        mappings: [RunProfileEnvMapping],
        database: DatabaseManager,
        resolver: (any CachedSecretItemResolving)?,
        resolvedSecretsClearer: (any RunResolvedSecretsClearing)? = nil
    ) {
        profileId = profile.id
        profileCreatedAt = profile.createdAt
        name = profile.name
        cacheDuration = RememberDuration(rawValue: profile.cacheDuration) ?? .fiveMinutes
        self.mappings = mappings.map(RunEditableMapping.init)
        self.database = database
        self.resolver = resolver
        self.resolvedSecretsClearer = resolvedSecretsClearer
    }

    // MARK: - Validation

    var slug: String {
        name
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    /// Trimmed variable names used by more than one row.
    var duplicateVariableNames: Set<String> {
        var seen: Set<String> = []
        var duplicates: Set<String> = []
        for name in mappings.map(Self.trimmedName) where !name.isEmpty {
            if !seen.insert(name).inserted { duplicates.insert(name) }
        }
        return duplicates
    }

    func isDuplicate(_ mapping: RunEditableMapping) -> Bool {
        duplicateVariableNames.contains(Self.trimmedName(mapping))
    }

    /// Any binding state can be saved; flagged rows stay flagged.
    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !slug.isEmpty
            && !mappings.isEmpty
            && mappings.allSatisfy { !Self.trimmedName($0).isEmpty }
            && duplicateVariableNames.isEmpty
    }

    private static func trimmedName(_ mapping: RunEditableMapping) -> String {
        mapping.envVariable.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Editing

    func apply(_ pick: RunPick, to target: PickerTarget) {
        switch target {
        case .add:
            mappings.append(RunEditableMapping(pick: pick))
        case .repick(let rowID):
            guard let index = mappings.firstIndex(where: { $0.id == rowID }) else { return }
            mappings[index].bind(to: pick)
        }
    }

    func remove(_ rowID: UUID) {
        mappings.removeAll { $0.id == rowID }
    }

    /// Binds a bound row to another field of the same item.
    func select(_ option: RunFieldOption, for rowID: UUID) {
        guard let row = mappings.first(where: { $0.id == rowID }),
              let vaultId = row.vaultId, let itemId = row.itemId,
              option.field != row.field else { return }
        apply(
            RunPick(vaultId: vaultId, itemId: itemId, field: option.field, totpOutput: option.isTOTP ? .code : nil),
            to: .repick(rowID)
        )
    }

    func setTOTPOutput(_ output: RunTOTPOutput, for rowID: UUID) {
        guard let row = mappings.first(where: { $0.id == rowID }),
              let vaultId = row.vaultId, let itemId = row.itemId, let field = row.field,
              row.totpOutput != output else { return }
        apply(RunPick(vaultId: vaultId, itemId: itemId, field: field, totpOutput: output), to: .repick(rowID))
    }

    // MARK: - Presentation

    func presentation(for mapping: RunEditableMapping) -> RunMappingRowPresentation {
        switch mapping.state {
        case .literal:
            return .literal(value: mapping.secretReference)
        case .pending:
            return .flagged(.pending, reference: mapping.secretReference)
        case .needsRepick:
            return .flagged(.needsRepick, reference: mapping.secretReference)
        case .bound:
            break
        }
        guard let itemId = mapping.itemId, let field = mapping.field else {
            return .flagged(.needsRepick, reference: mapping.secretReference)
        }
        guard lookedUpItemIDs.contains(itemId) else {
            return unreadableItemIDs.contains(itemId) ? .itemUnreadable : .loading
        }
        guard let metadata = itemMetadata[itemId], metadata.item.vaultId == mapping.vaultId else {
            return .itemMissing
        }
        var fields = metadata.fields
        var selected = fields.firstIndex { $0.field == field }
        if selected == nil {
            fields.insert(Self.unlistedOption(field), at: 0)
            selected = 0
        }
        return .bound(.init(
            title: metadata.item.title,
            vaultName: metadata.vaultName,
            isOffline: metadata.isOffline,
            fields: fields,
            selectedField: selected,
            totpOutput: fields[selected ?? 0].isTOTP ? mapping.totpOutput ?? .code : nil
        ))
    }

    /// A bound field the item no longer lists, so the menu still shows the current choice.
    private static func unlistedOption(_ field: RunItemField) -> RunFieldOption {
        switch field {
        case .standard(let standard):
            RunFieldOption(
                field: field, display: .standard(standard), isTOTP: standard == .totp,
                isSensitive: RunFieldCatalog.isSensitive(standard)
            )
        case .extra(let name):
            RunFieldOption(field: field, display: .custom(name: name, section: nil), isTOTP: false, isSensitive: false)
        case .section(let section, let name):
            RunFieldOption(field: field, display: .custom(name: name, section: section), isTOTP: false, isSensitive: false)
        }
    }

    // MARK: - Loading

    /// Reads metadata for bound items not looked up yet: items and vault names in one read each.
    func loadMetadata() async {
        let wanted = Set(mappings.filter { $0.state == .bound }.compactMap(\.itemId)).subtracting(lookedUpItemIDs)
        guard !wanted.isEmpty else { return }
        do {
            let loaded = try await Self.metadata(for: wanted, database: database, resolver: resolver)
            guard !Task.isCancelled else { return }
            itemMetadata.merge(loaded) { _, new in new }
            lookedUpItemIDs.formUnion(wanted)
            unreadableItemIDs.subtract(wanted)
        } catch {
            // A failed read never claims the item is missing.
            guard !Task.isCancelled else { return }
            unreadableItemIDs.formUnion(wanted)
        }
    }

    @concurrent
    private nonisolated static func metadata(
        for itemIDs: Set<String>,
        database: DatabaseManager,
        resolver: (any CachedSecretItemResolving)?
    ) async throws -> [String: ItemMetadata] {
        let (items, vaults) = try await database.reader.read { db in
            (
                try PassItem.filter(keys: itemIDs).filter(Column("state") == "Active").fetchAll(db),
                try PassVault.fetchAll(db)
            )
        }
        let vaultNames = Dictionary(vaults.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var metadata: [String: ItemMetadata] = [:]
        for item in items {
            try Task.checkCancellation()
            let isOffline = await resolver?.hasUsableCachedItem(itemId: item.id, vaultId: item.vaultId) == true
            metadata[item.id] = ItemMetadata(
                item: item,
                vaultName: vaultNames[item.vaultId] ?? "",
                isOffline: isOffline,
                fields: RunFieldCatalog.fields(for: item)
            )
        }
        return metadata
    }

    // MARK: - Saving

    /// The rows to save. Untouched rows take their binding from `stored` (read at save time);
    /// no two rows share a stored id.
    func mappingsToSave(stored: [RunProfileEnvMapping]) -> [RunProfileEnvMapping] {
        let storedByID = Dictionary(stored.compactMap { row in row.id.map { ($0, row) } }, uniquingKeysWith: { first, _ in first })
        var usedIDs: Set<Int64> = []
        return mappings.map { row in
            let id = row.persistedID.flatMap { usedIDs.insert($0).inserted ? $0 : nil }
            return row.mapping(profileId: profileId ?? 0, id: id, stored: id.flatMap { storedByID[$0] })
        }
    }

    @discardableResult
    func save() throws -> RunProfile {
        let profile = RunProfile(
            id: profileId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            slug: slug,
            cacheDuration: cacheDuration.rawValue,
            createdAt: profileId == nil ? Date() : profileCreatedAt
        )
        let stored = try profileId.map { try database.envMappings(forProfileId: $0) } ?? []
        let saved = try database.saveRunProfile(profile, mappings: mappingsToSave(stored: stored))
        // Resolved values of the old mappings must not outlive the save.
        resolvedSecretsClearer?.clearResolvedRunSecrets()
        return saved
    }
}

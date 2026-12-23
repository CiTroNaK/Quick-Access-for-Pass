import Foundation
import GRDB

/// Converts typed `pass://` Run mappings into item-and-field bindings using synced metadata and
/// Pass CLI 2.8.2's reference semantics. Runs at launch and after each successful sync.
///
/// A reference whose vault or item isn't synced yet stays pending and is retried. One that is
/// ambiguous, inactive, unparseable or names an unknown field needs re-picking and is never bound
/// automatically later, so a shared-vault change can't silently re-target a mapping.
nonisolated struct RunMappingMigrator: Sendable {
    let databaseManager: DatabaseManager

    /// Returns how many rows this run bound and flagged, and how many remain pending.
    @discardableResult
    func migratePending() throws -> (bound: Int, needsRepick: Int, pending: Int) {
        var bound = 0
        var needsRepick = 0
        var pending = 0
        for mapping in try databaseManager.pendingRunMappings() {
            guard let id = mapping.id else { continue }
            guard let result = try binding(for: mapping.secretReference) else {
                pending += 1
                continue
            }
            // Conditional: a concurrent user edit of the row wins.
            guard try databaseManager.bindPendingRunMapping(
                id: id, expectedReference: mapping.secretReference, to: result
            ) else { continue }
            switch result {
            case .bound: bound += 1
            case .needsRepick: needsRepick += 1
            }
        }
        return (bound, needsRepick, pending)
    }

    /// The binding `reference` resolves to now, or nil when its vault or item isn't synced yet.
    func binding(for reference: String) throws -> RunMappingBindingResult? {
        guard let parsed = RunSecretReference.parse(reference) else { return .needsRepick }
        let lookup = try databaseManager.reader.read { db in try Self.item(for: parsed, in: db) }
        switch lookup {
        case .notFound:
            return nil
        case .ambiguous:
            return .needsRepick
        case .found(let item):
            guard item.state == "Active",
                  let field = Self.field(named: parsed.field, in: item)
            else { return .needsRepick }
            return .bound(vaultId: item.vaultId, itemId: item.id, field: field, totpOutput: parsed.totp)
        }
    }

    // MARK: - Item

    private enum ItemLookup {
        case found(PassItem)
        case notFound
        case ambiguous
    }

    /// IDs only when both parts look like IDs; otherwise the exact (case-sensitive) vault name,
    /// then the exact item title within it. Several matches at either level are ambiguous.
    private static func item(for reference: RunSecretReference, in db: Database) throws -> ItemLookup {
        if reference.usesIDs {
            let vaults = try PassVault.filter(Column("shareId") == reference.vault).fetchAll(db)
            guard let vault = vaults.first else { return .notFound }
            guard vaults.count == 1 else { return .ambiguous }
            guard let item = try PassItem.fetchOne(db, key: reference.item) else { return .notFound }
            // The share names a different vault than the item lives in: Pass CLI would fail.
            return item.vaultId == vault.id ? .found(item) : .ambiguous
        }
        let vaults = try PassVault.fetchAll(db).filter { $0.name == reference.vault }
        guard let vault = vaults.first else { return .notFound }
        guard vaults.count == 1 else { return .ambiguous }
        let items = try PassItem
            .filter(Column("vaultId") == vault.id)
            .fetchAll(db)
            .filter { $0.title == reference.item }
        guard let item = items.first else { return .notFound }
        return items.count == 1 ? .found(item) : .ambiguous
    }

    // MARK: - Field

    /// The one listed field Pass CLI could mean by `name`: its name or alias compared without
    /// case, or, as Pass CLI's fallback does, its part after the last `.`. An unqualified name
    /// that matches several fields either way is ambiguous. A qualified name never falls back,
    /// so it can't bind to a same-named field outside a section the app doesn't decode.
    private static func field(named name: String, in item: PassItem) -> RunItemField? {
        let query = name.lowercased()
        let candidates = RunFieldCatalog.fields(for: item).map(\.field).filter { field in
            RunFieldCatalog.passCLINames(of: field, itemType: item.itemType).contains { passName in
                passName == query || unqualified(passName) == query
            }
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func unqualified(_ name: String) -> String {
        name.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? name
    }
}

import Foundation
import GRDB

nonisolated enum RunProfileError: Error, LocalizedError, Equatable {
    case reservedSlug

    var errorDescription: String? {
        switch self {
        case .reservedSlug:
            return String(localized: "The slug \"\(RunProxyProbeConstants.reservedPingSlug)\" is reserved for internal health checks. Choose a different slug.")
        }
    }
}

// MARK: - Run Profiles

nonisolated extension DatabaseManager {
    func allRunProfiles() throws -> [RunProfile] {
        try reader.read { db in
            try RunProfile.order(Column("name").asc).fetchAll(db)
        }
    }

    func findRunProfile(slug: String) throws -> RunProfile? {
        try reader.read { db in
            try RunProfile.filter(Column("slug") == slug).fetchOne(db)
        }
    }

    func saveRunProfile(_ profile: RunProfile, mappings: [RunProfileEnvMapping]) throws -> RunProfile {
        guard profile.slug != RunProxyProbeConstants.reservedPingSlug else {
            throw RunProfileError.reservedSlug
        }
        return try writer.write { db in
            var saved = profile
            if saved.id == nil {
                try saved.insert(db)
                saved.id = db.lastInsertedRowID
            } else {
                try saved.update(db)
            }
            let profileId = saved.id!
            try Self.saveEnvMappings(mappings, profileId: profileId, in: db)
            return saved
        }
    }

    /// Writes per row so that an untouched mapping keeps its identity and binding: rows with a
    /// known `id` are updated, others inserted, and the profile's remaining rows deleted.
    private static func saveEnvMappings(
        _ mappings: [RunProfileEnvMapping],
        profileId: Int64,
        in db: Database
    ) throws {
        let ofProfile = RunProfileEnvMapping.filter(Column("profileId") == profileId)
        let existingIDs = try Set(Int64.fetchAll(db, ofProfile.select(Column("id"))))
        let keptIDs = existingIDs.intersection(mappings.compactMap(\.id))
        try ofProfile.filter(!keptIDs.contains(Column("id"))).deleteAll(db)
        for mapping in mappings {
            var row = RunProfileEnvMapping(
                id: mapping.id.flatMap { keptIDs.contains($0) ? $0 : nil },
                profileId: profileId,
                envVariable: mapping.envVariable,
                secretReference: mapping.secretReference,
                state: mapping.state,
                vaultId: mapping.vaultId,
                itemId: mapping.itemId,
                field: mapping.field,
                totpOutput: mapping.totpOutput
            )
            if row.id == nil {
                try row.insert(db)
            } else {
                try row.update(db)
            }
        }
    }

    func deleteRunProfile(id: Int64) throws {
        _ = try writer.write { db in
            try RunProfile.deleteOne(db, key: id)
        }
    }

    func envMappings(forProfileId profileId: Int64) throws -> [RunProfileEnvMapping] {
        try reader.read { db in
            try RunProfileEnvMapping
                .filter(Column("profileId") == profileId)
                .order(Column("id"))
                .fetchAll(db)
        }
    }

    /// Whether synced metadata lists the item as active in that vault. Metadata only. A trashed,
    /// deleted, unsynced or moved item is not, so a binding to it must be picked again.
    func isActiveRunItem(itemId: String, vaultId: String) throws -> Bool {
        try reader.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM items WHERE id = ? AND vaultId = ? AND state = 'Active')",
                arguments: [itemId, vaultId]
            ) ?? false
        }
    }

    /// The subset of `keys` whose item synced metadata lists as active in that vault, in one read.
    /// Metadata only.
    func activeRunItems(
        among keys: Set<PreparedRunEnvironment.ItemKey>
    ) throws -> Set<PreparedRunEnvironment.ItemKey> {
        guard !keys.isEmpty else { return [] }
        let itemIds = Array(Set(keys.map(\.itemId)))
        return try reader.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, vaultId FROM items
                    WHERE state = 'Active' AND id IN (\(databaseQuestionMarks(count: itemIds.count)))
                    """,
                arguments: StatementArguments(itemIds)
            )
            let active = Set(rows.map { PreparedRunEnvironment.ItemKey(vaultId: $0["vaultId"], itemId: $0["id"]) })
            return keys.intersection(active)
        }
    }

    func pendingRunMappings() throws -> [RunProfileEnvMapping] {
        try reader.read { db in
            try RunProfileEnvMapping
                .filter(Column("state") == RunMappingState.pending.rawValue)
                .order(Column("id"))
                .fetchAll(db)
        }
    }

    /// Applies `result` only while the row is still pending with the reference it was computed
    /// from, so a concurrent user edit wins. Returns whether the row changed.
    func bindPendingRunMapping(
        id: Int64,
        expectedReference: String,
        to result: RunMappingBindingResult
    ) throws -> Bool {
        let assignments: [ColumnAssignment]
        switch result {
        case let .bound(vaultId, itemId, field, totpOutput):
            assignments = [
                Column("state").set(to: RunMappingState.bound.rawValue),
                Column("vaultId").set(to: vaultId),
                Column("itemId").set(to: itemId),
                Column("fieldJSON").set(to: try RunProfileEnvMapping.fieldJSON(field)),
                Column("totpOutput").set(to: totpOutput?.rawValue)
            ]
        case .needsRepick:
            assignments = [Column("state").set(to: RunMappingState.needsRepick.rawValue)]
        }
        return try writer.write { db in
            try RunProfileEnvMapping
                .filter(Column("id") == id)
                .filter(Column("state") == RunMappingState.pending.rawValue)
                .filter(Column("secretReference") == expectedReference)
                .updateAll(db, assignments) > 0
        }
    }
}

// MARK: - Run Auth Decisions

nonisolated extension DatabaseManager {
    func findValidRunDecision(
        appIdentifier: String,
        identity: RunAuthorizationIdentity,
        profileSlug: String
    ) throws -> RunAuthDecision? {
        try reader.read { db in
            try RunAuthDecision
                .filter(Column("appIdentifier") == appIdentifier)
                .filter(Column("profileSlug") == profileSlug)
                .filter(Column("matchType") == identity.matchType.rawValue)
                .filter(Column("matchValue") == identity.matchValue)
                .filter(Column("expiresAt") == nil || Column("expiresAt") > Date())
                .fetchOne(db)
        }
    }

    func saveRunDecision(
        appIdentifier: String,
        scope: RunAuthorizationScope,
        profileSlug: String,
        expiresAt: Date?,
        allowed: Bool,
        appTeamID: String? = nil
    ) throws {
        try writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO runAuthDecisions
                        (matchType, matchValue, commandText, appIdentifier, profileSlug, expiresAt, allowed, appTeamID)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(appIdentifier, profileSlug, matchType, matchValue) DO UPDATE SET
                        commandText = excluded.commandText,
                        expiresAt = excluded.expiresAt,
                        allowed = excluded.allowed,
                        appTeamID = excluded.appTeamID
                    """,
                arguments: [
                    scope.identity.matchType.rawValue, scope.identity.matchValue, scope.label,
                    appIdentifier, profileSlug, expiresAt, allowed, appTeamID
                ]
            )
        }
    }

    func allRunAuthDecisions() throws -> [RunAuthDecision] {
        try reader.read { db in
            try RunAuthDecision
                .filter(Column("expiresAt") == nil || Column("expiresAt") > Date())
                .order(sql: "(expiresAt IS NULL) ASC, expiresAt ASC")
                .fetchAll(db)
        }
    }

    func removeRunAuthDecision(id: Int64) throws {
        _ = try writer.write { db in
            try RunAuthDecision.deleteOne(db, key: id)
        }
    }

    func cleanupExpiredRunDecisions() throws {
        _ = try writer.write { db in
            try RunAuthDecision
                .filter(Column("expiresAt") != nil && Column("expiresAt") <= Date())
                .deleteAll(db)
        }
    }
}

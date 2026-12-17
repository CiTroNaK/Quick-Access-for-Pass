import GRDB

nonisolated extension DatabaseManager {
    /// Adds Pass CLI 2.7.1+ account-wide last use as nullable, non-secret usage metadata.
    /// Existing rows stay unknown until the next sync; no other row, snapshot or key is touched.
    static func registerPassUsageMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v18") { db in
            try db.alter(table: "items") { table in
                table.add(column: "passLastUsedAt", .datetime)
            }
        }
    }
}

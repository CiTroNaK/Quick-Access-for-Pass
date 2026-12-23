import GRDB

nonisolated extension DatabaseManager {
    /// Adds the binding of a Run mapping to a stable item identity and field. Rows without a
    /// `pass://` reference are literal values; the rest wait to be bound. Nothing else is touched.
    static func registerRunBindingMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v20") { db in
            try db.alter(table: "runProfileEnvMappings") { table in
                table.add(column: "state", .text).notNull().defaults(to: "pending")
                table.add(column: "vaultId", .text)
                table.add(column: "itemId", .text)
                table.add(column: "fieldJSON", .text)
                table.add(column: "totpOutput", .text)
            }
            try db.execute(sql: """
                UPDATE runProfileEnvMappings SET state = 'literal'
                WHERE secretReference NOT LIKE '%pass://%'
                """)
        }
    }
}

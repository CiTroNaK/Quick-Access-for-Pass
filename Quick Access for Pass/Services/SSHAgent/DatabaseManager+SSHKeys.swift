import Foundation
import GRDB

/// One SSH key item as the built-in SSH agent and Settings see it. Metadata only.
nonisolated struct SSHKeyListing: Sendable, Equatable, Identifiable {
    var id: String { itemID }

    let itemID: String
    let vaultID: String
    let shareID: String
    let vaultName: String
    let title: String
    let modifyTime: Date
    /// SSH wire format. Nil when unknown: not synced since v19, or unreadable.
    let publicKey: Data?
    let isSupported: Bool
}

nonisolated extension DatabaseManager {
    /// Active SSH key items in the named vaults (an empty set allows all), ordered by title.
    func sshKeyListings(vaultNames: Set<String>) throws -> [SSHKeyListing] {
        try reader.read { db in
            try Self.fetchSSHKeyListings(itemID: nil, vaultNames: vaultNames, in: db)
        }
    }

    /// Nil when the item is missing, not an active SSH key, or in a filtered-out vault.
    func sshKeyListing(itemID: String, vaultNames: Set<String>) throws -> SSHKeyListing? {
        try reader.read { db in
            try Self.fetchSSHKeyListings(itemID: itemID, vaultNames: vaultNames, in: db).first
        }
    }

    private static func fetchSSHKeyListings(
        itemID: String?, vaultNames: Set<String>, in db: Database
    ) throws -> [SSHKeyListing] {
        var sql = """
            SELECT i.id, i.vaultId, v.shareId, v.name, i.title, i.modifyTime, i.sshPublicKey, i.sshKeySupported
            FROM items i
            JOIN vaults v ON v.id = i.vaultId
            WHERE i.state = 'Active' AND i.itemType = ?
            """
        var arguments: StatementArguments = [ItemType.sshKey.rawValue]
        if let itemID {
            sql += " AND i.id = ?"
            arguments += [itemID]
        }
        if !vaultNames.isEmpty {
            sql += " AND v.name IN (\(databaseQuestionMarks(count: vaultNames.count)))"
            arguments += StatementArguments(Array(vaultNames))
        }
        sql += " ORDER BY i.title COLLATE NOCASE, i.id"
        return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
            SSHKeyListing(
                itemID: row["id"], vaultID: row["vaultId"], shareID: row["shareId"], vaultName: row["name"],
                title: row["title"], modifyTime: row["modifyTime"], publicKey: row["sshPublicKey"],
                isSupported: row["sshKeySupported"]
            )
        }
    }
}

import Foundation
import GRDB
import Testing
@testable import Quick_Access_for_Pass

@Suite("SSH key metadata")
struct SSHKeyMetadataTests {
    private static let date = Date(timeIntervalSince1970: 1_790_000_000)

    private static func publicBlob(_ base64: String) throws -> Data {
        try #require(Data(base64Encoded: base64))
    }

    private static func sshKeyItem(privateKey: String, publicKey: String = "") throws -> CLIItem {
        let content: [String: Any] = ["SshKey": ["private_key": privateKey, "public_key": publicKey]]
        let contentJSON = String(decoding: try JSONSerialization.data(withJSONObject: content), as: UTF8.self)
        let json = """
            {"id":"key-item","share_id":"share","vault_id":"vault","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"Deploy key","note":"","item_uuid":"u","content":\(contentJSON),
              "extra_fields":[]}}
            """
        return try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
    }

    private static func item(
        _ id: String, title: String? = nil, vault: String = "vault", type: ItemType = .sshKey,
        state: String = "Active", key: Data? = Data([0x01]), supported: Bool = true
    ) -> PassItem {
        PassItem(id: id, vaultId: vault, title: title ?? id, itemType: type, subtitle: "", url: nil,
                 hasTOTP: false, state: state, createTime: date, modifyTime: date, useCount: 0,
                 lastUsedAt: nil, sshPublicKey: key, sshKeySupported: supported)
    }

    private static func database() throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([
            PassVault(id: "vault", name: "Work", shareId: "share"),
            PassVault(id: "other", name: "Home", shareId: "share2")
        ])
        return database
    }

    // MARK: - Derivation

    @Test("sync stores the public key from the private key header, public_key text or PEM key")
    func publicKeyDerivation() throws {
        let header = PassItem(from: try Self.sshKeyItem(privateKey: SSHKeyFixtures.encGcmPrivate), vaultId: "vault")
        #expect(header.sshPublicKey == (try Self.publicBlob(SSHKeyFixtures.encGcmPublicBase64)))
        #expect(header.sshKeySupported)

        let text = PassItem(from: try Self.sshKeyItem(
            privateKey: "unparsable", publicKey: "ssh-ed25519 \(SSHKeyFixtures.ed25519PublicBase64) comment"
        ), vaultId: "vault")
        #expect(text.sshPublicKey == (try Self.publicBlob(SSHKeyFixtures.ed25519PublicBase64)))
        #expect(!text.sshKeySupported)

        let pem = PassItem(from: try Self.sshKeyItem(privateKey: SSHKeyFixtures.rsaPkcs8Private), vaultId: "vault")
        #expect(pem.sshPublicKey == (try Self.publicBlob(SSHKeyFixtures.rsaPublicBase64)))
        #expect(pem.sshKeySupported)

        let none = PassItem(from: try Self.sshKeyItem(privateKey: "unparsable", publicKey: "garbage"), vaultId: "vault")
        #expect(none.sshPublicKey == nil)
        #expect(!none.sshKeySupported)
    }

    @Test("the public key and supported flag are stored and cleared again")
    func columnsRoundTrip() throws {
        let database = try Self.database()
        try database.upsertItems([Self.item("key", key: Data([0x07]), supported: true)])
        let stored = try #require(try database.allActiveItems().first)
        #expect(stored.sshPublicKey == Data([0x07]))
        #expect(stored.sshKeySupported)

        try database.upsertItems([Self.item("key", key: nil, supported: false)])
        let cleared = try #require(try database.allActiveItems().first)
        #expect(cleared.sshPublicKey == nil)
        #expect(!cleared.sshKeySupported)
    }

    // MARK: - Listings

    @Test("listings hold active SSH key items, filtered by vault name and ordered by title then id")
    func listings() throws {
        let database = try Self.database()
        try database.upsertItems([
            Self.item("2", title: "beta"), Self.item("1", title: "Beta"),
            Self.item("home", title: "alpha", vault: "other"),
            Self.item("no-key", title: "gamma", key: nil, supported: false),
            Self.item("trashed", state: "Trashed"), Self.item("login", type: .login)
        ])
        #expect(try database.sshKeyListings(vaultNames: []).map(\.id) == ["home", "1", "2", "no-key"])
        let work = try database.sshKeyListings(vaultNames: ["Work"])
        #expect(work.map(\.id) == ["1", "2", "no-key"])
        #expect(work.first == SSHKeyListing(
            itemID: "1", vaultID: "vault", shareID: "share", vaultName: "Work", title: "Beta",
            modifyTime: Self.date, publicKey: Data([0x01]), isSupported: true
        ))
        #expect(work.last?.publicKey == nil)
        #expect(work.last?.isSupported == false)
        #expect(try database.sshKeyListings(vaultNames: ["Missing"]).isEmpty)
    }

    @Test("a single listing respects type, state and the vault filter")
    func singleListing() throws {
        let database = try Self.database()
        try database.upsertItems([
            Self.item("work"), Self.item("home", vault: "other"),
            Self.item("trashed", state: "Trashed"), Self.item("login", type: .login)
        ])
        #expect(try database.sshKeyListing(itemID: "work", vaultNames: [])?.itemID == "work")
        #expect(try database.sshKeyListing(itemID: "work", vaultNames: ["Work"])?.vaultName == "Work")
        #expect(try database.sshKeyListing(itemID: "home", vaultNames: ["Work"]) == nil)
        #expect(try database.sshKeyListing(itemID: "trashed", vaultNames: []) == nil)
        #expect(try database.sshKeyListing(itemID: "login", vaultNames: []) == nil)
        #expect(try database.sshKeyListing(itemID: "missing", vaultNames: []) == nil)
    }

    // MARK: - Usage-like columns

    @Test("a key-only change rewrites those columns without a source change",
          arguments: [(Data?.some(Data([0x07])), false), (Data?.none, true)])
    func keyOnlyChange(key: Data?, supported: Bool) throws {
        let database = try Self.database()
        let vault = PassVault(id: "vault", name: "Work", shareId: "share")
        _ = try database.syncMetadata(vaults: [vault], items: [Self.item("key", key: nil, supported: false)],
                                      descriptors: [])
        try database.recordUsage(itemId: "key")
        try database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO offlineItems (itemId, vaultId, selectedAt, cacheStatus, metadataGeneration)
                VALUES ('key', 'vault', ?, 'pending', 'original')
                """, arguments: [Self.date])
        }

        _ = try database.syncMetadata(vaults: [vault], items: [Self.item("key", key: key, supported: supported)],
                                      descriptors: [])

        let stored = try #require(try database.allActiveItems().first)
        #expect(stored.sshPublicKey == key)
        #expect(stored.sshKeySupported == supported)
        #expect(stored.useCount == 1)
        let generation = try database.reader.read {
            try String.fetchOne($0, sql: "SELECT metadataGeneration FROM offlineItems")
        }
        #expect(generation == "original")
        let changed = try database.writer.write { db in
            let existing = Dictionary(uniqueKeysWithValues: try PassItem.fetchAll(db).map { ($0.id, $0) })
            return try DatabaseManager.writeChangedItems(
                [Self.item("key", key: Data([0x09]), supported: true)], existing: existing, in: db
            )
        }
        #expect(changed.isEmpty)
    }

    // MARK: - Migration

    @Test("v19 adds the two columns without touching existing rows")
    func migration() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE items (id TEXT PRIMARY KEY, title TEXT)")
            try db.execute(sql: "INSERT INTO items (id, title) VALUES ('a', 'Synthetic')")
        }
        var migrator = DatabaseMigrator()
        DatabaseManager.registerSSHPublicKeyMigration(&migrator)
        try migrator.migrate(queue)
        try queue.read { (db: Database) throws in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT * FROM items"))
            #expect(row["title"] as String == "Synthetic")
            #expect(row["sshPublicKey"] as Data? == nil)
            #expect(row["sshKeySupported"] as Bool == false)
            #expect(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") == ["v19"])
        }
    }
}

import Foundation
import GRDB
import Testing
@testable import Quick_Access_for_Pass

@Suite("Pass CLI account-wide last use time")
struct PassLastUseTimeTests {
    private static func cliItem(lastUseTime: String?) throws -> CLIItem {
        let usage = lastUseTime.map { #""last_use_time":\#($0),"# } ?? ""
        let json = """
            {"id":"item","share_id":"share","vault_id":"vault","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",\(usage)"pinned":false,
             "content":{"title":"Synthetic","note":"","item_uuid":"uuid","content":{"Note":null},"extra_fields":[]}}
            """
        return try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
    }

    private static func item(
        _ id: String, title: String, useCount: Int = 0, lastUsedAt: Date? = nil, passLastUsedAt: Date? = nil
    ) -> PassItem {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        return PassItem(id: id, vaultId: "vault", title: title, itemType: .login, subtitle: "", url: nil,
                        hasTOTP: false, state: "Active", createTime: created, modifyTime: created,
                        useCount: useCount, lastUsedAt: lastUsedAt, passLastUsedAt: passLastUsedAt)
    }

    private static func database() throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([PassVault(id: "vault", name: "Vault", shareId: "share")])
        return database
    }

    @Test("decodes the CLI's UTC civil last use time into item metadata")
    func decodesLastUseTime() throws {
        let cli = try Self.cliItem(lastUseTime: #""2026-10-02T08:30:00""#)
        #expect(cli.lastUseTime == "2026-10-02T08:30:00")
        let item = PassItem(from: cli, vaultId: "vault")
        #expect(item.passLastUsedAt == Date(timeIntervalSince1970: 1_790_929_800))
    }

    @Test("absent, null or malformed last use stays unknown and keeps the item", arguments: [nil, "null", "42", #""soon""#])
    func unknownLastUseTime(raw: String?) throws {
        let cli = try Self.cliItem(lastUseTime: raw)
        #expect(PassItem(from: cli, vaultId: "vault").passLastUsedAt == nil)
    }

    @Test("last use is never encoded, so snapshots and list/view agreement ignore it")
    func lastUseTimeIsNotEncoded() throws {
        let used = try Self.cliItem(lastUseTime: #""2026-10-02T08:30:00""#)
        let unused = try Self.cliItem(lastUseTime: nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(used)
        let text = try #require(String(bytes: encoded, encoding: .utf8))
        #expect(!text.contains("last_use"))
        #expect(encoded == (try encoder.encode(unused)))
    }

    @Test("a last-use-only change updates the column without counting as a source change")
    func lastUseOnlyChangeIsNotSourceChange() throws {
        let database = try Self.database()
        try database.upsertItems([Self.item("item", title: "Synthetic")])
        let used = Date(timeIntervalSince1970: 1_790_929_800)
        let changed = try database.writer.write { db in
            let existing = Dictionary(uniqueKeysWithValues: try PassItem.fetchAll(db).map { ($0.id, $0) })
            return try DatabaseManager.writeChangedItems(
                [Self.item("item", title: "Synthetic", passLastUsedAt: used)], existing: existing, in: db
            )
        }
        #expect(changed.isEmpty)
        #expect(try database.allActiveItems().first?.passLastUsedAt == used)
    }

    @Test("a source change keeps local usage and takes the incoming last use")
    func sourceChangeKeepsLocalUsage() throws {
        let database = try Self.database()
        let local = Date(timeIntervalSince1970: 1_790_000_000)
        try database.upsertItems([Self.item("item", title: "Old", useCount: 3, lastUsedAt: local)])
        let used = Date(timeIntervalSince1970: 1_790_929_800)
        try database.upsertItems([Self.item("item", title: "New", passLastUsedAt: used)])
        let stored = try #require(try database.allActiveItems().first)
        #expect(stored.title == "New")
        #expect(stored.useCount == 3)
        #expect(stored.lastUsedAt == local)
        #expect(stored.passLastUsedAt == used)
    }

    @Test("last use time never changes ranking; use count, FTS rank and title decide")
    func lastUseTimeDoesNotAffectRanking() throws {
        let database = try Self.database()
        let recent = Date(timeIntervalSince1970: 1_790_900_000)
        try database.upsertItems([
            Self.item("b", title: "Alpha b", lastUsedAt: recent, passLastUsedAt: recent),
            Self.item("a", title: "Alpha a"),
            Self.item("frequent", title: "Alpha frequent", useCount: 2),
            Self.item("weak", title: "Mortgage statements archive bank", passLastUsedAt: recent),
            Self.item("strong", title: "Bank")
        ])
        #expect(try database.allActiveItems().map(\.id).prefix(3) == ["frequent", "a", "b"])
        #expect(try database.searchItems(query: "alpha").map(\.id) == ["frequent", "a", "b"])
        #expect(try database.searchItems(query: "bank").map(\.id) == ["strong", "weak"])
    }

    @Test("most recent use picks whichever source is newer")
    func mostRecentUse() {
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        #expect(Self.item("a", title: "a").mostRecentUseAt == nil)
        #expect(Self.item("a", title: "a", lastUsedAt: older).mostRecentUseAt == older)
        #expect(Self.item("a", title: "a", passLastUsedAt: newer).mostRecentUseAt == newer)
        #expect(Self.item("a", title: "a", lastUsedAt: newer, passLastUsedAt: older).mostRecentUseAt == newer)
        #expect(Self.item("a", title: "a", lastUsedAt: older, passLastUsedAt: newer).mostRecentUseAt == newer)
    }

    @Test("detail header text is localized in the view locale", arguments: ["en", "cs"])
    func lastUsedTextIsLocalized(language: String) {
        let now = Date(timeIntervalSince1970: 1_790_929_800)
        let text = ItemDetailView.lastUsedText(
            for: now.addingTimeInterval(-3 * 86_400), relativeTo: now, locale: Locale(identifier: language)
        )
        #expect(text.hasPrefix(language == "cs" ? "Naposledy použito " : "Last used "))
        // A clock skewed future time never reads as "in 5 minutes".
        let future = ItemDetailView.lastUsedText(for: now.addingTimeInterval(300), relativeTo: now,
                                                 locale: Locale(identifier: language))
        #expect(future.hasPrefix(language == "cs" ? "Naposledy použito " : "Last used "))
    }

    @Test("v18 is additive and leaves existing usage unknown")
    func migrationIsAdditive() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE items (id TEXT PRIMARY KEY, title TEXT, useCount INTEGER, lastUsedAt DATETIME);
                INSERT INTO items VALUES ('item', 'Synthetic', 2, '2026-10-01 12:00:00.000');
                """)
        }
        var migrator = DatabaseMigrator()
        DatabaseManager.registerPassUsageMigration(&migrator)
        try migrator.migrate(queue)
        try queue.read { (db: Database) throws in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT * FROM items"))
            #expect(row["title"] as String == "Synthetic")
            #expect(row["useCount"] as Int == 2)
            #expect(row["lastUsedAt"] as String == "2026-10-01 12:00:00.000")
            #expect(row["passLastUsedAt"] as String? == nil)
            #expect(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") == ["v18"])
        }
    }

    @Test("fresh databases register all eighteen migrations")
    func freshSchema() throws {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.reader.read { (db: Database) throws in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM grdb_migrations") == 18)
            #expect(try db.columns(in: "items").contains { $0.name == "passLastUsedAt" })
        }
    }
}

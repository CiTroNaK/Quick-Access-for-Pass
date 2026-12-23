import Foundation
import Testing
@testable import Quick_Access_for_Pass

@MainActor
@Suite("SSH keys list model")
struct SSHKeysListModelTests {
    private static let date = Date(timeIntervalSince1970: 1_790_000_000)

    private static func item(
        _ id: String, title: String? = nil, vault: String = "vault", key: Data? = Data([0x01]), supported: Bool = true
    ) -> PassItem {
        PassItem(id: id, vaultId: vault, title: title ?? id, itemType: .sshKey, subtitle: "", url: nil,
                 hasTOTP: false, state: "Active", createTime: date, modifyTime: date, useCount: 0,
                 lastUsedAt: nil, sshPublicKey: key, sshKeySupported: supported)
    }

    private static func database(_ items: [PassItem]) throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([
            PassVault(id: "vault", name: "Work", shareId: "share"),
            PassVault(id: "other", name: "Home", shareId: "share2")
        ])
        try database.upsertItems(items)
        return database
    }

    private static func rows(_ model: SSHKeysListModel) throws -> [SSHKeysListModel.Row] {
        guard case .loaded(let rows) = model.state else {
            Issue.record("Expected loaded rows, got \(model.state)")
            return []
        }
        return rows
    }

    @Test("availability follows key support and the cached copy")
    func availability() async throws {
        let database = try Self.database([
            Self.item("cached"), Self.item("live"),
            Self.item("unsupported", supported: false), Self.item("no-key", key: nil)
        ])
        let model = SSHKeysListModel(database: database, resolver: FakeCachedResolver(usable: ["cached", "unsupported", "no-key"]))
        #expect(model.state == .loading)

        await model.load(vaultNames: [])

        let byID = Dictionary(uniqueKeysWithValues: try Self.rows(model).map { ($0.id, $0.availability) })
        #expect(byID == ["cached": .offline, "live": .online, "unsupported": .unsupported, "no-key": .unsupported])
    }

    @Test("the vault filter is respected and no matching key is empty")
    func vaultFilter() async throws {
        let database = try Self.database([Self.item("work"), Self.item("home", vault: "other")])
        let model = SSHKeysListModel(database: database, resolver: FakeCachedResolver())

        await model.load(vaultNames: ["Home"])
        let rows = try Self.rows(model)
        #expect(rows.map(\.id) == ["home"])
        #expect(rows.map(\.vaultName) == ["Home"])

        await model.load(vaultNames: ["Missing"])
        #expect(model.state == .empty)
    }

    @Test("without a resolver supported keys need Pass CLI")
    func missingResolver() async throws {
        let model = SSHKeysListModel(database: try Self.database([Self.item("key")]), resolver: nil)
        await model.load(vaultNames: [])
        #expect(try Self.rows(model).map(\.availability) == [.online])
    }

    @Test("duplicate titles keep distinct rows")
    func duplicateTitles() async throws {
        let database = try Self.database([Self.item("1", title: "Deploy"), Self.item("2", title: "Deploy")])
        let model = SSHKeysListModel(database: database, resolver: FakeCachedResolver(usable: ["2"]))

        await model.load(vaultNames: [])

        let rows = try Self.rows(model)
        #expect(rows.map(\.id) == ["1", "2"])
        #expect(rows.map(\.title) == ["Deploy", "Deploy"])
        #expect(rows.map(\.availability) == [.online, .offline])
    }

    @Test("a late result from a superseded load is dropped")
    func supersededLoad() async throws {
        let database = try Self.database([Self.item("work"), Self.item("home", vault: "other")])
        let resolver = GatedCachedResolver(gatedItemID: "work")
        let model = SSHKeysListModel(database: database, resolver: resolver)

        let first = Task { await model.load(vaultNames: ["Work"]) }
        await resolver.waitUntilGated()
        await model.load(vaultNames: ["Home"])
        #expect(try Self.rows(model).map(\.id) == ["home"])

        await resolver.open()
        await first.value
        #expect(try Self.rows(model).map(\.id) == ["home"])
    }

    @Test(arguments: [0, 1, 2, 5])
    func summaryUsesPluralForms(count: Int) {
        let english = Locale(identifier: "en"), czech = Locale(identifier: "cs")
        #expect(SSHKeysLocalization.summary(total: count, offline: count, locale: english)
            == "\(count) \(count == 1 ? "key" : "keys"), \(count) available offline")
        let keys = count == 1 ? "klíč" : (2...4).contains(count) ? "klíče" : "klíčů"
        let available = count == 1 ? "dostupný" : (2...4).contains(count) ? "dostupné" : "dostupných"
        #expect(SSHKeysLocalization.summary(total: count, offline: count, locale: czech)
            == "\(count) \(keys), \(count) \(available) offline")
    }

    @Test("each summary number picks its own plural form")
    func summaryNumbersAreIndependent() {
        #expect(SSHKeysLocalization.summary(total: 5, offline: 1, locale: Locale(identifier: "cs"))
            == "5 klíčů, 1 dostupný offline")
        #expect(SSHKeysLocalization.summary(total: 1, offline: 0, locale: Locale(identifier: "en"))
            == "1 key, 0 available offline")
    }

    @Test(arguments: ["en", "cs"])
    func fixedCopyIsTranslated(language: String) {
        let czech = language == "cs"
        let locale = Locale(identifier: language)
        let expected: [(SSHKeysListModel.Availability, String)] = [
            (.offline, czech ? "Dostupný offline" : "Available offline"),
            (.online, czech ? "Vyžaduje Pass CLI" : "Needs Pass CLI"),
            (.unsupported, czech ? "Nepodporovaný typ klíče" : "Unsupported key type")
        ]
        for (availability, text) in expected {
            #expect(SSHKeysLocalization.text(availability.label, locale: locale) == text)
        }
    }
}

private nonisolated struct FakeCachedResolver: CachedSecretItemResolving {
    var usable: Set<String> = []

    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? { nil }
    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool { usable.contains(itemId) }
}

/// Suspends the lookup of one item until the test opens the gate.
private actor GatedCachedResolver: CachedSecretItemResolving {
    private let gatedItemID: String
    private var gate: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    init(gatedItemID: String) {
        self.gatedItemID = gatedItemID
    }

    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? { nil }

    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool {
        guard itemId == gatedItemID else { return false }
        await withCheckedContinuation { continuation in
            gate = continuation
            waiter?.resume()
            waiter = nil
        }
        return true
    }

    func waitUntilGated() async {
        guard gate == nil else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        gate?.resume()
        gate = nil
    }
}

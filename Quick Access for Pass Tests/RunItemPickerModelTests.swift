import Foundation
import Testing
@testable import Quick_Access_for_Pass

@MainActor
@Suite("Run item picker model")
struct RunItemPickerModelTests {
    private nonisolated static let date = Date(timeIntervalSince1970: 1_790_000_000)

    nonisolated static func item(
        _ id: String,
        title: String? = nil,
        type: ItemType = .login,
        vault: String = "vault",
        state: String = "Active",
        fieldKeys: [FieldKey] = []
    ) -> PassItem {
        PassItem(id: id, vaultId: vault, title: title ?? id, itemType: type, subtitle: "", url: nil,
                 hasTOTP: false, state: state, createTime: date, modifyTime: date, useCount: 0,
                 lastUsedAt: nil, fieldKeys: fieldKeys)
    }

    static func database(_ items: [PassItem]) throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([
            PassVault(id: "vault", name: "Work", shareId: "share"),
            PassVault(id: "other", name: "Home", shareId: "share2")
        ])
        try database.upsertItems(items)
        return database
    }

    @Test("search lists only active items with vault names and offline flags")
    func activeOnly() async throws {
        let database = try Self.database([
            Self.item("live", title: "GitHub"),
            Self.item("trashed", title: "GitHub old", state: "Trashed"),
            Self.item("home", title: "GitHub home", vault: "other")
        ])
        let model = RunItemPickerModel(database: database, resolver: FakePickerCachedResolver(usable: ["home"]))
        model.query = "github"

        await model.search()

        #expect(Set(model.results.map(\.id)) == ["live", "home"])
        let byID = Dictionary(uniqueKeysWithValues: model.results.map { ($0.id, $0) })
        #expect(byID["live"]?.vaultName == "Work")
        #expect(byID["home"]?.vaultName == "Home")
        #expect(byID["home"].map(model.isOffline) == true)
        #expect(byID["live"].map(model.isOffline) == false)
    }

    @Test("search status tells an empty result from a failed search")
    func searchStatus() async throws {
        let model = RunItemPickerModel(database: try Self.database([]), resolver: nil)
        #expect(model.searchStatus == .idle)
        model.query = "nothing"
        await model.search()
        #expect(model.searchStatus == .completed)
        #expect(model.results.isEmpty)

        let failing = RunItemPickerModel(source: .init(
            items: { _ in throw CancellationError() },
            vaultNames: { [:] },
            isOffline: { _ in false }
        ))
        await failing.search()
        #expect(failing.searchStatus == .failed)
        #expect(failing.results.isEmpty)
    }

    @Test("search caps results")
    func capped() async throws {
        let items = (0..<(RunItemPickerModel.resultLimit + 5)).map { Self.item("item-\($0)", title: "Token \($0)") }
        let model = RunItemPickerModel(database: try Self.database(items), resolver: nil)

        await model.search()

        #expect(model.results.count == RunItemPickerModel.resultLimit)
    }

    @Test("a late result for an old query is dropped")
    func lateResultDropped() async throws {
        let gate = SearchGate()
        let model = RunItemPickerModel(source: .init(
            items: { query in
                if query == "old" { await gate.wait() }
                return [Self.item(query)]
            },
            vaultNames: { ["vault": "Work"] },
            isOffline: { _ in true }
        ))
        model.query = "old"
        let old = Task { await model.search() }
        await gate.waitUntilWaiting()

        model.query = "new"
        await model.search()
        #expect(model.results.map(\.id) == ["new"])

        await gate.open()
        await old.value
        #expect(model.results.map(\.id) == ["new"])
        #expect(model.results.first.map(model.isOffline) == true)
    }

    @Test("offline flags belong to the query that produced them")
    func offlineFlagsKeyedByQuery() async throws {
        let gate = SearchGate()
        let model = RunItemPickerModel(source: .init(
            items: { _ in [Self.item("same")] },
            vaultNames: { [:] },
            isOffline: { _ in
                await gate.wait()
                return true
            }
        ))
        model.query = "first"
        let first = Task { await model.search() }
        await gate.waitUntilWaiting()
        // Results are published before their offline flags.
        #expect(model.results.map(\.id) == ["same"])
        #expect(model.results.first.map(model.isOffline) == false)
        await gate.open()
        await first.value
        #expect(model.results.first.map(model.isOffline) == true)
    }

    @Test("select lists the item's fields in catalog order without values")
    func selectListsFields() throws {
        let item = Self.item("login", fieldKeys: [
            .sectionHeader(name: "Deploy"),
            .extra(path: .customSection(sectionIndex: 0, fieldIndex: 0), name: "token", isSensitive: true),
            .extra(path: .topLevel(fieldIndex: 0), name: "note2", isSensitive: false)
        ])
        let model = RunItemPickerModel(database: try Self.database([item]), resolver: nil)

        model.select(item)

        #expect(model.selected?.id == "login")
        #expect(model.fields == RunFieldCatalog.fields(for: item))
        #expect(model.fields.map(\.field).prefix(3) == [.standard(.title), .standard(.note), .standard(.username)])

        model.back()
        #expect(model.selected == nil)
        #expect(model.fields.isEmpty)
    }

    @Test("binding carries the TOTP output only for one-time code fields")
    func bindingTOTP() throws {
        let item = Self.item("login", vault: "other")
        let model = RunItemPickerModel(database: try Self.database([item]), resolver: nil)
        model.select(item)
        let totp = try #require(model.fields.first { $0.isTOTP })
        let password = try #require(model.fields.first { $0.field == .standard(.password) })

        #expect(model.binding(for: totp, totp: .uri) == RunPick(
            vaultId: "other", itemId: "login", field: .standard(.totp), totpOutput: .uri
        ))
        #expect(model.binding(for: totp, totp: .code)?.totpOutput == .code)
        #expect(model.binding(for: password, totp: .uri) == RunPick(
            vaultId: "other", itemId: "login", field: .standard(.password), totpOutput: nil
        ))
    }

    @Test("binding needs a selected item")
    func bindingWithoutSelection() throws {
        let model = RunItemPickerModel(database: try Self.database([]), resolver: nil)
        let option = RunFieldOption(field: .standard(.title), display: .standard(.title), isTOTP: false, isSensitive: false)
        #expect(model.binding(for: option, totp: .code) == nil)
    }
}

nonisolated struct FakePickerCachedResolver: CachedSecretItemResolving {
    var usable: Set<String> = []

    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? { nil }
    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool { usable.contains(itemId) }
}

/// Suspends callers until opened, and lets the test wait for the first caller.
private actor SearchGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            arrivalWaiters.forEach { $0.resume() }
            arrivalWaiters.removeAll()
        }
    }

    func waitUntilWaiting() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

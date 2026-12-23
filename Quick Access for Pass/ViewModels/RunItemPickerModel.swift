import Foundation
import Observation

/// A picked item and field for a Run mapping. Identifiers and the field name only, never values.
nonisolated struct RunPick: Sendable, Equatable {
    let vaultId: String
    let itemId: String
    let field: RunItemField
    /// Set only for one-time code fields.
    let totpOutput: RunTOTPOutput?
}

/// Metadata-only search and field listing for the Run mapping picker sheet.
@MainActor
@Observable
final class RunItemPickerModel {
    nonisolated struct Result: Sendable, Identifiable {
        let item: PassItem
        let vaultName: String

        var id: String { item.id }
    }

    /// Where results come from; injectable so tests can control timing.
    nonisolated struct Source: Sendable {
        let items: @Sendable (String) async throws -> [PassItem]
        let vaultNames: @Sendable () async throws -> [String: String]
        let isOffline: @Sendable (PassItem) async -> Bool
    }

    /// Offline flags with the query whose results they describe, so a slower lookup for an
    /// earlier query never marks the current results.
    private nonisolated struct OfflineFlags: Sendable {
        let query: String
        let itemIDs: Set<String>
    }

    /// Whether `results` describe a finished search; views show "no matches" only after one.
    nonisolated enum SearchStatus: Sendable, Equatable {
        case idle, completed, failed
    }

    nonisolated static let resultLimit = 50

    var query = ""
    private(set) var results: [Result] = []
    private(set) var selected: PassItem?
    private(set) var fields: [RunFieldOption] = []
    private(set) var searchStatus = SearchStatus.idle

    private var resultsQuery: String?
    private var offlineFlags: OfflineFlags?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let source: Source

    init(source: Source) {
        self.source = source
    }

    convenience init(database: DatabaseManager, resolver: (any CachedSecretItemResolving)?) {
        self.init(source: Source(
            items: { query in try SearchService(databaseManager: database).search(query: query) },
            vaultNames: {
                Dictionary(try database.allVaults().map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            },
            isOffline: { item in
                await resolver?.hasUsableCachedItem(itemId: item.id, vaultId: item.vaultId) == true
            }
        ))
    }

    func isOffline(_ result: Result) -> Bool {
        guard let offlineFlags, offlineFlags.query == resultsQuery else { return false }
        return offlineFlags.itemIDs.contains(result.id)
    }

    /// Searches for the current `query`. A newer search supersedes this one: its results, and
    /// offline flags, are dropped if they arrive late.
    func search() async {
        generation += 1
        let current = generation
        let query = query
        let found: [Result]
        do {
            found = try await Self.results(for: query, source: source)
        } catch {
            guard current == generation, !Task.isCancelled else { return }
            results = []
            resultsQuery = query
            searchStatus = .failed
            return
        }
        // A cancelled search (its query changed) publishes nothing, even before the next one starts.
        guard current == generation, !Task.isCancelled else { return }
        results = found
        resultsQuery = query
        searchStatus = .completed

        let offline = await Self.offlineItemIDs(found, source: source)
        guard current == generation, !Task.isCancelled else { return }
        offlineFlags = OfflineFlags(query: query, itemIDs: offline)
    }

    func select(_ item: PassItem) {
        selected = item
        fields = RunFieldCatalog.fields(for: item)
    }

    /// Returns from the field step to the results.
    func back() {
        selected = nil
        fields = []
    }

    /// `nil` until an item is selected.
    func binding(for option: RunFieldOption, totp: RunTOTPOutput) -> RunPick? {
        guard let selected else { return nil }
        return RunPick(
            vaultId: selected.vaultId,
            itemId: selected.id,
            field: option.field,
            totpOutput: option.isTOTP ? totp : nil
        )
    }

    @concurrent
    private nonisolated static func results(for query: String, source: Source) async throws -> [Result] {
        let items = try await source.items(query).filter { $0.state == "Active" }.prefix(resultLimit)
        let vaultNames = try await source.vaultNames()
        return items.map { Result(item: $0, vaultName: vaultNames[$0.vaultId] ?? "") }
    }

    @concurrent
    private nonisolated static func offlineItemIDs(_ results: [Result], source: Source) async -> Set<String> {
        var ids: Set<String> = []
        for result in results where await source.isOffline(result.item) {
            ids.insert(result.id)
        }
        return ids
    }
}

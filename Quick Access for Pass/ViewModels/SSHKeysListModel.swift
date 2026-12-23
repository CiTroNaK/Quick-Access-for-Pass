import Foundation
import Observation

/// Metadata-only presentation of the SSH keys and whether each one has an offline copy.
@MainActor
@Observable
final class SSHKeysListModel {
    nonisolated enum Availability: Sendable, Equatable {
        case offline, online, unsupported

        var label: LocalizedStringResource {
            switch self {
            case .offline: "Available offline"
            case .online: "Needs Pass CLI"
            case .unsupported: "Unsupported key type"
            }
        }
    }

    nonisolated struct Row: Sendable, Equatable, Identifiable {
        let id: String
        let title: String
        let vaultName: String
        let availability: Availability
    }

    nonisolated enum LoadState: Sendable, Equatable {
        case loading
        case loaded([Row])
        case empty
    }

    private(set) var state = LoadState.loading

    private let database: DatabaseManager
    private let resolver: (any CachedSecretItemResolving)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadTask: Task<[Row], any Error>?

    init(database: DatabaseManager, resolver: (any CachedSecretItemResolving)?) {
        self.database = database
        self.resolver = resolver
    }

    /// Supersedes any load still running. Earlier rows stay visible until the new ones are ready.
    func load(vaultNames: Set<String>) async {
        generation += 1
        let current = generation
        loadTask?.cancel()
        let task = Task { [database, resolver] in
            try await Self.rows(database: database, resolver: resolver, vaultNames: vaultNames)
        }
        loadTask = task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard current == generation, !Task.isCancelled else { return }
        switch result {
        case .success(let rows):
            state = rows.isEmpty ? .empty : .loaded(rows)
        case .failure:
            // A failed reload keeps the rows already shown.
            if state == .loading { state = .empty }
        }
    }

    @concurrent
    private nonisolated static func rows(
        database: DatabaseManager, resolver: (any CachedSecretItemResolving)?, vaultNames: Set<String>
    ) async throws -> [Row] {
        var rows: [Row] = []
        for key in try database.sshKeyListings(vaultNames: vaultNames) {
            try Task.checkCancellation()
            let availability: Availability
            if !key.isSupported || key.publicKey == nil {
                availability = .unsupported
            } else if await resolver?.hasUsableCachedItem(itemId: key.itemID, vaultId: key.vaultID) == true {
                availability = .offline
            } else {
                availability = .online
            }
            rows.append(Row(id: key.itemID, title: key.title, vaultName: key.vaultName, availability: availability))
        }
        // A cancelled cache lookup reports no copy, so such rows must not be published.
        try Task.checkCancellation()
        return rows
    }
}

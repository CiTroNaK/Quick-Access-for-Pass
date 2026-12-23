import Foundation

/// Why a Run profile's environment could not be prepared. Fixed categories only: the client
/// message built from it names the variable and nothing about the item, vault or field.
nonisolated enum RunResolutionFailure: String, Sendable {
    /// The mapping is pending, needs re-picking, or its stored binding is incomplete.
    case needsRepicking
    /// The item has no usable Offline Mode copy and Pass CLI cannot read it.
    case unavailable
    /// The bound field is missing, ambiguous, or an unreadable one-time code.
    case fieldMissing
    /// The profile maps the variable more than once, as profiles saved before bindings could.
    /// Re-picking cannot fix it; one of the rows must be removed or renamed.
    case duplicateVariable
}

nonisolated struct RunResolutionError: Error, Sendable, Equatable {
    let variable: String
    let failure: RunResolutionFailure
}

/// Prepares a Run profile's environment in the app, without `pass-cli run`.
///
/// Each bound item still active in its vault in synced metadata is read once: from its authorized
/// usable Offline Mode copy when one exists (never contacting Pass CLI), otherwise through Pass
/// CLI's `item view` when Pass CLI is healthy.
/// Every bound field is checked against the item in memory, so a failure is reported before any
/// prompt, but no value leaves the app until `PreparedRunEnvironment.release(validating:)`.
nonisolated struct RunMappingResolver: Sendable {
    let databaseManager: DatabaseManager
    let resolver: any SecretItemResolving
    let cachedResolver: any CachedSecretItemResolving
    /// Read live at each use, so a recovered Pass CLI is used again at once.
    let isPassCLIAvailable: @Sendable () async -> Bool
    let now: @Sendable () -> Date

    init(
        databaseManager: DatabaseManager,
        resolver: any SecretItemResolving,
        cachedResolver: any CachedSecretItemResolving,
        isPassCLIAvailable: @escaping @Sendable () async -> Bool,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.databaseManager = databaseManager
        self.resolver = resolver
        self.cachedResolver = cachedResolver
        self.isPassCLIAvailable = isPassCLIAvailable
        self.now = now
    }

    /// Throws `RunResolutionError` naming the first mapping that cannot be served, or
    /// `CancellationError`. `reused` are mappings whose cached values the caller will reuse: they
    /// are not read, but their items must still be active in their vaults, so a trashed or moved
    /// item stops releasing from the cache too.
    @concurrent func prepare(
        _ mappings: [RunProfileEnvMapping], reused: [RunProfileEnvMapping] = []
    ) async throws -> PreparedRunEnvironment {
        var literals: [String: String] = [:]
        var sources: [PreparedRunEnvironment.ItemKey: ResolvedSecret<CLIItem>] = [:]
        var order: [PreparedRunEnvironment.ItemKey] = []
        var bindings: [PreparedRunEnvironment.ItemKey: [PreparedRunEnvironment.Binding]] = [:]
        var seen: Set<String> = []
        // One value per variable: a duplicate is ambiguous and could mix sources. Checked before
        // any item is read.
        for mapping in mappings where !seen.insert(mapping.envVariable).inserted {
            throw RunResolutionError(variable: mapping.envVariable, failure: .duplicateVariable)
        }
        try requireActiveItems(reused)

        for mapping in mappings {
            try Task.checkCancellation()
            let variable = mapping.envVariable
            switch mapping.state {
            case .literal:
                literals[variable] = mapping.secretReference
                continue
            case .pending, .needsRepick:
                throw RunResolutionError(variable: variable, failure: .needsRepicking)
            case .bound:
                break
            }
            // Corrupted rows can load as bound without a complete binding.
            guard let vaultId = mapping.vaultId, let itemId = mapping.itemId, let field = mapping.field else {
                throw RunResolutionError(variable: variable, failure: .needsRepicking)
            }
            let key = PreparedRunEnvironment.ItemKey(vaultId: vaultId, itemId: itemId)
            let source: ResolvedSecret<CLIItem>
            if let fetched = sources[key] {
                source = fetched
            } else {
                try requireActiveItem(key, variable: variable)
                source = try await fetch(key, variable: variable)
                sources[key] = source
                order.append(key)
            }
            let binding = PreparedRunEnvironment.Binding(variable: variable, field: field, totp: mapping.totpOutput ?? .code)
            // Checks the field resolves; the value is discarded, never released here.
            do {
                _ = try binding.value(in: source.value, at: now())
            } catch {
                throw RunResolutionError(variable: variable, failure: .fieldMissing)
            }
            bindings[key, default: []].append(binding)
        }

        let groups = order.compactMap { key -> PreparedRunEnvironment.ItemGroup? in
            guard let source = sources[key], let fields = bindings[key] else { return nil }
            return PreparedRunEnvironment.ItemGroup(source: source, bindings: fields)
        }
        return PreparedRunEnvironment(literals: literals, groups: groups, now: now)
    }

    /// A binding is served only while synced metadata still lists its item as active in the bound
    /// vault, like the SSH agent's listing check. A trashed, deleted or moved item needs re-picking
    /// and is never read; its offline copy or Pass CLI could otherwise still serve it.
    private func requireActiveItem(_ key: PreparedRunEnvironment.ItemKey, variable: String) throws {
        let isActive: Bool
        do {
            isActive = try databaseManager.isActiveRunItem(itemId: key.itemId, vaultId: key.vaultId)
        } catch {
            throw RunResolutionError(variable: variable, failure: .unavailable)
        }
        guard isActive else {
            throw RunResolutionError(variable: variable, failure: .needsRepicking)
        }
    }

    /// The set-based form of `requireActiveItem` for reused cached values. Names the first reused
    /// variable whose item is no longer active in its bound vault.
    private func requireActiveItems(_ reused: [RunProfileEnvMapping]) throws {
        var keyed: [(variable: String, key: PreparedRunEnvironment.ItemKey)] = []
        for mapping in reused where mapping.state == .bound {
            guard let vaultId = mapping.vaultId, let itemId = mapping.itemId else {
                throw RunResolutionError(variable: mapping.envVariable, failure: .needsRepicking)
            }
            keyed.append((mapping.envVariable, .init(vaultId: vaultId, itemId: itemId)))
        }
        guard !keyed.isEmpty else { return }
        let active: Set<PreparedRunEnvironment.ItemKey>
        do {
            active = try databaseManager.activeRunItems(among: Set(keyed.map(\.key)))
        } catch {
            throw RunResolutionError(variable: keyed[0].variable, failure: .unavailable)
        }
        if let inactive = keyed.first(where: { !active.contains($0.key) }) {
            throw RunResolutionError(variable: inactive.variable, failure: .needsRepicking)
        }
    }

    /// A failed lookup counts as no usable copy, so Pass CLI can still serve the item. Cancellation
    /// propagates.
    private func usableOfflineCopy(_ key: PreparedRunEnvironment.ItemKey) async throws -> ResolvedSecret<CLIItem>? {
        do {
            return try await cachedResolver.resolveCachedItem(itemId: key.itemId, vaultId: key.vaultId)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func fetch(_ key: PreparedRunEnvironment.ItemKey, variable: String) async throws -> ResolvedSecret<CLIItem> {
        do {
            // A fresh, single-use offline capability; never contacts Pass CLI.
            if let cached = try await usableOfflineCopy(key) {
                return cached
            }
            try Task.checkCancellation()
            guard await isPassCLIAvailable(),
                  let shareId = try databaseManager.vaultShareId(for: key.vaultId) else {
                throw RunResolutionError(variable: variable, failure: .unavailable)
            }
            return try await resolver.resolveItem(
                itemId: key.itemId, vaultId: key.vaultId, shareId: shareId, context: .ordinary
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw RunResolutionError(variable: variable, failure: .unavailable)
        }
    }
}

/// A Run environment whose items were read and checked but whose values were not released.
///
/// Immutable. Offline Mode copies carry single-use release capabilities, so `release` succeeds at
/// most once for an environment with offline items; prepare again for another request.
nonisolated final class PreparedRunEnvironment: Sendable {
    nonisolated struct ItemKey: Hashable, Sendable {
        let vaultId: String
        let itemId: String
    }

    nonisolated struct Binding: Sendable {
        let variable: String
        let field: RunItemField
        let totp: RunTOTPOutput

        /// A secret: never log it, persist it, or put it in an error.
        func value(in item: CLIItem, at date: Date) throws -> String {
            try RunFieldCatalog.value(of: field, totp: totp, in: item, at: date)
        }

        /// A one-time code is computed at release and never cached.
        func producesOneTimeCode(in item: CLIItem) -> Bool {
            RunFieldCatalog.producesOneTimeCode(field, totp: totp, in: item)
        }
    }

    nonisolated struct ItemGroup: Sendable {
        let source: ResolvedSecret<CLIItem>
        let bindings: [Binding]

        var isOffline: Bool { source.offlineCapability != nil }
    }

    private let literals: [String: String]
    private let groups: [ItemGroup]
    private let now: @Sendable () -> Date

    init(literals: [String: String], groups: [ItemGroup], now: @escaping @Sendable () -> Date) {
        self.literals = literals
        self.groups = groups
        self.now = now
    }

    /// Variables whose values came from Pass CLI rather than an Offline Mode copy, excluding
    /// one-time codes. Only these may be kept in the profile's in-memory cache; offline-sourced
    /// values and codes are prepared per request (a code's item may be read again).
    var liveVariables: Set<String> {
        let offline = Set(groups.filter(\.isOffline).flatMap { $0.bindings.map(\.variable) })
        let codes = Set(groups.flatMap { group in
            group.bindings.filter { $0.producesOneTimeCode(in: group.source.value) }.map(\.variable)
        })
        return Set(groups.filter { !$0.isOffline }.flatMap { $0.bindings.map(\.variable) })
            .subtracting(offline).subtracting(codes)
    }

    /// The values from Pass CLI items in `released`, for caching.
    func liveValues(in released: [String: String]) -> [String: String] {
        let live = liveVariables
        return released.filter { live.contains($0.key) }
    }

    /// Extracts every value, all or nothing. `validating` runs before Pass CLI and literal values
    /// are read, and inside each Offline Mode copy's release check, under that copy's lock.
    func release(validating: () throws -> Void) throws -> [String: String] {
        try validating()
        var environment = literals
        let date = now()
        for group in groups where !group.isOffline {
            for binding in group.bindings {
                environment[binding.variable] = try binding.value(in: group.source.value, at: date)
            }
        }
        for group in groups where group.isOffline {
            let values = try group.source.release(validating: validating) { item in
                try group.bindings.reduce(into: [String: String]()) { values, binding in
                    values[binding.variable] = try binding.value(in: item, at: date)
                }
            }
            environment.merge(values) { _, new in new }
        }
        return environment
    }
}

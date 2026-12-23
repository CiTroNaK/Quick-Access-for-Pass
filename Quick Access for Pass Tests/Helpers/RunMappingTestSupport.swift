import Foundation
import os
import Testing
@testable import Quick_Access_for_Pass

/// Synthetic login items, mappings and a database for Run resolution tests.
nonisolated enum RunTestItems {
    static let title = "Synthetic Payments Title"
    static let vaultName = "Synthetic Vault Name"
    static let extraName = "synthetic-extra-field-name"
    static let password = "synthetic-password-value"
    static let username = "synthetic-username-value"
    static let extraValue = "synthetic-extra-value"
    /// A synthetic RFC 6238 test seed, not a real account.
    static let totpURI = "otpauth://totp/Synthetic?secret=JBSWY3DPEHPK3PXP"
    static let totpExtraName = "synthetic-otp-field"

    static func login(id: String = "item") throws -> CLIItem {
        let json = """
            {"id":"\(id)","share_id":"share","vault_id":"vault","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"\(title)","note":"","item_uuid":"u-\(id)",
              "content":{"Login":{"email":"","username":"\(username)","password":"\(password)","urls":[],"totp_uri":""}},
              "extra_fields":[{"name":"\(extraName)","content":{"Hidden":"\(extraValue)"}}]}}
            """
        return try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
    }

    /// Item IDs the default database lists as active in `vault`.
    static let syncedItemIDs = ["item", "other", "missing"]

    /// A login with a one-time code URI and an extra one-time code field.
    static func totpLogin(id: String = "item") throws -> CLIItem {
        let json = """
            {"id":"\(id)","share_id":"share","vault_id":"vault","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"\(title)","note":"","item_uuid":"u-\(id)",
              "content":{"Login":{"email":"","username":"\(username)","password":"\(password)","urls":[],
               "totp_uri":"\(totpURI)"}},
              "extra_fields":[{"name":"\(totpExtraName)","content":{"Totp":"\(totpURI)"}}]}}
            """
        return try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
    }

    static func database(items: [PassItem]? = nil) throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([
            PassVault(id: "vault", name: vaultName, shareId: "share"),
            PassVault(id: "elsewhere", name: "Synthetic Other Vault", shareId: "share-elsewhere"),
        ])
        try database.upsertItems(items ?? syncedItemIDs.map { metadata(id: $0) })
        return database
    }

    /// Synced metadata for an item; `state` is Pass's item state, `Active` or `Trashed`.
    static func metadata(id: String, vaultId: String = "vault", state: String = "Active") -> PassItem {
        PassItem(
            id: id, vaultId: vaultId, title: title, itemType: .login, subtitle: username, url: nil,
            hasTOTP: false, state: state, createTime: Date(timeIntervalSince1970: 1),
            modifyTime: Date(timeIntervalSince1970: 2), useCount: 0, lastUsedAt: nil
        )
    }

    static func bound(
        _ variable: String, item: String = "item", field: RunItemField = .standard(.password),
        totp: RunTOTPOutput? = nil
    ) -> RunProfileEnvMapping {
        RunProfileEnvMapping(
            id: nil, profileId: 1, envVariable: variable,
            secretReference: "pass://\(vaultName)/\(title)/\(extraName)",
            state: .bound, vaultId: "vault", itemId: item, field: field, totpOutput: totp
        )
    }

    static func literal(_ variable: String, value: String) -> RunProfileEnvMapping {
        RunProfileEnvMapping(id: nil, profileId: 1, envVariable: variable, secretReference: value, state: .literal)
    }
}

/// Offline copy fake. Each call returns a fresh single-use capability from `authority`, so a test
/// can revoke every issued copy with `revokeAll()`. An optional gate suspends calls.
nonisolated final class FakeRunCachedResolver: CachedSecretItemResolving {
    private let items: OSAllocatedUnfairLock<[String: CLIItem]>
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let gate: OfflineTestGate?
    let authority = OfflineReleaseAuthority()

    init(items: [String: CLIItem] = [:], gate: OfflineTestGate? = nil) {
        self.items = OSAllocatedUnfairLock(initialState: items)
        self.gate = gate
    }

    var calls: Int { count.withLock { $0 } }

    func setItems(_ new: [String: CLIItem]) { items.withLock { $0 = new } }

    /// Invalidates every capability issued so far, as removing the copies does.
    func revokeAll() {
        _ = authority.beginMutation(.all)
    }

    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? {
        count.withLock { $0 += 1 }
        if let gate { try await gate.wait() }
        guard let item = items.withLock({ $0[itemId] }) else { return nil }
        return ResolvedSecret(value: item, offlineCapability: try issue(itemId: itemId, vaultId: vaultId))
    }

    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool {
        items.withLock { $0[itemId] != nil }
    }

    private func issue(itemId: String, vaultId: String) throws -> OfflineReleaseCapability {
        let key = OfflineSnapshotKey(vaultId: vaultId, itemId: itemId, schemaVersion: 1)
        let proof = OfflineReleaseProof(
            identity: OfflineSnapshotIdentity(key: key, revision: UUID(), keyFingerprint: Data(repeating: 7, count: 32)),
            selectionGeneration: UUID(), isManuallySelected: true, itemType: .login,
            ciphertextDigest: Data(repeating: 8, count: 32)
        )
        let capture = authority.capture(for: key)
        try authority.bind(capture, proof: proof)
        return try authority.authorize(capture, proof: proof)
    }
}

/// Pass CLI `item view` fake: returns configured items, throws for others, counts calls. An
/// optional gate suspends calls; `onCall` runs with the call's 1-based number before it returns.
nonisolated final class FakeRunLiveResolver: SecretItemResolving {
    private let items: [String: CLIItem]
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let gate: OfflineTestGate?
    private let onCall: (@Sendable (Int) -> Void)?

    init(items: [String: CLIItem] = [:], gate: OfflineTestGate? = nil, onCall: (@Sendable (Int) -> Void)? = nil) {
        self.items = items
        self.gate = gate
        self.onCall = onCall
    }

    var calls: Int { count.withLock { $0 } }

    func resolveItem(
        itemId: String, vaultId: String, shareId: String, context: SecretResolutionContext
    ) async throws -> ResolvedSecret<CLIItem> {
        let call = count.withLock { count in
            count += 1
            return count
        }
        if let gate { try await gate.wait() }
        onCall?(call)
        guard let item = items[itemId] else { throw CLIError.commandFailed("synthetic stderr \(RunTestItems.title)") }
        return ResolvedSecret(value: item, offlineCapability: nil)
    }

    func resolveTOTP(
        itemId: String, vaultId: String, shareId: String, context: SecretResolutionContext
    ) async throws -> ResolvedSecret<String> {
        throw OfflineSecretResolver.Error.unavailable
    }

    func resolveAutoFillValue(
        itemId: String, vaultId: String, shareId: String, kind: AutoFillValueKind, context: SecretResolutionContext
    ) async throws -> ResolvedSecret<String> {
        throw OfflineSecretResolver.Error.unavailable
    }
}

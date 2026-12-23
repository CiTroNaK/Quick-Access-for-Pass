import Foundation
import os
import Testing
@testable import Quick_Access_for_Pass

/// Synthetic SSH key items and fakes for the in-app SSH agent's key provider tests.
nonisolated enum SSHAgentTestItems {
    static let passphrase = "correct horse"
    static let modifyTime = Date(timeIntervalSince1970: 1_790_000_000)

    static func blob(_ base64: String) throws -> Data {
        try #require(Data(base64Encoded: base64))
    }

    static func item(privateKey: String, passphrase: String? = nil) throws -> CLIItem {
        let content: [String: Any] = ["SshKey": ["private_key": privateKey, "public_key": ""]]
        let contentJSON = try #require(String(bytes: try JSONSerialization.data(withJSONObject: content), encoding: .utf8))
        let fields = passphrase.map { #"[{"name":"Passphrase","content":{"Hidden":"\#($0)"}}]"# } ?? "[]"
        let json = """
            {"id":"key","share_id":"share","vault_id":"vault","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"Deploy key","note":"","item_uuid":"u","content":\(contentJSON),
              "extra_fields":\(fields)}}
            """
        return try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
    }

    static func listing(
        keyBlob: Data, modifyTime: Date = modifyTime, state: String = "Active", id: String = "key"
    ) -> PassItem {
        PassItem(id: id, vaultId: "vault", title: "Deploy key", itemType: .sshKey, subtitle: "", url: nil,
                 hasTOTP: false, state: state, createTime: modifyTime, modifyTime: modifyTime, useCount: 0,
                 lastUsedAt: nil, sshPublicKey: keyBlob, sshKeySupported: true)
    }

    static func database(keyBlob: Data) throws -> DatabaseManager {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([
            PassVault(id: "vault", name: "Work", shareId: "share"),
            PassVault(id: "other", name: "Home", shareId: "share2")
        ])
        try database.upsertItems([listing(keyBlob: keyBlob)])
        return database
    }

    static func identity(keyBlob: Data, itemID: String = "key") -> SSHAgentKeyIdentity {
        SSHAgentKeyIdentity(itemID: itemID, vaultID: "vault", shareID: "share", title: "Deploy key", keyBlob: keyBlob)
    }
}

/// Offline copy fake: returns the configured item (or nil) with a fresh offline capability, and
/// counts calls. An optional gate suspends every call before it returns.
nonisolated final class FakeCachedSSHResolver: CachedSecretItemResolving {
    private struct State {
        var item: CLIItem?
        var calls = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let gate: OfflineTestGate?
    private let authority: OfflineReleaseAuthority?
    private let afterIssue: (@Sendable () -> Void)?

    /// With `authority`, capabilities are issued from it, so a test can invalidate them; `afterIssue`
    /// runs once a capability is issued, just before it is returned.
    init(
        item: CLIItem?, gate: OfflineTestGate? = nil, authority: OfflineReleaseAuthority? = nil,
        afterIssue: (@Sendable () -> Void)? = nil
    ) {
        state = OSAllocatedUnfairLock(initialState: State(item: item))
        self.gate = gate
        self.authority = authority
        self.afterIssue = afterIssue
    }

    var calls: Int { state.withLock { $0.calls } }

    func setItem(_ item: CLIItem?) { state.withLock { $0.item = item } }

    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? {
        let item = state.withLock { state -> CLIItem? in
            state.calls += 1
            return state.item
        }
        if let gate { try await gate.wait() }
        guard let item else { return nil }
        let capability = try SSHTestOfflineCapability.issue(authority: authority ?? OfflineReleaseAuthority())
        afterIssue?()
        return ResolvedSecret(value: item, offlineCapability: capability)
    }

    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool {
        state.withLock { $0.item != nil }
    }
}

/// An Offline Mode lookup that always throws `error`, as a failing database read would.
nonisolated struct ThrowingCachedSecretResolver: CachedSecretItemResolving {
    nonisolated struct ReadFailure: Error {}

    let error: any Error

    func resolveCachedItem(itemId: String, vaultId: String) async throws -> ResolvedSecret<CLIItem>? { throw error }
    func hasUsableCachedItem(itemId: String, vaultId: String) async -> Bool { false }
}

/// Issues real single-use offline release capabilities for an SSH key item, as an
/// `OfflineSecretResolver` does when it serves a usable copy.
nonisolated enum SSHTestOfflineCapability {
    static func issue(
        itemID: String = "key", vaultID: String = "vault", authority: OfflineReleaseAuthority = OfflineReleaseAuthority()
    ) throws -> OfflineReleaseCapability {
        let key = OfflineSnapshotKey(vaultId: vaultID, itemId: itemID, schemaVersion: 1)
        let proof = OfflineReleaseProof(
            identity: OfflineSnapshotIdentity(key: key, revision: UUID(), keyFingerprint: Data(repeating: 7, count: 32)),
            selectionGeneration: UUID(), isManuallySelected: true, itemType: .sshKey,
            ciphertextDigest: Data(repeating: 8, count: 32)
        )
        let capture = authority.capture(for: key)
        try authority.bind(capture, proof: proof)
        return try authority.authorize(capture, proof: proof)
    }
}

/// Item fake for the general resolver: returns the configured item and counts calls. An optional
/// gate suspends calls. With `servesOfflineCopy`, each value carries a fresh offline capability, as
/// `OfflineSecretResolver.resolveItem` does when a copy became usable after `resolveCachedItem`.
nonisolated final class FakeLiveSSHResolver: SecretItemResolving {
    private let state: OSAllocatedUnfairLock<Int>
    private let item: CLIItem
    private let gate: OfflineTestGate?
    private let servesOfflineCopy: Bool

    init(item: CLIItem, gate: OfflineTestGate? = nil, servesOfflineCopy: Bool = false) {
        state = OSAllocatedUnfairLock(initialState: 0)
        self.item = item
        self.gate = gate
        self.servesOfflineCopy = servesOfflineCopy
    }

    var calls: Int { state.withLock { $0 } }

    func resolveItem(
        itemId: String, vaultId: String, shareId: String, context: SecretResolutionContext
    ) async throws -> ResolvedSecret<CLIItem> {
        state.withLock { $0 += 1 }
        if let gate { try await gate.wait() }
        return ResolvedSecret(value: item, offlineCapability: servesOfflineCopy ? try SSHTestOfflineCapability.issue() : nil)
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

/// Counts key parses, which stand in for key-derivation work.
nonisolated final class SSHParseCounter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var value: Int { count.withLock { $0 } }

    var parse: @Sendable (String, [String]) throws -> SSHPrivateKey {
        { [count] text, passphrases in
            count.withLock { $0 += 1 }
            return try SSHPrivateKey.parse(text, passphrases: passphrases)
        }
    }
}

nonisolated final class SSHTestFlag: Sendable {
    private let flag: OSAllocatedUnfairLock<Bool>

    init(_ value: Bool) { flag = OSAllocatedUnfairLock(initialState: value) }

    var value: Bool {
        get { flag.withLock { $0 } }
        set { flag.withLock { $0 = newValue } }
    }
}

/// Signals each join of an in-flight key load, so tests can order a second request after it.
actor SSHJoinSignal {
    private var joins = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func record() {
        joins += 1
        let ready = waiters
        waiters = []
        ready.forEach { $0.resume() }
    }

    func waitForJoin() async {
        guard joins == 0 else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

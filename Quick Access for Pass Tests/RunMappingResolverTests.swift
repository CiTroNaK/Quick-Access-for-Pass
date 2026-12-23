import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("Run mapping resolver")
struct RunMappingResolverTests {
    private struct Harness {
        let database: DatabaseManager
        let cached: FakeRunCachedResolver
        let live: FakeRunLiveResolver
        let cliAvailable: SSHTestFlag

        init(
            offline: [String: CLIItem] = [:], live: [String: CLIItem] = [:], cliAvailable: Bool = true,
            metadata: [PassItem]? = nil
        ) throws {
            database = try RunTestItems.database(items: metadata)
            cached = FakeRunCachedResolver(items: offline)
            self.live = FakeRunLiveResolver(items: live)
            self.cliAvailable = SSHTestFlag(cliAvailable)
        }

        var resolver: RunMappingResolver {
            let flag = cliAvailable
            return RunMappingResolver(
                databaseManager: database, resolver: live, cachedResolver: cached,
                isPassCLIAvailable: { flag.value }
            )
        }
    }

    private static func failure(_ harness: Harness, _ mappings: [RunProfileEnvMapping]) async -> RunResolutionError? {
        do {
            _ = try await harness.resolver.prepare(mappings)
            return nil
        } catch {
            return error as? RunResolutionError
        }
    }

    @Test("an offline copy is used with no Pass CLI call, and is not cacheable")
    func offlineCopyWithoutLiveCall() async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(offline: ["item": item], live: ["item": item])
        let prepared = try await harness.resolver.prepare([RunTestItems.bound("TOKEN")])
        #expect(try prepared.release(validating: {}) == ["TOKEN": RunTestItems.password])
        #expect(harness.live.calls == 0)
        #expect(prepared.liveVariables.isEmpty)
    }

    @Test("without a copy, Pass CLI item view is used and its values are cacheable")
    func liveWithoutCopy() async throws {
        let harness = try Harness(live: ["item": try RunTestItems.login()])
        let prepared = try await harness.resolver.prepare([RunTestItems.bound("TOKEN")])
        let released = try prepared.release(validating: {})
        #expect(released == ["TOKEN": RunTestItems.password])
        #expect(harness.live.calls == 1)
        #expect(prepared.liveValues(in: released) == released)
    }

    @Test("a failing offline lookup falls back to Pass CLI; cancellation still propagates", arguments: [false, true])
    func offlineLookupFailure(cancelled: Bool) async throws {
        let harness = try Harness(live: ["item": try RunTestItems.login()])
        let error: any Error = cancelled ? CancellationError() : ThrowingCachedSecretResolver.ReadFailure()
        let resolver = RunMappingResolver(
            databaseManager: harness.database, resolver: harness.live,
            cachedResolver: ThrowingCachedSecretResolver(error: error), isPassCLIAvailable: { true }
        )
        if cancelled {
            await #expect(throws: CancellationError.self) { try await resolver.prepare([RunTestItems.bound("TOKEN")]) }
            #expect(harness.live.calls == 0)
        } else {
            let prepared = try await resolver.prepare([RunTestItems.bound("TOKEN")])
            #expect(try prepared.release(validating: {}) == ["TOKEN": RunTestItems.password])
            #expect(harness.live.calls == 1)
        }
    }

    @Test("two variables on one item read it once", arguments: [true, false])
    func oneFetchPerItem(offline: Bool) async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(offline: offline ? ["item": item] : [:], live: ["item": item])
        let prepared = try await harness.resolver.prepare([
            RunTestItems.bound("PASS"), RunTestItems.bound("USER", field: .standard(.username)),
            RunTestItems.bound("EXTRA", field: .extra(name: RunTestItems.extraName)),
        ])
        #expect(try prepared.release(validating: {}) == [
            "PASS": RunTestItems.password, "USER": RunTestItems.username, "EXTRA": RunTestItems.extraValue,
        ])
        #expect(harness.cached.calls == 1)
        #expect(harness.live.calls == (offline ? 0 : 1))
    }

    @Test("literal values pass through without reading anything")
    func literalPassesThrough() async throws {
        let harness = try Harness()
        let prepared = try await harness.resolver.prepare([RunTestItems.literal("MODE", value: "plain-value")])
        #expect(try prepared.release(validating: {}) == ["MODE": "plain-value"])
        #expect(harness.cached.calls == 0)
        #expect(harness.live.calls == 0)
    }

    @Test("an offline item is released once, inside its release check")
    func offlineReleaseIsSingleUse() async throws {
        let harness = try Harness(offline: ["item": try RunTestItems.login()])
        let prepared = try await harness.resolver.prepare([RunTestItems.bound("A"), RunTestItems.bound("B")])
        _ = try prepared.release(validating: {})
        #expect(throws: OfflineReleaseError.self) { try prepared.release(validating: {}) }
    }

    @Test("a copy removed before release releases nothing")
    func removedCopyReleasesNothing() async throws {
        let harness = try Harness(offline: ["item": try RunTestItems.login()])
        let prepared = try await harness.resolver.prepare([RunTestItems.literal("MODE", value: "x"), RunTestItems.bound("A")])
        harness.cached.revokeAll()
        #expect(throws: OfflineReleaseError.self) { try prepared.release(validating: {}) }
    }

    @Test("a failing validation releases nothing")
    func validationFailureReleasesNothing() async throws {
        struct Revoked: Error {}
        let harness = try Harness(offline: ["item": try RunTestItems.login()], live: ["other": try RunTestItems.login(id: "other")])
        let prepared = try await harness.resolver.prepare([RunTestItems.bound("A"), RunTestItems.bound("B", item: "other")])
        #expect(throws: Revoked.self) { try prepared.release(validating: { throw Revoked() }) }
    }

    @Test("the first mapping resolves and the second fails: the error names only the second")
    func secondMappingFails() async throws {
        let harness = try Harness(live: ["item": try RunTestItems.login()])
        let error = await Self.failure(harness, [RunTestItems.bound("FIRST"), RunTestItems.bound("SECOND", item: "missing")])
        #expect(error == RunResolutionError(variable: "SECOND", failure: .unavailable))
    }

    @Test("mapping states and fields map to fixed failure categories", arguments: [
        (RunMappingState.pending, RunResolutionFailure.needsRepicking),
        (RunMappingState.needsRepick, RunResolutionFailure.needsRepicking),
    ])
    func unboundStates(state: RunMappingState, expected: RunResolutionFailure) async throws {
        let harness = try Harness(live: ["item": try RunTestItems.login()])
        let mapping = RunProfileEnvMapping(
            id: nil, profileId: 1, envVariable: "VAR", secretReference: "pass://v/i/f", state: state
        )
        #expect(await Self.failure(harness, [mapping]) == RunResolutionError(variable: "VAR", failure: expected))
        #expect(harness.live.calls == 0)
    }

    @Test("a bound row without vault, item or field needs re-picking", arguments: ["vault", "item", "field"])
    func incompleteBinding(missing: String) async throws {
        let harness = try Harness(live: ["item": try RunTestItems.login()])
        let mapping = RunProfileEnvMapping(
            id: nil, profileId: 1, envVariable: "VAR", secretReference: "pass://v/i/f", state: .bound,
            vaultId: missing == "vault" ? nil : "vault", itemId: missing == "item" ? nil : "item",
            field: missing == "field" ? nil : .standard(.password)
        )
        #expect(await Self.failure(harness, [mapping]) == RunResolutionError(variable: "VAR", failure: .needsRepicking))
    }

    @Test("a missing or ambiguous field is fieldMissing", arguments: [
        RunItemField.standard(.email), RunItemField.extra(name: "absent"), RunItemField.standard(.totp),
    ])
    func missingField(field: RunItemField) async throws {
        let harness = try Harness(offline: ["item": try RunTestItems.login()])
        let error = await Self.failure(harness, [RunTestItems.bound("VAR", field: field)])
        #expect(error == RunResolutionError(variable: "VAR", failure: .fieldMissing))
    }

    @Test("no copy and Pass CLI unavailable: unavailable, without calling Pass CLI")
    func cliUnavailable() async throws {
        let harness = try Harness(live: ["item": try RunTestItems.login()], cliAvailable: false)
        #expect(await Self.failure(harness, [RunTestItems.bound("VAR")]) == RunResolutionError(variable: "VAR", failure: .unavailable))
        #expect(harness.live.calls == 0)
    }

    @Test("an item synced in no vault or another vault than its binding needs re-picking, reading nothing", arguments: [
        "gone", "elsewhere",
    ])
    func bindingVaultNoLongerHoldsItem(boundVault: String) async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(offline: ["item": item], live: ["item": item])
        let mapping = RunProfileEnvMapping(
            id: nil, profileId: 1, envVariable: "VAR", secretReference: "pass://v/i/f", state: .bound,
            vaultId: boundVault, itemId: "item", field: .standard(.password)
        )
        #expect(await Self.failure(harness, [mapping]) == RunResolutionError(variable: "VAR", failure: .needsRepicking))
        #expect(harness.cached.calls == 0)
        #expect(harness.live.calls == 0)
    }

    @Test("a trashed, moved or unsynced item needs re-picking with no offline lookup or Pass CLI call", arguments: [
        "trashed", "moved", "unsynced",
    ])
    func itemNoLongerActiveInVault(change: String) async throws {
        let item = try RunTestItems.login()
        let metadata: [PassItem] = switch change {
        case "trashed": [RunTestItems.metadata(id: "item", state: "Trashed")]
        case "moved": [RunTestItems.metadata(id: "item", vaultId: "elsewhere")]
        default: []
        }
        let harness = try Harness(offline: ["item": item], live: ["item": item], metadata: metadata)
        let error = await Self.failure(harness, [RunTestItems.literal("MODE", value: "x"), RunTestItems.bound("VAR")])
        #expect(error == RunResolutionError(variable: "VAR", failure: .needsRepicking))
        #expect(harness.cached.calls == 0)
        #expect(harness.live.calls == 0)
    }

    @Test("the first variable of a no-longer-active item is named, even when it is bound twice", arguments: [true, false])
    func inactiveItemNamesFirstVariable(offline: Bool) async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(
            offline: offline ? ["other": item] : [:], live: ["item": item, "other": item],
            metadata: [RunTestItems.metadata(id: "item"), RunTestItems.metadata(id: "other", state: "Trashed")]
        )
        let error = await Self.failure(harness, [
            RunTestItems.bound("FIRST"), RunTestItems.bound("SECOND", item: "other"),
            RunTestItems.bound("THIRD", item: "other", field: .standard(.username)),
        ])
        #expect(error == RunResolutionError(variable: "SECOND", failure: .needsRepicking))
        #expect(harness.cached.calls == 1)
    }

    @Test("an item still active in its vault is read", arguments: [true, false])
    func activeItemIsRead(offline: Bool) async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(
            offline: offline ? ["item": item] : [:], live: ["item": item], metadata: [RunTestItems.metadata(id: "item")]
        )
        let prepared = try await harness.resolver.prepare([RunTestItems.bound("VAR")])
        #expect(try prepared.release(validating: {}) == ["VAR": RunTestItems.password])
        #expect(harness.cached.calls == 1)
        #expect(harness.live.calls == (offline ? 0 : 1))
    }

    @Test("a variable mapped twice is a duplicate, whatever the sources, and reads nothing", arguments: [true, false])
    func duplicateVariable(offline: Bool) async throws {
        let item = try RunTestItems.login()
        let harness = try Harness(offline: offline ? ["other": item] : [:], live: ["item": item, "other": item])
        let error = await Self.failure(harness, [
            RunTestItems.literal("X", value: "plain"), RunTestItems.bound("X", item: "other"),
        ])
        #expect(error == RunResolutionError(variable: "X", failure: .duplicateVariable))
        #expect(harness.cached.calls == 0)
        #expect(harness.live.calls == 0)
    }

    @Test("a duplicate variable's message says it is defined more than once, naming only the variable")
    func duplicateVariableMessage() {
        let message = RunProxyCoordinator.clientMessage(
            for: RunResolutionError(variable: "API_TOKEN", failure: .duplicateVariable)
        )
        #expect(message == "Cannot run: API_TOKEN is defined more than once in this profile.")
        #expect(!message.contains("re-picking"))
    }

    @Test("a variable an offline item binds is never cacheable, even if a live item binds it too")
    func offlineBoundVariableIsNotLive() async throws {
        let item = try RunTestItems.login()
        let offline = try #require(try await FakeRunCachedResolver(items: ["item": item]).resolveCachedItem(itemId: "item", vaultId: "vault"))
        let binding = PreparedRunEnvironment.Binding(variable: "X", field: .standard(.password), totp: .code)
        let other = PreparedRunEnvironment.Binding(variable: "Y", field: .standard(.username), totp: .code)
        let prepared = PreparedRunEnvironment(literals: [:], groups: [
            .init(source: ResolvedSecret(value: item, offlineCapability: nil), bindings: [binding, other]),
            .init(source: offline, bindings: [binding]),
        ], now: Date.init)
        #expect(prepared.liveVariables == ["Y"])
        let released = try prepared.release(validating: {})
        #expect(prepared.liveValues(in: released) == ["Y": RunTestItems.username])
    }

    @Test("one-time codes are never cacheable; their URIs and other Pass CLI values are")
    func oneTimeCodesAreNotCacheable() async throws {
        let harness = try Harness(live: ["item": try RunTestItems.totpLogin()])
        let prepared = try await harness.resolver.prepare([
            RunTestItems.bound("PASS"),
            RunTestItems.bound("CODE", field: .standard(.totp), totp: .code),
            RunTestItems.bound("DEFAULT_CODE", field: .standard(.totp)),
            RunTestItems.bound("URI", field: .standard(.totp), totp: .uri),
            RunTestItems.bound("EXTRA_CODE", field: .extra(name: RunTestItems.totpExtraName)),
            RunTestItems.bound("EXTRA_URI", field: .extra(name: RunTestItems.totpExtraName), totp: .uri),
        ])
        #expect(prepared.liveVariables == ["PASS", "URI", "EXTRA_URI"])
        let released = try prepared.release(validating: {})
        #expect(released.count == 6)
        #expect(Set(prepared.liveValues(in: released).keys) == ["PASS", "URI", "EXTRA_URI"])
    }

    @Test("client messages name only the variable and a fixed category", arguments: [
        RunResolutionFailure.needsRepicking, .unavailable, .fieldMissing, .duplicateVariable,
    ])
    func messagesCarryNoItemData(failure: RunResolutionFailure) {
        let message = RunProxyCoordinator.clientMessage(for: RunResolutionError(variable: "API_TOKEN", failure: failure))
        #expect(message.contains("API_TOKEN"))
        for forbidden in [
            RunTestItems.title, RunTestItems.vaultName, RunTestItems.extraName, RunTestItems.password,
            RunTestItems.username, "pass://",
        ] {
            #expect(!message.contains(forbidden))
        }
    }
}

import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("Items skipped by pass-cli item list")
struct CLIOmittedItemsTests {
    /// The tracing fmt layer's default ANSI-coloured ERROR line, as Pass CLI writes it to stderr.
    private static func tracingLine(_ message: String) -> String {
        "\u{1b}[2m2026-12-17T10:00:00.000000Z\u{1b}[0m \u{1b}[31mERROR\u{1b}[0m "
            + "\u{1b}[2mpass/src/item/open.rs\u{1b}[0m\u{1b}[2m:\u{1b}[0m\u{1b}[2m280:\u{1b}[0m \(message)"
    }

    @Test("recognises every per-item skip message with its item ID", arguments: [
        "Error getting item key for item ", "Error decoding item content for item ",
        "Error decrypting item content for item ", "Error parsing item data for item ",
        "Error parsing item state for item "
    ])
    func identifiedMessages(prefix: String) {
        let stderr = Self.tracingLine("\(prefix)AbC-_12+/==: Item content is missing or has an unknown content type")
        let report = CLIOmittedItemsReport.scan(stderr: Data(stderr.utf8))
        #expect(report.itemIDs == ["AbC-_12+/=="])
        #expect(!report.hasUnidentifiedItems)
    }

    @Test("a skip message whose ID cannot be read makes the vault uncertain")
    func unreadableIDs() {
        for message in ["Error parsing item data for item <weird id>: oops", "Error parsing item data for item : oops"] {
            let report = CLIOmittedItemsReport.scan(stderr: Data(Self.tracingLine(message).utf8))
            #expect(report.hasUnidentifiedItems, "\(message)")
            #expect(report.itemIDs.isEmpty, "\(message)")
        }
    }

    @Test("ID-less helper lines never retain a whole vault; the paired per-item line names the item")
    func idLessHelperLines() {
        let helperOnly = Self.tracingLine("Error decrypting item key: bad tag") + "\n"
            + Self.tracingLine("Error decrypting item content: bad tag")
        #expect(CLIOmittedItemsReport.scan(stderr: Data(helperOnly.utf8)).isEmpty)

        let paired = Self.tracingLine("Error decrypting item key: bad tag") + "\n"
            + Self.tracingLine("Error getting item key for item key-1: Error decrypting item key") + "\r\n"
            + Self.tracingLine("Error parsing item data for item data-2: unknown type")
        let report = CLIOmittedItemsReport.scan(stderr: Data(paired.utf8))
        #expect(report.itemIDs == ["key-1", "data-2"])
        #expect(!report.hasUnidentifiedItems)
    }

    @Test("invalid UTF-8 elsewhere in stderr does not hide skip messages")
    func invalidBytesElsewhere() {
        var stderr = Data([0xFF, 0xFE, 0x0A])
        stderr.append(Data(Self.tracingLine("Error parsing item state for item st-3: bad").utf8))
        #expect(CLIOmittedItemsReport.scan(stderr: stderr).itemIDs == ["st-3"])
    }

    @Test("unrelated stderr reports nothing")
    func unrelatedOutput() {
        let stderr = "warning: a newer version is available\n" + Self.tracingLine("Error sending get folder request")
        #expect(CLIOmittedItemsReport.scan(stderr: Data(stderr.utf8)).isEmpty)
        #expect(CLIOmittedItemsReport.scan(stderr: Data()).isEmpty)
    }

    @Test("the live runner reports skips from a successful run's stderr")
    func liveRunnerScansSuccessfulStderr() async throws {
        let script = #"printf '{"items":[]}'; printf '%s\n' 'ERROR open.rs:1: Error parsing item data for item gone-1: unknown type' >&2"#
        let output = try await CLIRunner.runItemList(executablePath: "/bin/sh", arguments: ["-c", script], timeout: 10)
        #expect(output.stdout == Data(#"{"items":[]}"#.utf8))
        #expect(output.omittedItems.itemIDs == ["gone-1"])
    }

    @Test("a sync keeps skipped items as present and defers folder membership")
    func syncRetainsSkippedItems() async throws {
        let runner = OmittingListRunner(omitted: CLIOmittedItemsReport(itemIDs: ["gone-1"]))
        let result = try await PassCLIService(cliPath: "/synthetic/pass-cli", runner: runner).fetchAllItems()
        let uncertainty = try #require(result.presenceUncertainties.first { $0.vaultID == "vault" })
        #expect(uncertainty.skippedItemIDs == ["gone-1"])
        #expect(!uncertainty.hasUnidentifiedSkippedItems)
        #expect(uncertainty.cliOmittedItemIDs == ["gone-1"])
        #expect(!uncertainty.blocksMembershipExpansion(restrictedVaultIDs: []))
        #expect(result.items.map(\.item.id) == ["kept"])
    }

    @Test("only CLI-logged skips leave membership expansion open; other uncertainty still blocks it")
    func membershipExpansionScope() {
        let omittedOnly = SyncItemPresenceUncertainty(vaultID: "b", skippedItemIDs: ["x"], hasUnidentifiedSkippedItems: false,
                                                      cliOmittedItemIDs: ["x"])
        #expect(!omittedOnly.blocksMembershipExpansion(restrictedVaultIDs: []))
        let mixed = SyncItemPresenceUncertainty(vaultID: "b", skippedItemIDs: ["x", "y"], hasUnidentifiedSkippedItems: false,
                                                cliOmittedItemIDs: ["x"])
        #expect(mixed.blocksMembershipExpansion(restrictedVaultIDs: []))
        let unreadableID = SyncItemPresenceUncertainty(vaultID: "b", skippedItemIDs: [], hasUnidentifiedSkippedItems: true)
        #expect(unreadableID.blocksMembershipExpansion(restrictedVaultIDs: []))
        #expect(!unreadableID.blocksMembershipExpansion(restrictedVaultIDs: ["b"]))

        let parsed = CLIItemListParseResult(
            items: [], skippedItems: [], totalItemCount: 0,
            presenceUncertainty: SyncItemPresenceUncertainty(vaultID: "b", skippedItemIDs: ["y"], hasUnidentifiedSkippedItems: false),
            contentProvenance: .unavailable, folderMembershipEvidence: nil
        ).retainingOmittedItems(CLIOmittedItemsReport(itemIDs: ["x", "y"]))
        // "y" was already uncertain for another reason, so it is not counted as a CLI-logged skip.
        #expect(parsed.presenceUncertainty.cliOmittedItemIDs == ["x"])
        #expect(parsed.presenceUncertainty.blocksMembershipExpansion(restrictedVaultIDs: []))
    }

    @Test("an omitted item is not deleted from local metadata")
    func omittedItemSurvivesItemSync() throws {
        let database = try DatabaseManager(inMemory: true, passphrase: Data("synthetic".utf8))
        try database.upsertVaults([PassVault(id: "vault", name: "Vault", shareId: "share")])
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        func item(_ id: String) -> PassItem {
            PassItem(id: id, vaultId: "vault", title: id, itemType: .note, subtitle: "", url: nil, hasTOTP: false,
                     state: "Active", createTime: created, modifyTime: created, useCount: 0, lastUsedAt: nil)
        }
        let vault = PassVault(id: "vault", name: "Vault", shareId: "share")
        _ = try database.syncMetadata(vaults: [vault], items: [item("kept"), item("gone-1")], descriptors: [])
        let uncertainty = SyncItemPresenceUncertainty(vaultID: "vault", skippedItemIDs: ["gone-1"],
                                                      hasUnidentifiedSkippedItems: false)
        _ = try database.syncMetadata(vaults: [vault], items: [item("kept")], descriptors: [],
                                      presenceUncertainties: [uncertainty])
        #expect(Set(try database.allActiveItems().map(\.id)) == ["kept", "gone-1"])
    }
}

private struct OmittingListRunner: CLIRunning {
    let omitted: CLIOmittedItemsReport

    func run(executablePath: String, arguments: [String], timeout: TimeInterval) async throws -> Data {
        if arguments == ["--version"] { return Data("Proton Pass CLI 2.8.2 (281af0b)".utf8) }
        if arguments == ["vault", "list", "--output", "json"] {
            return Data(#"{"vaults":[{"name":"Vault","vault_id":"vault","share_id":"share"}]}"#.utf8)
        }
        throw CLIError.commandFailed("Unexpected synthetic invocation")
    }

    func runItemList(executablePath: String, arguments: [String], timeout: TimeInterval) async throws -> CLIItemListOutput {
        let json = """
            {"items":[{"id":"kept","share_id":"share","vault_id":"vault","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"Synthetic","note":"","item_uuid":"uuid","content":{"Note":null},"extra_fields":[]}}]}
            """
        return CLIItemListOutput(stdout: Data(json.utf8), omittedItems: omitted)
    }
}

import Foundation
import os
@testable import Quick_Access_for_Pass

/// Key provider fake listing one synthetic identity. Records calls in order through `record`, so a
/// test can interleave them with its own observations.
nonisolated final class FakeSSHAgentKeyProvider: SSHAgentKeyProviding {
    static let keyBlob = Data([0x00, 0x00, 0x00, 0x03, 0x61, 0x62, 0x63])

    private let signable: Bool
    private let record: @Sendable (String) -> Void

    init(canSign: Bool = true, record: @escaping @Sendable (String) -> Void = { _ in }) {
        signable = canSign
        self.record = record
    }

    func identities() async throws -> [SSHAgentKeyIdentity] {
        [SSHAgentKeyIdentity(itemID: "key", vaultID: "vault", shareID: "share", title: "Deploy key",
                             keyBlob: Self.keyBlob)]
    }

    func canSign(_ keyBlob: Data) async -> Bool {
        record("canSign")
        return signable
    }

    func signature(for identity: SSHAgentKeyIdentity, data: [UInt8], flags: UInt32) async throws -> [UInt8] {
        record("signature")
        return [0x0A, 0x0B]
    }

    static func signRequest() -> SSHAgentMessage {
        var writer = SSHWireWriter()
        writer.appendString([UInt8](keyBlob))
        writer.appendString(Array("data".utf8))
        writer.appendUInt32(0)
        return SSHAgentMessage(type: .signRequest, payload: Data(writer.bytes))
    }
}

/// Thread-safe ordered event log for tests.
nonisolated final class OrderedEventLog: Sendable {
    private let events = OSAllocatedUnfairLock(initialState: [String]())

    func append(_ event: String) { events.withLock { $0.append(event) } }

    var snapshot: [String] { events.withLock { $0 } }
}

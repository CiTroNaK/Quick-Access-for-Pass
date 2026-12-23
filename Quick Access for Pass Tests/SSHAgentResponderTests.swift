import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("SSH agent responder")
struct SSHAgentResponderTests {
    private static let keyBlob = Data([0x00, 0x00, 0x00, 0x03, 0x61, 0x62, 0x63])
    private static let signature: [UInt8] = [0x0A, 0x0B, 0x0C]

    private struct FakeKeys: SSHAgentKeyProviding {
        var fails = false

        func identities() async throws -> [SSHAgentKeyIdentity] {
            [SSHAgentKeyIdentity(itemID: "key", vaultID: "vault", shareID: "share", title: "Deploy key",
                                 keyBlob: SSHAgentResponderTests.keyBlob)]
        }

        func canSign(_ keyBlob: Data) async -> Bool { keyBlob == SSHAgentResponderTests.keyBlob }

        func signature(for identity: SSHAgentKeyIdentity, data: [UInt8], flags: UInt32) async throws -> [UInt8] {
            if fails { throw SSHAgentKeyError.unavailable }
            return SSHAgentResponderTests.signature
        }
    }

    private static func signPayload(keyBlob: Data = keyBlob, flags: UInt32 = 0) -> Data {
        var writer = SSHWireWriter()
        writer.appendString([UInt8](keyBlob))
        writer.appendString(Array("data".utf8))
        writer.appendUInt32(flags)
        return Data(writer.bytes)
    }

    @Test("request identities answers with each key blob and title")
    func identities() async throws {
        let answer = await SSHAgentResponder(keys: FakeKeys()).respond(
            to: SSHAgentMessage(type: .requestIdentities, payload: Data())
        )
        #expect(answer.type == .identitiesAnswer)
        var reader = SSHWireReader(answer.payload)
        #expect(try reader.readUInt32() == 1)
        #expect(Data(try reader.readString()) == Self.keyBlob)
        #expect(try reader.readUTF8() == "Deploy key")
    }

    @Test("a sign request for a listed key answers with a sign response (type 14)")
    func sign() async throws {
        let answer = await SSHAgentResponder(keys: FakeKeys()).respond(
            to: SSHAgentMessage(type: .signRequest, payload: Self.signPayload())
        )
        #expect(answer.rawType == 14)
        var reader = SSHWireReader(answer.payload)
        #expect(try reader.readString() == Self.signature)
    }

    @Test("malformed, unlisted and failing sign requests answer failure")
    func signFailures() async throws {
        let responder = SSHAgentResponder(keys: FakeKeys())
        let truncated = Self.signPayload().prefix(9)
        for payload in [Data(), Data(truncated), Self.signPayload(keyBlob: Data([0x01]))] {
            let answer = await responder.respond(to: SSHAgentMessage(type: .signRequest, payload: payload))
            #expect(answer.type == .failure)
        }
        let failing = await SSHAgentResponder(keys: FakeKeys(fails: true)).respond(
            to: SSHAgentMessage(type: .signRequest, payload: Self.signPayload())
        )
        #expect(failing.type == .failure)
    }

    @Test("other requests answer failure", arguments: [17, 18, 19, 22, 23, 25, 26, 27, 200] as [UInt8])
    func otherRequests(_ type: UInt8) async throws {
        let wire = Data([0x00, 0x00, 0x00, 0x01, type])
        let message = try SSHAgentMessage.parse(from: wire)
        let answer = await SSHAgentResponder(keys: FakeKeys()).respond(to: message)
        #expect(answer.type == .failure)
        #expect(answer.payload.isEmpty)
    }
}

import Foundation
import os

/// Answers SSH agent requests in-process, after the proxy has authorized any sign request.
/// Lists SSH key items from synced metadata and signs with their private key fetched for that
/// request only. Adding, removing and locking keys, and extensions, are refused.
nonisolated struct SSHAgentResponder: Sendable {
    let keys: any SSHAgentKeyProviding

    func respond(to message: SSHAgentMessage) async -> SSHAgentMessage {
        switch message.type {
        case .requestIdentities:
            return await identitiesAnswer()
        case .signRequest:
            return await signResponse(for: message.payload)
        default:
            return SSHAgentMessage(type: .failure, payload: Data())
        }
    }

    private func identitiesAnswer() async -> SSHAgentMessage {
        let identities: [SSHAgentKeyIdentity]
        do {
            identities = try await keys.identities()
        } catch {
            AppLogger.sshProxy.error("listing SSH identities failed")
            return SSHAgentMessage(type: .failure, payload: Data())
        }
        var writer = SSHWireWriter()
        writer.appendUInt32(UInt32(identities.count))
        for identity in identities {
            writer.appendString([UInt8](identity.keyBlob))
            writer.appendString(identity.title)
            SSHKeyNameCache.shared.store(keyBlob: identity.keyBlob, comment: identity.title)
        }
        return SSHAgentMessage(type: .identitiesAnswer, payload: Data(writer.bytes))
    }

    private func signResponse(for payload: Data) async -> SSHAgentMessage {
        var reader = SSHWireReader(payload)
        guard let keyBlob = try? reader.readString(), let data = try? reader.readString(),
              let flags = try? reader.readUInt32() else {
            return SSHAgentMessage(type: .failure, payload: Data())
        }
        do {
            guard let identity = try await keys.identities().first(where: { $0.keyBlob == Data(keyBlob) }) else {
                AppLogger.sshProxy.notice("sign request for a key that is not listed")
                return SSHAgentMessage(type: .failure, payload: Data())
            }
            let signature = try await keys.signature(for: identity, data: data, flags: flags)
            var writer = SSHWireWriter()
            writer.appendString(signature)
            return SSHAgentMessage(type: .signResponse, payload: Data(writer.bytes))
        } catch {
            AppLogger.sshProxy.error("SSH signing failed: \(String(describing: type(of: error)), privacy: .public)")
            return SSHAgentMessage(type: .failure, payload: Data())
        }
    }
}

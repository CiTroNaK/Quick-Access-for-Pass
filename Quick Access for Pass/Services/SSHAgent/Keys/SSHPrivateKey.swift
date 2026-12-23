import CryptoKit
import Foundation
import Security

/// A decrypted SSH private key that can produce agent signatures. Callers call `wipe()` when done.
///
/// Wiping is best effort: it clears the byte buffers this value owns. CryptoKit keys and `SecKey`
/// objects created while parsing or signing, `Data` bridging copies, and Swift copy-on-write
/// copies of this value cannot be guaranteed to be zeroed.
nonisolated struct SSHPrivateKey: Sendable {
    nonisolated enum ECDSACurve: String, Sendable, CaseIterable {
        case nistp256, nistp384, nistp521

        var keyType: String { "ecdsa-sha2-\(rawValue)" }
        var scalarLength: Int {
            switch self {
            case .nistp256: 32
            case .nistp384: 48
            case .nistp521: 66
            }
        }
    }

    nonisolated enum Material: Sendable {
        case ed25519(seed: [UInt8])
        /// `scalar` is left-padded to the curve's scalar length.
        case ecdsa(curve: ECDSACurve, scalar: [UInt8])
        case rsa(RSAKeyComponents)
    }

    /// `SSH_AGENT_RSA_SHA2_256` and `SSH_AGENT_RSA_SHA2_512` sign-request flags.
    static let rsaSHA256Flag: UInt32 = 0x02
    static let rsaSHA512Flag: UInt32 = 0x04

    private(set) var material: Material
    /// The public key in SSH wire format, as listed by the agent. Always derived from the private
    /// key (CryptoKit public key, or the RSA modulus and exponent checked against its primes);
    /// never copied from the file.
    private(set) var publicKeyBlob: [UInt8]
    /// Whether the source file was passphrase-protected.
    let isEncryptedSource: Bool
    private var isWiped = false

    /// Builds a key and derives its public blob; wipes the material if derivation fails.
    init(material: Material, isEncryptedSource: Bool) throws {
        self.material = material
        self.publicKeyBlob = []
        self.isEncryptedSource = isEncryptedSource
        do {
            publicKeyBlob = try Self.derivePublicKeyBlob(material)
        } catch {
            wipe()
            throw error
        }
    }

    mutating func wipe() {
        isWiped = true
        switch material {
        case .ed25519(var seed):
            material = .ed25519(seed: [])
            seed.wipe()
        case .ecdsa(let curve, var scalar):
            material = .ecdsa(curve: curve, scalar: [])
            scalar.wipe()
        case .rsa(var components):
            material = .rsa(RSAKeyComponents(
                modulus: components.modulus, publicExponent: components.publicExponent,
                privateExponent: [], prime1: [], prime2: [], coefficient: []
            ))
            components.wipe()
        }
    }

    private static func derivePublicKeyBlob(_ material: Material) throws -> [UInt8] {
        var writer = SSHWireWriter()
        switch material {
        case .ed25519(let seed):
            let key = try cryptoKit { try Curve25519.Signing.PrivateKey(rawRepresentation: seed) }
            writer.appendString("ssh-ed25519")
            writer.appendString(Array(key.publicKey.rawRepresentation))
        case .ecdsa(let curve, let scalar):
            writer.appendString(curve.keyType)
            writer.appendString(curve.rawValue)
            writer.appendString(try ecdsaPublicPoint(curve: curve, scalar: scalar))
        case .rsa(let components):
            try components.validate()
            // The platform must accept the key too, so signing cannot fail later on structure.
            _ = try components.secKey()
            writer.appendString("ssh-rsa")
            writer.appendUnsignedMPInt(components.publicExponent)
            writer.appendUnsignedMPInt(components.modulus)
        }
        return writer.bytes
    }

    private static func ecdsaPublicPoint(curve: ECDSACurve, scalar: [UInt8]) throws -> [UInt8] {
        try cryptoKit {
            switch curve {
            case .nistp256: Array(try P256.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation)
            case .nistp384: Array(try P384.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation)
            case .nistp521: Array(try P521.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation)
            }
        }
    }

    /// Maps CryptoKit's rejection of key bytes to `malformed`.
    private static func cryptoKit<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw SSHKeyError.malformed }
    }

    // MARK: - Signing

    /// Returns an SSH `signature` blob (algorithm name and signature) for `data`.
    func sign(_ data: [UInt8], flags: UInt32) throws -> [UInt8] {
        guard !isWiped else { throw SSHKeyError.signingFailed }
        var writer = SSHWireWriter()
        switch material {
        case .ed25519(let seed):
            let key = try Self.cryptoKit { try Curve25519.Signing.PrivateKey(rawRepresentation: seed) }
            writer.appendString("ssh-ed25519")
            writer.appendString(Array(try key.signature(for: data)))
        case .ecdsa(let curve, let scalar):
            let raw = try Self.ecdsaSignature(curve: curve, scalar: scalar, data: data)
            let half = raw.count / 2
            var inner = SSHWireWriter()
            inner.appendUnsignedMPInt(Array(raw[..<half]))
            inner.appendUnsignedMPInt(Array(raw[half...]))
            writer.appendString(curve.keyType)
            writer.appendString(inner.bytes)
        case .rsa(let components):
            // Both bits set: SHA-256, the order OpenSSH's ssh-agent checks them in.
            let (name, algorithm): (String, SecKeyAlgorithm) = if flags & Self.rsaSHA256Flag != 0 {
                ("rsa-sha2-256", .rsaSignatureMessagePKCS1v15SHA256)
            } else if flags & Self.rsaSHA512Flag != 0 {
                ("rsa-sha2-512", .rsaSignatureMessagePKCS1v15SHA512)
            } else {
                ("ssh-rsa", .rsaSignatureMessagePKCS1v15SHA1)
            }
            let key = try components.secKey()
            guard let signature = SecKeyCreateSignature(key, algorithm, Data(data) as CFData, nil) else {
                throw SSHKeyError.signingFailed
            }
            writer.appendString(name)
            writer.appendString([UInt8](signature as Data))
        }
        return writer.bytes
    }

    private static func ecdsaSignature(curve: ECDSACurve, scalar: [UInt8], data: [UInt8]) throws -> [UInt8] {
        try cryptoKit {
            switch curve {
            case .nistp256:
                Array(try P256.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation)
            case .nistp384:
                Array(try P384.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation)
            case .nistp521:
                Array(try P521.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation)
            }
        }
    }
}

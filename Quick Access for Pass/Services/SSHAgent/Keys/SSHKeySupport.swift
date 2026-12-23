import CryptoKit
import Foundation

/// Which SSH key items the built-in agent can list and sign with. `classify` runs during sync on
/// items from shared vaults, so every input is untrusted: it never traps, never needs a
/// passphrase, and reads only the OpenSSH header, the `public_key` text and unencrypted PEM.
nonisolated enum SSHKeySupport: Sendable {
    static let supportedAlgorithms: Set<String> = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"
    ]

    private static let maxAlgorithmNameLength = 64

    /// The key type a public key blob names. Supported types must also be structurally valid
    /// (exact field sizes, matching curve, on-curve point, RSA size limits, no trailing bytes);
    /// other types are named without validating their body. Nil for unreadable blobs.
    static func algorithm(ofPublicKeyBlob blob: Data) -> String? {
        guard blob.count <= SSHKeyLimits.maxStringLength else { return nil }
        var reader = SSHWireReader(blob)
        guard let name = try? reader.readUTF8(), isPlausibleName(name) else { return nil }
        guard supportedAlgorithms.contains(name) else { return name }
        return (try? validateSupportedBody(name: name, reader: &reader)) == true ? name : nil
    }

    /// The public key the agent lists for an SSH key item, and whether it can sign with it.
    ///
    /// The public key comes from the OpenSSH private key's own unencrypted header (what parsing
    /// verifies against the derived key), else the item's `public_key` text, else the public half
    /// of an unencrypted RSA PEM key. Supported means a supported algorithm plus an OpenSSH key
    /// with a supported cipher, KDF and bcrypt cost, or an unencrypted PKCS#1/PKCS#8 RSA key whose
    /// derived public key is the listed one.
    static func classify(_ content: CLISshKeyContent) -> (publicKey: Data?, isSupported: Bool) {
        let textKey = publicKey(fromText: content.publicKey)
        guard var armor = try? SSHKeyArmor(content.privateKey) else { return (textKey, false) }
        defer { armor.body.wipe() }

        if armor.label == SSHKeyArmor.openSSHLabel {
            guard var header = try? OpenSSHKeyHeader(body: armor.body) else { return (textKey, false) }
            header.privateSection.wipe()
            let declared = Data(header.publicKey)
            guard let algorithm = algorithm(ofPublicKeyBlob: declared) else { return (textKey, false) }
            let cipherSupported = (try? header.encryption()) != nil
            return (declared, supportedAlgorithms.contains(algorithm) && cipherSupported)
        }

        let pemKey = unencryptedPEMPublicKey(armor)
        if let textKey {
            return (textKey, pemKey == textKey)
        }
        return (pemKey, pemKey != nil)
    }

    /// The blob from `<type> <base64> [comment]` text, if its type token names the blob's type.
    private static func publicKey(fromText text: String) -> Data? {
        guard text.utf8.count <= SSHKeyLimits.maxArmoredLength else { return nil }
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, let blob = Data(base64Encoded: String(tokens[1])),
              let algorithm = algorithm(ofPublicKeyBlob: blob), algorithm == tokens[0] else {
            return nil
        }
        return blob
    }

    /// The derived public key of an unencrypted PKCS#1 or PKCS#8 RSA key.
    private static func unencryptedPEMPublicKey(_ armor: SSHKeyArmor) -> Data? {
        guard !armor.isEncrypted else { return nil }
        let components: RSAKeyComponents? = switch armor.label {
        case "RSA PRIVATE KEY": try? RSAKeyComponents.fromPKCS1(armor.body)
        case "PRIVATE KEY": try? RSAKeyComponents.fromPKCS8(armor.body)
        default: nil
        }
        guard let components, var key = try? SSHPrivateKey(material: .rsa(components), isEncryptedSource: false) else {
            return nil
        }
        defer { key.wipe() }
        return Data(key.publicKeyBlob)
    }

    private static func isPlausibleName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maxAlgorithmNameLength && name.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }

    private static func validateSupportedBody(name: String, reader: inout SSHWireReader) throws -> Bool {
        switch name {
        case "ssh-ed25519":
            guard try reader.readString().count == 32 else { return false }
        case "ssh-rsa":
            let exponent = try reader.readUnsignedMPInt()
            let modulus = try reader.readUnsignedMPInt()
            guard exponent.last.map({ $0 & 1 == 1 }) == true, exponent.count <= modulus.count,
                  SSHKeyLimits.rsaModulusBits.contains(BigUnsigned.bitLength(modulus)) else { return false }
        default:
            let curveName = name.dropFirst("ecdsa-sha2-".count)
            guard try reader.readUTF8() == curveName else { return false }
            let point = try reader.readString()
            switch curveName {
            case "nistp256": _ = try P256.Signing.PublicKey(x963Representation: point)
            case "nistp384": _ = try P384.Signing.PublicKey(x963Representation: point)
            default: _ = try P521.Signing.PublicKey(x963Representation: point)
            }
        }
        return reader.isAtEnd
    }
}

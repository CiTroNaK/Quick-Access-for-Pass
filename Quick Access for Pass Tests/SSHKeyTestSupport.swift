import CryptoKit
import Foundation
import Security
import Testing
@testable import Quick_Access_for_Pass

/// Test-only codec for `openssh-key-v1` bodies, written independently of the app's reader so
/// hardening tests can splice fields (counts, lengths, check integers, padding, public keys).
nonisolated struct OpenSSHTestBody: Sendable {
    static let magic = Array("openssh-key-v1".utf8) + [0]

    var cipher: [UInt8]
    var kdf: [UInt8]
    var kdfOptions: [UInt8]
    var keyCount: UInt32
    var publicKey: [UInt8]
    var section: [UInt8]
    /// Bytes after the private section (the AES-GCM tag, if any).
    var trailer: [UInt8]

    init(cipher: String = "none", kdf: String = "none", kdfOptions: [UInt8] = [], publicKey: [UInt8], section: [UInt8]) {
        self.cipher = Array(cipher.utf8)
        self.kdf = Array(kdf.utf8)
        self.kdfOptions = kdfOptions
        self.keyCount = 1
        self.publicKey = publicKey
        self.section = section
        self.trailer = []
    }

    init(armored: String) throws {
        let bytes = try Self.body(of: armored)
        var offset = Self.magic.count
        try #require(Array(bytes.prefix(offset)) == Self.magic)
        func uint32() throws -> UInt32 {
            try #require(offset + 4 <= bytes.count)
            defer { offset += 4 }
            return bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
        }
        func string() throws -> [UInt8] {
            let count = Int(try uint32())
            try #require(offset + count <= bytes.count)
            defer { offset += count }
            return Array(bytes[offset..<(offset + count)])
        }
        cipher = try string()
        kdf = try string()
        kdfOptions = try string()
        keyCount = try uint32()
        publicKey = try string()
        section = try string()
        trailer = Array(bytes[offset...])
    }

    var encoded: [UInt8] {
        var out = Self.magic
        out += Self.string(cipher) + Self.string(kdf) + Self.string(kdfOptions)
        out += Self.uint32(keyCount) + Self.string(publicKey) + Self.string(section) + trailer
        return out
    }

    var armored: String { Self.armor(encoded, label: "OPENSSH PRIVATE KEY") }

    /// Byte offset of the private section's length field in `encoded`.
    var sectionLengthOffset: Int {
        Self.magic.count + 12 + cipher.count + kdf.count + kdfOptions.count + 4 + 4 + publicKey.count
    }

    static func uint32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    static func string(_ value: [UInt8]) -> [UInt8] { uint32(UInt32(value.count)) + value }
    static func string(_ value: String) -> [UInt8] { string(Array(value.utf8)) }

    /// The decoded base64 body of any PEM-style armour.
    static func body(of armored: String) throws -> [UInt8] {
        let lines = armored.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }
        let base64 = lines.joined().filter { !$0.isWhitespace }
        return try #require(Data(base64Encoded: base64).map { [UInt8]($0) })
    }

    static func armor(_ body: [UInt8], label: String) -> String {
        let dashes = String(repeating: "-", count: 5)
        let base64 = Data(body).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "\(dashes)BEGIN \(label)\(dashes)\n\(base64)\n\(dashes)END \(label)\(dashes)\n"
    }

    /// The PEM label of an armoured fixture.
    static func label(of armored: String) throws -> String {
        let begin = try #require(armored.range(of: "BEGIN "))
        let end = try #require(armored.range(of: "-----", range: begin.upperBound..<armored.endIndex))
        return String(armored[begin.upperBound..<end.lowerBound])
    }
}

nonisolated extension Array where Element == UInt8 {
    /// Replaces every occurrence of `pattern` with an equal-length `replacement`.
    func replacingAll(_ pattern: [UInt8], with replacement: [UInt8]) -> [UInt8] {
        precondition(pattern.count == replacement.count && !pattern.isEmpty)
        var result = self
        var index = 0
        while index + pattern.count <= result.count {
            if Array(result[index..<(index + pattern.count)]) == pattern {
                result.replaceSubrange(index..<(index + pattern.count), with: replacement)
                index += pattern.count
            } else {
                index += 1
            }
        }
        return result
    }
}

/// Deterministic xorshift generator so fuzz-style tests are reproducible.
nonisolated struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

/// Verifies SSH agent signatures with platform APIs against an SSH public key blob.
nonisolated enum SSHSignatureVerifier {
    /// Splits an SSH `signature` blob into its algorithm name and raw signature.
    static func parts(_ signature: [UInt8]) throws -> (name: String, raw: [UInt8]) {
        var reader = SSHWireReader(signature)
        let name = try reader.readUTF8()
        let raw = try reader.readString()
        try #require(reader.isAtEnd)
        return (name, raw)
    }

    static func verify(signature: [UInt8], publicKeyBlob: [UInt8], message: [UInt8]) throws -> Bool {
        let (name, raw) = try parts(signature)
        var key = SSHWireReader(publicKeyBlob)
        let keyType = try key.readUTF8()
        switch keyType {
        case "ssh-ed25519":
            try #require(name == "ssh-ed25519")
            return try Curve25519.Signing.PublicKey(rawRepresentation: key.readString())
                .isValidSignature(raw, for: message)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            try #require(name == keyType)
            _ = try key.readUTF8()
            let point = try key.readString()
            var inner = SSHWireReader(raw)
            let rValue = try inner.readUnsignedMPInt()
            let sValue = try inner.readUnsignedMPInt()
            func padded(_ value: [UInt8], _ length: Int) -> [UInt8] {
                [UInt8](repeating: 0, count: length - value.count) + value
            }
            switch keyType {
            case "ecdsa-sha2-nistp256":
                let signature = try P256.Signing.ECDSASignature(rawRepresentation: padded(rValue, 32) + padded(sValue, 32))
                return try P256.Signing.PublicKey(x963Representation: point).isValidSignature(signature, for: message)
            case "ecdsa-sha2-nistp384":
                let signature = try P384.Signing.ECDSASignature(rawRepresentation: padded(rValue, 48) + padded(sValue, 48))
                return try P384.Signing.PublicKey(x963Representation: point).isValidSignature(signature, for: message)
            default:
                let signature = try P521.Signing.ECDSASignature(rawRepresentation: padded(rValue, 66) + padded(sValue, 66))
                return try P521.Signing.PublicKey(x963Representation: point).isValidSignature(signature, for: message)
            }
        case "ssh-rsa":
            let algorithm: SecKeyAlgorithm = switch name {
            case "rsa-sha2-512": .rsaSignatureMessagePKCS1v15SHA512
            case "rsa-sha2-256": .rsaSignatureMessagePKCS1v15SHA256
            default: .rsaSignatureMessagePKCS1v15SHA1
            }
            let exponent = try key.readUnsignedMPInt()
            let modulus = try key.readUnsignedMPInt()
            let der = DER.tagged(0x30, DER.integer(modulus) + DER.integer(exponent))
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
            let publicKey = try #require(SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil))
            return SecKeyVerifySignature(publicKey, algorithm, Data(message) as CFData, Data(raw) as CFData, nil)
        default:
            Issue.record("unexpected key type \(keyType)")
            return false
        }
    }
}

/// One private key fixture in one storage format, with the public key it must list.
nonisolated struct SSHKeyCase: Sendable, CustomTestStringConvertible {
    let name: String
    let privateKey: String
    let publicBase64: String

    var testDescription: String { name }

    var publicBlob: [UInt8] { [UInt8](Data(base64Encoded: publicBase64) ?? Data()) }

    /// The `public_key` text an item would hold for this key.
    var publicKeyText: String {
        var reader = SSHWireReader(publicBlob)
        let type = (try? reader.readUTF8()) ?? ""
        return "\(type) \(publicBase64) synthetic"
    }

    /// The same key stored with every newline replaced by a space.
    var flattened: SSHKeyCase {
        SSHKeyCase(name: "\(name) (single line)", privateKey: privateKey.replacingOccurrences(of: "\n", with: " "),
                   publicBase64: publicBase64)
    }

    static let unencrypted: [SSHKeyCase] = [
        SSHKeyCase(name: "Ed25519 OpenSSH", privateKey: SSHKeyFixtures.ed25519Private,
                   publicBase64: SSHKeyFixtures.ed25519PublicBase64),
        SSHKeyCase(name: "P-256 OpenSSH", privateKey: SSHKeyFixtures.p256Private, publicBase64: SSHKeyFixtures.p256PublicBase64),
        SSHKeyCase(name: "P-384 OpenSSH", privateKey: SSHKeyFixtures.p384Private, publicBase64: SSHKeyFixtures.p384PublicBase64),
        SSHKeyCase(name: "P-521 OpenSSH", privateKey: SSHKeyFixtures.p521Private, publicBase64: SSHKeyFixtures.p521PublicBase64),
        SSHKeyCase(name: "RSA OpenSSH", privateKey: SSHKeyFixtures.rsaPrivate, publicBase64: SSHKeyFixtures.rsaPublicBase64),
        SSHKeyCase(name: "RSA PKCS#1 PEM", privateKey: SSHKeyFixtures.rsaPkcs1Private,
                   publicBase64: SSHKeyFixtures.rsaPkcs1PublicBase64),
        SSHKeyCase(name: "RSA PKCS#8 PEM", privateKey: SSHKeyFixtures.rsaPkcs8Private,
                   publicBase64: SSHKeyFixtures.rsaPkcs8PublicBase64),
    ]

    static let encrypted: [SSHKeyCase] = [
        SSHKeyCase(name: "Ed25519 aes256-ctr", privateKey: SSHKeyFixtures.encCtrPrivate,
                   publicBase64: SSHKeyFixtures.encCtrPublicBase64),
        SSHKeyCase(name: "Ed25519 aes256-gcm", privateKey: SSHKeyFixtures.encGcmPrivate,
                   publicBase64: SSHKeyFixtures.encGcmPublicBase64),
        SSHKeyCase(name: "Ed25519 aes256-cbc", privateKey: SSHKeyFixtures.encCbcPrivate,
                   publicBase64: SSHKeyFixtures.encCbcPublicBase64),
        SSHKeyCase(name: "RSA encrypted OpenSSH", privateKey: SSHKeyFixtures.encRsaPrivate,
                   publicBase64: SSHKeyFixtures.encRsaPublicBase64),
    ]

    /// Every unencrypted fixture in its native format and in the legacy single-line form.
    static let signingMatrix: [SSHKeyCase] = unencrypted + unencrypted.map(\.flattened)
}

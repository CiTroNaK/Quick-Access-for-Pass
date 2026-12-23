import CryptoKit
import Foundation
import Security
import Testing
@testable import Quick_Access_for_Pass

@Suite("SSH private key parsing and signing")
struct SSHPrivateKeyTests {
    private static let message = Array("synthetic session data to sign".utf8)
    private static let passphrase = "correct horse"

    private static func blob(_ base64: String) throws -> [UInt8] {
        try #require(Data(base64Encoded: base64).map { [UInt8]($0) })
    }

    /// Splits an SSH `signature` blob into its algorithm name and raw signature.
    private static func signatureParts(_ signature: [UInt8]) throws -> (String, [UInt8]) {
        var reader = SSHWireReader(signature)
        let name = try reader.readUTF8()
        let raw = try reader.readString()
        #expect(reader.isAtEnd)
        return (name, raw)
    }

    private static func publicKeyParts(_ blob: [UInt8]) throws -> SSHWireReader {
        var reader = SSHWireReader(blob)
        _ = try reader.readUTF8()
        return reader
    }

    @Test("every supported key and storage format lists its derived public key and signs verifiably",
          arguments: SSHKeyCase.signingMatrix)
    func signsAndVerifies(_ fixture: SSHKeyCase) throws {
        var key = try SSHPrivateKey.parse(fixture.privateKey, passphrases: [])
        defer { key.wipe() }
        #expect(key.publicKeyBlob == fixture.publicBlob)
        #expect(!key.isEncryptedSource)
        let flagSets: [UInt32] = fixture.name.hasPrefix("RSA") ? [0, SSHPrivateKey.rsaSHA256Flag, SSHPrivateKey.rsaSHA512Flag] : [0]
        for flags in flagSets {
            let signature = try key.sign(Self.message, flags: flags)
            #expect(try SSHSignatureVerifier.verify(signature: signature, publicKeyBlob: fixture.publicBlob, message: Self.message))
        }
    }

    @Test("a wiped key refuses to sign", arguments: SSHKeyCase.unencrypted)
    func wipedKeyRefusesToSign(_ fixture: SSHKeyCase) throws {
        var key = try SSHPrivateKey.parse(fixture.privateKey, passphrases: [])
        key.wipe()
        #expect(throws: SSHKeyError.self) { try key.sign(Self.message, flags: 0) }
        // The public half stays listable.
        #expect(key.publicKeyBlob == fixture.publicBlob)
    }

    @Test("RSA keys honour the SHA-2 sign-request flags", arguments: [
        (UInt32(0), "ssh-rsa", SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA1),
        (SSHPrivateKey.rsaSHA256Flag, "rsa-sha2-256", SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256),
        (SSHPrivateKey.rsaSHA512Flag, "rsa-sha2-512", SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA512),
        // Both bits: SHA-256, as OpenSSH's ssh-agent picks.
        (SSHPrivateKey.rsaSHA256Flag | SSHPrivateKey.rsaSHA512Flag, "rsa-sha2-256",
         SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256)
    ])
    func rsa(flags: UInt32, algorithm: String, verification: SecKeyAlgorithm) throws {
        let key = try SSHPrivateKey.parse(SSHKeyFixtures.rsaPrivate)
        let publicBlob = try Self.blob(SSHKeyFixtures.rsaPublicBase64)
        #expect(key.publicKeyBlob == publicBlob)
        let (name, raw) = try Self.signatureParts(try key.sign(Self.message, flags: flags))
        #expect(name == algorithm)
        var parts = try Self.publicKeyParts(publicBlob)
        let exponent = try parts.readUnsignedMPInt()
        let modulus = try parts.readUnsignedMPInt()
        let der = DER.tagged(0x30, DER.integer(modulus) + DER.integer(exponent))
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let publicKey = try #require(SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil))
        #expect(SecKeyVerifySignature(publicKey, verification, Data(Self.message) as CFData, Data(raw) as CFData, nil))
    }

    @Test("RSA PEM keys (PKCS#1 and PKCS#8) give the same key as OpenSSH format", arguments: [
        SSHKeyFixtures.rsaPkcs1Private, SSHKeyFixtures.rsaPkcs8Private
    ])
    func rsaPEM(privateKey: String) throws {
        let key = try SSHPrivateKey.parse(privateKey)
        #expect(key.publicKeyBlob == (try Self.blob(SSHKeyFixtures.rsaPublicBase64)))
        _ = try key.sign(Self.message, flags: SSHPrivateKey.rsaSHA512Flag)
    }

    @Test("encrypted keys open with the right passphrase candidate", arguments: SSHKeyCase.encrypted)
    func encrypted(_ fixture: SSHKeyCase) throws {
        var key = try SSHPrivateKey.parse(fixture.privateKey, passphrases: ["wrong", Self.passphrase])
        defer { key.wipe() }
        #expect(key.publicKeyBlob == fixture.publicBlob)
        #expect(key.isEncryptedSource)
        let signature = try key.sign(Self.message, flags: SSHPrivateKey.rsaSHA256Flag)
        #expect(try SSHSignatureVerifier.verify(signature: signature, publicKeyBlob: fixture.publicBlob, message: Self.message))
        // The unencrypted header names the public key without any passphrase.
        #expect(SSHPrivateKey.declaredPublicKeyBlob(fixture.privateKey) == fixture.publicBlob)
    }

    @Test("a wrong, empty or missing passphrase throws passphraseRequired", arguments: SSHKeyCase.encrypted)
    func wrongPassphrase(_ fixture: SSHKeyCase) {
        #expect(throws: SSHKeyError.passphraseRequired) { try SSHPrivateKey.parse(fixture.privateKey, passphrases: ["wrong"]) }
        #expect(throws: SSHKeyError.passphraseRequired) { try SSHPrivateKey.parse(fixture.privateKey, passphrases: [""]) }
        #expect(throws: SSHKeyError.passphraseRequired) { try SSHPrivateKey.parse(fixture.privateKey, passphrases: []) }
    }

    @Test("only the first maxPassphraseCandidates candidates are tried")
    func candidateCap() throws {
        let wrong = (1..<SSHKeyLimits.maxPassphraseCandidates).map { "wrong \($0)" }
        let opened = try SSHPrivateKey.parse(SSHKeyFixtures.encCtrPrivate, passphrases: wrong + [Self.passphrase])
        #expect(opened.publicKeyBlob == (try Self.blob(SSHKeyFixtures.encCtrPublicBase64)))
        #expect(throws: SSHKeyError.passphraseRequired) {
            try SSHPrivateKey.parse(SSHKeyFixtures.encCtrPrivate, passphrases: wrong + ["wrong last", Self.passphrase])
        }
    }

    @Test("a key stored with newlines replaced by spaces still parses")
    func legacySingleLine() throws {
        let flattened = SSHKeyFixtures.ed25519Private.replacingOccurrences(of: "\n", with: " ")
        let key = try SSHPrivateKey.parse(flattened)
        #expect(key.publicKeyBlob == (try Self.blob(SSHKeyFixtures.ed25519PublicBase64)))
    }

    @Test("text that is not a supported private key is rejected")
    func rejectsOtherText() {
        #expect(throws: SSHKeyError.unsupportedFormat) { try SSHPrivateKey.parse("not a key") }
        #expect(throws: SSHKeyError.unsupportedFormat) {
            try SSHPrivateKey.parse(SSHKeyFixtures.rsaPkcs1Private.replacingOccurrences(of: "RSA PRIVATE", with: "DSA PRIVATE"))
        }
        #expect(SSHPrivateKey.declaredPublicKeyBlob("not a key") == nil)
        #expect(SSHPrivateKey.declaredPublicKeyBlob(SSHKeyFixtures.rsaPkcs1Private) == nil)
    }

    @Test("encrypted PEM keys and unsupported OpenSSH ciphers are rejected as unsupported encryption", arguments: [
        SSHKeyFixtures.rsaLegacyEncryptedPrivate,
        SSHKeyFixtures.rsaLegacyEncryptedPrivate.replacingOccurrences(of: "\n", with: " "),
        SSHKeyFixtures.rsaPkcs8EncryptedPrivate,
        SSHKeyFixtures.encChachaPrivate,
    ])
    func unsupportedEncryption(privateKey: String) {
        #expect(throws: SSHKeyError.unsupportedEncryption) {
            try SSHPrivateKey.parse(privateKey, passphrases: [Self.passphrase, "correcthorse"])
        }
    }

    @Test("big-integer remainder and decrement")
    func bigUnsigned() throws {
        #expect(try BigUnsigned.remainder([0x01, 0x00, 0x00], [0x07]) == [0x02]) // 65536 mod 7
        #expect(try BigUnsigned.remainder([0x12, 0x34, 0x56, 0x78, 0x9A], [0x01, 0x00]) == [0x9A])
        #expect(try BigUnsigned.remainder([0x05], [0x09]) == [0x05])
        #expect(try BigUnsigned.decrement([0x01, 0x00]) == [0x00, 0xFF])
        #expect(throws: SSHKeyError.malformed) { try BigUnsigned.remainder([0x05], [0x00]) }
    }

    @Test("passphrase candidates follow Pass CLI's field-name rules, named fields first")
    func passphraseCandidates() throws {
        let json = """
            {"id":"i","share_id":"s","vault_id":"v","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"Key","note":"","item_uuid":"u","content":{"SshKey":{"private_key":"","public_key":""}},
              "extra_fields":[{"name":"Notes","content":{"Hidden":"fallback"}},
                              {"name":"Key Passphrase","content":{"Text":"named"}},
                              {"name":"Comment","content":{"Text":"ignored"}},
                              {"name":"Password","content":{"Hidden":"named"}}]}}
            """
        let item = try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
        #expect(SSHKeyItemPassphrases.candidates(for: item) == ["named", "fallback"])
    }

    @Test("passphrase candidates are capped at maxPassphraseCandidates")
    func passphraseCandidatesCap() throws {
        let fields = (0..<12).map { #"{"name":"Secret \#($0)","content":{"Hidden":"value \#($0)"}}"# }
        let json = """
            {"id":"i","share_id":"s","vault_id":"v","state":"Active","flags":[],
             "create_time":"2026-10-01T12:00:00","modify_time":"2026-10-01T12:00:00",
             "content":{"title":"Key","note":"","item_uuid":"u","content":{"SshKey":{"private_key":"","public_key":""}},
              "extra_fields":[\(fields.joined(separator: ","))]}}
            """
        let item = try JSONDecoder().decode(CLIItem.self, from: Data(json.utf8))
        let candidates = SSHKeyItemPassphrases.candidates(for: item)
        #expect(candidates.count == SSHKeyLimits.maxPassphraseCandidates)
        #expect(candidates.first == "value 0")
    }
}

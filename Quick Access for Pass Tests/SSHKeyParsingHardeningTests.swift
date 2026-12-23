import Foundation
import Testing
@testable import Quick_Access_for_Pass

/// Untrusted-input hardening for in-app SSH key parsing: every malformed input must throw a
/// typed error, never trap, and never yield a key whose listed public key differs from the
/// private key it signs with.
@Suite("SSH key parsing hardening")
struct SSHKeyParsingHardeningTests {
    private static let passphrase = "correct horse"
    private static let allFixtures = SSHKeyCase.unencrypted + SSHKeyCase.encrypted

    private static func setUInt32(_ value: UInt32, at offset: Int, in bytes: [UInt8]) -> [UInt8] {
        var result = bytes
        result.replaceSubrange(offset..<(offset + 4), with: OpenSSHTestBody.uint32(value))
        return result
    }

    // MARK: - Truncation and length fields

    @Test("every 16-byte prefix of every fixture throws", arguments: SSHKeyParsingHardeningTests.allFixtures)
    func truncatedPrefixes(_ fixture: SSHKeyCase) throws {
        let label = try OpenSSHTestBody.label(of: fixture.privateKey)
        let body = try OpenSSHTestBody.body(of: fixture.privateKey)
        for length in stride(from: 0, to: body.count, by: 16) {
            let truncated = OpenSSHTestBody.armor(Array(body.prefix(length)), label: label)
            #expect(throws: SSHKeyError.self, "prefix \(length)") {
                try SSHPrivateKey.parse(truncated, passphrases: [Self.passphrase])
            }
        }
        // Truncating the armoured text itself (losing the END line) is also rejected.
        for length in stride(from: 0, to: fixture.privateKey.count, by: 16) {
            let text = String(fixture.privateKey.prefix(length))
            #expect(throws: SSHKeyError.self) { try SSHPrivateKey.parse(text, passphrases: [Self.passphrase]) }
        }
    }

    @Test("a 0xFFFFFFFF length field anywhere in the OpenSSH header or section throws malformed")
    func hugeLengthFields() throws {
        let body = try OpenSSHTestBody(armored: SSHKeyFixtures.ed25519Private)
        let encoded = body.encoded
        let magic = OpenSSHTestBody.magic.count
        // Cipher name length, then the private section length, then the first string inside it.
        let offsets = [magic, body.sectionLengthOffset, body.sectionLengthOffset + 4 + 8]
        for offset in offsets {
            let spliced = Self.setUInt32(0xFFFF_FFFF, at: offset, in: encoded)
            #expect(throws: SSHKeyError.malformed, "offset \(offset)") {
                try SSHPrivateKey.parse(OpenSSHTestBody.armor(spliced, label: "OPENSSH PRIVATE KEY"), passphrases: [])
            }
            if offset == magic {
                #expect(SSHPrivateKey.declaredPublicKeyBlob(OpenSSHTestBody.armor(spliced, label: "OPENSSH PRIVATE KEY")) == nil)
            }
        }
        // An mpint length inside an RSA private section.
        let rsa = try OpenSSHTestBody(armored: SSHKeyFixtures.rsaPrivate)
        var section = rsa.section
        // check-ints (8) + "ssh-rsa" string (11) → modulus mpint length.
        section = Self.setUInt32(0xFFFF_FFFF, at: 19, in: section)
        var spliced = rsa
        spliced.section = section
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(spliced.armored, passphrases: []) }
    }

    @Test("a DER length with an oversized long form throws malformed")
    func hugeDERLength() throws {
        let body = try OpenSSHTestBody.body(of: SSHKeyFixtures.rsaPkcs1Private)
        // Replace the outer SEQUENCE length (0x82 hi lo) with a four-byte 0xFFFFFFFF length.
        #expect(body[0] == 0x30 && body[1] == 0x82)
        let spliced = [0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF] + Array(body[4...])
        #expect(throws: SSHKeyError.malformed) {
            try SSHPrivateKey.parse(OpenSSHTestBody.armor(spliced, label: "RSA PRIVATE KEY"), passphrases: [])
        }
    }

    @Test("input over maxArmoredLength is rejected before decoding")
    func oversizedInput() {
        let padding = String(repeating: "A", count: SSHKeyLimits.maxArmoredLength)
        let text = SSHKeyFixtures.ed25519Private.replacingOccurrences(of: "\n", with: "\n\(padding)\n", range: nil)
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(text, passphrases: []) }
        #expect(SSHPrivateKey.declaredPublicKeyBlob(text) == nil)
    }

    // MARK: - OpenSSH structure

    @Test("nkeys other than 1 throws malformed", arguments: [UInt32(0), 2, 0xFFFF_FFFF])
    func keyCount(_ count: UInt32) throws {
        var body = try OpenSSHTestBody(armored: SSHKeyFixtures.ed25519Private)
        body.keyCount = count
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(body.armored, passphrases: []) }
        #expect(SSHPrivateKey.declaredPublicKeyBlob(body.armored) == nil)
    }

    @Test("mismatched check integers in an unencrypted key throw malformed",
          arguments: SSHKeyCase.unencrypted.filter { $0.privateKey.contains("OPENSSH") })
    func checkIntegers(_ fixture: SSHKeyCase) throws {
        var body = try OpenSSHTestBody(armored: fixture.privateKey)
        body.section[7] ^= 0x01
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(body.armored, passphrases: []) }
    }

    @Test("padding that is not 1, 2, 3… throws malformed",
          arguments: SSHKeyCase.unencrypted.filter { $0.privateKey.contains("OPENSSH") })
    func badPadding(_ fixture: SSHKeyCase) throws {
        var body = try OpenSSHTestBody(armored: fixture.privateKey)
        let last = try #require(body.section.last)
        // Comments end in a printable byte, so a last byte below 8 is padding.
        guard last >= 1, last < 8 else {
            // Already block-aligned: a full block of padding keeps alignment but breaks the sequence.
            body.section += [1, 2, 3, 4, 5, 6, 7, 9]
            #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(body.armored, passphrases: []) }
            return
        }
        body.section[body.section.count - 1] = last &+ 1
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(body.armored, passphrases: []) }

        // Dropping the padding misaligns the section to the cipher block size.
        var unaligned = try OpenSSHTestBody(armored: fixture.privateKey)
        unaligned.section.removeLast(Int(last))
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(unaligned.armored, passphrases: []) }
    }

    @Test("trailing bytes after the private section throw malformed")
    func trailingBytes() throws {
        var body = try OpenSSHTestBody(armored: SSHKeyFixtures.ed25519Private)
        body.trailer = [0, 0, 0, 0]
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(body.armored, passphrases: []) }
    }

    @Test("cipher none with a KDF, or a KDF with cipher none, is rejected")
    func inconsistentKDF() throws {
        var body = try OpenSSHTestBody(armored: SSHKeyFixtures.ed25519Private)
        body.kdf = Array("bcrypt".utf8)
        body.kdfOptions = OpenSSHTestBody.string(Array(repeating: 1, count: 16)) + OpenSSHTestBody.uint32(1)
        #expect(throws: SSHKeyError.self) { try SSHPrivateKey.parse(body.armored, passphrases: [Self.passphrase]) }
    }

    @Test("bcrypt rounds outside 1...maxBcryptRounds throw unsupportedEncryption before any derivation",
          arguments: [UInt32(0), UInt32(SSHKeyLimits.maxBcryptRounds + 1), 100_000, 0xFFFF_FFFF])
    func bcryptRounds(_ rounds: UInt32) throws {
        var body = try OpenSSHTestBody(armored: SSHKeyFixtures.encCtrPrivate)
        var options = body.kdfOptions
        options.replaceSubrange((options.count - 4)..<options.count, with: OpenSSHTestBody.uint32(rounds))
        body.kdfOptions = options
        #expect(throws: SSHKeyError.unsupportedEncryption) {
            try SSHPrivateKey.parse(body.armored, passphrases: [Self.passphrase])
        }
    }

    // MARK: - Public key binding

    @Test("a header public key from another key throws malformed", arguments: [
        (SSHKeyFixtures.ed25519Private, SSHKeyFixtures.encCtrPublicBase64),
        (SSHKeyFixtures.p256Private, SSHKeyFixtures.otherP256PublicBase64),
        (SSHKeyFixtures.rsaPrivate, SSHKeyFixtures.encRsaPublicBase64),
    ])
    func swappedHeaderPublicKey(privateKey: String, otherBase64: String) throws {
        var body = try OpenSSHTestBody(armored: privateKey)
        body.publicKey = [UInt8](try #require(Data(base64Encoded: otherBase64)))
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(body.armored, passphrases: []) }
    }

    /// Splices another key's public value into both the header and the private section, so the
    /// file is self-consistent and only derivation from the private scalar/seed can catch it.
    @Test("a public key swapped consistently in header and private section throws malformed", arguments: [
        (SSHKeyFixtures.ed25519Private, SSHKeyFixtures.ed25519PublicBase64, SSHKeyFixtures.encCtrPublicBase64),
        (SSHKeyFixtures.p256Private, SSHKeyFixtures.p256PublicBase64, SSHKeyFixtures.otherP256PublicBase64),
    ])
    func swappedPublicKeyEverywhere(privateKey: String, ownBase64: String, otherBase64: String) throws {
        let own = try Self.publicValue(ownBase64)
        let other = try Self.publicValue(otherBase64)
        let body = try OpenSSHTestBody.body(of: privateKey)
        let spliced = body.replacingAll(own, with: other)
        try #require(spliced != body)
        let text = OpenSSHTestBody.armor(spliced, label: "OPENSSH PRIVATE KEY")
        #expect(SSHPrivateKey.declaredPublicKeyBlob(text) == [UInt8](try #require(Data(base64Encoded: otherBase64))))
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(text, passphrases: []) }
    }

    /// The trailing public value (Ed25519 key or ECDSA point) of a public key blob.
    private static func publicValue(_ base64: String) throws -> [UInt8] {
        var reader = SSHWireReader([UInt8](try #require(Data(base64Encoded: base64))))
        let type = try reader.readUTF8()
        if type.hasPrefix("ecdsa-") { _ = try reader.readString() }
        return try reader.readString()
    }

    @Test("an RSA key whose modulus is not the product of its primes throws malformed")
    func inconsistentRSA() throws {
        let body = try OpenSSHTestBody(armored: SSHKeyFixtures.rsaPrivate)
        var section = body.section
        // check-ints (8) + "ssh-rsa" (4 + 7) + modulus length (4) + sign byte → flip a modulus byte.
        section[8 + 11 + 4 + 10] ^= 0x01
        var publicKey = body.publicKey
        // The header carries the same modulus; flip it identically so only n = p·q can catch it.
        if let range = Self.range(of: Array(body.section[(8 + 11 + 4)..<(8 + 11 + 4 + 64)]), in: publicKey) {
            publicKey[range.lowerBound + 10] ^= 0x01
        }
        var spliced = body
        spliced.section = section
        spliced.publicKey = publicKey
        #expect(throws: SSHKeyError.malformed) { try SSHPrivateKey.parse(spliced.armored, passphrases: []) }
    }

    private static func range(of pattern: [UInt8], in bytes: [UInt8]) -> Range<Int>? {
        guard pattern.count <= bytes.count else { return nil }
        for start in 0...(bytes.count - pattern.count) where Array(bytes[start..<(start + pattern.count)]) == pattern {
            return start..<(start + pattern.count)
        }
        return nil
    }

    // MARK: - Fuzz-style robustness

    @Test("random byte flips in every fixture never trap", arguments: SSHKeyParsingHardeningTests.allFixtures)
    func mutatedFixtures(_ fixture: SSHKeyCase) throws {
        var generator = SeededGenerator(seed: fixture.name.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 })
        let label = try OpenSSHTestBody.label(of: fixture.privateKey)
        let body = try OpenSSHTestBody.body(of: fixture.privateKey)
        for _ in 0..<200 {
            var mutated = body
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                let index = Int.random(in: 0..<mutated.count, using: &generator)
                mutated[index] = UInt8.random(in: 0...255, using: &generator)
            }
            let text = OpenSSHTestBody.armor(mutated, label: label)
            // No candidates: encrypted fixtures stop before key derivation.
            if var key = try? SSHPrivateKey.parse(text, passphrases: []) {
                // Anything that still parses must list the key it signs with.
                #expect(key.publicKeyBlob == SSHPrivateKey.declaredPublicKeyBlob(text) || !label.contains("OPENSSH"))
                key.wipe()
            }
            _ = SSHPrivateKey.declaredPublicKeyBlob(text)
        }
    }

    @Test("random armoured garbage never traps")
    func randomGarbage() {
        var generator = SeededGenerator(seed: 0xC0FFEE)
        let labels = ["OPENSSH PRIVATE KEY", "RSA PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "EC PRIVATE KEY"]
        for round in 0..<500 {
            let count = Int.random(in: 0..<400, using: &generator)
            var bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
            if round.isMultiple(of: 2) { bytes = OpenSSHTestBody.magic + bytes }
            let text = OpenSSHTestBody.armor(bytes, label: labels[round % labels.count])
            _ = try? SSHPrivateKey.parse(text, passphrases: [])
            _ = SSHPrivateKey.declaredPublicKeyBlob(text)
        }
    }
}

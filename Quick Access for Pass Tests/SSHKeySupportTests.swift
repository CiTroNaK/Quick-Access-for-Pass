import Foundation
import Testing
@testable import Quick_Access_for_Pass

@Suite("SSH key support classification")
struct SSHKeySupportTests {
    private static func content(_ privateKey: String, _ publicKey: String = "") -> CLISshKeyContent {
        CLISshKeyContent(privateKey: privateKey, publicKey: publicKey)
    }

    /// A cipher-`none` OpenSSH key whose header declares `publicKey`; the private section is
    /// placeholder bytes because classification reads only the header.
    private static func headerOnlyKey(publicKey: [UInt8], cipher: String = "none", kdf: String = "none") -> String {
        let section = [UInt8](repeating: 0, count: 8) + OpenSSHTestBody.string("placeholder") + [1, 2, 3, 4, 5]
        return OpenSSHTestBody(cipher: cipher, kdf: kdf, publicKey: publicKey, section: section).armored
    }

    private static func isNothing(_ result: (publicKey: Data?, isSupported: Bool)) -> Bool {
        result.publicKey == nil && !result.isSupported
    }

    private static func blob(_ base64: String) -> Data { Data(base64Encoded: base64) ?? Data() }

    // MARK: - Supported

    @Test("supported keys classify as their public blob and supported",
          arguments: SSHKeyCase.unencrypted + SSHKeyCase.encrypted + SSHKeyCase.unencrypted.map(\.flattened))
    func supported(_ fixture: SSHKeyCase) {
        let expected = Data(fixture.publicBlob)
        // Without public_key text: header, or the unencrypted PEM key itself.
        let bare = SSHKeySupport.classify(Self.content(fixture.privateKey))
        #expect(bare.publicKey == expected)
        #expect(bare.isSupported)
        // With matching public_key text.
        let withText = SSHKeySupport.classify(Self.content(fixture.privateKey, fixture.publicKeyText))
        #expect(withText.publicKey == expected)
        #expect(withText.isSupported)
    }

    @Test("the OpenSSH header wins over different public_key text")
    func headerPrecedence() {
        let other = SSHKeyCase.unencrypted[1]
        let result = SSHKeySupport.classify(Self.content(SSHKeyFixtures.ed25519Private, other.publicKeyText))
        #expect(result.publicKey == Self.blob(SSHKeyFixtures.ed25519PublicBase64))
        #expect(result.isSupported)
    }

    @Test("public_key text wins over a PEM key, which must then match it to be supported")
    func textPrecedenceOverPEM() {
        let other = SSHKeyCase.encrypted[3]
        let result = SSHKeySupport.classify(Self.content(SSHKeyFixtures.rsaPkcs1Private, other.publicKeyText))
        #expect(result.publicKey == Data(other.publicBlob))
        #expect(!result.isSupported)
    }

    // MARK: - Unsupported

    @Test("a security-key (sk-ssh-ed25519) key is listed but unsupported")
    func securityKey() {
        var writer = SSHWireWriter()
        writer.appendString("sk-ssh-ed25519@openssh.com")
        writer.appendString([UInt8](repeating: 7, count: 32))
        writer.appendString("ssh:")
        let result = SSHKeySupport.classify(Self.content(Self.headerOnlyKey(publicKey: writer.bytes)))
        #expect(result.publicKey == Data(writer.bytes))
        #expect(!result.isSupported)
    }

    @Test("a DSA key is listed but unsupported")
    func dsaKey() {
        var writer = SSHWireWriter()
        writer.appendString("ssh-dss")
        for byte: UInt8 in [0x41, 0x42, 0x43, 0x44] { writer.appendUnsignedMPInt([UInt8](repeating: byte, count: 20)) }
        let result = SSHKeySupport.classify(Self.content(Self.headerOnlyKey(publicKey: writer.bytes)))
        #expect(result.publicKey == Data(writer.bytes))
        #expect(!result.isSupported)
    }

    @Test("an OpenSSH certificate as public_key text is unsupported")
    func certificate() throws {
        let tokens = SSHKeyFixtures.rsaCertPublicText.split(separator: " ")
        let certBlob = try #require(Data(base64Encoded: String(tokens[1])))
        #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: certBlob) == "ssh-rsa-cert-v01@openssh.com")
        let result = SSHKeySupport.classify(Self.content(SSHKeyFixtures.rsaPkcs1Private, SSHKeyFixtures.rsaCertPublicText))
        #expect(result.publicKey == certBlob)
        #expect(!result.isSupported)
    }

    @Test("encrypted PEM keys are unsupported but still listed from public_key text", arguments: [
        SSHKeyFixtures.rsaPkcs8EncryptedPrivate, SSHKeyFixtures.rsaLegacyEncryptedPrivate,
    ])
    func encryptedPEM(privateKey: String) {
        let rsa = SSHKeyCase.unencrypted[5]
        let result = SSHKeySupport.classify(Self.content(privateKey, rsa.publicKeyText))
        #expect(result.publicKey == Data(rsa.publicBlob))
        #expect(!result.isSupported)
        #expect(Self.isNothing(SSHKeySupport.classify(Self.content(privateKey))))
    }

    @Test("an OpenSSH key with the chacha20-poly1305 cipher is unsupported")
    func chacha() {
        let result = SSHKeySupport.classify(Self.content(SSHKeyFixtures.encChachaPrivate))
        #expect(result.publicKey == Self.blob(SSHKeyFixtures.encChachaPublicBase64))
        #expect(!result.isSupported)
    }

    @Test("an OpenSSH key with bcrypt rounds over the limit is unsupported")
    func excessiveRounds() throws {
        var body = try OpenSSHTestBody(armored: SSHKeyFixtures.encCtrPrivate)
        var options = body.kdfOptions
        options.replaceSubrange((options.count - 4)..<options.count, with: OpenSSHTestBody.uint32(100_000))
        body.kdfOptions = options
        let result = SSHKeySupport.classify(Self.content(body.armored))
        #expect(result.publicKey == Self.blob(SSHKeyFixtures.encCtrPublicBase64))
        #expect(!result.isSupported)
    }

    @Test("empty or unreadable content classifies as nothing")
    func empty() {
        #expect(Self.isNothing(SSHKeySupport.classify(Self.content(""))))
        #expect(Self.isNothing(SSHKeySupport.classify(Self.content("   \n"))))
        #expect(Self.isNothing(SSHKeySupport.classify(Self.content("not a key", "ssh-ed25519 !!!"))))
        // A public key alone is listed but cannot sign.
        let result = SSHKeySupport.classify(Self.content("", SSHKeyCase.unencrypted[0].publicKeyText))
        #expect(result.publicKey == Self.blob(SSHKeyFixtures.ed25519PublicBase64))
        #expect(!result.isSupported)
    }

    @Test("public_key text whose type token disagrees with its blob is ignored")
    func mismatchedTextType() {
        let text = "ssh-rsa \(SSHKeyFixtures.ed25519PublicBase64)"
        #expect(Self.isNothing(SSHKeySupport.classify(Self.content("", text))))
    }

    // MARK: - Algorithm names

    @Test("algorithm(ofPublicKeyBlob:) names well-formed blobs", arguments: SSHKeyCase.unencrypted)
    func algorithmNames(_ fixture: SSHKeyCase) throws {
        let blob = Data(fixture.publicBlob)
        let name = try #require(SSHKeySupport.algorithm(ofPublicKeyBlob: blob))
        #expect(SSHKeySupport.supportedAlgorithms.contains(name))
        #expect(fixture.publicKeyText.hasPrefix(name + " "))
        for length in 0..<blob.count {
            #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: blob.prefix(length)) == nil, "prefix \(length)")
        }
        #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: blob + Data([0])) == nil)
    }

    @Test("supported algorithm names with inconsistent bodies are rejected")
    func inconsistentBlobs() {
        var curveMismatch = SSHWireWriter()
        curveMismatch.appendString("ecdsa-sha2-nistp256")
        curveMismatch.appendString("nistp384")
        curveMismatch.appendString([4] + [UInt8](repeating: 1, count: 64))
        #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: Data(curveMismatch.bytes)) == nil)

        var smallRSA = SSHWireWriter()
        smallRSA.appendString("ssh-rsa")
        smallRSA.appendUnsignedMPInt([0x01, 0x00, 0x01])
        smallRSA.appendUnsignedMPInt([0xC1] + [UInt8](repeating: 0x55, count: 63))
        #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: Data(smallRSA.bytes)) == nil)

        var hugeLength = SSHWireWriter()
        hugeLength.appendUInt32(0xFFFF_FFFF)
        #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: Data(hugeLength.bytes)) == nil)
        #expect(SSHKeySupport.algorithm(ofPublicKeyBlob: Data()) == nil)
    }

    // MARK: - Untrusted input

    @Test("random and mutated content never traps")
    func randomContent() throws {
        var generator = SeededGenerator(seed: 0x5EED_CAFE)
        let fixtures = SSHKeyCase.unencrypted + SSHKeyCase.encrypted
        for round in 0..<600 {
            let fixture = fixtures[round % fixtures.count]
            let privateKey: String
            let publicKey: String
            switch round % 3 {
            case 0:
                let label = try OpenSSHTestBody.label(of: fixture.privateKey)
                var body = try OpenSSHTestBody.body(of: fixture.privateKey)
                for _ in 0..<Int.random(in: 1...3, using: &generator) {
                    body[Int.random(in: 0..<body.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator)
                }
                privateKey = OpenSSHTestBody.armor(body, label: label)
                publicKey = fixture.publicKeyText
            case 1:
                let bytes = (0..<Int.random(in: 0..<300, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }
                privateKey = OpenSSHTestBody.armor(OpenSSHTestBody.magic + bytes, label: "OPENSSH PRIVATE KEY")
                publicKey = "ssh-ed25519 " + Data(bytes).base64EncodedString()
            default:
                let scalars = (0..<Int.random(in: 0..<200, using: &generator)).compactMap { _ in
                    Unicode.Scalar(UInt32.random(in: 0...0x2FF, using: &generator))
                }
                privateKey = String(String.UnicodeScalarView(scalars))
                publicKey = String(privateKey.reversed())
            }
            let result = SSHKeySupport.classify(Self.content(privateKey, publicKey))
            if result.isSupported { #expect(result.publicKey != nil) }
        }
    }
}

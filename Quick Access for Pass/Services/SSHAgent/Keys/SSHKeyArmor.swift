import Foundation

/// PEM-style armour: `-----BEGIN <label>-----`, optional RFC 1421 headers, base64 body.
/// Whitespace inside the body is ignored, which also accepts keys stored with newlines replaced
/// by spaces.
nonisolated struct SSHKeyArmor: Sendable {
    static let openSSHLabel = "OPENSSH PRIVATE KEY"

    let label: String
    /// Legacy `Proc-Type: 4,ENCRYPTED` PEM. The body of such a key is never decoded.
    let isEncrypted: Bool
    /// The decoded body; may hold unencrypted private material, so callers wipe it.
    var body: [UInt8]

    private static let dashes = "-----"
    private static let maxLabelLength = 64

    init(_ text: String) throws {
        guard text.utf8.count <= SSHKeyLimits.maxArmoredLength else { throw SSHKeyError.malformed }
        guard let begin = text.range(of: "\(Self.dashes)BEGIN "),
              let labelEnd = text.range(of: Self.dashes, range: begin.upperBound..<text.endIndex) else {
            throw SSHKeyError.unsupportedFormat
        }
        let label = String(text[begin.upperBound..<labelEnd.lowerBound])
        guard !label.isEmpty, label.count <= Self.maxLabelLength, !label.contains(where: \.isNewline),
              let end = text.range(of: "\(Self.dashes)END \(label)\(Self.dashes)", range: labelEnd.upperBound..<text.endIndex) else {
            throw SSHKeyError.unsupportedFormat
        }
        var inner = Substring(text[labelEnd.upperBound..<end.lowerBound])
        self.label = label
        // Legacy PEM headers ("Proc-Type:", "DEK-Info:") precede a blank line.
        if inner.contains("Proc-Type:") || inner.contains("DEK-Info:") {
            if inner.contains("ENCRYPTED") {
                self.isEncrypted = true
                self.body = []
                return
            }
            guard let blank = inner.range(of: "\n\n") ?? inner.range(of: "\r\n\r\n") else { throw SSHKeyError.malformed }
            inner = inner[blank.upperBound...]
        }
        self.isEncrypted = false
        let base64 = inner.filter { !$0.isWhitespace }
        guard var decoded = Data(base64Encoded: base64) else { throw SSHKeyError.malformed }
        self.body = [UInt8](decoded)
        decoded.resetBytes(in: 0..<decoded.count)
    }
}

/// An `openssh-key-v1` container's unencrypted header and private section, structurally parsed
/// but not decrypted. Reading it needs no passphrase.
nonisolated struct OpenSSHKeyHeader: Sendable {
    static let magic = Array("openssh-key-v1".utf8) + [0]

    let cipher: String
    let kdf: String
    let kdfOptions: [UInt8]
    /// The public key blob the file declares; untrusted until compared with the derived key.
    let publicKey: [UInt8]
    /// The (possibly encrypted) private section; may hold plaintext secrets for cipher `none`.
    var privateSection: [UInt8]
    /// Bytes after the private section: an authentication tag for AEAD ciphers.
    let trailer: [UInt8]

    var isEncrypted: Bool { cipher != "none" }

    init(body: [UInt8]) throws {
        var reader = SSHWireReader(body)
        guard try reader.readBytes(count: Self.magic.count) == Self.magic else { throw SSHKeyError.malformed }
        cipher = try reader.readUTF8()
        kdf = try reader.readUTF8()
        kdfOptions = try reader.readString()
        guard try reader.readUInt32() == 1 else { throw SSHKeyError.malformed }
        publicKey = try reader.readString()
        guard !publicKey.isEmpty else { throw SSHKeyError.malformed }
        privateSection = try reader.readString()
        trailer = try reader.readBytes(count: reader.remainingCount)
    }

    /// The cipher and bcrypt parameters, checked against what Quick Access supports and the
    /// limits, before any key derivation runs.
    func encryption() throws -> OpenSSHEncryption {
        guard let cipher = OpenSSHCipher(rawValue: cipher) else { throw SSHKeyError.unsupportedEncryption }
        guard trailer.count == cipher.tagLength,
              !privateSection.isEmpty, privateSection.count.isMultiple(of: cipher.blockSize) else {
            throw SSHKeyError.malformed
        }
        if cipher == .none {
            guard kdf == "none", kdfOptions.isEmpty else { throw SSHKeyError.malformed }
            return OpenSSHEncryption(cipher: cipher, salt: [], rounds: 0)
        }
        guard kdf == "bcrypt" else { throw SSHKeyError.unsupportedEncryption }
        var options = SSHWireReader(kdfOptions)
        let salt = try options.readString()
        let rounds = try options.readUInt32()
        guard options.isAtEnd, !salt.isEmpty, salt.count <= 1024 else { throw SSHKeyError.malformed }
        guard rounds >= 1, rounds <= UInt32(SSHKeyLimits.maxBcryptRounds) else { throw SSHKeyError.unsupportedEncryption }
        return OpenSSHEncryption(cipher: cipher, salt: salt, rounds: Int(rounds))
    }
}

nonisolated enum OpenSSHCipher: String, Sendable {
    case none
    case aes256CTR = "aes256-ctr"
    case aes256CBC = "aes256-cbc"
    case aes256GCM = "aes256-gcm@openssh.com"

    var keyLength: Int { 32 }
    var ivLength: Int { self == .aes256GCM ? 12 : 16 }
    var blockSize: Int { self == .none ? 8 : 16 }
    var tagLength: Int { self == .aes256GCM ? 16 : 0 }
}

nonisolated struct OpenSSHEncryption: Sendable {
    let cipher: OpenSSHCipher
    let salt: [UInt8]
    let rounds: Int
}

import CommonCrypto
import CryptoKit
import Foundation

nonisolated extension SSHPrivateKey {
    /// Parses an OpenSSH (`openssh-key-v1`) or RSA PEM (PKCS#1 / unencrypted PKCS#8) private key,
    /// trying at most `SSHKeyLimits.maxPassphraseCandidates` passphrases in order when the key is
    /// encrypted. CPU-heavy (bcrypt-pbkdf, RSA validation): call off the cooperative pool.
    static func parse(_ text: String, passphrases: [String] = []) throws -> SSHPrivateKey {
        var armor = try SSHKeyArmor(text)
        defer { armor.body.wipe() }
        switch armor.label {
        case SSHKeyArmor.openSSHLabel:
            return try parseOpenSSH(armor.body, passphrases: Array(passphrases.prefix(SSHKeyLimits.maxPassphraseCandidates)))
        case "RSA PRIVATE KEY", "PRIVATE KEY":
            guard !armor.isEncrypted else { throw SSHKeyError.unsupportedEncryption }
            let components = armor.label == "PRIVATE KEY"
                ? try RSAKeyComponents.fromPKCS8(armor.body)
                : try RSAKeyComponents.fromPKCS1(armor.body)
            return try SSHPrivateKey(material: .rsa(components), isEncryptedSource: false)
        case "ENCRYPTED PRIVATE KEY":
            throw SSHKeyError.unsupportedEncryption
        default:
            throw armor.isEncrypted ? SSHKeyError.unsupportedEncryption : SSHKeyError.unsupportedFormat
        }
    }

    /// The public key blob an OpenSSH private key declares in its unencrypted header, without
    /// decrypting anything. Untrusted: `parse` rejects keys whose derived blob differs. Returns
    /// nil for other formats and unreadable headers.
    static func declaredPublicKeyBlob(_ text: String) -> [UInt8]? {
        guard var armor = try? SSHKeyArmor(text) else { return nil }
        defer { armor.body.wipe() }
        guard armor.label == SSHKeyArmor.openSSHLabel, var header = try? OpenSSHKeyHeader(body: armor.body) else {
            return nil
        }
        header.privateSection.wipe()
        return header.publicKey
    }

    private static func parseOpenSSH(_ body: [UInt8], passphrases: [String]) throws -> SSHPrivateKey {
        var header = try OpenSSHKeyHeader(body: body)
        defer { header.privateSection.wipe() }
        let encryption = try header.encryption()
        var key = if encryption.cipher == .none {
            try decodePrivateSection(header.privateSection, blockSize: encryption.cipher.blockSize, isEncryptedSource: false)
        } else {
            try decryptWithCandidates(header: header, encryption: encryption, passphrases: passphrases)
        }
        guard key.publicKeyBlob == header.publicKey else {
            key.wipe()
            throw SSHKeyError.malformed
        }
        return key
    }

    private static func decryptWithCandidates(
        header: OpenSSHKeyHeader, encryption: OpenSSHEncryption, passphrases: [String]
    ) throws -> SSHPrivateKey {
        let cipher = encryption.cipher
        for passphrase in passphrases where !passphrase.isEmpty {
            var password = Array(passphrase.utf8)
            var derived = try BcryptPBKDF.derive(
                password: password, salt: encryption.salt, rounds: encryption.rounds,
                keyLength: cipher.keyLength + cipher.ivLength
            )
            password.wipe()
            var cipherKey = Array(derived[..<cipher.keyLength])
            let iv = Array(derived[cipher.keyLength...])
            derived.wipe()
            let decrypted = try? decrypt(cipher: cipher, key: cipherKey, iv: iv, data: header.privateSection, tag: header.trailer)
            cipherKey.wipe()
            // A wrong passphrase fails authentication (GCM) or leaves the check integers unequal.
            guard var plaintext = decrypted else { continue }
            defer { plaintext.wipe() }
            guard checkIntegersMatch(plaintext) else { continue }
            return try decodePrivateSection(plaintext, blockSize: cipher.blockSize, isEncryptedSource: true)
        }
        throw SSHKeyError.passphraseRequired
    }

    private static func decrypt(cipher: OpenSSHCipher, key: [UInt8], iv: [UInt8], data: [UInt8], tag: [UInt8]) throws -> [UInt8] {
        if cipher == .aes256GCM {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: data, tag: tag)
            return Array(try AES.GCM.open(box, using: SymmetricKey(data: key)))
        }
        guard data.count.isMultiple(of: kCCBlockSizeAES128) else { throw SSHKeyError.malformed }
        let mode = cipher == .aes256CTR ? CCMode(kCCModeCTR) : CCMode(kCCModeCBC)
        var cryptor: CCCryptorRef?
        let created = CCCryptorCreateWithMode(
            CCOperation(kCCDecrypt), mode, CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
            iv, key, key.count, nil, 0, 0, CCModeOptions(cipher == .aes256CTR ? kCCModeOptionCTR_BE : 0), &cryptor
        )
        guard created == kCCSuccess, let cryptor else { throw SSHKeyError.malformed }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        let status = CCCryptorUpdate(cryptor, data, data.count, &output, output.count, &moved)
        guard status == kCCSuccess, moved == data.count else {
            output.wipe()
            throw SSHKeyError.malformed
        }
        return output
    }

    private static func checkIntegersMatch(_ section: [UInt8]) -> Bool {
        var reader = SSHWireReader(section)
        guard let first = try? reader.readUInt32(), let second = try? reader.readUInt32() else { return false }
        return first == second
    }

    /// Decodes a decrypted private section: equal check integers, one key, a comment and
    /// `1, 2, 3…` padding to the cipher block size. The section's own public value must equal the
    /// one derived from the private scalar or seed.
    private static func decodePrivateSection(_ section: [UInt8], blockSize: Int, isEncryptedSource: Bool) throws -> SSHPrivateKey {
        guard checkIntegersMatch(section), section.count.isMultiple(of: blockSize) else { throw SSHKeyError.malformed }
        var reader = SSHWireReader(section)
        _ = try reader.readBytes(count: 8)
        let keyType = try reader.readUTF8()
        var (key, sectionPublic) = switch keyType {
        case "ssh-ed25519": try decodeEd25519(&reader, isEncryptedSource: isEncryptedSource)
        case "ssh-rsa": try decodeRSA(&reader, isEncryptedSource: isEncryptedSource)
        default: try decodeECDSA(keyType: keyType, &reader, isEncryptedSource: isEncryptedSource)
        }
        do {
            guard key.publicKeyBlob == sectionPublic else { throw SSHKeyError.malformed }
            _ = try reader.readString() // comment
            let padding = try reader.readBytes(count: reader.remainingCount)
            guard padding.count < blockSize, padding.enumerated().allSatisfy({ $1 == UInt8($0 + 1) }) else {
                throw SSHKeyError.malformed
            }
        } catch {
            key.wipe()
            throw error
        }
        return key
    }

    /// An Ed25519 key and the public key blob its private section declares.
    private static func decodeEd25519(
        _ reader: inout SSHWireReader, isEncryptedSource: Bool
    ) throws -> (SSHPrivateKey, [UInt8]) {
        let publicKey = try reader.readString()
        var privateKey = try reader.readString()
        defer { privateKey.wipe() }
        guard publicKey.count == 32, privateKey.count == 64, Array(privateKey[32...]) == publicKey else {
            throw SSHKeyError.malformed
        }
        var sectionPublic = SSHWireWriter()
        sectionPublic.appendString("ssh-ed25519")
        sectionPublic.appendString(publicKey)
        let key = try SSHPrivateKey(material: .ed25519(seed: Array(privateKey[..<32])), isEncryptedSource: isEncryptedSource)
        return (key, sectionPublic.bytes)
    }

    /// An ECDSA key and the public key blob its private section declares.
    private static func decodeECDSA(
        keyType: String, _ reader: inout SSHWireReader, isEncryptedSource: Bool
    ) throws -> (SSHPrivateKey, [UInt8]) {
        guard keyType.hasPrefix("ecdsa-sha2-"), let curve = ECDSACurve(rawValue: try reader.readUTF8()),
              curve.keyType == keyType else {
            throw SSHKeyError.unsupportedKeyType
        }
        let point = try reader.readString()
        var scalar = try reader.readUnsignedMPInt()
        defer { scalar.wipe() }
        guard scalar.count <= curve.scalarLength else { throw SSHKeyError.malformed }
        var sectionPublic = SSHWireWriter()
        sectionPublic.appendString(keyType)
        sectionPublic.appendString(curve.rawValue)
        sectionPublic.appendString(point)
        let padded = [UInt8](repeating: 0, count: curve.scalarLength - scalar.count) + scalar
        let key = try SSHPrivateKey(material: .ecdsa(curve: curve, scalar: padded), isEncryptedSource: isEncryptedSource)
        return (key, sectionPublic.bytes)
    }

    /// An RSA key and the public key blob its private section declares.
    private static func decodeRSA(
        _ reader: inout SSHWireReader, isEncryptedSource: Bool
    ) throws -> (SSHPrivateKey, [UInt8]) {
        var components = RSAKeyComponents(
            modulus: try reader.readUnsignedMPInt(), publicExponent: try reader.readUnsignedMPInt(),
            privateExponent: [], prime1: [], prime2: [], coefficient: []
        )
        do {
            components.privateExponent = try reader.readUnsignedMPInt()
            components.coefficient = try reader.readUnsignedMPInt()
            components.prime1 = try reader.readUnsignedMPInt()
            components.prime2 = try reader.readUnsignedMPInt()
        } catch {
            components.wipe()
            throw error
        }
        var sectionPublic = SSHWireWriter()
        sectionPublic.appendString("ssh-rsa")
        sectionPublic.appendUnsignedMPInt(components.publicExponent)
        sectionPublic.appendUnsignedMPInt(components.modulus)
        let key = try SSHPrivateKey(material: .rsa(components), isEncryptedSource: isEncryptedSource)
        return (key, sectionPublic.bytes)
    }
}

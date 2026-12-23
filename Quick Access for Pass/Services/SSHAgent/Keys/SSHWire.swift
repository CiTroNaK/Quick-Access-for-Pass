import Foundation

/// Errors from in-app SSH private key parsing and signing. Cases carry no payload, so nothing
/// derived from an untrusted key file can reach logs or clients through an error.
nonisolated enum SSHKeyError: Error, Equatable, Sendable {
    /// The text is not a private key format Quick Access can read.
    case unsupportedFormat
    /// The key algorithm (for example a security key or a post-quantum hybrid) cannot sign here.
    case unsupportedKeyType
    /// The key is encrypted with a cipher, key-derivation function or cost Quick Access does not use.
    case unsupportedEncryption
    /// The key is encrypted and none of the item's passphrase candidates opened it.
    case passphraseRequired
    /// The key structure is damaged, over a size limit, or internally inconsistent.
    case malformed
    /// The platform rejected the key, failed to sign, or the key was already wiped.
    case signingFailed
}

/// Limits applied to untrusted SSH key input before any allocation or key derivation.
nonisolated enum SSHKeyLimits: Sendable {
    /// Highest accepted bcrypt-pbkdf cost; `ssh-keygen` defaults to 16.
    static let maxBcryptRounds = 1024
    /// Passphrase candidates tried per encrypted key.
    static let maxPassphraseCandidates = 8
    /// Longest accepted armoured private key text, in characters.
    static let maxArmoredLength = 64 * 1024
    /// Accepted RSA modulus sizes, in bits.
    static let rsaModulusBits = 1024...16384
    /// Longest accepted wire `string` field, in bytes.
    static let maxStringLength = 64 * 1024
}

/// Reads RFC 4251 wire values: `uint32`, `string` and `mpint`. Every read is bounds-checked and
/// throws `SSHKeyError.malformed`; no length arithmetic can trap.
nonisolated struct SSHWireReader: Sendable {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }
    init(_ data: Data) { self.bytes = [UInt8](data) }

    var isAtEnd: Bool { offset == bytes.count }
    var remainingCount: Int { bytes.count - offset }

    mutating func readUInt32() throws -> UInt32 {
        guard remainingCount >= 4 else { throw SSHKeyError.malformed }
        let value = bytes[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        offset += 4
        return value
    }

    mutating func readBytes(count: Int) throws -> [UInt8] {
        let (end, overflow) = offset.addingReportingOverflow(count)
        guard count >= 0, !overflow, end <= bytes.count else { throw SSHKeyError.malformed }
        let result = Array(bytes[offset..<end])
        offset = end
        return result
    }

    /// A length-prefixed byte string of at most `SSHKeyLimits.maxStringLength` bytes.
    mutating func readString() throws -> [UInt8] {
        let length = try readUInt32()
        guard length <= UInt32(SSHKeyLimits.maxStringLength) else { throw SSHKeyError.malformed }
        return try readBytes(count: Int(length))
    }

    mutating func readUTF8() throws -> String {
        guard let text = String(bytes: try readString(), encoding: .utf8) else { throw SSHKeyError.malformed }
        return text
    }

    /// An unsigned `mpint` with any sign-padding byte removed. The raw copy is wiped, since
    /// mpints carry private exponents and primes.
    mutating func readUnsignedMPInt() throws -> [UInt8] {
        var raw = try readString()
        defer { raw.wipe() }
        guard raw.first.map({ $0 & 0x80 == 0 }) ?? true else { throw SSHKeyError.malformed }
        return Array(raw.drop { $0 == 0 })
    }
}

nonisolated struct SSHWireWriter: Sendable {
    private(set) var bytes: [UInt8] = []

    mutating func appendUInt32(_ value: UInt32) {
        bytes += [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    /// Appends a length-prefixed string. Callers only write values bounded by parsing limits.
    mutating func appendString<C: Collection>(_ value: C) where C.Element == UInt8 {
        appendUInt32(UInt32(clamping: value.count))
        bytes += value
    }

    mutating func appendString(_ value: String) { appendString(Array(value.utf8)) }

    /// Encodes a non-negative big-endian integer as an `mpint`.
    mutating func appendUnsignedMPInt(_ magnitude: [UInt8]) {
        var trimmed = Array(magnitude.drop { $0 == 0 })
        if let first = trimmed.first, first & 0x80 != 0 { trimmed.insert(0, at: 0) }
        appendString(trimmed)
    }
}

nonisolated extension Array where Element: FixedWidthInteger {
    /// Best-effort clearing of secret bytes or limbs before release. Copies made by the platform,
    /// copy-on-write sharing or the optimizer are outside this guarantee.
    mutating func wipe() {
        for index in indices { self[index] = 0 }
    }
}

import Foundation
import Security

/// RSA private key components as unsigned big-endian magnitudes, leading zeros removed.
nonisolated struct RSAKeyComponents: Sendable {
    var modulus: [UInt8]
    var publicExponent: [UInt8]
    var privateExponent: [UInt8]
    var prime1: [UInt8]
    var prime2: [UInt8]
    /// `prime2⁻¹ mod prime1` (PKCS#1 `coefficient`, OpenSSH `iqmp`).
    var coefficient: [UInt8]

    /// Best effort: clears the private components held by this value only.
    mutating func wipe() {
        privateExponent.wipe()
        prime1.wipe()
        prime2.wipe()
        coefficient.wipe()
    }

    /// Size of the modulus in bits.
    var modulusBits: Int { BigUnsigned.bitLength(modulus) }

    /// Rejects keys outside the size limits or whose modulus is not the product of its primes,
    /// so the listed public key (modulus and exponent) is bound to the private material.
    func validate() throws {
        guard SSHKeyLimits.rsaModulusBits.contains(modulusBits),
              let lastExponentByte = publicExponent.last, lastExponentByte & 1 == 1,
              publicExponent.count <= modulus.count else {
            throw SSHKeyError.malformed
        }
        for component in [privateExponent, prime1, prime2, coefficient] where component.isEmpty || component.count > modulus.count {
            throw SSHKeyError.malformed
        }
        var product = BigUnsigned.multiply(prime1, prime2)
        defer { product.wipe() }
        guard product == modulus else { throw SSHKeyError.malformed }
    }

    /// PKCS#1 `RSAPrivateKey` DER, as `SecKeyCreateWithData` expects. The caller wipes the result.
    func pkcs1DER() throws -> [UInt8] {
        var prime1MinusOne = try BigUnsigned.decrement(prime1)
        var prime2MinusOne = try BigUnsigned.decrement(prime2)
        defer {
            prime1MinusOne.wipe()
            prime2MinusOne.wipe()
        }
        var exponent1 = try BigUnsigned.remainder(privateExponent, prime1MinusOne)
        var exponent2 = try BigUnsigned.remainder(privateExponent, prime2MinusOne)
        defer {
            exponent1.wipe()
            exponent2.wipe()
        }
        var content: [UInt8] = []
        defer { content.wipe() }
        DER.appendInteger([0], to: &content)
        for value in [modulus, publicExponent, privateExponent, prime1, prime2, exponent1, exponent2, coefficient] {
            DER.appendInteger(value, to: &content)
        }
        var out: [UInt8] = [0x30] + DER.length(content.count)
        out.reserveCapacity(out.count + content.count)
        out += content
        return out
    }

    /// A platform private key for these components, after `validate()`.
    func secKey() throws -> SecKey {
        var der = try pkcs1DER()
        defer { der.wipe() }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil) else {
            throw SSHKeyError.malformed
        }
        return key
    }

    /// Parses two-prime PKCS#1 `RSAPrivateKey` DER.
    static func fromPKCS1(_ der: [UInt8]) throws -> RSAKeyComponents {
        var outer = DERReader(der)
        var sequence = try outer.readSequence()
        guard outer.isAtEnd, try sequence.readUnsignedInteger().isEmpty else { throw SSHKeyError.malformed }
        var components = RSAKeyComponents(
            modulus: try sequence.readUnsignedInteger(), publicExponent: try sequence.readUnsignedInteger(),
            privateExponent: [], prime1: [], prime2: [], coefficient: []
        )
        do {
            components.privateExponent = try sequence.readUnsignedInteger()
            components.prime1 = try sequence.readUnsignedInteger()
            components.prime2 = try sequence.readUnsignedInteger()
            var exponent1 = try sequence.readUnsignedInteger()
            var exponent2 = try sequence.readUnsignedInteger()
            exponent1.wipe()
            exponent2.wipe()
            components.coefficient = try sequence.readUnsignedInteger()
            // Multi-prime keys (`otherPrimeInfos`) are not supported.
            guard sequence.isAtEnd else { throw SSHKeyError.malformed }
        } catch {
            components.wipe()
            throw error
        }
        return components
    }

    /// Parses an unencrypted PKCS#8 `PrivateKeyInfo` holding an RSA key.
    static func fromPKCS8(_ der: [UInt8]) throws -> RSAKeyComponents {
        var outer = DERReader(der)
        var sequence = try outer.readSequence()
        guard outer.isAtEnd, try sequence.readUnsignedInteger().count <= 1 else { throw SSHKeyError.malformed }
        var algorithm = try sequence.readSequence()
        let rsaEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
        guard try algorithm.read(tag: 0x06) == rsaEncryption else { throw SSHKeyError.unsupportedKeyType }
        var inner = try sequence.read(tag: 0x04)
        defer { inner.wipe() }
        return try fromPKCS1(inner)
    }
}

nonisolated enum DER: Sendable {
    static func length(_ count: Int) -> [UInt8] {
        guard count >= 0x80 else { return [UInt8(count)] }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tagged(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + length(content.count) + content
    }

    static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        appendInteger(magnitude, to: &out)
        return out
    }

    /// Appends an INTEGER without building intermediate copies of the magnitude.
    static func appendInteger(_ magnitude: [UInt8], to out: inout [UInt8]) {
        let significant = magnitude.drop { $0 == 0 }
        let needsSignByte = significant.first.map { $0 & 0x80 != 0 } ?? true
        out.append(0x02)
        out += length(significant.count + (needsSignByte ? 1 : 0))
        if needsSignByte { out.append(0) }
        out += significant
    }
}

/// A bounds-checked DER reader over a window of one shared buffer, so nested reads never copy
/// the enclosing (secret-bearing) structure.
nonisolated struct DERReader: Sendable {
    private let bytes: [UInt8]
    private var offset: Int
    private let end: Int

    init(_ bytes: [UInt8]) {
        self.init(bytes: bytes, range: 0..<bytes.count)
    }

    private init(bytes: [UInt8], range: Range<Int>) {
        self.bytes = bytes
        self.offset = range.lowerBound
        self.end = range.upperBound
    }

    var isAtEnd: Bool { offset == end }

    private mutating func readElement(tag expected: UInt8) throws -> Range<Int> {
        guard end - offset >= 2, bytes[offset] == expected else { throw SSHKeyError.malformed }
        let first = bytes[offset + 1]
        offset += 2
        var length = Int(first)
        if first & 0x80 != 0 {
            let count = Int(first & 0x7F)
            guard (1...4).contains(count), count <= end - offset else { throw SSHKeyError.malformed }
            length = bytes[offset..<(offset + count)].reduce(0) { ($0 << 8) | Int($1) }
            offset += count
        }
        guard length <= end - offset else { throw SSHKeyError.malformed }
        let range = offset..<(offset + length)
        offset += length
        return range
    }

    mutating func read(tag expected: UInt8) throws -> [UInt8] {
        Array(bytes[try readElement(tag: expected)])
    }

    mutating func readSequence() throws -> DERReader {
        DERReader(bytes: bytes, range: try readElement(tag: 0x30))
    }

    mutating func readUnsignedInteger() throws -> [UInt8] {
        let range = try readElement(tag: 0x02)
        guard let first = range.first, bytes[first] & 0x80 == 0 else { throw SSHKeyError.malformed }
        return Array(bytes[range].drop { $0 == 0 })
    }
}

/// The big-integer operations RSA validation and CRT exponents need, on big-endian magnitudes.
/// Inputs are bounded by `SSHKeyLimits` before these run.
nonisolated enum BigUnsigned: Sendable {
    static func bitLength(_ value: [UInt8]) -> Int {
        guard let index = value.firstIndex(where: { $0 != 0 }) else { return 0 }
        let leading = value[index]
        return (value.count - index - 1) * 8 + (8 - leading.leadingZeroBitCount)
    }

    static func decrement(_ value: [UInt8]) throws -> [UInt8] {
        guard value.contains(where: { $0 != 0 }) else { throw SSHKeyError.malformed }
        var result = value
        var index = result.count - 1
        while index >= 0 {
            if result[index] > 0 {
                result[index] -= 1
                return result
            }
            result[index] = 0xFF
            index -= 1
        }
        throw SSHKeyError.malformed
    }

    /// `lhs × rhs` by schoolbook multiplication, with leading zeros removed.
    static func multiply(_ lhs: [UInt8], _ rhs: [UInt8]) -> [UInt8] {
        var left = limbs(lhs)
        var right = limbs(rhs)
        var product = [UInt32](repeating: 0, count: left.count + right.count)
        defer {
            left.wipe()
            right.wipe()
            product.wipe()
        }
        for (leftIndex, leftLimb) in left.enumerated() {
            var carry: UInt64 = 0
            for (rightIndex, rightLimb) in right.enumerated() {
                let total = UInt64(leftLimb) * UInt64(rightLimb) + UInt64(product[leftIndex + rightIndex]) + carry
                product[leftIndex + rightIndex] = UInt32(truncatingIfNeeded: total)
                carry = total >> 32
            }
            product[leftIndex + right.count] = UInt32(truncatingIfNeeded: carry)
        }
        return bytes(product)
    }

    /// `dividend mod divisor` by binary long division.
    static func remainder(_ dividend: [UInt8], _ divisor: [UInt8]) throws -> [UInt8] {
        var modulus = limbs(divisor)
        defer { modulus.wipe() }
        guard modulus.contains(where: { $0 != 0 }) else { throw SSHKeyError.malformed }
        var result = [UInt32](repeating: 0, count: modulus.count + 1)
        defer { result.wipe() }
        for byte in dividend {
            for bit in stride(from: 7, through: 0, by: -1) {
                shiftLeftOne(&result, carryIn: UInt32((byte >> UInt8(bit)) & 1))
                if compare(result, modulus) >= 0 { subtract(&result, modulus) }
            }
        }
        return bytes(result)
    }

    /// Big-endian bytes of little-endian limbs, leading zeros removed.
    private static func bytes(_ limbs: [UInt32]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(limbs.count * 4)
        for limb in limbs.reversed() {
            out += [UInt8(limb >> 24), UInt8((limb >> 16) & 0xFF), UInt8((limb >> 8) & 0xFF), UInt8(limb & 0xFF)]
        }
        defer { out.wipe() }
        return Array(out.drop { $0 == 0 })
    }

    /// Little-endian 32-bit limbs.
    private static func limbs(_ bytes: [UInt8]) -> [UInt32] {
        var limbs: [UInt32] = []
        var index = bytes.count
        while index > 0 {
            let start = max(0, index - 4)
            limbs.append(bytes[start..<index].reduce(0) { ($0 << 8) | UInt32($1) })
            index = start
        }
        return limbs
    }

    private static func shiftLeftOne(_ value: inout [UInt32], carryIn: UInt32) {
        var carry = carryIn
        for index in value.indices {
            let next = value[index] >> 31
            value[index] = (value[index] << 1) | carry
            carry = next
        }
    }

    private static func compare(_ lhs: [UInt32], _ rhs: [UInt32]) -> Int {
        for index in stride(from: max(lhs.count, rhs.count) - 1, through: 0, by: -1) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right ? -1 : 1 }
        }
        return 0
    }

    private static func subtract(_ value: inout [UInt32], _ amount: [UInt32]) {
        var borrow: UInt64 = 0
        for index in value.indices {
            let subtrahend = UInt64(index < amount.count ? amount[index] : 0) + borrow
            let minuend = UInt64(value[index])
            if minuend >= subtrahend {
                value[index] = UInt32(minuend - subtrahend)
                borrow = 0
            } else {
                value[index] = UInt32(minuend + (1 << 32) - subtrahend)
                borrow = 1
            }
        }
    }
}

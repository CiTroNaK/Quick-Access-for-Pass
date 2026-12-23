import CryptoKit
import Foundation

/// OpenBSD `bcrypt_pbkdf`, the key-derivation function of encrypted OpenSSH private keys.
/// Ported from OpenBSD `lib/libutil/bcrypt_pbkdf.c` (ISC licence).
nonisolated enum BcryptPBKDF: Sendable {
    private static let hashWords = 8
    private static let hashLength = hashWords * 4

    static func derive(password: [UInt8], salt: [UInt8], rounds: Int, keyLength: Int) throws -> [UInt8] {
        guard (1...SSHKeyLimits.maxBcryptRounds).contains(rounds), !password.isEmpty, !salt.isEmpty,
              keyLength > 0, keyLength <= hashLength * hashLength, salt.count <= SSHKeyLimits.maxStringLength else {
            throw SSHKeyError.malformed
        }
        let stride = (keyLength + hashLength - 1) / hashLength
        let amount = (keyLength + stride - 1) / stride
        var key = [UInt8](repeating: 0, count: keyLength)
        var sha2pass = Array(SHA512.hash(data: password))
        defer { sha2pass.wipe() }

        var remaining = keyLength
        var count: UInt32 = 1
        while remaining > 0 {
            var countSalt = salt + [UInt8(count >> 24), UInt8((count >> 16) & 0xFF), UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)]
            var sha2salt = Array(SHA512.hash(data: countSalt))
            var output = hash(sha2pass: sha2pass, sha2salt: sha2salt)
            var block = output
            for _ in 1..<rounds {
                sha2salt = Array(SHA512.hash(data: block))
                block = hash(sha2pass: sha2pass, sha2salt: sha2salt)
                for index in 0..<output.count { output[index] ^= block[index] }
            }
            // Output bytes are interleaved across the key rather than written sequentially.
            let produced = min(amount, remaining)
            var written = 0
            for index in 0..<produced {
                let destination = index * stride + Int(count - 1)
                if destination >= keyLength { break }
                key[destination] = output[index]
                written += 1
            }
            remaining -= written
            count += 1
            countSalt.wipe()
            sha2salt.wipe()
            output.wipe()
            block.wipe()
        }
        return key
    }

    private static func hash(sha2pass: [UInt8], sha2salt: [UInt8]) -> [UInt8] {
        var state = Blowfish()
        state.expandState(salt: sha2salt, key: sha2pass)
        for _ in 0..<64 {
            state.expand0(key: sha2salt)
            state.expand0(key: sha2pass)
        }
        var cdata = Array("OxychromaticBlowfishSwatDynamite".utf8).withUnsafeBufferPointer { buffer in
            (0..<hashWords).map { word -> UInt32 in
                var position = word * 4
                return Blowfish.stream2word(buffer, &position)
            }
        }
        for _ in 0..<64 {
            var index = 0
            while index < hashWords {
                var left = cdata[index]
                var right = cdata[index + 1]
                state.encipher(&left, &right)
                cdata[index] = left
                cdata[index + 1] = right
                index += 2
            }
        }
        var out = [UInt8](repeating: 0, count: hashLength)
        for index in 0..<hashWords {
            out[4 * index + 3] = UInt8((cdata[index] >> 24) & 0xFF)
            out[4 * index + 2] = UInt8((cdata[index] >> 16) & 0xFF)
            out[4 * index + 1] = UInt8((cdata[index] >> 8) & 0xFF)
            out[4 * index] = UInt8(cdata[index] & 0xFF)
        }
        return out
    }
}

/// The Blowfish state with the Eksblowfish key schedule used by bcrypt.
nonisolated struct Blowfish: Sendable {
    private var pArray = BlowfishConstants.initialP
    private var sBoxes = BlowfishConstants.initialS

    private func feistel(_ value: UInt32) -> UInt32 {
        let first = sBoxes[Int(value >> 24)]
        let second = sBoxes[256 + Int((value >> 16) & 0xFF)]
        let third = sBoxes[512 + Int((value >> 8) & 0xFF)]
        let fourth = sBoxes[768 + Int(value & 0xFF)]
        return ((first &+ second) ^ third) &+ fourth
    }

    mutating func encipher(_ left: inout UInt32, _ right: inout UInt32) {
        var xl = left
        var xr = right
        xl ^= pArray[0]
        var round = 1
        while round <= 16 {
            xr ^= feistel(xl) ^ pArray[round]
            xl ^= feistel(xr) ^ pArray[round + 1]
            round += 2
        }
        left = xr ^ pArray[17]
        right = xl
    }

    /// Reads a big-endian word cyclically from `data`, as OpenBSD's `Blowfish_stream2word`.
    static func stream2word(_ data: UnsafeBufferPointer<UInt8>, _ position: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            if position >= data.count { position = 0 }
            word = (word << 8) | UInt32(data[position])
            position += 1
        }
        return word
    }

    mutating func expandState(salt: [UInt8], key: [UInt8]) {
        salt.withUnsafeBufferPointer { saltBuffer in
            key.withUnsafeBufferPointer { keyBuffer in
                var keyPosition = 0
                for index in 0..<18 { pArray[index] ^= Self.stream2word(keyBuffer, &keyPosition) }
                var saltPosition = 0
                var left: UInt32 = 0
                var right: UInt32 = 0
                var index = 0
                while index < 18 {
                    left ^= Self.stream2word(saltBuffer, &saltPosition)
                    right ^= Self.stream2word(saltBuffer, &saltPosition)
                    encipher(&left, &right)
                    pArray[index] = left
                    pArray[index + 1] = right
                    index += 2
                }
                index = 0
                while index < 1024 {
                    left ^= Self.stream2word(saltBuffer, &saltPosition)
                    right ^= Self.stream2word(saltBuffer, &saltPosition)
                    encipher(&left, &right)
                    sBoxes[index] = left
                    sBoxes[index + 1] = right
                    index += 2
                }
            }
        }
    }

    mutating func expand0(key: [UInt8]) {
        key.withUnsafeBufferPointer { keyBuffer in
            var keyPosition = 0
            for index in 0..<18 { pArray[index] ^= Self.stream2word(keyBuffer, &keyPosition) }
            var left: UInt32 = 0
            var right: UInt32 = 0
            var index = 0
            while index < 18 {
                encipher(&left, &right)
                pArray[index] = left
                pArray[index + 1] = right
                index += 2
            }
            index = 0
            while index < 1024 {
                encipher(&left, &right)
                sBoxes[index] = left
                sBoxes[index + 1] = right
                index += 2
            }
        }
    }
}

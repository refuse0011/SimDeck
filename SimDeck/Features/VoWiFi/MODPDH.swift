import Foundation
import Security

/// Pure-Swift big unsigned integer & RFC MODP Diffie-Hellman (Groups 2, 5, 14)
/// with zero third-party dependencies.
struct BigUInt: Comparable {
    // Little-endian base-2^32 limbs (trimmed: no trailing zero limbs)
    var limbs: [UInt32]

    static let zero = BigUInt(limbs: [])
    static let one = BigUInt(limbs: [1])

    init(limbs: [UInt32]) {
        var trimmed = limbs
        while let last = trimmed.last, last == 0 {
            trimmed.removeLast()
        }
        self.limbs = trimmed
    }

    init(bigEndianData data: Data) {
        var result: [UInt32] = []
        let bytes = [UInt8](data)
        var i = bytes.count
        while i > 0 {
            var limb: UInt32 = 0
            for shift in 0..<4 where i > 0 {
                i -= 1
                limb |= UInt32(bytes[i]) << (shift * 8)
            }
            result.append(limb)
        }
        self.init(limbs: result)
    }

    init?(hex: String) {
        let cleaned = hex.filter { !$0.isWhitespace && $0 != ":" }
        guard !cleaned.isEmpty else { return nil }
        let padded = (cleaned.count % 2 == 0) ? cleaned : "0" + cleaned
        var data = Data()
        var idx = padded.startIndex
        while idx < padded.endIndex {
            let next = padded.index(idx, offsetBy: 2)
            guard let b = UInt8(padded[idx..<next], radix: 16) else { return nil }
            data.append(b)
            idx = next
        }
        self.init(bigEndianData: data)
    }

    func bigEndianData(paddedTo length: Int) -> Data {
        var bytes: [UInt8] = []
        for limb in limbs {
            bytes.append(UInt8(limb & 0xFF))
            bytes.append(UInt8((limb >> 8) & 0xFF))
            bytes.append(UInt8((limb >> 16) & 0xFF))
            bytes.append(UInt8((limb >> 24) & 0xFF))
        }
        while let last = bytes.last, last == 0 {
            bytes.removeLast()
        }
        bytes.reverse()
        if bytes.count < length {
            return Data(repeating: 0, count: length - bytes.count) + Data(bytes)
        }
        return Data(bytes)
    }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let word = index / 32
        let offset = index % 32
        guard word < limbs.count else { return false }
        return ((limbs[word] >> offset) & 1) == 1
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    static func == (lhs: BigUInt, rhs: BigUInt) -> Bool {
        lhs.limbs == rhs.limbs
    }

    func shiftedLeft(by bits: Int) -> BigUInt {
        guard !limbs.isEmpty, bits > 0 else { return self }
        let wordShift = bits / 32
        let bitShift = bits % 32
        var out = [UInt32](repeating: 0, count: wordShift + limbs.count + (bitShift > 0 ? 1 : 0))
        if bitShift == 0 {
            for i in 0..<limbs.count {
                out[i + wordShift] = limbs[i]
            }
        } else {
            var carry: UInt32 = 0
            for i in 0..<limbs.count {
                out[i + wordShift] = (limbs[i] << bitShift) | carry
                carry = limbs[i] >> (32 - bitShift)
            }
            out[limbs.count + wordShift] = carry
        }
        return BigUInt(limbs: out)
    }

    mutating func shiftRightBy1InPlace() {
        var carry: UInt32 = 0
        for i in stride(from: limbs.count - 1, through: 0, by: -1) {
            let nextCarry = (limbs[i] & 1) << 31
            limbs[i] = (limbs[i] >> 1) | carry
            carry = nextCarry
        }
        while let last = limbs.last, last == 0 {
            limbs.removeLast()
        }
    }

    mutating func subtractInPlace(_ rhs: BigUInt) {
        var borrow: Int64 = 0
        for i in 0..<limbs.count {
            let sub = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = Int64(limbs[i]) - sub - borrow
            if diff < 0 {
                diff += 0x1_0000_0000
                borrow = 1
            } else {
                borrow = 0
            }
            limbs[i] = UInt32(diff)
        }
        while let last = limbs.last, last == 0 {
            limbs.removeLast()
        }
    }

    static func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        guard !a.limbs.isEmpty, !b.limbs.isEmpty else { return .zero }
        var out = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let prod = ai * UInt64(b.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(prod & 0xFFFF_FFFF)
                carry = prod >> 32
            }
            out[i + b.limbs.count] = UInt32(carry)
        }
        return BigUInt(limbs: out)
    }

    static func mod(_ a: BigUInt, _ m: BigUInt) -> BigUInt {
        var rem = a
        if rem < m { return rem }
        let shiftCount = rem.bitWidth - m.bitWidth
        var shifted = m.shiftedLeft(by: shiftCount)
        for _ in 0...shiftCount {
            if !(rem < shifted) {
                rem.subtractInPlace(shifted)
            }
            shifted.shiftRightBy1InPlace()
        }
        return rem
    }

    static func modExp(base: BigUInt, exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt.one
        var b = mod(base, modulus)
        let expBits = exponent.bitWidth
        for i in 0..<expBits {
            if exponent.bit(at: i) {
                result = mod(multiply(result, b), modulus)
            }
            if i + 1 < expBits {
                b = mod(multiply(b, b), modulus)
            }
        }
        return result
    }
}

struct MODPDHKeyPair {
    let group: UInt16
    let byteLength: Int
    let prime: BigUInt
    let privateKey: BigUInt
    let publicKeyBytes: Data

    func computeSharedSecret(peerPublicBytes: Data) -> Data {
        let peerPub = BigUInt(bigEndianData: peerPublicBytes)
        let shared = BigUInt.modExp(base: peerPub, exponent: privateKey, modulus: prime)
        return shared.bigEndianData(paddedTo: byteLength)
    }

    static func generate(group: UInt16) -> MODPDHKeyPair? {
        let primeHex: String
        let byteLen: Int
        switch group {
        case 2: // RFC 2409 §6.2 — 1024-bit MODP Group
            byteLen = 128
            primeHex = """
            FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1
            29024E08 8A67CC74 020BBEA6 3B139B22 514A0879 8E3404DD
            EF9519B3 CD3A431B 302B0A6D F25F1437 4FE1356D 6D51C245
            E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED
            EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE65381
            FFFFFFFF FFFFFFFF
            """
        case 5: // RFC 3526 §2 — 1536-bit MODP Group
            byteLen = 192
            primeHex = """
            FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1
            29024E08 8A67CC74 020BBEA6 3B139B22 514A0879 8E3404DD
            EF9519B3 CD3A431B 302B0A6D F25F1437 4FE1356D 6D51C245
            E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED
            EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE45B3D
            C2007CB8 A163BF05 98DA4836 1C55D39A 69163FA8 FD24CF5F
            83655D23 DCA3AD96 1C62F356 208552BB 9ED52907 7096966D
            670C354E 4ABC9804 F1746C08 CA237327 FFFFFFFF FFFFFFFF
            """
        case 14: // RFC 3526 §3 — 2048-bit MODP Group
            byteLen = 256
            primeHex = """
            FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1
            29024E08 8A67CC74 020BBEA6 3B139B22 514A0879 8E3404DD
            EF9519B3 CD3A431B 302B0A6D F25F1437 4FE1356D 6D51C245
            E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED
            EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE45B3D
            C2007CB8 A163BF05 98DA4836 1C55D39A 69163FA8 FD24CF5F
            83655D23 DCA3AD96 1C62F356 208552BB 9ED52907 7096966D
            670C354E 4ABC9804 F1746C08 CA18217C 32905E46 2E36CE3B
            E39E772C 180E8603 9B2783A2 EC07A28F B5C55DF0 6F4C52C9
            DE2BCBF6 95581718 3995497C EA956AE5 15D22618 98FA0510
            15728E5A 8AACAA68 FFFFFFFF FFFFFFFF
            """
        default:
            return nil
        }

        guard let prime = BigUInt(hex: primeHex) else { return nil }
        // 256-bit random exponent is strong & fast for IKEv2 MODP groups (RFC 3526 §8)
        var privBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, privBytes.count, &privBytes)
        privBytes[0] |= 0x80 // Ensure top bit set
        let priv = BigUInt(bigEndianData: Data(privBytes))
        let generator = BigUInt(limbs: [2])
        let pub = BigUInt.modExp(base: generator, exponent: priv, modulus: prime)
        return MODPDHKeyPair(
            group: group,
            byteLength: byteLen,
            prime: prime,
            privateKey: priv,
            publicKeyBytes: pub.bigEndianData(paddedTo: byteLen)
        )
    }
}

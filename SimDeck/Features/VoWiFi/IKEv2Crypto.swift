import Foundation
import CryptoKit
import CommonCrypto

enum IKEv2CryptoError: LocalizedError {
    case invalidKeyLength
    case cryptoFailed(Int32)
    case icvMismatch
    case invalidPadding
    case invalidPublicKey

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "加密密钥长度无效"
        case .cryptoFailed(let status): return "AES 加解密失败 (CCCrypt status=\(status))"
        case .icvMismatch: return "IKEv2/ESP 完整性校验 (ICV) 不匹配"
        case .invalidPadding: return "IKEv2/ESP 填充格式无效"
        case .invalidPublicKey: return "无效的 DH ECP-256 公钥长度"
        }
    }
}

enum AESCBCHelper {
    static func encrypt(data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256,
              iv.count == kCCBlockSizeAES128 else {
            throw IKEv2CryptoError.invalidKeyLength
        }
        var outLength = 0
        let outCapacity = data.count
        var outBuffer = Data(count: outCapacity)
        let status = outBuffer.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0), // Manual RFC 7296 / RFC 4303 padding
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw IKEv2CryptoError.cryptoFailed(status)
        }
        outBuffer.count = outLength
        return outBuffer
    }

    static func decrypt(data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256,
              iv.count == kCCBlockSizeAES128 else {
            throw IKEv2CryptoError.invalidKeyLength
        }
        var outLength = 0
        let outCapacity = data.count
        var outBuffer = Data(count: outCapacity)
        let status = outBuffer.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw IKEv2CryptoError.cryptoFailed(status)
        }
        outBuffer.count = outLength
        return outBuffer
    }
}

struct IKEv2Keys {
    let skD: Data   // 32 bytes
    let skAi: Data  // 32 bytes (HMAC-SHA256-128)
    let skAr: Data  // 32 bytes
    let skEi: Data  // 32 bytes (AES-CBC-256)
    let skEr: Data  // 32 bytes
    let skPi: Data  // 32 bytes
    let skPr: Data  // 32 bytes

    static func prfSHA256(key: Data, data: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: symKey)
        return Data(mac)
    }

    static func hmacSHA256_128(key: Data, data: Data) -> Data {
        prfSHA256(key: key, data: data).prefix(16)
    }

    /// RFC 7296 §2.13 prf+ expansion
    static func prfPlus(key: Data, seed: Data, length: Int) -> Data {
        var result = Data()
        var prev = Data()
        var counter: UInt8 = 1
        while result.count < length {
            var input = Data()
            input.append(prev)
            input.append(seed)
            input.append(counter)
            prev = prfSHA256(key: key, data: input)
            result.append(prev)
            counter &+= 1
        }
        return Data(result.prefix(length))
    }

    static func derive(
        sharedSecret: Data,
        nonceI: Data,
        nonceR: Data,
        spiI: Data,
        spiR: Data
    ) -> IKEv2Keys {
        let skeySeed = prfSHA256(key: nonceI + nonceR, data: sharedSecret)
        let seed = nonceI + nonceR + spiI + spiR
        let keymat = prfPlus(key: skeySeed, seed: seed, length: 32 * 7)
        return IKEv2Keys(
            skD: keymat.subdata(in: 0..<32),
            skAi: keymat.subdata(in: 32..<64),
            skAr: keymat.subdata(in: 64..<96),
            skEi: keymat.subdata(in: 96..<128),
            skEr: keymat.subdata(in: 128..<160),
            skPi: keymat.subdata(in: 160..<192),
            skPr: keymat.subdata(in: 192..<224)
        )
    }

    /// RFC 7296 §2.17 Child SA KEYMAT (initiator-to-responder encr/integ, responder-to-initiator encr/integ)
    func deriveChildSAKeys(nonceI: Data, nonceR: Data) -> (encI: Data, intI: Data, encR: Data, intR: Data) {
        let keymat = Self.prfPlus(key: skD, seed: nonceI + nonceR, length: 32 * 4)
        return (
            encI: keymat.subdata(in: 0..<32),
            intI: keymat.subdata(in: 32..<64),
            encR: keymat.subdata(in: 64..<96),
            intR: keymat.subdata(in: 96..<128)
        )
    }
}

/// RFC 4187 EAP-AKA key derivation (FIPS 186-2 SHA-1 PRF) and AT_MAC helper
struct EAPAKACrypto {
    let kEncr: Data // 16 bytes
    let kAut: Data  // 16 bytes
    let msk: Data   // 64 bytes
    let emsk: Data  // 64 bytes

    static func deriveKeys(identity: String, ik: Data, ck: Data) -> EAPAKACrypto {
        var mkInput = Data(identity.utf8)
        mkInput.append(ik)
        mkInput.append(ck)
        let mk = Data(Insecure.SHA1.hash(data: mkInput)) // 20 bytes

        // RFC 4187 §7: 160 bytes output (K_encr=16, K_aut=16, MSK=64, EMSK=64)
        let keyStream = fips186_2_PRF(key: mk, outputBytes: 160)
        return EAPAKACrypto(
            kEncr: keyStream.subdata(in: 0..<16),
            kAut: keyStream.subdata(in: 16..<32),
            msk: keyStream.subdata(in: 32..<96),
            emsk: keyStream.subdata(in: 96..<160)
        )
    }

    static func hmacSHA1_128(kAut: Data, data: Data) -> Data {
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: data, using: SymmetricKey(data: kAut))
        return Data(mac).prefix(16)
    }

    /// Minimal FIPS 186-2 Change Notice 1 PRF (without mod q) used by RFC 4187 EAP-AKA
    private static func fips186_2_PRF(key: Data, outputBytes: Int) -> Data {
        var xkey = Data(key.prefix(20))
        if xkey.count < 20 {
            xkey.append(Data(repeating: 0, count: 20 - xkey.count))
        }
        var out = Data()
        let numBlocks = (outputBytes + 39) / 40
        for _ in 0..<numBlocks {
            for _ in 0..<2 {
                // SHA-1 G(t, XVAL) where t = standard SHA-1 initial IV
                let w = sha1CompressNoPadding(block20: xkey)
                out.append(w)
                // XKEY = (1 + XKEY + w_0) mod 2^160
                xkey = addMod160(a: xkey, b: w)
            }
        }
        return Data(out.prefix(outputBytes))
    }

    private static func addMod160(a: Data, b: Data) -> Data {
        var res = [UInt8](repeating: 0, count: 20)
        var carry: UInt16 = 1
        for i in stride(from: 19, through: 0, by: -1) {
            let sum = UInt16(a[i]) + UInt16(b[i]) + carry
            res[i] = UInt8(sum & 0xFF)
            carry = sum >> 8
        }
        return Data(res)
    }

    private static func sha1CompressNoPadding(block20: Data) -> Data {
        var padded = [UInt8](block20)
        if padded.count < 64 {
            padded.append(contentsOf: [UInt8](repeating: 0, count: 64 - padded.count))
        }
        var w = [UInt32](repeating: 0, count: 80)
        for i in 0..<16 {
            w[i] = (UInt32(padded[i*4]) << 24) |
                   (UInt32(padded[i*4+1]) << 16) |
                   (UInt32(padded[i*4+2]) << 8) |
                   UInt32(padded[i*4+3])
        }
        for i in 16..<80 {
            let val = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]
            w[i] = (val << 1) | (val >> 31)
        }

        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        var a = h0, b = h1, c = h2, d = h3, e = h4
        for i in 0..<80 {
            let f: UInt32
            let k: UInt32
            switch i {
            case 0..<20:
                f = (b & c) | ((~b) & d)
                k = 0x5A827999
            case 20..<40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            case 40..<60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            default:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            }
            let rotA = (a << 5) | (a >> 27)
            let temp = rotA &+ f &+ e &+ k &+ w[i]
            e = d
            d = c
            c = (b << 30) | (b >> 2)
            b = a
            a = temp
        }

        h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d; h4 &+= e
        var out = Data()
        for word in [h0, h1, h2, h3, h4] {
            out.append(contentsOf: [
                UInt8((word >> 24) & 0xFF),
                UInt8((word >> 16) & 0xFF),
                UInt8((word >> 8) & 0xFF),
                UInt8(word & 0xFF)
            ])
        }
        return out
    }
}

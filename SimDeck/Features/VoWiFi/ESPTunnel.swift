import Foundation
import Security

/// Pure-Swift userspace IPsec ESP encapsulator/decapsulator (AES-256-CBC + HMAC-SHA256-128)
/// for running inside UDP/4500 NAT-T without requiring NetworkExtension / VPN entitlement.
final class UserspaceESPTunnel {
    let initiatorSPI: Data // 4 bytes (inbound SPI)
    let responderSPI: Data // 4 bytes (outbound SPI)
    let encKeyOut: Data    // 16 or 32 bytes (AES-128/256-CBC)
    let intKeyOut: Data
    let encKeyIn: Data
    let intKeyIn: Data
    let integAlg: UInt16   // 2=HMAC-SHA1-96, 12=HMAC-SHA256-128, 13=HMAC-SHA384-192
    let innerIPv4: String
    let innerIPv6: String
    let pcscfAddresses: [String]
    let pcscfIPv6Addresses: [String]
    let dnsAddresses: [String]

    private var outboundSeq: UInt32 = 0
    private var icvBytes: Int { integAlg == 2 ? 12 : (integAlg == 13 ? 24 : 16) }

    init(
        initiatorSPI: Data,
        responderSPI: Data,
        encKeyOut: Data,
        intKeyOut: Data,
        encKeyIn: Data,
        intKeyIn: Data,
        integAlg: UInt16 = 12,
        innerIPv4: String,
        innerIPv6: String = "",
        pcscfAddresses: [String],
        pcscfIPv6Addresses: [String] = [],
        dnsAddresses: [String]
    ) {
        self.initiatorSPI = initiatorSPI
        self.responderSPI = responderSPI
        self.encKeyOut = encKeyOut
        self.intKeyOut = intKeyOut
        self.encKeyIn = encKeyIn
        self.intKeyIn = intKeyIn
        self.integAlg = integAlg
        self.innerIPv4 = innerIPv4
        self.innerIPv6 = innerIPv6
        self.pcscfAddresses = pcscfAddresses
        self.pcscfIPv6Addresses = pcscfIPv6Addresses
        self.dnsAddresses = dnsAddresses
    }

    func encapsulate(ipPacket: Data, nextHeader: UInt8 = 4) throws -> Data {
        outboundSeq &+= 1
        var iv = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &iv)
        let ivData = Data(iv)

        // RFC 4303 ESP padding to 16-byte block boundary (payload + pad + padLen(1) + nextHeader(1))
        let rawLen = ipPacket.count + 2
        let padLen = (16 - (rawLen % 16)) % 16
        var plaintext = ipPacket
        if padLen > 0 {
            for i in 1...padLen { plaintext.append(UInt8(i)) }
        }
        plaintext.append(UInt8(padLen))
        plaintext.append(nextHeader)

        let ciphertext = try AESCBCHelper.encrypt(data: plaintext, key: encKeyOut, iv: ivData)

        var esp = Data()
        esp.append(responderSPI)
        esp.append(contentsOf: [
            UInt8((outboundSeq >> 24) & 0xFF),
            UInt8((outboundSeq >> 16) & 0xFF),
            UInt8((outboundSeq >> 8) & 0xFF),
            UInt8(outboundSeq & 0xFF)
        ])
        esp.append(ivData)
        esp.append(ciphertext)
        esp.append(IKEv2Keys.computeICV(alg: integAlg, key: intKeyOut, data: esp))
        return esp
    }

    func decapsulate(espPacket: Data) throws -> (payload: Data, nextHeader: UInt8) {
        let icvLen = icvBytes
        guard espPacket.count >= 8 + 16 + 16 + icvLen else {
            throw IKEv2CryptoError.invalidPadding
        }
        let authData = espPacket.prefix(espPacket.count - icvLen)
        let icv = espPacket.suffix(icvLen)
        let expected = IKEv2Keys.computeICV(alg: integAlg, key: intKeyIn, data: authData)
        guard icv == expected else {
            throw IKEv2CryptoError.icvMismatch
        }

        let iv = authData.subdata(in: 8..<24)
        let ciphertext = authData.subdata(in: 24..<authData.count)
        let plaintext = try AESCBCHelper.decrypt(data: ciphertext, key: encKeyIn, iv: iv)
        guard plaintext.count >= 2 else {
            throw IKEv2CryptoError.invalidPadding
        }
        let nextHeader = plaintext[plaintext.count - 1]
        let padLen = Int(plaintext[plaintext.count - 2])
        guard padLen + 2 <= plaintext.count else {
            throw IKEv2CryptoError.invalidPadding
        }
        let payload = plaintext.prefix(plaintext.count - padLen - 2)
        return (Data(payload), nextHeader)
    }
}

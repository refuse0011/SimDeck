import Foundation

enum IPv4UDPPacket {
    static func build(srcIP: String, srcPort: UInt16, dstIP: String, dstPort: UInt16, payload: Data) -> Data? {
        guard let src = parseIPv4(srcIP), let dst = parseIPv4(dstIP) else { return nil }

        let udpLen = UInt16(8 + payload.count)
        let totalLen = UInt16(20 + Int(udpLen))

        var header = Data([
            0x45, 0x00,                               // Version 4, IHL 5, TOS 0
            UInt8(totalLen >> 8), UInt8(totalLen & 0xFF),
            0x00, 0x00,                               // Identification
            0x40, 0x00,                               // Don't fragment
            64,                                       // TTL
            17,                                       // Protocol = UDP
            0x00, 0x00                                // Checksum placeholder
        ])
        header.append(src)
        header.append(dst)

        let ipChecksum = internetChecksum(header)
        header[10] = UInt8(ipChecksum >> 8)
        header[11] = UInt8(ipChecksum & 0xFF)

        var udp = Data([
            UInt8(srcPort >> 8), UInt8(srcPort & 0xFF),
            UInt8(dstPort >> 8), UInt8(dstPort & 0xFF),
            UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
            0x00, 0x00                                // UDP checksum (0 = optional in IPv4, still computed below)
        ])
        udp.append(payload)

        // UDP pseudo-header checksum
        var pseudo = Data()
        pseudo.append(src)
        pseudo.append(dst)
        pseudo.append(contentsOf: [0x00, 17, UInt8(udpLen >> 8), UInt8(udpLen & 0xFF)])
        pseudo.append(udp)
        let udpChecksum = internetChecksum(pseudo)
        udp[6] = UInt8(udpChecksum >> 8)
        udp[7] = UInt8(udpChecksum & 0xFF)

        return header + udp
    }

    static func parse(_ ipPacket: Data) -> (srcIP: String, dstIP: String, srcPort: UInt16, dstPort: UInt16, payload: Data)? {
        guard ipPacket.count >= 28 else { return nil }
        let version = ipPacket[0] >> 4
        guard version == 4 else { return nil }
        let ihl = Int(ipPacket[0] & 0x0F) * 4
        guard ihl >= 20, ipPacket[9] == 17, ipPacket.count >= ihl + 8 else { return nil }

        let srcIP = ipPacket.subdata(in: 12..<16).map { String($0) }.joined(separator: ".")
        let dstIP = ipPacket.subdata(in: 16..<20).map { String($0) }.joined(separator: ".")
        let srcPort = (UInt16(ipPacket[ihl]) << 8) | UInt16(ipPacket[ihl + 1])
        let dstPort = (UInt16(ipPacket[ihl + 2]) << 8) | UInt16(ipPacket[ihl + 3])
        let udpLen = Int((UInt16(ipPacket[ihl + 4]) << 8) | UInt16(ipPacket[ihl + 5]))
        let payloadStart = ihl + 8
        let payloadEnd = min(ipPacket.count, ihl + udpLen)
        guard payloadEnd >= payloadStart else { return nil }
        return (srcIP, dstIP, srcPort, dstPort, ipPacket.subdata(in: payloadStart..<payloadEnd))
    }

    private static func parseIPv4(_ ip: String) -> Data? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for p in parts {
            guard let b = UInt8(p) else { return nil }
            bytes.append(b)
        }
        return Data(bytes)
    }

    private static func internetChecksum(_ data: Data) -> UInt16 {
        var sum: UInt32 = 0
        var idx = data.startIndex
        while idx < data.endIndex {
            let high = UInt32(data[idx])
            let next = data.index(after: idx)
            let low: UInt32 = next < data.endIndex ? UInt32(data[next]) : 0
            sum &+= (high << 8) | low
            if next < data.endIndex {
                idx = data.index(after: next)
            } else {
                break
            }
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }
}

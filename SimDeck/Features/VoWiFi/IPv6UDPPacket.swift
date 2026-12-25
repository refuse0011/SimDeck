import Foundation

enum IPv6UDPPacket {
    static func parseIPv6(_ str: String) -> Data? {
        var addr = in6_addr()
        let ok = str.withCString { inet_pton(AF_INET6, $0, &addr) }
        guard ok == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Data($0) }
    }

    static func formatIPv6(_ data: Data) -> String {
        guard data.count == 16 else { return "" }
        var addr = in6_addr()
        _ = withUnsafeMutableBytes(of: &addr) { ptr in
            data.copyBytes(to: ptr)
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count)) != nil else { return "" }
        return String(cString: buf)
    }

    static func buildUDP(srcIP: String, srcPort: UInt16, dstIP: String, dstPort: UInt16, payload: Data) -> Data? {
        guard let src = parseIPv6(srcIP), let dst = parseIPv6(dstIP) else { return nil }
        let udpLen = UInt16(8 + payload.count)
        var udp = Data([
            UInt8(srcPort >> 8), UInt8(srcPort & 0xFF),
            UInt8(dstPort >> 8), UInt8(dstPort & 0xFF),
            UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
            0x00, 0x00
        ])
        udp.append(payload)

        // RFC 8200 IPv6 pseudo-header checksum (mandatory for UDP over IPv6)
        var pseudo = Data()
        pseudo.append(src)
        pseudo.append(dst)
        let len32 = UInt32(udpLen)
        pseudo.append(contentsOf: [
            UInt8((len32 >> 24) & 0xFF), UInt8((len32 >> 16) & 0xFF),
            UInt8((len32 >> 8) & 0xFF), UInt8(len32 & 0xFF),
            0x00, 0x00, 0x00, 17
        ])
        pseudo.append(udp)
        let sum = internetChecksum(pseudo)
        let finalSum: UInt16 = sum == 0 ? 0xFFFF : sum
        udp[6] = UInt8(finalSum >> 8)
        udp[7] = UInt8(finalSum & 0xFF)
        return udp
    }

    static func buildPacket(srcIP: String, dstIP: String, nextHeader: UInt8, payload: Data) -> Data? {
        guard let src = parseIPv6(srcIP), let dst = parseIPv6(dstIP) else { return nil }
        let pLen = UInt16(payload.count)
        var hdr = Data([
            0x60, 0x00, 0x00, 0x00,       // Version 6
            UInt8(pLen >> 8), UInt8(pLen & 0xFF),
            nextHeader,
            64                            // Hop limit
        ])
        hdr.append(src)
        hdr.append(dst)
        return hdr + payload
    }

    static func buildFragments(srcIP: String, dstIP: String, nextHeader: UInt8, payload: Data, maxPacketBytes: Int = 1280) -> [Data] {
        guard let src = parseIPv6(srcIP), let dst = parseIPv6(dstIP) else { return [] }
        if 40 + payload.count <= maxPacketBytes {
            if let single = buildPacket(srcIP: srcIP, dstIP: dstIP, nextHeader: nextHeader, payload: payload) {
                return [single]
            }
            return []
        }

        // IPv6 Fragment Extension Header (40B base + 8B frag header)
        let maxChunk = ((maxPacketBytes - 48) / 8) * 8
        guard maxChunk >= 8 else { return [] }
        let ident = UInt32.random(in: 1...UInt32.max)
        var out: [Data] = []
        var offset = 0

        while offset < payload.count {
            let end = min(offset + maxChunk, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            let hasMore = end < payload.count
            let offAndM = UInt16((offset / 8) << 3) | (hasMore ? 1 : 0)

            var fragHdr = Data([
                nextHeader, 0x00,
                UInt8(offAndM >> 8), UInt8(offAndM & 0xFF),
                UInt8((ident >> 24) & 0xFF), UInt8((ident >> 16) & 0xFF),
                UInt8((ident >> 8) & 0xFF), UInt8(ident & 0xFF)
            ])
            fragHdr.append(chunk)

            let totalPayload = UInt16(fragHdr.count)
            var base = Data([
                0x60, 0x00, 0x00, 0x00,
                UInt8(totalPayload >> 8), UInt8(totalPayload & 0xFF),
                44, // Fragment Header
                64
            ])
            base.append(src)
            base.append(dst)
            out.append(base + fragHdr)
            offset = end
        }
        return out
    }

    static func parsePacket(_ data: Data) -> (nextHeader: UInt8, payload: Data)? {
        guard data.count >= 40, (data[0] >> 4) == 6 else { return nil }
        let pLen = Int((UInt16(data[4]) << 8) | UInt16(data[5]))
        let end = min(data.count, 40 + pLen)
        guard end >= 40 else { return nil }
        return (data[6], data.subdata(in: 40..<end))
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

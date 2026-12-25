import Foundation

struct BERTLVNode {
    let tag: UInt32
    let isConstructed: Bool
    let value: Data
    let children: [BERTLVNode]

    func first(tag target: UInt32) -> BERTLVNode? {
        children.first(where: { $0.tag == target })
    }

    func all(tag target: UInt32) -> [BERTLVNode] {
        children.filter { $0.tag == target }
    }

    func deepFirst(tag target: UInt32) -> BERTLVNode? {
        if tag == target { return self }
        for child in children {
            if let hit = child.deepFirst(tag: target) {
                return hit
            }
        }
        return nil
    }
}

enum BERTLV {
    static func parse(_ data: Data) -> [BERTLVNode] {
        var idx = data.startIndex
        return parseSlice(data, index: &idx, end: data.endIndex)
    }

    private static func parseSlice(_ data: Data, index: inout Data.Index, end: Data.Index) -> [BERTLVNode] {
        var nodes: [BERTLVNode] = []

        while index < end {
            // Skip padding bytes (0x00 / 0xFF)
            while index < end && (data[index] == 0x00 || data[index] == 0xFF) {
                index = data.index(after: index)
            }
            guard index < end else { break }

            // Parse tag
            let firstByte = data[index]
            index = data.index(after: index)
            let isConstructed = (firstByte & 0x20) != 0
            var tag = UInt32(firstByte)

            if (firstByte & 0x1F) == 0x1F {
                var count = 0
                while index < end && count < 3 {
                    let b = data[index]
                    index = data.index(after: index)
                    tag = (tag << 8) | UInt32(b)
                    count += 1
                    if (b & 0x80) == 0 { break }
                }
            }

            guard index < end else { break }

            // Parse length
            let lenByte = data[index]
            index = data.index(after: index)
            var length = 0
            if (lenByte & 0x80) == 0 {
                length = Int(lenByte)
            } else {
                let numLenBytes = Int(lenByte & 0x7F)
                guard numLenBytes > 0, numLenBytes <= 4 else { break }
                for _ in 0..<numLenBytes {
                    guard index < end else { return nodes }
                    length = (length << 8) | Int(data[index])
                    index = data.index(after: index)
                }
            }

            guard length >= 0, let valueEnd = data.index(index, offsetBy: length, limitedBy: end) else {
                break
            }

            let value = Data(data[index..<valueEnd])
            index = valueEnd

            let children: [BERTLVNode]
            if isConstructed && !value.isEmpty {
                children = parse(value)
            } else {
                children = []
            }
            nodes.append(BERTLVNode(tag: tag, isConstructed: isConstructed, value: value, children: children))
        }

        return nodes
    }

    static func encode(tag: UInt32, value: Data) -> Data {
        var out = Data()
        out.append(contentsOf: encodeTag(tag))
        out.append(contentsOf: encodeLength(value.count))
        out.append(value)
        return out
    }

    static func encode(tag: UInt32, children: [Data]) -> Data {
        var combined = Data()
        for child in children { combined.append(child) }
        return encode(tag: tag, value: combined)
    }

    private static func encodeTag(_ tag: UInt32) -> [UInt8] {
        if tag <= 0xFF { return [UInt8(tag)] }
        if tag <= 0xFFFF { return [UInt8((tag >> 8) & 0xFF), UInt8(tag & 0xFF)] }
        if tag <= 0xFFFFFF {
            return [UInt8((tag >> 16) & 0xFF), UInt8((tag >> 8) & 0xFF), UInt8(tag & 0xFF)]
        }
        return [
            UInt8((tag >> 24) & 0xFF),
            UInt8((tag >> 16) & 0xFF),
            UInt8((tag >> 8) & 0xFF),
            UInt8(tag & 0xFF)
        ]
    }

    private static func encodeLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        if length <= 0xFF { return [0x81, UInt8(length)] }
        if length <= 0xFFFF { return [0x82, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)] }
        return [
            0x83,
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF)
        ]
    }

    static func parseUnsignedInt(_ data: Data) -> UInt64 {
        var result: UInt64 = 0
        for b in data {
            result = (result << 8) | UInt64(b)
        }
        return result
    }
}

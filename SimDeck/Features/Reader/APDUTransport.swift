import Foundation

struct APDUCommand: Equatable {
    let cla: UInt8
    let ins: UInt8
    let p1: UInt8
    let p2: UInt8
    let data: Data
    let le: UInt8?

    func serialized() -> Data {
        var bytes = Data([cla, ins, p1, p2])
        if !data.isEmpty {
            bytes.append(UInt8(data.count))
            bytes.append(data)
        }
        if let le {
            bytes.append(le)
        }
        return bytes
    }
}

struct APDUResponse: Equatable {
    let data: Data
    let sw1: UInt8
    let sw2: UInt8

    var isSuccess: Bool { sw1 == 0x90 && sw2 == 0x00 }
    var statusWord: UInt16 { (UInt16(sw1) << 8) | UInt16(sw2) }
}

protocol APDUTransportProtocol: AnyObject {
    var isConnected: Bool { get }
    func transmit(_ command: APDUCommand) async throws -> APDUResponse
}

struct LPAActivationCode: Equatable {
    let smdpAddress: String
    let matchingID: String
    let oid: String?
    let confirmationCodeRequired: Bool

    static func parse(_ raw: String) -> LPAActivationCode? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.uppercased().hasPrefix("LPA:1$") else { return nil }
        let parts = trimmed.dropFirst(6).split(separator: "$", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        let smdp = String(parts[0])
        let matchingID = String(parts[1])
        guard !smdp.isEmpty else { return nil }
        let oid = parts.count >= 3 && !parts[2].isEmpty ? String(parts[2]) : nil
        let requiresCC = parts.count >= 4 ? (parts[3] == "1") : false
        return LPAActivationCode(
            smdpAddress: smdp,
            matchingID: matchingID,
            oid: oid,
            confirmationCodeRequired: requiresCC
        )
    }
}

import Foundation

enum VoWiFiCodecKind: String, Equatable, Sendable {
    case amrWB = "AMR-WB"
    case amrNB = "AMR"
    case pcma = "PCMA"
    case pcmu = "PCMU"

    var sampleRate: Double {
        self == .amrWB ? 16000 : 8000
    }

    var frameSamples: Int {
        self == .amrWB ? 320 : 160
    }
}

struct VoWiFiAudioCodec: Equatable, Sendable {
    let kind: VoWiFiCodecKind
    let payloadType: UInt8
    let octetAligned: Bool

    static let defaultPCMU = VoWiFiAudioCodec(kind: .pcmu, payloadType: 0, octetAligned: true)

    var displayName: String {
        switch kind {
        case .amrWB, .amrNB:
            return "\(kind.rawValue) (\(Int(kind.sampleRate))Hz, octet-align=\(octetAligned ? 1 : 0), PT=\(payloadType))"
        case .pcma, .pcmu:
            return "\(kind.rawValue) (8kHz, PT=\(payloadType))"
        }
    }
}

enum VoWiFiCallState: Equatable {
    case idle
    case calling(String)
    case ringing(String)
    case incoming(String)
    case connected(String, Date)
    case ended(String)

    var isActive: Bool {
        switch self {
        case .calling, .ringing, .incoming, .connected:
            return true
        case .idle, .ended:
            return false
        }
    }

    var remoteNumber: String {
        switch self {
        case .calling(let n), .ringing(let n), .incoming(let n), .connected(let n, _):
            return n
        case .idle, .ended:
            return ""
        }
    }

    var statusLabel: String {
        switch self {
        case .idle: return "就绪"
        case .calling: return "正在呼叫…"
        case .ringing: return "对方振铃中…"
        case .incoming: return "来电…"
        case .connected: return "通话中"
        case .ended(let reason): return reason
        }
    }
}

struct VoWiFiCallRecord: Identifiable, Codable, Equatable {
    enum Direction: String, Codable {
        case outgoing
        case incoming
        case missed
    }

    let id: UUID
    let number: String
    let direction: Direction
    let timestamp: Date
    let durationSeconds: Int
    let localLine: String

    init(
        id: UUID = UUID(),
        number: String,
        direction: Direction,
        timestamp: Date = Date(),
        durationSeconds: Int = 0,
        localLine: String = ""
    ) {
        self.id = id
        self.number = number
        self.direction = direction
        self.timestamp = timestamp
        self.durationSeconds = durationSeconds
        self.localLine = localLine
    }
}

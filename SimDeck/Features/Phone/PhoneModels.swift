import Foundation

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

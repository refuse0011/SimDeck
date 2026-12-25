import Foundation

enum SMSDirection: String, Codable {
    case incoming
    case outgoing
}

struct SMSMessage: Identifiable, Codable, Equatable {
    let id: UUID
    let peer: String
    let body: String
    let direction: SMSDirection
    let timestamp: Date
    var status: String
    var plmn: String
    var recipient: String

    init(
        id: UUID = UUID(),
        peer: String,
        body: String,
        direction: SMSDirection,
        timestamp: Date = Date(),
        status: String,
        plmn: String = "",
        recipient: String = ""
    ) {
        self.id = id
        self.peer = peer
        self.body = body
        self.direction = direction
        self.timestamp = timestamp
        self.status = status
        self.plmn = plmn
        self.recipient = recipient
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        peer = try c.decode(String.self, forKey: .peer)
        body = try c.decode(String.self, forKey: .body)
        direction = try c.decode(SMSDirection.self, forKey: .direction)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        status = try c.decode(String.self, forKey: .status)
        plmn = try c.decodeIfPresent(String.self, forKey: .plmn) ?? ""
        recipient = try c.decodeIfPresent(String.self, forKey: .recipient) ?? ""
    }

    var recipientDisplay: String {
        let flag = Self.flagFor(plmn: plmn, number: recipient)
        if !recipient.isEmpty {
            return flag.isEmpty ? recipient : "\(flag) \(recipient)"
        }
        if !plmn.isEmpty {
            return flag.isEmpty ? "PLMN \(plmn)" : "\(flag) PLMN \(plmn)"
        }
        return ""
    }

    static func flagFor(plmn: String, number: String) -> String {
        if plmn.hasPrefix("262") || number.hasPrefix("+49") { return "🇩🇪" }
        if plmn.hasPrefix("234") || number.hasPrefix("+44") { return "🇬🇧" }
        if plmn.hasPrefix("515") || number.hasPrefix("+63") { return "🇵🇭" }
        if plmn.hasPrefix("460") || number.hasPrefix("+86") { return "🇨🇳" }
        if plmn.hasPrefix("454") || number.hasPrefix("+852") { return "🇭🇰" }
        if plmn.hasPrefix("310") || plmn.hasPrefix("311") || number.hasPrefix("+1") { return "🇺🇸" }
        return "📱"
    }
}

struct SMSConversation: Identifiable {
    let id: String
    let peer: String
    let recipient: String
    let plmn: String
    let latest: SMSMessage
    let messages: [SMSMessage]

    var recipientDisplay: String {
        let flag = SMSMessage.flagFor(plmn: plmn, number: recipient)
        if !recipient.isEmpty { return "\(flag) \(recipient)" }
        if !plmn.isEmpty { return "\(flag) PLMN \(plmn)" }
        return ""
    }
}

@MainActor
final class SMSStore: ObservableObject {
    @Published private(set) var messages: [SMSMessage] = []

    private let storageKey = "simdeck.sms.messages.v1"
    private let maxMessages = 200

    init() {
        load()
    }

    var conversations: [SMSConversation] {
        let grouped = Dictionary(grouping: messages) { msg in
            let lineKey = msg.recipient.isEmpty ? msg.plmn : msg.recipient
            return "\(msg.peer)|\(lineKey)"
        }
        return grouped.compactMap { key, items in
            let sorted = items.sorted { $0.timestamp < $1.timestamp }
            guard let latest = sorted.last else { return nil }
            let recv = sorted.last(where: { !$0.recipient.isEmpty })?.recipient ?? latest.recipient
            let plmn = sorted.last(where: { !$0.plmn.isEmpty })?.plmn ?? latest.plmn
            return SMSConversation(id: key, peer: latest.peer, recipient: recv, plmn: plmn, latest: latest, messages: sorted)
        }
        .sorted { $0.latest.timestamp > $1.latest.timestamp }
    }

    func append(_ message: SMSMessage) {
        messages.append(message)
        if messages.count > maxMessages {
            messages.removeFirst(messages.count - maxMessages)
        }
        save()
    }

    func updateStatus(id: UUID, status: String) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[idx].status = status
        save()
    }

    func deleteConversation(id: String) {
        messages.removeAll { msg in
            let lineKey = msg.recipient.isEmpty ? msg.plmn : msg.recipient
            return "\(msg.peer)|\(lineKey)" == id
        }
        save()
    }

    func clear() {
        messages = []
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([SMSMessage].self, from: data) else {
            return
        }
        messages = decoded
    }

    private func save() {
        guard let encoded = try? JSONEncoder().encode(messages) else { return }
        UserDefaults.standard.set(encoded, forKey: storageKey)
    }
}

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

    init(
        id: UUID = UUID(),
        peer: String,
        body: String,
        direction: SMSDirection,
        timestamp: Date = Date(),
        status: String,
        plmn: String = ""
    ) {
        self.id = id
        self.peer = peer
        self.body = body
        self.direction = direction
        self.timestamp = timestamp
        self.status = status
        self.plmn = plmn
    }
}

struct SMSConversation: Identifiable {
    let id: String
    let peer: String
    let latest: SMSMessage
    let messages: [SMSMessage]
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
        let grouped = Dictionary(grouping: messages) { $0.peer }
        return grouped.compactMap { peer, items in
            let sorted = items.sorted { $0.timestamp < $1.timestamp }
            guard let latest = sorted.last else { return nil }
            return SMSConversation(id: peer, peer: peer, latest: latest, messages: sorted)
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

    func deleteConversation(peer: String) {
        messages.removeAll { $0.peer == peer }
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

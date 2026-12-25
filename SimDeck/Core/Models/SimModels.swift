import Foundation
import SwiftData

@Model
final class SimCardRecord {
    var id: UUID
    var nickname: String
    var iccid: String
    var carrier: String
    var countryCode: String
    var phoneNumber: String
    var kindRaw: String
    var expiryDate: Date?
    var renewalCycleDays: Int
    var autoRenewReminderEnabled: Bool
    var reminderLeadDays: Int
    var notes: String
    var createdAt: Date

    @Relationship(deleteRule: .cascade, inverse: \CardBillRecord.card)
    var bills: [CardBillRecord]

    var kind: SimCardKind {
        get { SimCardKind(rawValue: kindRaw) ?? .eSIM }
        set { kindRaw = newValue.rawValue }
    }

    var daysUntilExpiry: Int? {
        guard let expiryDate else { return nil }
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        let end = cal.startOfDay(for: expiryDate)
        return cal.dateComponents([.day], from: start, to: end).day
    }

    init(
        id: UUID = UUID(),
        nickname: String,
        iccid: String,
        carrier: String,
        countryCode: String = "",
        phoneNumber: String = "",
        kind: SimCardKind = .eSIM,
        expiryDate: Date? = nil,
        renewalCycleDays: Int = 30,
        autoRenewReminderEnabled: Bool = true,
        reminderLeadDays: Int = 7,
        notes: String = "",
        createdAt: Date = Date(),
        bills: [CardBillRecord] = []
    ) {
        self.id = id
        self.nickname = nickname
        self.iccid = iccid
        self.carrier = carrier
        self.countryCode = countryCode
        self.phoneNumber = phoneNumber
        self.kindRaw = kind.rawValue
        self.expiryDate = expiryDate
        self.renewalCycleDays = renewalCycleDays
        self.autoRenewReminderEnabled = autoRenewReminderEnabled
        self.reminderLeadDays = reminderLeadDays
        self.notes = notes
        self.createdAt = createdAt
        self.bills = bills
    }
}

enum SimCardKind: String, CaseIterable, Identifiable, Codable {
    case eSIM
    case physicalSIM
    case removableESIM

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .eSIM: return "eSIM"
        case .physicalSIM: return "实体卡"
        case .removableESIM: return "外置 eSIM 卡"
        }
    }
}

@Model
final class CardBillRecord {
    var id: UUID
    var title: String
    var amount: Double
    var currency: String
    var date: Date
    var notes: String
    var card: SimCardRecord?

    init(
        id: UUID = UUID(),
        title: String,
        amount: Double,
        currency: String = "CNY",
        date: Date = Date(),
        notes: String = "",
        card: SimCardRecord? = nil
    ) {
        self.id = id
        self.title = title
        self.amount = amount
        self.currency = currency
        self.date = date
        self.notes = notes
        self.card = card
    }
}

@Model
final class GatewayEndpoint {
    var id: UUID
    var name: String
    var baseURLString: String
    var requiresToken: Bool
    var lastConnectedAt: Date?
    var notes: String

    init(
        id: UUID = UUID(),
        name: String,
        baseURLString: String,
        requiresToken: Bool = false,
        lastConnectedAt: Date? = nil,
        notes: String = ""
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.requiresToken = requiresToken
        self.lastConnectedAt = lastConnectedAt
        self.notes = notes
    }
}

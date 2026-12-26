import Foundation
import UserNotifications

@MainActor
final class ReminderScheduler {
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    func scheduleReminder(for card: SimCardRecord) async {
        let center = UNUserNotificationCenter.current()
        let identifier = notificationID(for: card.id)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])

        guard card.autoRenewReminderEnabled, let expiry = card.expiryDate else { return }

        let settings = await center.notificationSettings()
        let granted: Bool
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            granted = true
        case .notDetermined:
            granted = await requestAuthorization()
        default:
            granted = false
        }
        guard granted else { return }

        guard let fireDate = Calendar.current.date(
            byAdding: .day,
            value: -max(0, card.reminderLeadDays),
            to: expiry
        ), fireDate > Date() else {
            return
        }

        var components = Calendar.current.dateComponents([.year, .month, .day], from: fireDate)
        components.hour = 9
        components.minute = 0

        let content = UNMutableNotificationContent()
        content.title = "SIM 保号提醒：\(card.nickname)"
        content.body = "\(card.carrier) 将于 \(card.reminderLeadDays) 天后到期，请及时检查余额或保号。"
        content.sound = .default

        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        try? await center.add(request)
    }

    func cancelReminder(for cardID: UUID) {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [notificationID(for: cardID)])
    }

    private func notificationID(for cardID: UUID) -> String {
        "simdeck.renewal.\(cardID.uuidString)"
    }
}

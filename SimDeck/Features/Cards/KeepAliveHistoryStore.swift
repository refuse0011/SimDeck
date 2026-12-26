import Foundation
import SwiftUI

/// Persists full per-card keep-alive history timestamps (newest first) in UserDefaults,
/// seamlessly migrating legacy single-timestamp keys (`simdeck.last_keepalive.<cardID>`).
@MainActor
final class KeepAliveHistoryStore: ObservableObject {
    static let shared = KeepAliveHistoryStore()

    @Published private(set) var revision: Int = 0
    private var history: [String: [Double]] = [:]
    private let storageKey = "simdeck.keepalive_history.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: [Double]].self, from: data) {
            history = decoded
        }
    }

    func timestamps(for cardID: UUID) -> [Double] {
        let key = cardID.uuidString
        var list = history[key] ?? []
        let legacyTS = UserDefaults.standard.double(forKey: "simdeck.last_keepalive.\(key)")
        if legacyTS > 0 && !list.contains(where: { abs($0 - legacyTS) < 1.0 }) {
            list.append(legacyTS)
            list.sort(by: >)
            history[key] = list
            save()
        }
        return list
    }

    func dates(for cardID: UUID) -> [Date] {
        timestamps(for: cardID).map { Date(timeIntervalSince1970: $0) }
    }

    func latestDate(for cardID: UUID) -> Date? {
        guard let first = timestamps(for: cardID).first, first > 0 else { return nil }
        return Date(timeIntervalSince1970: first)
    }

    func record(for cardID: UUID, at date: Date = Date()) {
        let key = cardID.uuidString
        var list = timestamps(for: cardID)
        let ts = date.timeIntervalSince1970
        list.insert(ts, at: 0)
        // Keep last 50 records per card
        if list.count > 50 {
            list = Array(list.prefix(50))
        }
        history[key] = list
        UserDefaults.standard.set(ts, forKey: "simdeck.last_keepalive.\(key)")
        save()
        revision &+= 1
    }

    func clear(for cardID: UUID) {
        let key = cardID.uuidString
        history.removeValue(forKey: key)
        UserDefaults.standard.removeObject(forKey: "simdeck.last_keepalive.\(key)")
        save()
        revision &+= 1
    }

    func totalRecordCount() -> Int {
        history.values.reduce(0) { $0 + $1.count }
    }

    func exportAll() -> [String: [Double]] {
        history
    }

    func mergeAll(_ incoming: [String: [Double]]) {
        for (key, vals) in incoming {
            var merged = Set(history[key] ?? [])
            for v in vals where v > 0 {
                merged.insert(v)
            }
            let sorted = merged.sorted(by: >)
            if !sorted.isEmpty {
                history[key] = Array(sorted.prefix(50))
                if let latest = sorted.first {
                    UserDefaults.standard.set(latest, forKey: "simdeck.last_keepalive.\(key)")
                }
            }
        }
        save()
        revision &+= 1
    }

    private func save() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

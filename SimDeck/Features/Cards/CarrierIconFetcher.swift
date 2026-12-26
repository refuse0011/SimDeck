import Foundation
import SwiftUI
import UIKit

struct AppStoreIconCandidate: Identifiable, Equatable {
    let id: Int
    let trackName: String
    let sellerName: String
    let artworkURL: String
}

/// Fetches and caches official carrier app icons from Apple's public iTunes Search API.
@MainActor
final class CarrierIconStore: ObservableObject {
    static let shared = CarrierIconStore()

    @Published private(set) var iconURLs: [String: String] = [:]
    private var memoryImages: [String: UIImage] = [:]
    private let urlsStorageKey = "simdeck.carrier_icon_urls.v1"

    private let cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("CarrierIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: urlsStorageKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            iconURLs = decoded
        }
    }

    func iconURL(forKey key: String) -> String? {
        iconURLs[key]
    }

    func setIconURL(_ urlString: String, forKey key: String) {
        iconURLs[key] = urlString
        saveURLs()
    }

    func clearIcon(forKey key: String) {
        iconURLs.removeValue(forKey: key)
        saveURLs()
    }

    func exportURLs() -> [String: String] {
        iconURLs
    }

    func mergeURLs(_ incoming: [String: String]) {
        for (k, v) in incoming where !v.isEmpty {
            iconURLs[k] = v
        }
        saveURLs()
    }

    func image(forURL urlString: String) -> UIImage? {
        if let cached = memoryImages[urlString] { return cached }
        let file = diskPath(forURL: urlString)
        if let data = try? Data(contentsOf: file), let img = UIImage(data: data) {
            memoryImages[urlString] = img
            return img
        }
        return nil
    }

    func loadImage(forURL urlString: String) async -> UIImage? {
        if let cached = image(forURL: urlString) { return cached }
        guard let url = URL(string: urlString) else { return nil }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let img = UIImage(data: data) else { return nil }
            memoryImages[urlString] = img
            try? data.write(to: diskPath(forURL: urlString), options: .atomic)
            return img
        } catch {
            return nil
        }
    }

    /// Searches Apple's public App Store API for matching carrier app icons.
    func searchIcons(query rawQuery: String, countryCode: String = "", limit: Int = 6) async -> [AppStoreIconCandidate] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let smartQuery = Self.normalizedSearchTerm(for: trimmed)

        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        var items = [
            URLQueryItem(name: "term", value: smartQuery),
            URLQueryItem(name: "entity", value: "software"),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        let cc = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cc.count == 2 {
            items.append(URLQueryItem(name: "country", value: cc))
        }
        comps.queryItems = items
        guard let url = comps.url else { return [] }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else {
                return []
            }
            let candidates = results.compactMap { row -> AppStoreIconCandidate? in
                guard let id = row["trackId"] as? Int,
                      let name = row["trackName"] as? String,
                      let art = (row["artworkUrl512"] as? String) ?? (row["artworkUrl100"] as? String) else {
                    return nil
                }
                let seller = (row["sellerName"] as? String) ?? ""
                return AppStoreIconCandidate(id: id, trackName: name, sellerName: seller, artworkURL: art)
            }
            if !candidates.isEmpty || cc.isEmpty {
                return candidates
            }
            // Retry globally without country filter if local store returned nothing
            return await searchIcons(query: trimmed, countryCode: "", limit: limit)
        } catch {
            return []
        }
    }

    /// Convenience helper: auto-fetch and cache the first matching App Store icon if none is set yet.
    @discardableResult
    func fetchAndAssignIfNeeded(forKey key: String, carrier: String, countryCode: String = "") async -> String? {
        if let existing = iconURLs[key], !existing.isEmpty {
            _ = await loadImage(forURL: existing)
            return existing
        }
        let results = await searchIcons(query: carrier, countryCode: countryCode, limit: 1)
        guard let first = results.first else { return nil }
        setIconURL(first.artworkURL, forKey: key)
        _ = await loadImage(forURL: first.artworkURL)
        return first.artworkURL
    }

    private static func normalizedSearchTerm(for raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("lebara") { return "MyLebara" }
        if lower.contains("voxi") { return "VOXI mobile" }
        if lower.contains("vodafone de") || lower.contains("德国沃达丰") { return "MeinVodafone" }
        if lower.contains("vodafone uk") { return "My Vodafone" }
        if lower.contains("giffgaff") { return "giffgaff" }
        if lower.contains("dito") { return "DITO" }
        if lower.contains("cellfie") { return "Cellfie" }
        if lower.contains("telekom") { return "MeinMagenta" }
        return raw
    }

    private func diskPath(forURL urlString: String) -> URL {
        let hash = urlString.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return cacheDir.appendingPathComponent("\(hash).img")
    }

    private func saveURLs() {
        if let data = try? JSONEncoder().encode(iconURLs) {
            UserDefaults.standard.set(data, forKey: urlsStorageKey)
        }
    }
}

struct CarrierIconView: View {
    let iconURL: String?
    let size: CGFloat
    let fallbackFlag: String?
    let fallbackColors: [Color]

    @State private var loadedImage: UIImage?

    var body: some View {
        Group {
            if let img = loadedImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
                    )
            } else if let flag = fallbackFlag, !flag.isEmpty {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: size, height: size)
                    .overlay(Text(flag).font(.system(size: size * 0.52)))
            } else {
                SimDeckIconBadge(
                    systemImage: "simcard.fill",
                    colors: fallbackColors,
                    size: size
                )
            }
        }
        .task(id: iconURL) {
            guard let url = iconURL, !url.isEmpty else {
                loadedImage = nil
                return
            }
            if let cached = CarrierIconStore.shared.image(forURL: url) {
                loadedImage = cached
                return
            }
            loadedImage = await CarrierIconStore.shared.loadImage(forURL: url)
        }
    }
}

struct AppStoreIconPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let initialQuery: String
    let countryCode: String
    let selectedURL: String?
    let onSelect: (String?) -> Void

    @State private var query = ""
    @State private var candidates: [AppStoreIconCandidate] = []
    @State private var isSearching = false

    var body: some View {
        NavigationStack {
            Form {
                Section("搜索 App Store 运营商 App") {
                    HStack {
                        TextField("例如 MyLebara / VOXI / MeinVodafone", text: $query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("搜索") {
                            Task { await search() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
                    }
                }
                Section("选择图标") {
                    if isSearching {
                        HStack {
                            Spacer()
                            ProgressView()
                            Text("正在从 App Store 拉取…").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                        }
                    } else if candidates.isEmpty {
                        Text("未找到匹配图标，可换个关键词重试")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(candidates) { item in
                            Button {
                                onSelect(item.artworkURL)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    CarrierIconView(iconURL: item.artworkURL, size: 46, fallbackFlag: nil, fallbackColors: [.blue, .indigo])
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.trackName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if !item.sellerName.isEmpty {
                                            Text(item.sellerName)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if selectedURL == item.artworkURL {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
                if selectedURL != nil {
                    Section {
                        Button("移除自定义图标", role: .destructive) {
                            onSelect(nil)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("运营商图标 (App Store)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                query = initialQuery
                if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Task { await search() }
                }
            }
        }
    }

    private func search() async {
        isSearching = true
        candidates = await CarrierIconStore.shared.searchIcons(
            query: query,
            countryCode: countryCode,
            limit: 8
        )
        isSearching = false
    }
}

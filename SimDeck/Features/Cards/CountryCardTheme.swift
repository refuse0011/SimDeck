import SwiftUI
import PhotosUI
import UIKit

/// Stores per-card visual customization (custom photo background, theme override, phone privacy mask)
/// without modifying the SwiftData schema.
@MainActor
final class CardVisualStore: ObservableObject {
    static let shared = CardVisualStore()

    @Published private(set) var revision: Int = 0
    private var memoryImages: [String: UIImage] = [:]
    private let themeStorageKey = "simdeck.card_theme_overrides.v1"
    private let maskedStorageKey = "simdeck.card_phone_masked.v1"
    private var themeOverrides: [String: String] = [:]
    private var maskedCardIDs: Set<String> = []

    private let bgDir: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CardBackgrounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: themeStorageKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            themeOverrides = decoded
        }
        if let arr = UserDefaults.standard.stringArray(forKey: maskedStorageKey) {
            maskedCardIDs = Set(arr)
        }
    }

    func isPhoneMasked(for cardID: UUID) -> Bool {
        maskedCardIDs.contains(cardID.uuidString)
    }

    func togglePhoneMask(for cardID: UUID) {
        let key = cardID.uuidString
        if maskedCardIDs.contains(key) {
            maskedCardIDs.remove(key)
        } else {
            maskedCardIDs.insert(key)
        }
        UserDefaults.standard.set(Array(maskedCardIDs), forKey: maskedStorageKey)
        revision &+= 1
    }

    func themeOverride(for cardID: UUID) -> String? {
        themeOverrides[cardID.uuidString]
    }

    func setThemeOverride(_ themeID: String?, for cardID: UUID) {
        let key = cardID.uuidString
        if let themeID, !themeID.isEmpty {
            themeOverrides[key] = themeID
        } else {
            themeOverrides.removeValue(forKey: key)
        }
        if let data = try? JSONEncoder().encode(themeOverrides) {
            UserDefaults.standard.set(data, forKey: themeStorageKey)
        }
        revision &+= 1
    }

    func customBackgroundImage(for cardID: UUID) -> UIImage? {
        let key = cardID.uuidString
        if let cached = memoryImages[key] { return cached }
        let file = bgDir.appendingPathComponent("\(key).jpg")
        guard let data = try? Data(contentsOf: file), let img = UIImage(data: data) else {
            return nil
        }
        memoryImages[key] = img
        return img
    }

    func hasCustomBackground(for cardID: UUID) -> Bool {
        let file = bgDir.appendingPathComponent("\(cardID.uuidString).jpg")
        return memoryImages[cardID.uuidString] != nil || FileManager.default.fileExists(atPath: file.path)
    }

    func setCustomBackground(imageData: Data, for cardID: UUID) {
        let key = cardID.uuidString
        let file = bgDir.appendingPathComponent("\(key).jpg")
        // Downscale & compress so card scrolling stays silky smooth and disk usage stays tiny.
        if let source = UIImage(data: imageData) {
            let resized = Self.downscale(image: source, maxDimension: 1200)
            if let jpeg = resized.jpegData(compressionQuality: 0.82) {
                try? jpeg.write(to: file, options: .atomic)
                memoryImages[key] = resized
                revision &+= 1
                return
            }
        }
        try? imageData.write(to: file, options: .atomic)
        if let img = UIImage(data: imageData) {
            memoryImages[key] = img
        }
        revision &+= 1
    }

    func clearCustomBackground(for cardID: UUID) {
        let key = cardID.uuidString
        let file = bgDir.appendingPathComponent("\(key).jpg")
        try? FileManager.default.removeItem(at: file)
        memoryImages.removeValue(forKey: key)
        revision &+= 1
    }

    /// Removes all persisted visual customization when a card is deleted.
    func removeAllData(for cardID: UUID) {
        let key = cardID.uuidString
        let file = bgDir.appendingPathComponent("\(key).jpg")
        try? FileManager.default.removeItem(at: file)
        memoryImages.removeValue(forKey: key)
        themeOverrides.removeValue(forKey: key)
        if let data = try? JSONEncoder().encode(themeOverrides) {
            UserDefaults.standard.set(data, forKey: themeStorageKey)
        }
        if maskedCardIDs.remove(key) != nil {
            UserDefaults.standard.set(Array(maskedCardIDs), forKey: maskedStorageKey)
        }
        revision &+= 1
    }

    func exportThemeOverrides() -> [String: String] {
        themeOverrides
    }

    func exportMaskedCardIDs() -> [String] {
        Array(maskedCardIDs)
    }

    func mergeVisualPrefs(themes: [String: String], masked: [String]) {
        for (k, v) in themes {
            themeOverrides[k] = v
        }
        if let data = try? JSONEncoder().encode(themeOverrides) {
            UserDefaults.standard.set(data, forKey: themeStorageKey)
        }
        for id in masked {
            maskedCardIDs.insert(id)
        }
        UserDefaults.standard.set(Array(maskedCardIDs), forKey: maskedStorageKey)
        revision &+= 1
    }

    private static func downscale(image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let ratio = maxDimension / longest
        let targetSize = CGSize(width: size.width * ratio, height: size.height * ratio)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}

enum CountryCardTheme {
    struct Preset: Identifiable {
        let id: String
        let title: String
        let subtitle: String
    }

    static let selectablePresets: [Preset] = [
        Preset(id: "AUTO", title: "自动匹配", subtitle: "按号码/国家自动匹配国旗与地标卡面"),
        Preset(id: "GB", title: "英国 · 大本钟", subtitle: "米字旗色调 · 威斯敏斯特与泰晤士河"),
        Preset(id: "DE", title: "德国 · 勃兰登堡门", subtitle: "黑红金浪潮 · 柏林电视塔"),
        Preset(id: "PH", title: "菲律宾 · 马荣火山", subtitle: "蓝红金光芒 · 热带海湾"),
        Preset(id: "GE", title: "格鲁吉亚 · 圣三一教堂", subtitle: "红白十字丝带 · 卡兹别克雪山"),
        Preset(id: "JP", title: "日本 · 富士山与鸟居", subtitle: "和纸绯日 · 樱花湖畔"),
        Preset(id: "KR", title: "韩国 · 景福宫与南山塔", subtitle: "太极丝带 · 暮色宫檐"),
        Preset(id: "TW", title: "中国台湾 · 台北 101", subtitle: "蓝红暮光 · 阿里山云海"),
        Preset(id: "TH", title: "泰国 · 郑王庙", subtitle: "红白蓝旗带 · 湄南河暮色"),
        Preset(id: "MY", title: "马来西亚 · 双子塔", subtitle: "星月蓝红 · 热带倒影"),
        Preset(id: "US", title: "美国 · 自由女神像", subtitle: "星条暮光 · 曼哈顿天际线"),
        Preset(id: "CA", title: "加拿大 · 落基山与枫叶", subtitle: "枫红碧湖 · 国家电视塔"),
        Preset(id: "AU", title: "澳大利亚 · 悉尼歌剧院", subtitle: "南十字星 · 海港大桥暮色"),
        Preset(id: "HK", title: "中国香港 · 维多利亚港", subtitle: "紫荆绯红 · 金色帆影"),
        Preset(id: "CN", title: "中国 · 天坛与长城", subtitle: "漆红金云 · 远山暮辉"),
        Preset(id: "SG", title: "新加坡 · 滨海湾金沙", subtitle: "红白暮色 · 擎天树倒影"),
        Preset(id: "FR", title: "法国 · 埃菲尔铁塔", subtitle: "蓝白红水彩 · 塞纳河畔"),
        Preset(id: "NL", title: "荷兰 · 阿姆斯特丹运河", subtitle: "红白蓝暮色 · 风车与郁金香"),
        Preset(id: "ES", title: "西班牙 · 圣家族大教堂", subtitle: "红黄落日 · 地中海剪影"),
        Preset(id: "IT", title: "意大利 · 罗马斗兽场", subtitle: "绿白红水彩 · 托斯卡纳余晖"),
        Preset(id: "OBSIDIAN", title: "曜石黑", subtitle: "极简深邃金属光泽"),
        Preset(id: "AURORA", title: "极光蓝", subtitle: "深蓝靛紫渐变光晕"),
        Preset(id: "EMERALD", title: "祖母绿", subtitle: "深林墨绿金属质感")
    ]

    /// Maps supported theme/ISO keys to bundled flag+landmark artwork imagesets in Assets.xcassets.
    static func bundledArtworkName(forThemeKey key: String) -> String? {
        switch key.uppercased() {
        case "GB": return "card_bg_gb"
        case "DE": return "card_bg_de"
        case "PH": return "card_bg_ph"
        case "GE": return "card_bg_ge"
        case "JP": return "card_bg_jp"
        case "KR": return "card_bg_kr"
        case "TW": return "card_bg_tw"
        case "TH": return "card_bg_th"
        case "MY": return "card_bg_my"
        case "US": return "card_bg_us"
        case "CA": return "card_bg_ca"
        case "AU": return "card_bg_au"
        case "HK": return "card_bg_hk"
        case "CN": return "card_bg_cn"
        case "SG": return "card_bg_sg"
        case "FR": return "card_bg_fr"
        case "NL": return "card_bg_nl"
        case "ES": return "card_bg_es"
        case "IT": return "card_bg_it"
        default: return nil
        }
    }

    static func resolveISO(countryCode: String, phone: String, iccid: String) -> String? {
        if let iso = CountryLookup.iso(forPhoneNumber: phone) { return iso }
        if let iso = CountryLookup.iso(forICCID: iccid) { return iso }
        let cc = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if cc == "UK" { return "GB" }
        if cc.count == 2 { return cc }
        return nil
    }

    static func englishName(forISO iso: String?) -> String {
        guard let iso, iso.count == 2 else { return "GLOBAL" }
        let name = Locale(identifier: "en_US").localizedString(forRegionCode: iso.uppercased())
        return (name ?? iso).uppercased()
    }

    static func usesLightBackground(themeKey: String) -> Bool {
        themeKey == "JP" || themeKey == "KR"
    }

    static func timeZone(forISO iso: String?) -> TimeZone? {
        guard let iso = iso?.uppercased(), let id = isoToTimeZone[iso] else { return nil }
        return TimeZone(identifier: id)
    }

    static func localTimeString(forISO iso: String?, at date: Date = Date()) -> String? {
        guard let tz = timeZone(forISO: iso) else { return nil }
        let formatter = DateFormatter()
        formatter.timeZone = tz
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func maskPhoneNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Preserve leading country code + two spaces when present
        if let range = trimmed.range(of: "  ") {
            let prefix = String(trimmed[..<range.upperBound])
            let body = String(trimmed[range.upperBound...])
            return prefix + maskDigits(body)
        }
        return maskDigits(trimmed)
    }

    private static func maskDigits(_ s: String) -> String {
        let chars = Array(s)
        guard chars.count > 4 else { return String(repeating: "•", count: chars.count) }
        let keepHead = min(2, max(1, chars.count / 4))
        let keepTail = min(4, max(2, chars.count / 3))
        if keepHead + keepTail >= chars.count {
            return String(chars.prefix(1)) + "•••" + String(chars.suffix(2))
        }
        let head = String(chars.prefix(keepHead))
        let tail = String(chars.suffix(keepTail))
        return "\(head)••••\(tail)"
    }

    private static let isoToTimeZone: [String: String] = [
        "GB": "Europe/London", "IE": "Europe/Dublin", "PT": "Europe/Lisbon",
        "DE": "Europe/Berlin", "FR": "Europe/Paris", "NL": "Europe/Amsterdam",
        "BE": "Europe/Brussels", "LU": "Europe/Luxembourg", "ES": "Europe/Madrid",
        "IT": "Europe/Rome", "CH": "Europe/Zurich", "AT": "Europe/Vienna",
        "PL": "Europe/Warsaw", "CZ": "Europe/Prague", "SK": "Europe/Bratislava",
        "HU": "Europe/Budapest", "SE": "Europe/Stockholm", "NO": "Europe/Oslo",
        "DK": "Europe/Copenhagen", "FI": "Europe/Helsinki", "IS": "Atlantic/Reykjavik",
        "GR": "Europe/Athens", "RO": "Europe/Bucharest", "BG": "Europe/Sofia",
        "HR": "Europe/Zagreb", "SI": "Europe/Ljubljana", "RS": "Europe/Belgrade",
        "UA": "Europe/Kyiv", "EE": "Europe/Tallinn", "LV": "Europe/Riga",
        "LT": "Europe/Vilnius", "TR": "Europe/Istanbul", "RU": "Europe/Moscow",
        "GE": "Asia/Tbilisi", "AM": "Asia/Yerevan", "AZ": "Asia/Baku",
        "KZ": "Asia/Almaty", "UZ": "Asia/Tashkent", "KG": "Asia/Bishkek",
        "AE": "Asia/Dubai", "SA": "Asia/Riyadh", "QA": "Asia/Qatar",
        "KW": "Asia/Kuwait", "IL": "Asia/Jerusalem", "OM": "Asia/Muscat",
        "IN": "Asia/Kolkata", "PK": "Asia/Karachi", "LK": "Asia/Colombo",
        "BD": "Asia/Dhaka", "NP": "Asia/Kathmandu",
        "TH": "Asia/Bangkok", "VN": "Asia/Ho_Chi_Minh", "KH": "Asia/Phnom_Penh",
        "LA": "Asia/Vientiane", "MY": "Asia/Kuala_Lumpur", "SG": "Asia/Singapore",
        "ID": "Asia/Jakarta", "PH": "Asia/Manila",
        "CN": "Asia/Shanghai", "HK": "Asia/Hong_Kong", "MO": "Asia/Macau",
        "TW": "Asia/Taipei", "JP": "Asia/Tokyo", "KR": "Asia/Seoul",
        "MN": "Asia/Ulaanbaatar",
        "AU": "Australia/Sydney", "NZ": "Pacific/Auckland", "FJ": "Pacific/Fiji",
        "US": "America/New_York", "CA": "America/Toronto", "MX": "America/Mexico_City",
        "BR": "America/Sao_Paulo", "AR": "America/Argentina/Buenos_Aires",
        "CL": "America/Santiago", "CO": "America/Bogota", "PE": "America/Lima",
        "EG": "Africa/Cairo", "ZA": "Africa/Johannesburg", "NG": "Africa/Lagos",
        "KE": "Africa/Nairobi", "MA": "Africa/Casablanca"
    ]
}

/// Crisp metallic gold EMV/SIM contact chip rendered in pure SwiftUI.
struct SimGoldChipView: View {
    var width: CGFloat = 44
    var height: CGFloat = 32

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.94, green: 0.81, blue: 0.50),
                            Color(red: 0.80, green: 0.62, blue: 0.30),
                            Color(red: 0.90, green: 0.74, blue: 0.42),
                            Color(red: 0.68, green: 0.50, blue: 0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            // Contact pad grid lines
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                Path { p in
                    // Horizontal dividers
                    p.move(to: CGPoint(x: 0, y: h * 0.34))
                    p.addLine(to: CGPoint(x: w, y: h * 0.34))
                    p.move(to: CGPoint(x: 0, y: h * 0.66))
                    p.addLine(to: CGPoint(x: w, y: h * 0.66))
                    // Vertical dividers
                    p.move(to: CGPoint(x: w * 0.34, y: 0))
                    p.addLine(to: CGPoint(x: w * 0.34, y: h))
                    p.move(to: CGPoint(x: w * 0.66, y: 0))
                    p.addLine(to: CGPoint(x: w * 0.66, y: h))
                }
                .stroke(Color(red: 0.38, green: 0.27, blue: 0.08).opacity(0.42), lineWidth: 0.9)

                // Center rounded contact pad
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.96, green: 0.84, blue: 0.55),
                                Color(red: 0.78, green: 0.60, blue: 0.28)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .stroke(Color(red: 0.38, green: 0.27, blue: 0.08).opacity(0.45), lineWidth: 0.9)
                    )
                    .frame(width: w * 0.36, height: h * 0.38)
                    .position(x: w * 0.5, y: h * 0.5)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.55), Color.black.opacity(0.28)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
        )
        .shadow(color: Color.black.opacity(0.28), radius: 3, x: 0, y: 1.5)
    }
}

/// Full-bleed country card artwork: uses bundled flag-color + world-landmark art when available,
/// and falls back cleanly to rich procedural SwiftUI flag-color gradients for all other countries.
struct CountryCardArtwork: View {
    let themeKey: String
    let seed: String

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            ZStack {
                if let assetName = CountryCardTheme.bundledArtworkName(forThemeKey: themeKey),
                   let uiImg = UIImage(named: assetName) {
                    Image(uiImage: uiImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: w, height: h)
                        .clipped()

                    // Subtle top/bottom atmospheric scrim for crisp readability without muting the landmark art
                    if !CountryCardTheme.usesLightBackground(themeKey: themeKey) {
                        LinearGradient(
                            colors: [
                                Color.black.opacity(0.24),
                                Color.clear,
                                Color.black.opacity(0.18),
                                Color.black.opacity(0.50)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        LinearGradient(
                            colors: [Color.clear, Color.clear, Color.black.opacity(0.28)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                } else {
                    baseLayer(w: w, h: h)

                    // Subtle specular top-left gloss across procedural cards
                    LinearGradient(
                        colors: [
                            Color.white.opacity(CountryCardTheme.usesLightBackground(themeKey: themeKey) ? 0.22 : 0.12),
                            Color.clear,
                            Color.black.opacity(CountryCardTheme.usesLightBackground(themeKey: themeKey) ? 0.06 : 0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    // Very subtle wireless/globe arc watermark on top-center
                    Circle()
                        .stroke(
                            (CountryCardTheme.usesLightBackground(themeKey: themeKey) ? Color.black : Color.white)
                                .opacity(0.06),
                            lineWidth: 1
                        )
                        .frame(width: w * 0.72, height: w * 0.72)
                        .offset(x: w * 0.28, y: -h * 0.26)

                    Circle()
                        .stroke(
                            (CountryCardTheme.usesLightBackground(themeKey: themeKey) ? Color.black : Color.white)
                                .opacity(0.05),
                            lineWidth: 1
                        )
                        .frame(width: w * 0.48, height: w * 0.48)
                        .offset(x: w * 0.28, y: -h * 0.26)
                }
            }
            .frame(width: w, height: h)
        }
    }

    @ViewBuilder
    private func baseLayer(w: CGFloat, h: CGFloat) -> some View {
        switch themeKey {
        case "GB":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.13, blue: 0.32), Color(red: 0.09, green: 0.19, blue: 0.44), Color(red: 0.04, green: 0.09, blue: 0.22)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Stylish Union-inspired diagonal ribbons
                Rectangle()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: w * 0.16, height: h * 2.2)
                    .rotationEffect(.degrees(-40))
                    .offset(x: -w * 0.30, y: -h * 0.20)
                Rectangle()
                    .fill(Color(red: 0.78, green: 0.08, blue: 0.19))
                    .frame(width: w * 0.09, height: h * 2.2)
                    .rotationEffect(.degrees(-40))
                    .offset(x: -w * 0.30, y: -h * 0.20)
                Rectangle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: w * 0.11, height: h * 2.2)
                    .rotationEffect(.degrees(50))
                    .offset(x: -w * 0.36, y: -h * 0.36)
                Rectangle()
                    .fill(Color(red: 0.78, green: 0.08, blue: 0.19))
                    .frame(width: w * 0.06, height: h * 2.2)
                    .rotationEffect(.degrees(50))
                    .offset(x: -w * 0.36, y: -h * 0.36)
                // Soft spotlight behind top-right label
                RadialGradient(
                    colors: [Color(red: 0.25, green: 0.45, blue: 0.85).opacity(0.32), .clear],
                    center: .topTrailing, startRadius: 8, endRadius: w * 0.65
                )
                // Subtle golden dusk glow on right horizon
                Ellipse()
                    .fill(Color(red: 0.96, green: 0.74, blue: 0.40).opacity(0.18))
                    .frame(width: w * 0.55, height: h * 0.55)
                    .offset(x: w * 0.28, y: h * 0.26)
                    .blur(radius: 26)
            }

        case "DE":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.09, green: 0.09, blue: 0.12), Color(red: 0.14, green: 0.10, blue: 0.11), Color(red: 0.07, green: 0.07, blue: 0.09)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Sweeping red & amber metallic bands
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.78, green: 0.10, blue: 0.16).opacity(0.75), Color(red: 0.96, green: 0.68, blue: 0.12).opacity(0.55)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .frame(width: w * 1.1, height: h * 0.34)
                    .rotationEffect(.degrees(-14))
                    .offset(x: w * 0.18, y: -h * 0.18)
                    .blur(radius: 22)
                // Crisp subtle tricolor accent line along top edge
                VStack(spacing: 0) {
                    Rectangle().fill(Color.black.opacity(0.55)).frame(height: 3)
                    Rectangle().fill(Color(red: 0.86, green: 0.12, blue: 0.16).opacity(0.85)).frame(height: 3)
                    Rectangle().fill(Color(red: 0.98, green: 0.78, blue: 0.18).opacity(0.90)).frame(height: 3)
                    Spacer()
                }
                RadialGradient(
                    colors: [Color(red: 0.95, green: 0.74, blue: 0.20).opacity(0.22), .clear],
                    center: .bottomTrailing, startRadius: 6, endRadius: w * 0.6
                )
            }

        case "JP":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.96, green: 0.94, blue: 0.91), Color(red: 0.92, green: 0.87, blue: 0.84), Color(red: 0.86, green: 0.78, blue: 0.75)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                // Crimson sun
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(red: 0.84, green: 0.15, blue: 0.22), Color(red: 0.72, green: 0.10, blue: 0.16)],
                            center: .center, startRadius: 4, endRadius: w * 0.16
                        )
                    )
                    .frame(width: w * 0.24, height: w * 0.24)
                    .offset(x: w * 0.16, y: -h * 0.16)
                    .opacity(0.92)
                // Minimalist misty mountain arc
                Path { p in
                    p.move(to: CGPoint(x: -w * 0.05, y: h * 0.95))
                    p.addQuadCurve(to: CGPoint(x: w * 0.56, y: h * 0.36), control: CGPoint(x: w * 0.34, y: h * 0.66))
                    p.addQuadCurve(to: CGPoint(x: w * 1.10, y: h * 0.95), control: CGPoint(x: w * 0.78, y: h * 0.68))
                    p.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.85), Color(red: 0.56, green: 0.52, blue: 0.58).opacity(0.55)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                // Soft blossom blush top-right
                Circle()
                    .fill(Color(red: 0.95, green: 0.62, blue: 0.68).opacity(0.28))
                    .frame(width: w * 0.38, height: w * 0.38)
                    .offset(x: w * 0.42, y: h * 0.06)
                    .blur(radius: 18)
            }

        case "TH":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.62, green: 0.10, blue: 0.14), Color(red: 0.11, green: 0.16, blue: 0.38), Color(red: 0.08, green: 0.10, blue: 0.24)],
                    startPoint: .top, endPoint: .bottom
                )
                VStack(spacing: 0) {
                    Color(red: 0.68, green: 0.10, blue: 0.15).frame(height: h * 0.17)
                    Color.white.opacity(0.92).frame(height: h * 0.12)
                    Color(red: 0.12, green: 0.18, blue: 0.42).frame(height: h * 0.38)
                    Color.white.opacity(0.92).frame(height: h * 0.12)
                    Color(red: 0.68, green: 0.10, blue: 0.15).frame(height: h * 0.21)
                }
                .opacity(0.85)
                RadialGradient(
                    colors: [Color(red: 0.98, green: 0.78, blue: 0.32).opacity(0.32), .clear],
                    center: .trailing, startRadius: 10, endRadius: w * 0.62
                )
            }

        case "PH":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.22, blue: 0.56), Color(red: 0.07, green: 0.16, blue: 0.40)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.56))
                    p.addLine(to: CGPoint(x: w, y: h * 0.32))
                    p.addLine(to: CGPoint(x: w, y: h))
                    p.addLine(to: CGPoint(x: 0, y: h))
                    p.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.78, green: 0.12, blue: 0.22), Color(red: 0.45, green: 0.06, blue: 0.14)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
                RadialGradient(
                    colors: [Color(red: 0.99, green: 0.84, blue: 0.24).opacity(0.34), .clear],
                    center: UnitPoint(x: 0.14, y: 0.22), startRadius: 6, endRadius: w * 0.46
                )
            }

        case "US":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.12, blue: 0.28), Color(red: 0.12, green: 0.15, blue: 0.36), Color(red: 0.32, green: 0.08, blue: 0.14)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                ForEach(0..<4, id: \.self) { idx in
                    Capsule()
                        .fill(Color(red: 0.80, green: 0.12, blue: 0.20).opacity(0.32))
                        .frame(width: w * 0.9, height: h * 0.07)
                        .rotationEffect(.degrees(-18))
                        .offset(x: w * 0.22, y: CGFloat(idx - 1) * h * 0.17 - h * 0.10)
                }
                RadialGradient(
                    colors: [Color(red: 0.36, green: 0.56, blue: 0.98).opacity(0.28), .clear],
                    center: .topLeading, startRadius: 10, endRadius: w * 0.62
                )
            }

        case "HK", "CN", "MO", "TW":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.58, green: 0.07, blue: 0.15), Color(red: 0.34, green: 0.04, blue: 0.10), Color(red: 0.16, green: 0.04, blue: 0.08)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Circle()
                    .fill(Color(red: 0.98, green: 0.78, blue: 0.32).opacity(0.24))
                    .frame(width: w * 0.58, height: w * 0.58)
                    .offset(x: w * 0.26, y: -h * 0.20)
                    .blur(radius: 24)
            }

        case "GE":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.24, green: 0.08, blue: 0.15), Color(red: 0.12, green: 0.11, blue: 0.18), Color(red: 0.07, green: 0.07, blue: 0.12)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: w * 0.07, height: h * 1.4)
                    .offset(x: w * 0.24, y: 0)
                Rectangle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: w * 1.2, height: h * 0.11)
                    .offset(x: 0, y: -h * 0.16)
                RadialGradient(
                    colors: [Color(red: 0.88, green: 0.16, blue: 0.28).opacity(0.32), .clear],
                    center: .topTrailing, startRadius: 8, endRadius: w * 0.62
                )
            }

        case "FR", "NL", "IT", "ES", "PT", "IE", "BE":
            ZStack {
                let accents: [Color] = {
                    switch themeKey {
                    case "IT", "IE": return [Color(red: 0.06, green: 0.44, blue: 0.28), Color(red: 0.80, green: 0.14, blue: 0.18)]
                    case "ES", "PT": return [Color(red: 0.72, green: 0.10, blue: 0.18), Color(red: 0.96, green: 0.72, blue: 0.14)]
                    default: return [Color(red: 0.08, green: 0.24, blue: 0.60), Color(red: 0.78, green: 0.14, blue: 0.22)]
                    }
                }()
                LinearGradient(
                    colors: [Color(red: 0.08, green: 0.10, blue: 0.16), Color(red: 0.12, green: 0.14, blue: 0.20)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RadialGradient(colors: [accents[0].opacity(0.65), .clear], center: .topLeading, startRadius: 6, endRadius: w * 0.68)
                RadialGradient(colors: [accents[1].opacity(0.55), .clear], center: .trailing, startRadius: 6, endRadius: w * 0.62)
            }

        case "AURORA":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.10, blue: 0.24), Color(red: 0.12, green: 0.22, blue: 0.46), Color(red: 0.24, green: 0.12, blue: 0.42)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color.cyan.opacity(0.32), .clear],
                    center: .topTrailing, startRadius: 10, endRadius: w * 0.68
                )
                RadialGradient(
                    colors: [Color.purple.opacity(0.28), .clear],
                    center: .bottomLeading, startRadius: 10, endRadius: w * 0.58
                )
            }

        case "EMERALD":
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.18, blue: 0.15), Color(red: 0.06, green: 0.28, blue: 0.22), Color(red: 0.03, green: 0.10, blue: 0.10)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [Color.mint.opacity(0.28), .clear],
                    center: .topTrailing, startRadius: 10, endRadius: w * 0.65
                )
            }

        case "OBSIDIAN":
            obsidianGradient(accent: Color(red: 0.72, green: 0.24, blue: 0.26))

        default:
            // Deterministic sleek dark metallic palette keyed off card seed (similar to minimalist Airalo style).
            let palette: [Color] = [
                Color(red: 0.68, green: 0.22, blue: 0.24),
                Color(red: 0.18, green: 0.44, blue: 0.76),
                Color(red: 0.14, green: 0.54, blue: 0.46),
                Color(red: 0.44, green: 0.26, blue: 0.68),
                Color(red: 0.74, green: 0.46, blue: 0.18)
            ]
            let idx = abs(seed.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % palette.count
            obsidianGradient(accent: palette[idx])
        }
    }

    private func obsidianGradient(accent: Color) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.09, blue: 0.14), Color(red: 0.11, green: 0.13, blue: 0.19), Color(red: 0.05, green: 0.06, blue: 0.09)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [accent.opacity(0.44), .clear],
                center: .trailing, startRadius: 10, endRadius: 240
            )
            RadialGradient(
                colors: [Color.white.opacity(0.08), .clear],
                center: .topLeading, startRadius: 4, endRadius: 180
            )
        }
    }
}

/// Reusable sheet to pick a custom photo or preset gradient theme for any SIM card.
struct CardAppearanceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let cardID: UUID
    let cardTitle: String
    let resolvedISO: String?
    @ObservedObject private var visualStore = CardVisualStore.shared
    @State private var selectedPhotoItem: PhotosPickerItem?

    private var currentOverride: String {
        visualStore.themeOverride(for: cardID) ?? "AUTO"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("实时预览") {
                    let previewKey = currentOverride == "AUTO" ? (resolvedISO ?? "OBSIDIAN") : currentOverride
                    ZStack {
                        if let custom = visualStore.customBackgroundImage(for: cardID) {
                            Image(uiImage: custom)
                                .resizable()
                                .scaledToFill()
                        } else {
                            CountryCardArtwork(themeKey: previewKey, seed: cardTitle)
                        }
                        VStack {
                            HStack {
                                Spacer()
                                Text(CountryCardTheme.englishName(forISO: resolvedISO))
                                    .font(.caption2.weight(.bold))
                                    .tracking(1.2)
                                    .foregroundStyle(
                                        visualStore.hasCustomBackground(for: cardID) || !CountryCardTheme.usesLightBackground(themeKey: previewKey)
                                            ? Color.white.opacity(0.92)
                                            : Color.black.opacity(0.68)
                                    )
                            }
                            Spacer()
                            HStack {
                                SimGoldChipView(width: 40, height: 29)
                                Spacer()
                            }
                            Spacer()
                        }
                        .padding(16)
                    }
                    .frame(height: 156)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                Section("自定义相册图片") {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                        Label("从相册选择卡面背景", systemImage: "photo.on.rectangle.angled")
                    }
                    if visualStore.hasCustomBackground(for: cardID) {
                        Button(role: .destructive) {
                            visualStore.clearCustomBackground(for: cardID)
                        } label: {
                            Label("恢复预设卡面", systemImage: "arrow.counterclockwise")
                        }
                    }
                }

                Section("预设主题") {
                    ForEach(CountryCardTheme.selectablePresets) { preset in
                        Button {
                            visualStore.clearCustomBackground(for: cardID)
                            visualStore.setThemeOverride(preset.id == "AUTO" ? nil : preset.id, for: cardID)
                        } label: {
                            HStack(spacing: 12) {
                                CountryCardArtwork(
                                    themeKey: preset.id == "AUTO" ? (resolvedISO ?? "OBSIDIAN") : preset.id,
                                    seed: cardTitle
                                )
                                .frame(width: 48, height: 32)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(preset.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !visualStore.hasCustomBackground(for: cardID) && currentOverride == preset.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("卡面样式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: selectedPhotoItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        visualStore.setCustomBackground(imageData: data, for: cardID)
                    }
                }
            }
        }
    }
}

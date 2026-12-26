import Foundation

struct EUICCInfo: Equatable {
    var eid: String = ""
    var freeNonVolatileBytes: UInt64?
    var freeVolatileBytes: UInt64?
    var activePLMN: String?

    var maskedEID: String {
        guard eid.count >= 4 else { return eid.isEmpty ? "—" : eid }
        return "•••• •••• \(eid.suffix(4))"
    }

    var formattedFreeSpace: String {
        guard let bytes = freeNonVolatileBytes else { return "—" }
        return String(format: "%.2f KB", Double(bytes) / 1024.0)
    }

    var formattedRAM: String {
        guard let bytes = freeVolatileBytes else { return "—" }
        return String(format: "%.2f KB", Double(bytes) / 1024.0)
    }
}

struct EUICCProfile: Identifiable, Equatable {
    var id: String { iccid }
    let iccid: String
    let iccidBytes: Data
    var isEnabled: Bool
    var nickname: String
    var serviceProviderName: String
    var profileName: String
    var profileClass: UInt8?

    var displayTitle: String {
        if !nickname.isEmpty { return nickname }
        if !profileName.isEmpty { return profileName }
        if !serviceProviderName.isEmpty { return serviceProviderName }
        return iccid
    }

    var displaySubtitle: String {
        let country = EUICCHelper.countryName(forICCID: iccid)
        let spn = serviceProviderName.isEmpty ? profileName : serviceProviderName
        if !spn.isEmpty && !country.isEmpty {
            return "\(spn) · \(country)"
        }
        return spn.isEmpty ? country : spn
    }

    var maskedICCID: String {
        guard iccid.count >= 4 else { return iccid }
        return "•••• •••• \(iccid.suffix(4))"
    }

    var flagEmoji: String {
        EUICCHelper.flagEmoji(forICCID: iccid)
    }
}

enum EUICCHelper {
    // Prefix table sorted by longest-match priority (after "89")
    private static let countryTable: [(prefix: String, flag: String, name: String)] = [
        ("89852", "🇭🇰", "香港"),
        ("89853", "🇲🇴", "澳门"),
        ("89886", "🇹🇼", "台湾"),
        ("89352", "🇱🇺", "卢森堡"),
        ("89353", "🇮🇪", "爱尔兰"),
        ("89358", "🇫🇮", "芬兰"),
        ("89372", "🇪🇪", "爱沙尼亚"),
        ("89380", "🇺🇦", "乌克兰"),
        ("89420", "🇨🇿", "捷克"),
        ("89971", "🇦🇪", "阿联酋"),
        ("89972", "🇮🇱", "以色列"),
        ("8986", "🇨🇳", "中国"),
        ("8981", "🇯🇵", "日本"),
        ("8982", "🇰🇷", "韩国"),
        ("8944", "🇬🇧", "英国"),
        ("8949", "🇩🇪", "德国"),
        ("8933", "🇫🇷", "法国"),
        ("8939", "🇮🇹", "意大利"),
        ("8934", "🇪🇸", "西班牙"),
        ("8931", "🇳🇱", "荷兰"),
        ("8932", "🇧🇪", "比利时"),
        ("8941", "🇨🇭", "瑞士"),
        ("8943", "🇦🇹", "奥地利"),
        ("8945", "🇩🇰", "丹麦"),
        ("8946", "🇸🇪", "瑞典"),
        ("8947", "🇳🇴", "挪威"),
        ("8948", "🇵🇱", "波兰"),
        ("8961", "🇦🇺", "澳大利亚"),
        ("8962", "🇮🇩", "印度尼西亚"),
        ("8963", "🇵🇭", "菲律宾"),
        ("8964", "🇳🇿", "新西兰"),
        ("8965", "🇸🇬", "新加坡"),
        ("8966", "🇹🇭", "泰国"),
        ("8960", "🇲🇾", "马来西亚"),
        ("8984", "🇻🇳", "越南"),
        ("8990", "🇹🇷", "土耳其"),
        ("8991", "🇮🇳", "印度"),
        ("8901", "🇺🇸", "美国"),
        ("8902", "🇺🇸", "美国"),
        ("891", "🇺🇸", "美国/加拿大"),
        ("897", "🇷🇺", "俄罗斯"),
    ]

    static func flagEmoji(forICCID iccid: String) -> String {
        for entry in countryTable where iccid.hasPrefix(entry.prefix) {
            return entry.flag
        }
        return "🌐"
    }

    static func countryName(forICCID iccid: String) -> String {
        for entry in countryTable where iccid.hasPrefix(entry.prefix) {
            return entry.name
        }
        return ""
    }

    static func decodeICCID(_ data: Data) -> String {
        var digits = ""
        for byte in data {
            let low = byte & 0x0F
            let high = (byte >> 4) & 0x0F
            if low <= 9 { digits.append(String(low)) }
            if high <= 9 { digits.append(String(high)) }
        }
        return digits
    }

    static func decodeHex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }
}

enum EUICCNotificationOperation: String, Codable {
    case install = "安装"
    case enable = "启用"
    case disable = "停用"
    case delete = "删除"
    case other = "通知"

    static func from(bitString: Data) -> EUICCNotificationOperation {
        // SGP.22 BIT STRING: first byte is unused bits count, second byte holds operation flags
        guard bitString.count >= 2 else { return .other }
        let flags = bitString[1]
        if (flags & 0x80) != 0 { return .install }
        if (flags & 0x40) != 0 { return .enable }
        if (flags & 0x20) != 0 { return .disable }
        if (flags & 0x10) != 0 { return .delete }
        return .other
    }
}

enum EUICCNotificationStatus: String, Codable {
    case pending = "待发"
    case sent = "已发"
    case failed = "失败"
    case unretrievable = "无法取出"
}

struct EUICCNotificationRecord: Identifiable, Codable, Equatable {
    var id: String { "\(eid)|\(seqNumber)" }
    let eid: String
    let seqNumber: UInt64
    var operation: EUICCNotificationOperation
    var address: String
    var iccid: String
    var status: EUICCNotificationStatus
    var lastError: String?
    var timestamp: Date
    var isOnCard: Bool

    var flagEmoji: String {
        EUICCHelper.flagEmoji(forICCID: iccid)
    }
}

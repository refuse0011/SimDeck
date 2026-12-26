import Foundation

/// Global ITU-T E.164 calling-code & 3GPP MCC country/flag lookup (zero dependencies).
enum CountryLookup {
    /// Generates the Unicode flag emoji for any 2-letter ISO 3166-1 alpha-2 region code.
    static func flag(forISO iso: String) -> String {
        let upper = iso.uppercased()
        guard upper.count == 2 else { return "🌐" }
        let base: UInt32 = 0x1F1E6 - 0x41 // 'A' -> 🇦
        var out = ""
        for scalar in upper.unicodeScalars {
            guard scalar.value >= 0x41 && scalar.value <= 0x5A,
                  let flagScalar = UnicodeScalar(base + scalar.value) else {
                return "🌐"
            }
            out.unicodeScalars.append(flagScalar)
        }
        return out
    }

    static func name(forISO iso: String) -> String {
        let upper = iso.uppercased()
        guard upper.count == 2 else { return "" }
        return Locale(identifier: "zh_Hans").localizedString(forRegionCode: upper)
            ?? Locale.current.localizedString(forRegionCode: upper)
            ?? upper
    }

    /// Resolves an ISO region code from an E.164 prefix (without leading '+').
    static func iso(forE164Digits digits: String) -> String? {
        if digits.hasPrefix("882") || digits.hasPrefix("883") { return nil } // ITU global networks
        for len in stride(from: min(3, digits.count), through: 1, by: -1) {
            let prefix = String(digits.prefix(len))
            if let iso = e164ToISO[prefix] {
                return iso
            }
        }
        return nil
    }

    static func iso(forICCID iccid: String) -> String? {
        let digits = iccid.filter(\.isNumber)
        guard digits.hasPrefix("89"), digits.count >= 4 else { return nil }
        let cc = String(digits.dropFirst(2))
        // Common US/global issuer quirks in ITU E.118 ICCIDs
        if cc.hasPrefix("01") || cc.hasPrefix("02") { return "US" }
        if cc.hasPrefix("882") || cc.hasPrefix("883") { return nil }
        return iso(forE164Digits: cc)
    }

    static func iso(forPLMN plmn: String) -> String? {
        let digits = plmn.filter(\.isNumber)
        guard digits.count >= 3 else { return nil }
        let mcc = String(digits.prefix(3))
        return mccToISO[mcc]
    }

    static func iso(forPhoneNumber phone: String) -> String? {
        let trimmed = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("+") || trimmed.hasPrefix("00") else { return nil }
        let digits: String
        if trimmed.hasPrefix("+") {
            digits = trimmed.dropFirst().filter(\.isNumber)
        } else {
            digits = trimmed.dropFirst(2).filter(\.isNumber)
        }
        guard !digits.isEmpty else { return nil }
        return iso(forE164Digits: digits)
    }

    static func flag(forICCID iccid: String) -> String {
        guard let iso = iso(forICCID: iccid) else { return "🌐" }
        return flag(forISO: iso)
    }

    static func countryName(forICCID iccid: String) -> String {
        if iccid.filter(\.isNumber).hasPrefix("89882") || iccid.filter(\.isNumber).hasPrefix("89883") {
            return "国际漫游"
        }
        guard let iso = iso(forICCID: iccid) else { return "" }
        return name(forISO: iso)
    }

    static func flag(forPLMN plmn: String, phoneNumber: String = "") -> String {
        if let iso = iso(forPLMN: plmn) ?? iso(forPhoneNumber: phoneNumber) {
            return flag(forISO: iso)
        }
        return "📱"
    }

    static func countryName(forPLMN plmn: String, phoneNumber: String = "") -> String {
        if let iso = iso(forPLMN: plmn) ?? iso(forPhoneNumber: phoneNumber) {
            return name(forISO: iso)
        }
        return ""
    }

    static let supportedCurrencies: [String] = [
        "CNY", "USD", "GBP", "EUR", "PHP", "HKD", "JPY", "THB",
        "SGD", "GEL", "KRW", "MYR", "TWD", "MOP", "AUD", "CAD"
    ]

    static func defaultCurrency(forISO iso: String?) -> String {
        guard let iso = iso?.uppercased() else { return "CNY" }
        switch iso {
        case "GB", "GI": return "GBP"
        case "DE", "FR", "ES", "IT", "NL", "IE", "PT", "AT", "BE", "FI", "GR", "LU", "SI", "SK", "EE", "LV", "LT", "CY", "MT", "HR": return "EUR"
        case "PH": return "PHP"
        case "JP": return "JPY"
        case "HK": return "HKD"
        case "MO": return "MOP"
        case "TW": return "TWD"
        case "TH": return "THB"
        case "SG": return "SGD"
        case "MY": return "MYR"
        case "GE": return "GEL"
        case "KR": return "KRW"
        case "US", "PR": return "USD"
        case "CA": return "CAD"
        case "AU": return "AUD"
        case "CN": return "CNY"
        default: return "USD"
        }
    }

    /// Returns the ITU-T E.164 calling code (digits only, e.g. "63" for "PH", "44" for "GB").
    static func callingCode(forISO iso: String) -> String? {
        let upper = iso.uppercased()
        guard upper.count == 2 else { return nil }
        return isoToE164[upper]
    }

    /// Resolves an ISO 3166-1 alpha-2 code from user input: ISO code ("PH", "UK"),
    /// Chinese name ("菲律宾", "英国", "中国香港"), English name ("Philippines"), or common aliases.
    static func iso(forCountryInput raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let upper = trimmed.uppercased()

        if upper == "UK" { return "GB" }
        if upper.count == 2, isoToE164[upper] != nil {
            return upper
        }
        if let alias = countryAliases[lower] {
            return alias
        }
        if let matched = countryNameIndex[lower] {
            return matched
        }
        // Fallback: allow partial/stripped matches for inputs like "菲律宾 PH" or "中国-香港"
        let cleaned = lower
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
        if let matched = countryNameIndex[cleaned] {
            return matched
        }
        return nil
    }

    /// Whether a matched Chinese country name could still be a prefix of a longer name (e.g. "中国" -> "中国香港").
    static func isPrefixOfLongerCountryName(_ raw: String) -> Bool {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return false }
        return cleaned == "中国" || cleaned == "china"
    }

    /// Applies an E.164 calling code to an existing phone number string, preserving subscriber digits
    /// and separating the country code with two spaces (e.g. "+63  " or "+63  9171234567").
    static func applyCallingCode(_ code: String, toPhoneNumber current: String) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "+" {
            return "+\(code)  "
        }
        if trimmed.hasPrefix("+") {
            let digits = trimmed.dropFirst().filter(\.isNumber)
            // Find existing calling code prefix (longest match 3 -> 2 -> 1)
            for len in stride(from: min(3, digits.count), through: 1, by: -1) {
                let prefix = String(digits.prefix(len))
                if e164ToISO[prefix] != nil {
                    let rest = String(digits.dropFirst(len))
                    return rest.isEmpty ? "+\(code)  " : "+\(code)  \(rest)"
                }
            }
            return digits.isEmpty ? "+\(code)  " : "+\(code)  \(digits)"
        }
        let localDigits = trimmed.filter(\.isNumber)
        return localDigits.isEmpty ? "+\(code)  " : "+\(code)  \(localDigits)"
    }

    /// Formats an international phone number with two spaces after the matched ITU-T E.164 country code (e.g. "+44  7343139262").
    static func formatPhoneWithTwoSpaces(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("+") else { return raw }
        let digits = trimmed.dropFirst().filter(\.isNumber)
        guard !digits.isEmpty else { return "+" }
        // Match longest valid E.164 country code (3 -> 2 -> 1 digits)
        for len in stride(from: min(3, digits.count), through: 1, by: -1) {
            let prefix = String(digits.prefix(len))
            if e164ToISO[prefix] != nil {
                let rest = String(digits.dropFirst(len))
                if rest.isEmpty {
                    // Keep auto-inserted two trailing spaces so users can immediately type subscriber digits.
                    if raw == "+\(prefix)  " {
                        return raw
                    }
                    return "+\(prefix)"
                }
                return "+\(prefix)  \(rest)"
            }
        }
        return "+\(digits)"
    }

    private static let isoToE164: [String: String] = {
        var map: [String: String] = [:]
        // Deterministic ordering so primary calling code wins if duplicates exist
        let sorted = e164ToISO.sorted {
            if $0.key.count != $1.key.count { return $0.key.count < $1.key.count }
            return $0.key < $1.key
        }
        for (code, iso) in sorted {
            if map[iso] == nil {
                map[iso] = code
            }
        }
        // Common shared-code overrides
        map["CA"] = "1"
        map["KZ"] = "7"
        map["SG"] = "65"
        map["HK"] = "852"
        map["MO"] = "853"
        map["TW"] = "886"
        return map
    }()

    private static let countryAliases: [String: String] = [
        "uk": "GB", "england": "GB", "britain": "GB", "great britain": "GB",
        "大不列颠": "GB", "英格兰": "GB",
        "usa": "US", "america": "US", "美利坚": "US", "美": "US",
        "香港": "HK", "hk": "HK", "hongkong": "HK", "中国香港": "HK", "香港特别行政区": "HK",
        "澳门": "MO", "mo": "MO", "macau": "MO", "macao": "MO", "中国澳门": "MO", "澳门特别行政区": "MO",
        "台湾": "TW", "tw": "TW", "taiwan": "TW", "中国台湾": "TW",
        "中国大陆": "CN", "大陆": "CN", "内地": "CN", "中华人民共和国": "CN",
        "菲": "PH", "philippines": "PH", "ph": "PH",
        "德国": "DE", "deutschland": "DE",
        "格鲁吉亚": "GE", "乔治亚": "GE",
        "澳洲": "AU", "澳大利亚": "AU",
        "大马": "MY", "马来西亚": "MY",
        "南韩": "KR", "韩国": "KR", "korea": "KR", "south korea": "KR",
        "阿联酋": "AE", "迪拜": "AE", "uae": "AE",
        "俄罗斯": "RU", "俄国": "RU", "russia": "RU",
        "越南": "VN", "vietnam": "VN",
        "荷兰": "NL", "holland": "NL",
        "新西兰": "NZ", "纽西兰": "NZ",
        "土耳其": "TR", "turkiye": "TR", "türkiye": "TR",
        "泰国": "TH", "暹罗": "TH"
    ]

    private static let countryNameIndex: [String: String] = {
        var index: [String: String] = [:]
        let locales = [
            Locale(identifier: "zh_Hans"),
            Locale(identifier: "zh_Hant"),
            Locale(identifier: "en_US")
        ]
        for (iso, _) in isoToE164 {
            for loc in locales {
                if let localized = loc.localizedString(forRegionCode: iso) {
                    let key = localized.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !key.isEmpty, index[key] == nil {
                        index[key] = iso
                    }
                    let compact = key.replacingOccurrences(of: " ", with: "")
                    if !compact.isEmpty, index[compact] == nil {
                        index[compact] = iso
                    }
                }
            }
        }
        return index
    }()

    // Complete ITU-T E.164 calling codes -> ISO 3166-1 alpha-2
    private static let e164ToISO: [String: String] = [
        // Zone 1
        "1": "US",
        // Zone 2 (Africa)
        "20": "EG", "211": "SS", "212": "MA", "213": "DZ", "216": "TN", "218": "LY",
        "220": "GM", "221": "SN", "222": "MR", "223": "ML", "224": "GN", "225": "CI",
        "226": "BF", "227": "NE", "228": "TG", "229": "BJ", "230": "MU", "231": "LR",
        "232": "SL", "233": "GH", "234": "NG", "235": "TD", "236": "CF", "237": "CM",
        "238": "CV", "239": "ST", "240": "GQ", "241": "GA", "242": "CG", "243": "CD",
        "244": "AO", "245": "GW", "246": "IO", "248": "SC", "249": "SD", "250": "RW",
        "251": "ET", "252": "SO", "253": "DJ", "254": "KE", "255": "TZ", "256": "UG",
        "257": "BI", "258": "MZ", "260": "ZM", "261": "MG", "262": "RE", "263": "ZW",
        "264": "NA", "265": "MW", "266": "LS", "267": "BW", "268": "SZ", "269": "KM",
        "27": "ZA", "290": "SH", "291": "ER", "297": "AW", "298": "FO", "299": "GL",
        // Zone 3 & 4 (Europe)
        "30": "GR", "31": "NL", "32": "BE", "33": "FR", "34": "ES", "350": "GI",
        "351": "PT", "352": "LU", "353": "IE", "354": "IS", "355": "AL", "356": "MT",
        "357": "CY", "358": "FI", "359": "BG", "36": "HU", "370": "LT", "371": "LV",
        "372": "EE", "373": "MD", "374": "AM", "375": "BY", "376": "AD", "377": "MC",
        "378": "SM", "379": "VA", "380": "UA", "381": "RS", "382": "ME", "383": "XK",
        "385": "HR", "386": "SI", "387": "BA", "389": "MK", "39": "IT",
        "40": "RO", "41": "CH", "420": "CZ", "421": "SK", "423": "LI", "43": "AT",
        "44": "GB", "45": "DK", "46": "SE", "47": "NO", "48": "PL", "49": "DE",
        // Zone 5 (Americas)
        "500": "FK", "501": "BZ", "502": "GT", "503": "SV", "504": "HN", "505": "NI",
        "506": "CR", "507": "PA", "508": "PM", "509": "HT", "51": "PE", "52": "MX",
        "53": "CU", "54": "AR", "55": "BR", "56": "CL", "57": "CO", "58": "VE",
        "590": "GP", "591": "BO", "592": "GY", "593": "EC", "594": "GF", "595": "PY",
        "596": "MQ", "597": "SR", "598": "UY", "599": "CW",
        // Zone 6 (SE Asia & Oceania)
        "60": "MY", "61": "AU", "62": "ID", "63": "PH", "64": "NZ", "65": "SG",
        "66": "TH", "670": "TL", "672": "NF", "673": "BN", "674": "NR", "675": "PG",
        "676": "TO", "677": "SB", "678": "VU", "679": "FJ", "680": "PW", "681": "WF",
        "682": "CK", "683": "NU", "685": "WS", "686": "KI", "687": "NC", "688": "TV",
        "689": "PF", "690": "TK", "691": "FM", "692": "MH",
        // Zone 7 (RU/KZ)
        "7": "RU",
        // Zone 8 (East Asia)
        "81": "JP", "82": "KR", "84": "VN", "850": "KP", "852": "HK", "853": "MO",
        "855": "KH", "856": "LA", "86": "CN", "880": "BD", "886": "TW",
        // Zone 9 (West/South/Central Asia)
        "90": "TR", "91": "IN", "92": "PK", "93": "AF", "94": "LK", "95": "MM",
        "960": "MV", "961": "LB", "962": "JO", "963": "SY", "964": "IQ", "965": "KW",
        "966": "SA", "967": "YE", "968": "OM", "970": "PS", "971": "AE", "972": "IL",
        "973": "BH", "974": "QA", "975": "BT", "976": "MN", "977": "NP", "98": "IR",
        "992": "TJ", "993": "TM", "994": "AZ", "995": "GE", "996": "KG", "998": "UZ"
    ]

    // Complete 3GPP MCC -> ISO 3166-1 alpha-2
    private static let mccToISO: [String: String] = [
        // Europe (2xx)
        "202": "GR", "204": "NL", "206": "BE", "208": "FR", "212": "MC", "213": "AD",
        "214": "ES", "216": "HU", "218": "BA", "219": "HR", "220": "RS", "221": "XK",
        "222": "IT", "225": "VA", "226": "RO", "228": "CH", "230": "CZ", "231": "SK",
        "232": "AT", "234": "GB", "235": "GB", "238": "DK", "240": "SE", "242": "NO",
        "244": "FI", "246": "LT", "247": "LV", "248": "EE", "250": "RU", "255": "UA",
        "257": "BY", "259": "MD", "260": "PL", "262": "DE", "266": "GI", "268": "PT",
        "270": "LU", "272": "IE", "274": "IS", "276": "AL", "278": "MT", "280": "CY",
        "282": "GE", "283": "AM", "284": "BG", "286": "TR", "288": "FO", "289": "GE",
        "290": "GL", "292": "SM", "293": "SI", "294": "MK", "295": "LI", "297": "ME",
        // North America & Caribbean (3xx)
        "302": "CA", "308": "PM", "310": "US", "311": "US", "312": "US", "313": "US",
        "314": "US", "315": "US", "316": "US", "330": "PR", "332": "VI", "334": "MX",
        "338": "JM", "340": "GP", "342": "BB", "344": "AG", "346": "KY", "348": "VG",
        "350": "BM", "352": "GD", "354": "MS", "356": "KN", "358": "LC", "360": "VC",
        "362": "CW", "363": "AW", "364": "BS", "365": "AI", "366": "DM", "368": "CU",
        "370": "DO", "372": "HT", "374": "TT", "376": "TC",
        // Asia (4xx)
        "400": "AZ", "401": "KZ", "402": "BT", "404": "IN", "405": "IN", "406": "IN",
        "410": "PK", "412": "AF", "413": "LK", "414": "MM", "415": "LB", "416": "JO",
        "417": "SY", "418": "IQ", "419": "KW", "420": "SA", "421": "YE", "422": "OM",
        "424": "AE", "425": "IL", "426": "BH", "427": "QA", "428": "MN", "429": "NP",
        "430": "AE", "431": "AE", "432": "IR", "434": "UZ", "436": "TJ", "437": "KG",
        "438": "TM", "440": "JP", "441": "JP", "450": "KR", "452": "VN", "454": "HK",
        "455": "MO", "456": "KH", "457": "LA", "460": "CN", "461": "CN", "466": "TW",
        "467": "KP", "470": "BD", "472": "MV",
        // Oceania & SE Asia (5xx)
        "502": "MY", "505": "AU", "510": "ID", "514": "TL", "515": "PH", "520": "TH",
        "525": "SG", "528": "BN", "530": "NZ", "536": "NR", "537": "PG", "539": "TO",
        "540": "SB", "541": "VU", "542": "FJ", "543": "WF", "544": "AS", "545": "KI",
        "546": "NC", "547": "PF", "548": "CK", "549": "WS", "550": "FM", "551": "MH",
        "552": "PW", "553": "TV", "555": "NU",
        // Africa (6xx)
        "602": "EG", "603": "DZ", "604": "MA", "605": "TN", "606": "LY", "607": "GM",
        "608": "SN", "609": "MR", "610": "ML", "611": "GN", "612": "CI", "613": "BF",
        "614": "NE", "615": "TG", "616": "BJ", "617": "MU", "618": "LR", "619": "SL",
        "620": "GH", "621": "NG", "622": "TD", "623": "CF", "624": "CM", "625": "CV",
        "626": "ST", "627": "GQ", "628": "GA", "629": "CG", "630": "CD", "631": "AO",
        "632": "GW", "633": "SC", "634": "SD", "635": "RW", "636": "ET", "637": "SO",
        "638": "DJ", "639": "KE", "640": "TZ", "641": "UG", "642": "BI", "643": "MZ",
        "645": "ZM", "646": "MG", "647": "RE", "648": "ZW", "649": "NA", "650": "MW",
        "651": "LS", "652": "BW", "653": "SZ", "654": "KM", "655": "ZA", "657": "ER",
        "658": "SH", "659": "SS",
        // South & Central America (7xx)
        "702": "BZ", "704": "GT", "706": "SV", "708": "HN", "710": "NI", "712": "CR",
        "714": "PA", "716": "PE", "722": "AR", "724": "BR", "730": "CL", "732": "CO",
        "734": "VE", "736": "BO", "738": "GY", "740": "EC", "742": "GF", "744": "PY",
        "746": "SR", "748": "UY", "750": "FK"
    ]
}

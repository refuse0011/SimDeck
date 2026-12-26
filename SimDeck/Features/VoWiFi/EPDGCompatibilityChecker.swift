import Foundation

enum EPDGCheckVerdict: Equatable {
    case supported
    case sinkholed
    case nxdomain
    case networkError(String)
}

struct EPDGCheckResult: Equatable {
    let plmn: String
    let fqdn: String
    let ipv4: [String]
    let ipv6: [String]
    let systemDNSIPs: [String]
    let systemIsFakeIP: Bool
    let latencyMs: Int
    let dnsStatus: Int?
    let resolverUsed: String
    let verdict: EPDGCheckVerdict

    var allRealIPs: [String] { ipv4 + ipv6 }

    var summaryTitle: String {
        switch verdict {
        case .supported: return "公网已开放 ePDG，具备拉起 Wi-Fi Calling 条件"
        case .sinkholed: return "未在公网开放 ePDG（返回回环地址）"
        case .nxdomain: return "未找到 ePDG 域名 (NXDOMAIN)"
        case .networkError(let msg): return "检测失败：\(msg)"
        }
    }

    var actionSteps: [String] {
        var steps: [String] = []
        switch verdict {
        case .supported:
            steps.append("该运营商已公布真实 ePDG 网关 IP，可在「读卡器」启用该卡后直接打开 Wi-Fi 通话。")
            if systemIsFakeIP {
                steps.append("检测到系统 DNS 返回了代理 Fake-IP（\(systemDNSIPs.joined(separator: ", "))）。建议在代理工具中将 3gppnetwork.org 设为直连，或开启「连接时自动用 DoH 绕过 Fake-IP」。")
            }
            steps.append("若部分运营商限制出口国家（如英国卡），请确保网络出口位于归属国或直连可达。")
            steps.append("若 IKE_AUTH / REGISTER 返回 403，请在「查看 / 修改配置」中填写 15 位 IMEI 后重试。")
        case .sinkholed:
            steps.append("运营商在 GSMA 公共 DNS 中将 ePDG 指向了 127.0.0.1 / ::1，说明公网未部署或未开放 VoWiFi，即使用原生手机通常也无法从公网拉起。")
            steps.append("确认方法：检查运营商官网 / App 或联系客服确认当前套餐是否支持并已开通 Wi-Fi Calling。")
            steps.append("若通过官网或抓包拿到了非默认私有 ePDG 域名，可在「查看 / 修改配置 → ePDG」手动填入后再次尝试。")
            steps.append("在未开放前，该 eSIM 仍可正常在 SimDeck 中下载写入、切卡管理和记录备注（蜂窝漫游下正常收发短信/通话）。")
        case .nxdomain:
            steps.append("请核对 MCC/MNC 是否准确（注意 2 位 MNC 补 0 规则，例如 23487 → mnc087.mcc234）。")
            steps.append("若 PLMN 无误仍返回 NXDOMAIN，说明该运营商未在 3GPP 公共域发布 ePDG，可能未支持 VoWiFi 或使用私有域名。")
            steps.append("若有运营商私有 ePDG 域名，可在「查看 / 修改配置 → ePDG」手动填入。")
        case .networkError:
            steps.append("请确认当前设备已联网，且能够访问 dns.google / cloudflare-dns.com。")
            steps.append("如开启了代理或防火墙，请切换节点或关闭抓包后重试。")
        }
        return steps
    }

    func formattedReport() -> String {
        let country = CountryLookup.countryName(forPLMN: plmn)
        let flag = CountryLookup.flag(forPLMN: plmn)
        var lines = [
            "SimDeck ePDG / VoWiFi 检测报告",
            "PLMN: \(flag) \(plmn)\(country.isEmpty ? "" : " (\(country))")",
            "FQDN: \(fqdn)",
            "结论: \(summaryTitle)",
            "DoH 源: \(resolverUsed) (\(latencyMs) ms)",
            "真实 IPv4: \(ipv4.isEmpty ? "无" : ipv4.joined(separator: ", "))",
            "真实 IPv6: \(ipv6.isEmpty ? "无" : ipv6.joined(separator: ", "))",
            "系统 DNS: \(systemDNSIPs.isEmpty ? "无" : systemDNSIPs.joined(separator: ", "))\(systemIsFakeIP ? " [Fake-IP]" : "")",
            "建议步骤:"
        ]
        for (i, s) in actionSteps.enumerated() {
            lines.append("\(i + 1). \(s)")
        }
        return lines.joined(separator: "\n")
    }
}

struct EPDGCarrierPreset: Identifiable, Hashable {
    var id: String { plmn }
    let plmn: String
    let name: String
}

enum EPDGCompatibilityChecker {
    static let presets: [EPDGCarrierPreset] = [
        .init(plmn: "23487", name: "Lebara UK"),
        .init(plmn: "23415", name: "Vodafone UK / VOXI"),
        .init(plmn: "23410", name: "O2 UK / Giffgaff"),
        .init(plmn: "23420", name: "Three UK"),
        .init(plmn: "23430", name: "EE UK"),
        .init(plmn: "26202", name: "Vodafone DE"),
        .init(plmn: "26201", name: "Telekom DE"),
        .init(plmn: "26203", name: "O2 DE"),
        .init(plmn: "51566", name: "DITO PH"),
        .init(plmn: "51502", name: "Globe PH"),
        .init(plmn: "51503", name: "Smart PH"),
        .init(plmn: "28204", name: "Cellfie GE"),
        .init(plmn: "28201", name: "Silknet / Geocell GE"),
        .init(plmn: "28202", name: "Magti GE"),
        .init(plmn: "45400", name: "CSL HK"),
        .init(plmn: "45403", name: "3 HK"),
        .init(plmn: "45412", name: "CMHK"),
        .init(plmn: "310260", name: "T-Mobile US"),
        .init(plmn: "310410", name: "AT&T US"),
        .init(plmn: "311480", name: "Verizon US"),
        .init(plmn: "44010", name: "Docomo JP"),
        .init(plmn: "44020", name: "SoftBank JP"),
        .init(plmn: "44050", name: "au / KDDI JP")
    ]

    static func deriveFQDN(fromPLMN rawPLMN: String) -> (plmn: String, fqdn: String)? {
        let digits = rawPLMN.filter(\.isNumber)
        guard digits.count == 5 || digits.count == 6 else { return nil }
        let mcc = String(digits.prefix(3))
        let mncRaw = String(digits.dropFirst(3))
        let mnc3 = mncRaw.count == 2 ? "0\(mncRaw)" : mncRaw
        return (digits, "epdg.epc.mnc\(mnc3).mcc\(mcc).pub.3gppnetwork.org")
    }

    static func check(plmn rawPLMN: String, customHost: String? = nil) async -> EPDGCheckResult {
        let cleanCustom = customHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let derived = deriveFQDN(fromPLMN: rawPLMN)
        let plmn = derived?.plmn ?? rawPLMN.filter(\.isNumber)
        let fqdn = !cleanCustom.isEmpty ? cleanCustom : (derived?.fqdn ?? "")
        guard !fqdn.isEmpty else {
            return EPDGCheckResult(
                plmn: plmn,
                fqdn: "",
                ipv4: [],
                ipv6: [],
                systemDNSIPs: [],
                systemIsFakeIP: false,
                latencyMs: 0,
                dnsStatus: nil,
                resolverUsed: "—",
                verdict: .networkError("请输入 5–6 位 PLMN 或有效 ePDG 域名")
            )
        }

        let start = Date()
        // Check system DNS concurrently for Fake-IP comparison
        let sysTask = Task.detached(priority: .utility) { () -> [String] in
            (try? await EPDGResolver.resolve(host: fqdn).allAddresses) ?? []
        }

        let aResult = await queryDoH(host: fqdn, type: "A")
        let aaaaResult = await queryDoH(host: fqdn, type: "AAAA")
        let systemIPs = await sysTask.value
        let latencyMs = max(1, Int(Date().timeIntervalSince(start) * 1000))
        let sysFake = systemIPs.contains { EPDGResolver.isFakeIP($0) }

        if aResult.error != nil && aaaaResult.error != nil {
            return EPDGCheckResult(
                plmn: plmn,
                fqdn: fqdn,
                ipv4: [],
                ipv6: [],
                systemDNSIPs: systemIPs,
                systemIsFakeIP: sysFake,
                latencyMs: latencyMs,
                dnsStatus: nil,
                resolverUsed: aResult.resolver,
                verdict: .networkError(aResult.error ?? "DoH 查询失败")
            )
        }

        let allV4 = aResult.ips
        let allV6 = aaaaResult.ips
        let status = aResult.status ?? aaaaResult.status
        let realV4 = allV4.filter { !isLoopbackOrInvalid($0) }
        let realV6 = allV6.filter { !isLoopbackOrInvalid($0) }
        let hasLoopback = (allV4 + allV6).contains { isLoopbackOrInvalid($0) }

        let verdict: EPDGCheckVerdict
        if !realV4.isEmpty || !realV6.isEmpty {
            verdict = .supported
        } else if hasLoopback {
            verdict = .sinkholed
        } else if status == 3 {
            verdict = .nxdomain
        } else {
            verdict = .nxdomain
        }

        return EPDGCheckResult(
            plmn: plmn,
            fqdn: fqdn,
            ipv4: allV4,
            ipv6: allV6,
            systemDNSIPs: systemIPs,
            systemIsFakeIP: sysFake,
            latencyMs: latencyMs,
            dnsStatus: status,
            resolverUsed: aResult.resolver,
            verdict: verdict
        )
    }

    private static func isLoopbackOrInvalid(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "0.0.0.0" || ip == "::1" || ip == "::" || ip.hasPrefix("127.")
    }

    private static func queryDoH(host: String, type: String) async -> (ips: [String], status: Int?, resolver: String, error: String?) {
        let endpoints: [(name: String, url: String)] = [
            ("dns.google", "https://dns.google/resolve?name=\(host)&type=\(type)"),
            ("cloudflare-dns", "https://cloudflare-dns.com/dns-query?name=\(host)&type=\(type)")
        ]
        var lastErr: String?
        let expectedType = (type == "AAAA") ? 28 : 1

        for ep in endpoints {
            guard let url = URL(string: ep.url) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    lastErr = "响应解析失败"
                    continue
                }
                let status = json["Status"] as? Int
                var ips: [String] = []
                if let answers = json["Answer"] as? [[String: Any]] {
                    for ans in answers {
                        if let t = ans["type"] as? Int, t == expectedType,
                           let d = ans["data"] as? String {
                            ips.append(d)
                        }
                    }
                }
                return (ips, status, ep.name, nil)
            } catch {
                lastErr = error.localizedDescription
            }
        }
        return ([], nil, "dns.google", lastErr ?? "网络异常")
    }
}

import Foundation

@MainActor
final class VoWiFiManager: ObservableObject {
    @Published var isEnabled = false
    @Published private(set) var isRunning = false
    @Published private(set) var completedStageIndex: Int = -1
    @Published private(set) var activeStage: VoWiFiStage?
    @Published private(set) var failedStage: VoWiFiStage?
    @Published var customEPDGOverride = ""
    @Published private(set) var resolvedResult: EPDGResolveResult?
    @Published private(set) var espTunnel: UserspaceESPTunnel?
    @Published private(set) var statusSummary: String = "未启动"
    @Published private(set) var logs: [String] = []

    private var activeSession: IKEv2Session?

    func effectiveEPDGHost(for identity: USIMIdentity?) -> String {
        let override = customEPDGOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty { return override }
        return identity?.defaultEPDGHost ?? ""
    }

    func startHandshake(
        identity: USIMIdentity?,
        usimAuth: @escaping (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult
    ) async {
        guard !isRunning else { return }
        guard let identity else {
            isEnabled = false
            failedStage = .resolve
            statusSummary = "请先在「读卡器」读取包含有效 USIM 的 eSIM 卡"
            return
        }

        isRunning = true
        isEnabled = true
        completedStageIndex = -1
        failedStage = nil
        resolvedResult = nil
        espTunnel = nil
        logs = []

        func log(_ msg: String) {
            let line = "[\(Self.timestamp())] \(msg)"
            Task { @MainActor in
                self.logs.append(line)
            }
        }

        defer { isRunning = false }

        // Stage 1: Resolve ePDG FQDN
        activeStage = .resolve
        let targetHost = effectiveEPDGHost(for: identity)
        statusSummary = "正在解析 ePDG: \(targetHost)…"
        log("IMSI: \(maskIMSI(identity.imsi))  PLMN: \(identity.plmn)")
        log("NAI: \(identity.eapAKANAI)")
        log("1/4 DNS 解析 \(targetHost)…")

        let resolved: EPDGResolveResult
        do {
            resolved = try await EPDGResolver.resolve(host: targetHost)
            resolvedResult = resolved
            completedStageIndex = VoWiFiStage.resolve.rawValue
            log("✅ DNS 成功 (\(resolved.latencyMs) ms): \(resolved.allAddresses.joined(separator: ", "))")
        } catch {
            failedStage = .resolve
            activeStage = nil
            isEnabled = false
            statusSummary = error.localizedDescription
            log("❌ \(error.localizedDescription)")
            return
        }

        guard let primaryIP = resolved.primaryAddress else {
            failedStage = .ike
            activeStage = nil
            isEnabled = false
            statusSummary = "ePDG DNS 未返回可用 IP 地址"
            return
        }

        if primaryIP.hasPrefix("198.18.") || primaryIP.hasPrefix("198.19.") {
            log("⚠️ 检测到 Fake-IP (\(primaryIP))，当前系统可能开启了代理/VPN，建议将 *.pub.3gppnetwork.org 设为直连或关闭 Fake-IP 后重试如遇异常。")
        }

        // Stages 2-4: Real IKEv2 (ECP-256) + USIM EAP-AKA (00 88 00 81) + ESP Tunnel
        activeStage = .ike
        statusSummary = "正在建立 IKEv2 + EAP-AKA 鉴权隧道…"

        let portsToTry: [UInt16] = [4500, 500]
        var lastError: Error?

        for port in portsToTry {
            let session = IKEv2Session(
                serverIP: primaryIP,
                port: port,
                identity: identity,
                usimAuth: { rand, autn in
                    await MainActor.run {
                        self.completedStageIndex = max(self.completedStageIndex, VoWiFiStage.ike.rawValue)
                        self.activeStage = .auth
                        self.statusSummary = "正在通过 USB 读卡器执行 USIM EAP-AKA 鉴权…"
                    }
                    return try await usimAuth(rand, autn)
                },
                log: log
            )
            self.activeSession = session

            do {
                let tunnel = try await session.establishTunnel()
                self.espTunnel = tunnel
                self.completedStageIndex = VoWiFiStage.tunnel.rawValue
                self.activeStage = nil
                self.statusSummary = "ESP 隧道已建立！内网 IP: \(tunnel.innerIPv4.isEmpty ? "已分配" : tunnel.innerIPv4)"
                log("下一步：在 ESP 隧道内向 P-CSCF (\(tunnel.pcscfAddresses.joined(separator: ", "))) 发起 SIP REGISTER / SMS。")
                return
            } catch {
                session.close()
                lastError = error
                let desc = error.localizedDescription
                log("⚠️ UDP/\(port) 失败：\(desc)")

                // If ePDG explicitly answered with a protocol/auth/DH error, don't waste time retrying port 500
                if desc.contains("ePDG 拒绝") || desc.contains("DH Group") || desc.contains("EAP-AKA") || desc.contains("AUTHENTICATION_FAILED") {
                    break
                }
            }
        }

        activeSession = nil
        activeStage = nil
        isEnabled = false
        failedStage = (completedStageIndex >= VoWiFiStage.ike.rawValue) ? .auth : .ike
        let finalMsg = lastError?.localizedDescription ?? "IKEv2/EAP-AKA 隧道建立失败"
        statusSummary = finalMsg
        log("❌ 最终失败：\(finalMsg)")
    }

    func stop() {
        activeSession?.close()
        activeSession = nil
        espTunnel = nil
        isEnabled = false
        isRunning = false
        activeStage = nil
        failedStage = nil
        statusSummary = "已停止"
        logs.append("[\(Self.timestamp())] 已断开 VoWiFi 会话")
    }

    func formattedLogs() -> String {
        logs.joined(separator: "\n")
    }

    func clearLogs() {
        logs = []
    }

    private func maskIMSI(_ imsi: String) -> String {
        guard imsi.count >= 6 else { return imsi }
        return "\(imsi.prefix(5))••••\(imsi.suffix(3))"
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

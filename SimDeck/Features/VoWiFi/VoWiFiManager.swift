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
    @Published private(set) var ikeResult: IKEv2InitProbeResult?
    @Published private(set) var statusSummary: String = "未启动"
    @Published private(set) var logs: [String] = []

    func reset() {
        isEnabled = false
        isRunning = false
        completedStageIndex = -1
        activeStage = nil
        failedStage = nil
        resolvedResult = nil
        ikeResult = nil
        statusSummary = "未启动"
        logs = []
    }

    func effectiveEPDGHost(for identity: USIMIdentity?) -> String {
        let override = customEPDGOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty { return override }
        return identity?.defaultEPDGHost ?? ""
    }

    func startHandshake(identity: USIMIdentity?) async {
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
        ikeResult = nil
        logs = []

        func log(_ msg: String) {
            let ts = Self.timestamp()
            logs.append("[\(ts)] \(msg)")
        }

        defer { isRunning = false }

        // Stage 1: Resolve ePDG FQDN
        activeStage = .resolve
        let targetHost = effectiveEPDGHost(for: identity)
        statusSummary = "正在解析 ePDG: \(targetHost)…"
        log("IMSI: \(maskIMSI(identity.imsi))  PLMN: \(identity.plmn)")
        log("NAI: \(identity.eapAKANAI)")
        log("1/6 DNS 解析 \(targetHost)…")

        let resolved: EPDGResolveResult
        do {
            resolved = try await EPDGResolver.resolve(host: targetHost)
            resolvedResult = resolved
            completedStageIndex = VoWiFiStage.resolve.rawValue
            log("✅ 解析成功 (\(resolved.latencyMs) ms): \(resolved.allAddresses.joined(separator: ", "))")
        } catch {
            failedStage = .resolve
            activeStage = nil
            isEnabled = false
            statusSummary = error.localizedDescription
            log("❌ \(error.localizedDescription)")
            return
        }

        // Stage 2: IKEv2 SA_INIT reachability probe (try UDP/4500 NAT-T first, then UDP/500)
        guard let primaryIP = resolved.primaryAddress else {
            failedStage = .ike
            activeStage = nil
            isEnabled = false
            statusSummary = "ePDG DNS 未返回可用 IP 地址"
            return
        }

        activeStage = .ike
        statusSummary = "正在探测 ePDG IKEv2 (\(primaryIP))…"
        log("2/6 发送 RFC 7296 IKE_SA_INIT 探测至 \(primaryIP):4500 (NAT-T)…")

        do {
            let probe = try await IKEv2Probe.sendSAInitProbe(to: primaryIP, port: 4500, timeoutSeconds: 4.5)
            ikeResult = probe
            completedStageIndex = VoWiFiStage.ike.rawValue
            log("✅ UDP/4500 收到响应 (\(probe.latencyMs) ms): SPIr=\(probe.responderSPI) exch=\(probe.exchangeType) next=\(probe.nextPayload) len=\(probe.responseBytes)B")
            if let notify = probe.notifySummary {
                log("   Notify: \(notify)")
            }
            log("   Raw: \(probe.rawPreviewHex)")
        } catch {
            log("ℹ️ UDP/4500 未响应（\(error.localizedDescription)），回退探测 UDP/500…")
            do {
                let probe = try await IKEv2Probe.sendSAInitProbe(to: primaryIP, port: 500, timeoutSeconds: 4.5)
                ikeResult = probe
                completedStageIndex = VoWiFiStage.ike.rawValue
                log("✅ UDP/500 收到响应 (\(probe.latencyMs) ms): SPIr=\(probe.responderSPI) exch=\(probe.exchangeType) next=\(probe.nextPayload) len=\(probe.responseBytes)B")
                if let notify = probe.notifySummary {
                    log("   Notify: \(notify)")
                }
                log("   Raw: \(probe.rawPreviewHex)")
            } catch {
                failedStage = .ike
                activeStage = nil
                isEnabled = false
                statusSummary = "ePDG IKEv2 探测无响应（请检查当前网络/VPN 是否阻断 UDP 500/4500）"
                log("❌ UDP/500 失败：\(error.localizedDescription)")
                return
            }
        }

        // Stages 3..6 are upcoming milestones
        activeStage = nil
        statusSummary = "阶段 1 完成：ePDG 解析与 IKEv2 链路已通（下一步接入 EAP-AKA 双向密钥派生与 ESP 隧道）"
        log("下一步：在当前 IKEv2 通道上接入 DH 密钥派生 + USIM EAP-AKA (00 88 00 81) + 用户态 ESP 隧道 + SIP REGISTER。")
    }

    func stop() {
        isEnabled = false
        isRunning = false
        activeStage = nil
        failedStage = nil
        statusSummary = "已停止"
        logs.append("[\(Self.timestamp())] 已停止 VoWiFi 会话")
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

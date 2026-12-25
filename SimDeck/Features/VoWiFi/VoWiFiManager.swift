import Foundation

@MainActor
final class VoWiFiManager: ObservableObject {
    @Published var isEnabled = false
    @Published private(set) var isRunning = false
    @Published private(set) var completedStageIndex: Int = -1
    @Published private(set) var activeStage: VoWiFiStage?
    @Published private(set) var failedStage: VoWiFiStage?
    @Published var customEPDGOverride = ""
    @Published var customIMSDomain = ""
    @Published var customAPN = "ims"
    @Published var customIMEI = ""
    @Published var keepaliveSeconds = 20
    @Published private(set) var negotiatedIKESummary = "自动协商 (AES-128/256 + SHA1/256 + MODP/ECP)"
    @Published private(set) var negotiatedESPSummary = "自动协商 (AES-128/256 + SHA1/256)"
    @Published private(set) var resolvedResult: EPDGResolveResult?
    @Published private(set) var espTunnel: UserspaceESPTunnel?
    @Published private(set) var imsRegistration: IMSRegistrationResult?
    @Published private(set) var statusSummary: String = "未启动"
    @Published private(set) var logs: [String] = []

    private var activeSession: IKEv2Session?
    private var handshakeTask: Task<Void, Never>?

    func toggle(
        enabled: Bool,
        identity: USIMIdentity?,
        usimAuth: @escaping (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult
    ) {
        if enabled {
            handshakeTask?.cancel()
            handshakeTask = Task {
                await startHandshake(identity: identity, usimAuth: usimAuth)
            }
        } else {
            stop()
        }
    }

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
        imsRegistration = nil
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
                customIMEI: customIMEI,
                apn: customAPN,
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
                self.activeStage = .ims
                self.statusSummary = "ESP 隧道已通 (\(tunnel.innerIPv4))，正在发起 IMS SIP REGISTER…"

                // Stage 5: IMS SIP REGISTER over userspace ESP tunnel
                let ims = IMSClient(
                    session: session,
                    tunnel: tunnel,
                    identity: identity,
                    homeDomainOverride: customIMSDomain,
                    usimAuth: usimAuth,
                    log: log
                )
                do {
                    let reg = try await ims.register()
                    self.imsRegistration = reg
                    self.completedStageIndex = VoWiFiStage.ready.rawValue
                    self.activeStage = nil
                    let uriPart = reg.associatedURI.map { " · \($0)" } ?? ""
                    self.statusSummary = "✅ IMS 已注册就绪！\(tunnel.innerIPv4)\(uriPart)"
                    log("🎉 VoWiFi 已就绪！IMS 注册成功 (\(reg.pcscfIP))\(uriPart)")
                } catch {
                    self.failedStage = .ims
                    self.activeStage = nil
                    self.statusSummary = "ESP 隧道已通，但 IMS 注册失败：\(error.localizedDescription)"
                    log("❌ IMS 注册失败：\(error.localizedDescription)")
                }
                return
            } catch {
                session.close()
                if Task.isCancelled || !self.isEnabled {
                    return
                }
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
        handshakeTask?.cancel()
        handshakeTask = nil
        activeSession?.close()
        activeSession = nil
        espTunnel = nil
        imsRegistration = nil
        isEnabled = false
        isRunning = false
        activeStage = nil
        failedStage = nil
        statusSummary = "已停止"
        logs.append("[\(Self.timestamp())] 已手动断开 VoWiFi 会话")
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

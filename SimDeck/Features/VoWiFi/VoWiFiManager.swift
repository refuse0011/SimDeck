import Foundation
import AVFoundation
import AudioToolbox
import UserNotifications

@MainActor
final class VoWiFiManager: ObservableObject {
    @Published var isEnabled = false
    @Published private(set) var isRunning = false
    @Published private(set) var completedStageIndex: Int = -1
    @Published private(set) var activeStage: VoWiFiStage?
    @Published private(set) var failedStage: VoWiFiStage?
    @Published var customEPDGOverride = ""
    @Published var customIMSDomain = ""
    @Published var customPCSCFOverride = ""
    @Published var customAPN = "ims"
    @Published var customIMEI = "" {
        didSet {
            UserDefaults.standard.set(customIMEI, forKey: Self.customIMEIKey)
        }
    }
    @Published var customSMSC = ""
    @Published var keepaliveSeconds = 20
    @Published var useDoHBypassFakeIP = false
    @Published var enableBackgroundKeepAlive = true
    @Published private(set) var cachedRealEPDGIP: String = ""
    @Published private(set) var isRefreshingEPDG = false
    @Published private(set) var negotiatedIKESummary = "自动协商 (AES-128/256 + SHA1/256 + MODP/ECP)"
    @Published private(set) var negotiatedESPSummary = "自动协商 (AES-128/256 + SHA1/256)"
    @Published private(set) var resolvedResult: EPDGResolveResult?
    @Published private(set) var espTunnel: UserspaceESPTunnel?
    @Published private(set) var imsRegistration: IMSRegistrationResult?
    @Published private(set) var statusSummary: String = "未启动"
    @Published private(set) var logs: [String] = []

    let smsStore = SMSStore()
    @Published private(set) var currentPhoneNumber: String = ""
    @Published private(set) var needsReconnectAfterSwitch: Bool = false
    @Published private(set) var callState: VoWiFiCallState = .idle
    @Published private(set) var isCallMuted: Bool = false
    @Published private(set) var isCallSpeaker: Bool = false
    @Published private(set) var callHistory: [VoWiFiCallRecord] = []

    private var activeSession: IKEv2Session?
    private var activeIMSClient: IMSClient?
    private var keepaliveTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var currentPLMN: String = ""
    private var currentIMSI: String = ""
    private var pendingCallNumber: String = ""
    private var pendingCallDirection: VoWiFiCallRecord.Direction = .outgoing
    private var pendingCallStartDate: Date?
    private var callEndedResetTask: Task<Void, Never>?
    private var incomingRingTask: Task<Void, Never>?
    private let callHistoryKey = "simdeck.call_history.v1"
    private static let customIMEIKey = "simdeck.custom_imei.v1"

    init() {
        customIMEI = UserDefaults.standard.string(forKey: Self.customIMEIKey) ?? ""
        loadCallHistory()
    }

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

    func refreshRealEPDGIP(for identity: USIMIdentity?) async {
        guard let identity, !isRefreshingEPDG else { return }
        isRefreshingEPDG = true
        defer { isRefreshingEPDG = false }
        let host = identity.defaultEPDGHost
        if let ips = try? await EPDGResolver.resolveRealViaDoH(host: host), let first = ips.first {
            cachedRealEPDGIP = first
            UserDefaults.standard.set(first, forKey: "simdeck.real_epdg.\(identity.plmn)")
            logs.append("[\(Self.timestamp())] ✅ DoH 获取真实 ePDG IP (\(identity.plmn)): \(ips.joined(separator: ", "))")
        } else {
            logs.append("[\(Self.timestamp())] ⚠️ DoH 未能获取 \(host) 的真实 IP")
        }
    }

    func loadCachedRealEPDGIP(for identity: USIMIdentity?) {
        guard let identity else { cachedRealEPDGIP = ""; return }
        cachedRealEPDGIP = UserDefaults.standard.string(forKey: "simdeck.real_epdg.\(identity.plmn)") ?? ""
    }

    func effectiveEPDGHost(for identity: USIMIdentity?) -> String {
        let override = customEPDGOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty { return override }
        return identity?.defaultEPDGHost ?? ""
    }

    func handleIdentityChanged(_ newIdentity: USIMIdentity?) {
        loadCachedRealEPDGIP(for: newIdentity)
        guard let newIdentity else {
            if isEnabled || isRunning {
                stop()
            }
            needsReconnectAfterSwitch = false
            return
        }
        let switched = !currentIMSI.isEmpty && currentIMSI != newIdentity.imsi
        if switched && (isEnabled || isRunning) {
            stop()
            needsReconnectAfterSwitch = true
            statusSummary = "已切卡至 PLMN \(newIdentity.plmn)，点击可重新连接 VoWiFi"
            logs.append("[\(Self.timestamp())] ℹ️ 检测到切卡（PLMN \(newIdentity.plmn)），已断开旧卡隧道")
        }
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
        needsReconnectAfterSwitch = false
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
        if !identity.smsc.isEmpty {
            log("卡内 SMSC (EF_SMSP): \(identity.smsc)")
        } else {
            log("卡内 SMSC (EF_SMSP): 未读到，将使用预设/手动配置")
        }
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

        guard var primaryIP = resolved.primaryAddress else {
            failedStage = .ike
            activeStage = nil
            isEnabled = false
            statusSummary = "ePDG DNS 未返回可用 IP 地址"
            return
        }

        if EPDGResolver.isFakeIP(primaryIP) && useDoHBypassFakeIP && customEPDGOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            log("ℹ️ 检测到 Fake-IP (\(primaryIP))，自动通过 DoH 查询真实 ePDG IP…")
            if let realIPs = try? await EPDGResolver.resolveRealViaDoH(host: targetHost), let firstReal = realIPs.first {
                cachedRealEPDGIP = firstReal
                UserDefaults.standard.set(firstReal, forKey: "simdeck.real_epdg.\(identity.plmn)")
                log("✅ DoH 真实 ePDG IP: \(realIPs.joined(separator: ", "))")
                primaryIP = firstReal
            } else if let cached = UserDefaults.standard.string(forKey: "simdeck.real_epdg.\(identity.plmn)"), !cached.isEmpty {
                cachedRealEPDGIP = cached
                log("ℹ️ DoH 无响应，使用缓存的真实 ePDG IP: \(cached)")
                primaryIP = cached
            } else {
                log("⚠️ DoH 未获取到真实 IP，继续尝试 \(primaryIP)")
            }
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

                // Resolve P-CSCF: manual override -> CP-assigned -> internal DNS lookup over ESP
                var effectivePCSCF = tunnel.pcscfAddresses
                let manualPCSCF = customPCSCFOverride.trimmingCharacters(in: .whitespacesAndNewlines)
                if !manualPCSCF.isEmpty {
                    effectivePCSCF = [manualPCSCF]
                    log("   使用手动配置的 P-CSCF: \(manualPCSCF)")
                } else if effectivePCSCF.isEmpty && tunnel.pcscfIPv6Addresses.isEmpty && !tunnel.dnsAddresses.isEmpty {
                    let domain = customIMSDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? identity.defaultIMSDomain
                        : customIMSDomain.trimmingCharacters(in: .whitespacesAndNewlines)
                    log("   CP 未下发 IPv4 P-CSCF，尝试通过隧道内 DNS (\(tunnel.dnsAddresses.joined(separator: ", "))) 查询…")
                    let candidates = ["pcscf.\(domain)", "sip.\(domain)", domain]
                    for dnsIP in tunnel.dnsAddresses where effectivePCSCF.isEmpty {
                        for host in candidates where effectivePCSCF.isEmpty {
                            if let ips = try? await Self.queryInternalDNS(session: session, tunnel: tunnel, dnsIP: dnsIP, host: host), !ips.isEmpty {
                                effectivePCSCF = ips
                                log("   ✅ 内网 DNS 解析 \(host) → \(ips.joined(separator: ", "))")
                            }
                        }
                    }
                }

                let resolvedTunnel = UserspaceESPTunnel(
                    initiatorSPI: tunnel.initiatorSPI,
                    responderSPI: tunnel.responderSPI,
                    encKeyOut: tunnel.encKeyOut,
                    intKeyOut: tunnel.intKeyOut,
                    encKeyIn: tunnel.encKeyIn,
                    intKeyIn: tunnel.intKeyIn,
                    integAlg: tunnel.integAlg,
                    innerIPv4: tunnel.innerIPv4,
                    innerIPv6: tunnel.innerIPv6,
                    pcscfAddresses: effectivePCSCF,
                    pcscfIPv6Addresses: tunnel.pcscfIPv6Addresses,
                    dnsAddresses: tunnel.dnsAddresses
                )
                self.espTunnel = resolvedTunnel
                let innerDisplay = resolvedTunnel.innerIPv4.isEmpty ? resolvedTunnel.innerIPv6 : resolvedTunnel.innerIPv4
                self.statusSummary = "ESP 隧道已通 (\(innerDisplay))，正在发起 IMS SIP REGISTER…"

                // Stage 5: IMS SIP REGISTER over userspace ESP tunnel
                let ims = IMSClient(
                    session: session,
                    tunnel: resolvedTunnel,
                    identity: identity,
                    homeDomainOverride: customIMSDomain,
                    customIMEI: customIMEI,
                    customSMSC: customSMSC,
                    usimAuth: usimAuth,
                    log: log
                )
                do {
                    guard !Task.isCancelled && self.isEnabled else { return }
                    let reg = try await ims.register()
                    guard !Task.isCancelled && self.isEnabled else {
                        ims.stopIncomingListener()
                        return
                    }
                    self.imsRegistration = reg
                    self.activeIMSClient = ims
                    self.currentPLMN = identity.plmn
                    self.currentIMSI = identity.imsi
                    self.currentPhoneNumber = Self.extractPhoneNumber(from: reg.associatedURI)
                    self.completedStageIndex = VoWiFiStage.ready.rawValue
                    self.activeStage = nil
                    let uriPart = reg.associatedURI.map { " · \($0)" } ?? ""
                    self.statusSummary = "✅ IMS 已注册就绪！\(innerDisplay)\(uriPart)"
                    log("🎉 VoWiFi 已就绪！IMS 注册成功 (\(reg.pcscfIP))\(uriPart)")

                    // Start SMS over IP + Voice Call listener & best-effort SUBSCRIBE reg
                    ims.setCallStateHandler { [weak self] newState in
                        Task { @MainActor [weak self] in
                            self?.handleCallStateUpdate(newState)
                        }
                    }
                    ims.startIncomingListener { [weak self] sender, text in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.smsStore.append(SMSMessage(
                                peer: sender,
                                body: text,
                                direction: .incoming,
                                status: "已收到",
                                plmn: self.currentPLMN,
                                recipient: self.currentPhoneNumber
                            ))
                        }
                    }
                    Task {
                        await ims.sendSubscribeReg()
                    }

                    // Start RFC 3948 NAT-T keepalive loop (default 20s) + optional background keepalive
                    if self.enableBackgroundKeepAlive {
                        BackgroundKeepAlive.shared.start()
                        log("   已启用后台保活（静音音频，不打断其他 App 播放）")
                    }
                    session.setConnectionClosedHandler { [weak self] errMsg in
                        Task { @MainActor [weak self] in
                            guard let self, self.isEnabled else { return }
                            self.handleUnexpectedDisconnect(reason: errMsg)
                        }
                    }
                    self.keepaliveTask?.cancel()
                    let interval = max(10, self.keepaliveSeconds)
                    log("   已启动 \(interval)s NAT-T 保活与短信监听")
                    self.keepaliveTask = Task { [weak self] in
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                            guard !Task.isCancelled else { break }
                            await MainActor.run {
                                self?.activeSession?.sendNATKeepalive()
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled || !self.isEnabled { return }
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

    func sendSMS(to recipient: String, text: String) async {
        let cleanPeer = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPeer.isEmpty, !cleanText.isEmpty else { return }

        let msg = SMSMessage(
            peer: cleanPeer,
            body: cleanText,
            direction: .outgoing,
            status: "发送中…",
            plmn: currentPLMN,
            recipient: currentPhoneNumber
        )
        smsStore.append(msg)

        guard let ims = activeIMSClient else {
            smsStore.updateStatus(id: msg.id, status: "失败：VoWiFi 未连接")
            return
        }
        do {
            try await ims.sendSMS(to: cleanPeer, text: cleanText)
            smsStore.updateStatus(id: msg.id, status: "已提交")
        } catch {
            smsStore.updateStatus(id: msg.id, status: "失败：\(error.localizedDescription)")
        }
    }

    // MARK: - VoWiFi Voice Calling (SIP INVITE + RTP)

    func makeCall(to number: String) async {
        let clean = number.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
        guard !clean.isEmpty else { return }
        guard let ims = activeIMSClient, isEnabled else {
            callState = .ended("请先开启 Wi-Fi 通话")
            scheduleCallIdleReset()
            return
        }

        _ = await ensureMicrophonePermission()
        callEndedResetTask?.cancel()
        pendingCallNumber = clean
        pendingCallDirection = .outgoing
        pendingCallStartDate = nil
        isCallMuted = false
        isCallSpeaker = false
        do {
            try await ims.makeCall(to: clean)
        } catch {
            callState = .ended("呼叫失败：\(error.localizedDescription)")
            scheduleCallIdleReset()
        }
    }

    func answerCall() async {
        guard let ims = activeIMSClient else { return }
        _ = await ensureMicrophonePermission()
        do {
            try await ims.answerIncomingCall()
        } catch {
            callState = .ended("接听失败：\(error.localizedDescription)")
            scheduleCallIdleReset()
        }
    }

    func hangupCall() async {
        guard let ims = activeIMSClient else {
            callState = .idle
            return
        }
        await ims.hangupCall()
    }

    func toggleMute() {
        isCallMuted.toggle()
        activeIMSClient?.setCallMuted(isCallMuted)
    }

    func toggleSpeaker() {
        isCallSpeaker.toggle()
        activeIMSClient?.setCallSpeaker(isCallSpeaker)
    }

    func sendDTMF(_ digit: Character) {
        activeIMSClient?.sendDTMF(digit)
    }

    func clearCallHistory() {
        callHistory = []
        UserDefaults.standard.removeObject(forKey: callHistoryKey)
    }

    private func handleCallStateUpdate(_ newState: VoWiFiCallState) {
        callEndedResetTask?.cancel()
        switch newState {
        case .incoming(let number):
            pendingCallNumber = number
            pendingCallDirection = .incoming
            pendingCallStartDate = nil
            isCallMuted = false
            isCallSpeaker = false
            startIncomingRingAndNotification(caller: number)
        case .connected(_, let start):
            stopIncomingRing()
            pendingCallStartDate = start
        case .ended:
            stopIncomingRing()
            if !pendingCallNumber.isEmpty {
                let dur = pendingCallStartDate.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
                let dir: VoWiFiCallRecord.Direction = (pendingCallDirection == .incoming && dur == 0) ? .missed : pendingCallDirection
                appendCallRecord(VoWiFiCallRecord(
                    number: pendingCallNumber,
                    direction: dir,
                    durationSeconds: dur,
                    localLine: currentPhoneNumber
                ))
            }
            pendingCallNumber = ""
            pendingCallStartDate = nil
            isCallMuted = false
            isCallSpeaker = false
            if isEnabled && enableBackgroundKeepAlive {
                BackgroundKeepAlive.shared.start()
            }
            scheduleCallIdleReset()
        default:
            break
        }
        callState = newState
    }

    private func startIncomingRingAndNotification(caller: String) {
        stopIncomingRing()
        let lineBadge = ProfileMetadataStore.shared.lineBadge(
            forPhoneNumber: currentPhoneNumber,
            plmn: currentPLMN,
            fallbackDisplay: currentPhoneNumber
        )
        // Fire immediate local notification (works when app is in background with keepalive active)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let deliver = {
                let content = UNMutableNotificationContent()
                content.title = "VoWiFi 来电"
                content.body = lineBadge.isEmpty ? "\(caller) 正在呼叫…" : "\(caller) → \(lineBadge)"
                content.sound = .default
                if #available(iOS 15.0, *) {
                    content.interruptionLevel = .timeSensitive
                }
                let req = UNNotificationRequest(identifier: "simdeck.incoming_call", content: content, trigger: nil)
                center.add(req, withCompletionHandler: nil)
            }
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                deliver()
            } else if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    if granted { deliver() }
                }
            }
        }
        // Subtle repeating ring/vibrate loop while incoming call is unanswered
        incomingRingTask = Task { @MainActor in
            while !Task.isCancelled {
                AudioServicesPlaySystemSound(1005)
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                try? await Task.sleep(nanoseconds: 2_200_000_000)
            }
        }
    }

    private func stopIncomingRing() {
        incomingRingTask?.cancel()
        incomingRingTask = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["simdeck.incoming_call"])
    }

    private func scheduleCallIdleReset() {
        callEndedResetTask?.cancel()
        callEndedResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if case .ended = self?.callState {
                    self?.callState = .idle
                }
            }
        }
    }

    private func appendCallRecord(_ record: VoWiFiCallRecord) {
        callHistory.insert(record, at: 0)
        if callHistory.count > 100 {
            callHistory = Array(callHistory.prefix(100))
        }
        if let data = try? JSONEncoder().encode(callHistory) {
            UserDefaults.standard.set(data, forKey: callHistoryKey)
        }
    }

    private func loadCallHistory() {
        guard let data = UserDefaults.standard.data(forKey: callHistoryKey),
              let decoded = try? JSONDecoder().decode([VoWiFiCallRecord].self, from: data) else {
            return
        }
        callHistory = decoded
    }

    private func ensureMicrophonePermission() async -> Bool {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                return true
            case .denied:
                return false
            case .undetermined:
                return await withCheckedContinuation { cont in
                    AVAudioApplication.requestRecordPermission { granted in
                        cont.resume(returning: granted)
                    }
                }
            @unknown default:
                return false
            }
        }
        return true
    }

    private func handleUnexpectedDisconnect(reason: String) {
        stopIncomingRing()
        callEndedResetTask?.cancel()
        callState = .idle
        pendingCallNumber = ""
        pendingCallStartDate = nil
        isCallMuted = false
        isCallSpeaker = false
        keepaliveTask?.cancel()
        keepaliveTask = nil
        activeIMSClient?.stopIncomingListener()
        activeIMSClient = nil
        activeSession?.close()
        activeSession = nil
        espTunnel = nil
        imsRegistration = nil
        completedStageIndex = -1
        isEnabled = false
        isRunning = false
        activeStage = nil
        failedStage = .tunnel
        BackgroundKeepAlive.shared.stop()
        statusSummary = "连接已断开：\(reason)"
        logs.append("[\(Self.timestamp())] ⚠️ 隧道意外断开：\(reason)")
    }

    func stop() {
        stopIncomingRing()
        callEndedResetTask?.cancel()
        callState = .idle
        pendingCallNumber = ""
        pendingCallStartDate = nil
        isCallMuted = false
        isCallSpeaker = false
        keepaliveTask?.cancel()
        keepaliveTask = nil
        BackgroundKeepAlive.shared.stop()
        activeIMSClient?.stopIncomingListener()
        activeIMSClient = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        activeSession?.setConnectionClosedHandler(nil)
        activeSession?.close()
        activeSession = nil
        espTunnel = nil
        imsRegistration = nil
        currentPhoneNumber = ""
        currentPLMN = ""
        currentIMSI = ""
        needsReconnectAfterSwitch = false
        isEnabled = false
        isRunning = false
        completedStageIndex = -1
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

    private static func extractPhoneNumber(from associatedURI: String?) -> String {
        guard let associatedURI else { return "" }
        for part in associatedURI.split(separator: ",") {
            let s = part.trimmingCharacters(in: .whitespaces)
            guard let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r else { continue }
            let uri = String(s[s.index(after: l)..<r])
            let lower = uri.lowercased()
            if lower.hasPrefix("tel:") {
                return String(uri.dropFirst(4))
            }
            if lower.hasPrefix("sip:+"), let at = uri.firstIndex(of: "@") {
                return String(uri[uri.index(uri.startIndex, offsetBy: 4)..<at])
            }
        }
        return ""
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    /// Minimal UDP/53 DNS A-record query sent inside the live userspace ESP tunnel.
    private static func queryInternalDNS(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        dnsIP: String,
        host: String
    ) async throws -> [String] {
        var dns = Data([
            UInt8.random(in: 0...255), UInt8.random(in: 0...255), // Transaction ID
            0x01, 0x00, // Standard recursive query
            0x00, 0x01, // QDCOUNT = 1
            0x00, 0x00, // ANCOUNT = 0
            0x00, 0x00, // NSCOUNT = 0
            0x00, 0x00  // ARCOUNT = 0
        ])
        for label in host.split(separator: ".") {
            let bytes = Data(label.utf8)
            dns.append(UInt8(bytes.count))
            dns.append(bytes)
        }
        dns.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01]) // End, QTYPE=A, QCLASS=IN

        guard let ipPkt = IPv4UDPPacket.build(
            srcIP: tunnel.innerIPv4,
            srcPort: UInt16.random(in: 40000...55000),
            dstIP: dnsIP,
            dstPort: 53,
            payload: dns
        ) else { return [] }

        let respIP = try await session.exchangeESP(tunnel: tunnel, ipPacket: ipPkt, label: "DNS \(host)", timeout: 3.0)
        guard let udp = IPv4UDPPacket.parse(respIP) else { return [] }
        let msg = udp.payload
        guard msg.count >= 12 else { return [] }
        let anCount = (Int(msg[6]) << 8) | Int(msg[7])
        guard anCount > 0 else { return [] }

        // Skip header + question
        var idx = 12
        while idx < msg.count && msg[idx] != 0 {
            if (msg[idx] & 0xC0) == 0xC0 { idx += 2; break }
            idx += Int(msg[idx]) + 1
        }
        if idx < msg.count && msg[idx] == 0 { idx += 1 }
        idx += 4 // QTYPE + QCLASS

        var ips: [String] = []
        for _ in 0..<anCount {
            guard idx < msg.count else { break }
            if (msg[idx] & 0xC0) == 0xC0 { idx += 2 }
            else {
                while idx < msg.count && msg[idx] != 0 { idx += Int(msg[idx]) + 1 }
                idx += 1
            }
            guard idx + 10 <= msg.count else { break }
            let rType = (Int(msg[idx]) << 8) | Int(msg[idx + 1])
            let rdLen = (Int(msg[idx + 8]) << 8) | Int(msg[idx + 9])
            idx += 10
            guard idx + rdLen <= msg.count else { break }
            if rType == 1 && rdLen == 4 {
                let ip = msg.subdata(in: idx..<(idx + 4)).map { String($0) }.joined(separator: ".")
                ips.append(ip)
            }
            idx += rdLen
        }
        return ips
    }
}

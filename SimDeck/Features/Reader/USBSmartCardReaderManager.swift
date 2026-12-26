import Foundation
import CryptoTokenKit
import CryptoKit

struct SmartCardSlotItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
}

enum EUICCError: LocalizedError {
    case noEntitlement
    case slotUnavailable
    case noCardInserted
    case sessionFailed(String)
    case apduError(UInt16)
    case selectISDRFailed(UInt16)
    case es10Error(String)
    case confirmationCodeRequired
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .noEntitlement:
            return "未检测到 smartcard 权限（签名证书需包含 com.apple.security.smartcard）"
        case .slotUnavailable:
            return "无法打开 USB 读卡器卡槽"
        case .noCardInserted:
            return "卡槽已识别，但未检测到 SIM / eSIM 芯片（请检查插卡方向）"
        case .sessionFailed(let msg):
            return "建立智能卡会话失败：\(msg)"
        case .apduError(let sw):
            return String(format: "APDU 返回异常状态字：0x%04X", sw)
        case .selectISDRFailed(let sw):
            return String(format: "未找到 eUICC ISD-R 应用（SW=0x%04X），可能为普通实体 SIM 卡", sw)
        case .es10Error(let msg):
            return "eUICC 操作失败：\(msg)"
        case .confirmationCodeRequired:
            return "该 eSIM 需要填写确认码（Confirmation Code）"
        case .downloadFailed(let msg):
            return "下载写入失败：\(msg)"
        }
    }
}

@MainActor
final class USBSmartCardReaderManager: ObservableObject {
    @Published private(set) var isSupportedBySigning = false
    @Published private(set) var slots: [SmartCardSlotItem] = []
    @Published private(set) var connectedSlotName: String?
    @Published private(set) var isBusy = false
    @Published private(set) var euiccInfo = EUICCInfo()
    @Published private(set) var usimIdentity: USIMIdentity?
    @Published private(set) var profiles: [EUICCProfile] = []
    @Published private(set) var atrHex: String?
    @Published private(set) var fallbackICCID: String?
    @Published private(set) var statusMessage: String = "请插入 USB 读卡器"
    @Published private(set) var lastError: String?
    @Published private(set) var debugLogs: [String] = []
    @Published private(set) var isDownloading = false
    @Published private(set) var downloadLogs: [String] = []
    @Published private(set) var downloadError: String?
    @Published private(set) var downloadSuccess = false
    @Published private(set) var notifications: [EUICCNotificationRecord] = []
    @Published private(set) var isRefreshingNotifications = false
    @Published private(set) var activeNotificationID: String?
    @Published var pendingNotificationPrompt: String?

    var pendingNotificationCount: Int {
        notifications.filter { $0.status == .pending }.count
    }

    private let es9Client = ES9Client()
    private let notificationsStorageKey = "simdeck.euicc.notifications.v1"

    init() {
        loadNotificationsFromStorage()
    }

    private static let isdrAID = Data([
        0xA0, 0x00, 0x00, 0x05, 0x59, 0x10, 0x10, 0xFF,
        0xFF, 0xFF, 0xFF, 0x89, 0x00, 0x00, 0x01, 0x00
    ])
    private static let usimAID = Data([
        0xA0, 0x00, 0x00, 0x00, 0x87, 0x10, 0x02
    ])

    private var slotManager: TKSmartCardSlotManager?
    private var slotObservation: NSKeyValueObservation?
    private var didAutoReadSlot: String?

    func startMonitoring() {
        guard let manager = TKSmartCardSlotManager.default else {
            isSupportedBySigning = false
            slots = []
            statusMessage = "未检测到 smartcard 权限（签名证书需包含 com.apple.security.smartcard）"
            return
        }

        isSupportedBySigning = true
        slotManager = manager
        updateSlots(from: manager.slotNames)

        if slotObservation == nil {
            slotObservation = manager.observe(\.slotNames, options: [.new]) { [weak self] mgr, _ in
                let names = mgr.slotNames
                Task { @MainActor in
                    self?.updateSlots(from: names)
                }
            }
        }
    }

    func refresh() {
        lastError = nil
        didAutoReadSlot = nil
        startMonitoring()
        if let slot = slots.first {
            Task { await readCard(slotName: slot.name) }
        }
    }

    func disconnect() {
        connectedSlotName = nil
        euiccInfo = EUICCInfo()
        usimIdentity = nil
        profiles = []
        atrHex = nil
        fallbackICCID = nil
        lastError = nil
        statusMessage = slots.isEmpty ? "未检测到 USB 读卡器" : "已断开连接"
    }

    private func updateSlots(from names: [String]) {
        slots = names.sorted().map { SmartCardSlotItem(name: $0) }
        if slots.isEmpty {
            connectedSlotName = nil
            euiccInfo = EUICCInfo()
            profiles = []
            atrHex = nil
            fallbackICCID = nil
            didAutoReadSlot = nil
            statusMessage = "未检测到 USB 读卡器，请确认已通过拓展坞/转接头连接。"
        } else {
            statusMessage = "检测到 \(slots.count) 个 USB 读卡器卡槽"
            if connectedSlotName == nil, !isBusy, let first = slots.first, didAutoReadSlot != first.name {
                didAutoReadSlot = first.name
                Task { await readCard(slotName: first.name) }
            }
        }
    }

    // MARK: - High-level eUICC actions

    func readCard(slotName: String) async {
        guard !isBusy else { return }
        isBusy = true
        lastError = nil
        statusMessage = "正在读取 eUICC 信息与 Profile 列表…"
        defer { isBusy = false }

        do {
            var logs: [String] = []
            let result = try await withCardSession(slotName: slotName) { card, atr in
                var info = EUICCInfo()
                var identity: USIMIdentity? = nil
                var fallbackICCID: String? = nil

                // 1. Optional: read active USIM identity (IMSI / MCC / MNC / PLMN)
                if let id = try? await Self.readUSIMIdentity(card: card) {
                    identity = id
                    info.activePLMN = id.plmn
                    logs.append("PLMN: \(id.plmn) (IMSI len=\(id.imsi.count))")
                }

                // 2. Optional: fallback EF_ICCID
                fallbackICCID = try? await Self.readEFICCID(card: card)
                if let fallbackICCID {
                    logs.append("EF_ICCID: \(fallbackICCID)")
                }

                // 3. Select ISD-R for SGP.22 ES10 operations (try P2=00, then P2=04)
                let selectResp = try await Self.transmit(
                    card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: 0
                )
                logs.append(String(format: "SELECT ISD-R: SW=%04X len=%d", selectResp.sw, selectResp.data.count))
                guard selectResp.sw == 0x9000 else {
                    throw EUICCError.selectISDRFailed(selectResp.sw)
                }

                // 4. GetEuiccData (EID: BF3E 03 5C 01 5A)
                let eidCmd = BERTLV.encode(tag: 0xBF3E, value: BERTLV.encode(tag: 0x5C, value: Data([0x5A])))
                do {
                    let eidResp = try await Self.sendES10(card: card, payload: eidCmd, label: "EID", logs: &logs)
                    let nodes = BERTLV.parse(eidResp)
                    if let eidData = nodes.first(where: { $0.tag == 0xBF3E })?.deepFirst(tag: 0x5A)?.value {
                        info.eid = EUICCHelper.decodeHex(eidData)
                    } else if !eidResp.isEmpty {
                        logs.append("EID parse miss: \(Self.hexPreview(eidResp))")
                    }
                } catch {
                    logs.append("EID err: \(error.localizedDescription)")
                }

                // 5. GetEUICCInfo2 (BF22 00) -> extCardResource (tag 84 in SGP.22)
                let info2Cmd = BERTLV.encode(tag: 0xBF22, value: Data())
                do {
                    let info2Resp = try await Self.sendES10(card: card, payload: info2Cmd, label: "Info2", logs: &logs)
                    let nodes = BERTLV.parse(info2Resp)
                    if let extBytes = nodes.first(where: { $0.tag == 0xBF22 })?.first(tag: 0x84)?.value {
                        let extNodes = BERTLV.parse(extBytes)
                        // ETSI TS 102 226: 81=installedApp, 82=freeNonVolatileMemory, 83=freeVolatileMemory
                        if let freeNV = extNodes.first(where: { $0.tag == 0x82 })?.value {
                            info.freeNonVolatileBytes = BERTLV.parseUnsignedInt(freeNV)
                        }
                        if let freeV = extNodes.first(where: { $0.tag == 0x83 })?.value {
                            info.freeVolatileBytes = BERTLV.parseUnsignedInt(freeV)
                        }
                        logs.append("Info2 mem: NV=\(info.freeNonVolatileBytes ?? 0) RAM=\(info.freeVolatileBytes ?? 0)")
                    } else if !info2Resp.isEmpty {
                        logs.append("Info2 extCardResource(84) miss: \(Self.hexPreview(info2Resp))")
                    }
                } catch {
                    logs.append("Info2 err: \(error.localizedDescription)")
                }

                // 6. GetProfilesInfo (BF2D 00)
                let listCmd = BERTLV.encode(tag: 0xBF2D, value: Data())
                let listResp = try await Self.sendES10(card: card, payload: listCmd, label: "Profiles", logs: &logs)
                let parsedProfiles = Self.parseProfilesInfo(listResp)
                if parsedProfiles.isEmpty {
                    logs.append("Profiles raw(\(listResp.count)B): \(Self.hexPreview(listResp))")
                }

                return (atr, info, identity, parsedProfiles, fallbackICCID)
            }

            self.debugLogs = logs
            self.connectedSlotName = slotName
            self.atrHex = result.0
            self.euiccInfo = result.1
            self.usimIdentity = result.2
            self.profiles = result.3
            self.fallbackICCID = result.4
            self.statusMessage = "已读卡 · \(result.3.count) 个 Profile"
        } catch {
            self.lastError = error.localizedDescription
            self.statusMessage = error.localizedDescription
        }
    }

    func setProfileEnabled(_ profile: EUICCProfile, enabled: Bool) async {
        guard let slotName = connectedSlotName, !isBusy else { return }
        isBusy = true
        lastError = nil
        statusMessage = enabled ? "正在启用 \(profile.displayTitle)…" : "正在禁用 \(profile.displayTitle)…"
        var opLogs: [String] = []
        let currentlyEnabled = profiles.first(where: { $0.isEnabled && $0.iccid != profile.iccid })

        do {
            try await withCardSession(slotName: slotName) { card, _ in
                let selectResp = try await Self.transmit(
                    card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: 0
                )
                guard selectResp.sw == 0x9000 else {
                    throw EUICCError.selectISDRFailed(selectResp.sw)
                }

                // Use refreshFlag = 0x00 for USB CCID readers (no modem CAT/STK refresh channel)
                let firstCode = try await Self.sendProfileStateCommand(
                    card: card,
                    target: profile,
                    enable: enabled,
                    refreshFlag: false,
                    logs: &opLogs
                )

                if firstCode != 0 {
                    // Fallback when switching directly from another active profile returns 2/5/7
                    if enabled, let active = currentlyEnabled, (firstCode == 2 || firstCode == 5 || firstCode == 7) {
                        opLogs.append("Switch fallback: disable active \(active.iccid.suffix(4)) first")
                        let disCode = try await Self.sendProfileStateCommand(
                            card: card,
                            target: active,
                            enable: false,
                            refreshFlag: false,
                            logs: &opLogs
                        )
                        guard disCode == 0 else {
                            throw EUICCError.es10Error(Self.describeResultCode(disCode, isEnable: false))
                        }
                        let retryCode = try await Self.sendProfileStateCommand(
                            card: card,
                            target: profile,
                            enable: true,
                            refreshFlag: false,
                            logs: &opLogs
                        )
                        guard retryCode == 0 else {
                            throw EUICCError.es10Error(Self.describeResultCode(retryCode, isEnable: true))
                        }
                    } else {
                        throw EUICCError.es10Error(Self.describeResultCode(firstCode, isEnable: enabled))
                    }
                }
            }
            self.debugLogs.append(contentsOf: opLogs)
            isBusy = false
            await readCard(slotName: slotName)
            await refreshNotifications()
            let pending = pendingNotificationCount
            if pending > 0 {
                pendingNotificationPrompt = "配置状态已切换，卡内有 \(pending) 条待发通知，建议发送给运营商同步状态"
            }
        } catch {
            self.debugLogs.append(contentsOf: opLogs)
            isBusy = false
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
        }
    }

    private static func sendProfileStateCommand(
        card: TKSmartCard,
        target: EUICCProfile,
        enable: Bool,
        refreshFlag: Bool,
        logs: inout [String]
    ) async throws -> UInt8 {
        let commandTag: UInt32 = enable ? 0xBF31 : 0xBF32
        let profileIdentifier = BERTLV.encode(
            tag: 0xA0,
            value: BERTLV.encode(tag: 0x5A, value: target.iccidBytes)
        )
        let flag = BERTLV.encode(tag: 0x81, value: Data([refreshFlag ? 0x01 : 0x00]))
        let cmd = BERTLV.encode(tag: commandTag, children: [profileIdentifier, flag])

        let label = enable ? "Enable" : "Disable"
        let resp = try await sendES10(card: card, payload: cmd, label: label, logs: &logs)
        let nodes = BERTLV.parse(resp)
        let resultCode = nodes.first(where: { $0.tag == commandTag })?.first(tag: 0x80)?.value.first ?? 0
        logs.append("\(label)(\(target.iccid.suffix(4)), refresh=\(refreshFlag ? 1 : 0)): rc=\(resultCode)")
        return resultCode
    }

    private static func describeResultCode(_ code: UInt8, isEnable: Bool) -> String {
        switch code {
        case 1: return "未找到目标 ICCID / AID (rc=1)"
        case 2: return isEnable ? "目标 Profile 当前不是禁用状态 (rc=2)" : "目标 Profile 当前不是启用状态 (rc=2)"
        case 3: return "运营商策略禁止此操作 (rc=3)"
        case 4: return "错误的重新启用操作 (rc=4)"
        case 5: return "卡片 CAT 通道忙 (rc=5)"
        case 7: return "未定义错误 (rc=7)，请重试或拔插读卡器"
        case 127: return "eUICC 内部错误 (rc=127)"
        default: return "状态码 \(code)"
        }
    }

    func deleteProfile(_ profile: EUICCProfile) async {
        guard let slotName = connectedSlotName, !isBusy else { return }
        if profile.isEnabled {
            lastError = "无法删除正在启用的 eSIM（\(profile.displayTitle)），请先关闭该号码及 Wi-Fi 通话后再删除"
            return
        }
        isBusy = true
        lastError = nil
        statusMessage = "正在删除 \(profile.displayTitle)…"

        do {
            try await withCardSession(slotName: slotName) { card, _ in
                let selectResp = try await Self.transmit(
                    card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: nil
                )
                guard selectResp.sw == 0x9000 else {
                    throw EUICCError.selectISDRFailed(selectResp.sw)
                }

                let cmd = BERTLV.encode(tag: 0xBF33, value: BERTLV.encode(tag: 0x5A, value: profile.iccidBytes))
                let resp = try await Self.sendES10(card: card, payload: cmd)
                let nodes = BERTLV.parse(resp)
                let resultCode = nodes.first(where: { $0.tag == 0xBF33 })?.first(tag: 0x80)?.value.first
                if let code = resultCode, code != 0 {
                    let msg: String
                    switch code {
                    case 1: msg = "未找到对应 ICCID (rc=1)"
                    case 2: msg = "该 Profile 仍处于启用状态，请先停用后再删除 (rc=2)"
                    case 3: msg = "运营商策略不允许删除该 Profile (rc=3)"
                    case 127: msg = "eUICC 内部错误 (rc=127)"
                    default: msg = "状态码 \(code)"
                    }
                    throw EUICCError.es10Error("删除失败：\(msg)")
                }
            }
            isBusy = false
            await readCard(slotName: slotName)
            await refreshNotifications()
            let pending = pendingNotificationCount
            if pending > 0 {
                pendingNotificationPrompt = "删卡完成，卡内有 \(pending) 条待发通知，建议发送给运营商同步状态"
            }
        } catch {
            isBusy = false
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
        }
    }

    func setNickname(_ nickname: String, for profile: EUICCProfile) async {
        guard let slotName = connectedSlotName, !isBusy else { return }
        isBusy = true
        lastError = nil
        statusMessage = "正在修改昵称…"

        do {
            try await withCardSession(slotName: slotName) { card, _ in
                let selectResp = try await Self.transmit(
                    card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: nil
                )
                guard selectResp.sw == 0x9000 else {
                    throw EUICCError.selectISDRFailed(selectResp.sw)
                }

                let nickData = Data(nickname.utf8.prefix(64))
                let cmd = BERTLV.encode(
                    tag: 0xBF29,
                    children: [
                        BERTLV.encode(tag: 0x5A, value: profile.iccidBytes),
                        BERTLV.encode(tag: 0x90, value: nickData)
                    ]
                )
                let resp = try await Self.sendES10(card: card, payload: cmd)
                let nodes = BERTLV.parse(resp)
                let resultCode = nodes.first(where: { $0.tag == 0xBF29 })?.first(tag: 0x80)?.value.first
                if let code = resultCode, code != 0 {
                    throw EUICCError.es10Error("修改昵称失败，状态码 \(code)")
                }
            }
            isBusy = false
            await readCard(slotName: slotName)
        } catch {
            isBusy = false
            lastError = error.localizedDescription
            statusMessage = error.localizedDescription
        }
    }

    // MARK: - ES10b + ES9+ Profile Download

    func resetDownloadState() {
        downloadLogs = []
        downloadError = nil
        downloadSuccess = false
    }

    func downloadProfile(lpa: LPAActivationCode, confirmationCode: String? = nil) async {
        guard let slotName = connectedSlotName ?? slots.first?.name else {
            downloadError = "未检测到 USB 读卡器，请先插入读卡器并读取卡片。"
            return
        }
        guard !isBusy, !isDownloading else { return }

        isDownloading = true
        downloadError = nil
        downloadSuccess = false
        downloadLogs = []

        func appendLog(_ line: String) {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            let stamped = "[\(f.string(from: Date()))] \(line)"
            self.downloadLogs.append(stamped)
            self.debugLogs.append("[DL] \(stamped)")
        }

        es9Client.setLogHandler { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.downloadLogs.append(msg)
                self?.debugLogs.append("[DL] \(msg)")
            }
        }

        do {
            appendLog("目标 SM-DP+: \(lpa.smdpAddress)")
            let slot: TKSmartCardSlot = try await withCheckedThrowingContinuation { cont in
                guard let manager = slotManager ?? TKSmartCardSlotManager.default else {
                    cont.resume(throwing: EUICCError.noEntitlement)
                    return
                }
                manager.getSlot(withName: slotName) { s in
                    if let s { cont.resume(returning: s) }
                    else { cont.resume(throwing: EUICCError.slotUnavailable) }
                }
            }
            guard let card = slot.makeSmartCard() else {
                throw EUICCError.noCardInserted
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                card.beginSession { ok, err in
                    if ok { cont.resume() }
                    else { cont.resume(throwing: EUICCError.sessionFailed(err?.localizedDescription ?? "未知错误")) }
                }
            }
            var sessionActive = true
            defer {
                if sessionActive {
                    card.endSession()
                }
            }

            var stepLogs: [String] = []

            // 1. Select ISD-R
            let sel = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: 0)
            guard sel.sw == 0x9000 else {
                throw EUICCError.selectISDRFailed(sel.sw)
            }

            // 2. GetEUICCChallenge (BF2E 00)
            appendLog("1/7 获取 eUICC Challenge…")
            let chalResp = try await Self.sendES10(card: card, payload: BERTLV.encode(tag: 0xBF2E, value: Data()), label: "Challenge", logs: &stepLogs)
            guard let challenge = BERTLV.parse(chalResp).first(where: { $0.tag == 0xBF2E })?.first(tag: 0x80)?.value else {
                throw EUICCError.downloadFailed("无法解析 eUICCChallenge")
            }

            // 3. GetEUICCInfo1 (BF20 00)
            appendLog("2/7 获取 eUICCInfo1…")
            let info1Resp = try await Self.sendES10(card: card, payload: BERTLV.encode(tag: 0xBF20, value: Data()), label: "Info1", logs: &stepLogs)
            guard !info1Resp.isEmpty else {
                throw EUICCError.downloadFailed("eUICCInfo1 返回为空")
            }

            // 4. ES9+ initiateAuthentication
            appendLog("3/7 连接 SM-DP+ initiateAuthentication…")
            let initAuth = try await es9Client.initiateAuthentication(
                smdpHost: lpa.smdpAddress,
                euiccChallenge: challenge,
                euiccInfo1: info1Resp
            )
            appendLog("   txId: \(initAuth.transactionId)")

            // 5. ES10b AuthenticateServer (BF38)
            appendLog("4/7 卡片认证 AuthenticateServer…")
            let tac = Data([0x35, 0x20, 0x82, 0x10]) // Standard generic 8-digit TAC in BCD
            let deviceInfo = BERTLV.encode(
                tag: 0xA1,
                children: [
                    BERTLV.encode(tag: 0x80, value: tac),
                    BERTLV.encode(tag: 0xA1, value: Data())
                ]
            )
            let ctxParams1 = BERTLV.encode(
                tag: 0xA0,
                children: [
                    BERTLV.encode(tag: 0x80, value: Data(lpa.matchingID.utf8)),
                    deviceInfo
                ]
            )
            let authServerCmd = BERTLV.encode(
                tag: 0xBF38,
                children: [
                    initAuth.serverSigned1,
                    initAuth.serverSignature1,
                    initAuth.euiccCiPKIdToBeUsed,
                    initAuth.serverCertificate,
                    ctxParams1
                ]
            )
            let authServerResp = try await Self.sendES10(card: card, payload: authServerCmd, label: "AuthSrv", logs: &stepLogs)
            for l in stepLogs.suffix(8) { appendLog("   \(l)") }
            appendLog("   AuthSrv head: \(Self.hexPreview(authServerResp, maxBytes: 24))")
            appendLog("   AuthSrv tail: \(authServerResp.suffix(8).map { String(format: "%02X", $0) }.joined(separator: " "))")
            let authRespNodes = BERTLV.parse(authServerResp)
            appendLog("   AuthSrv root tags: \(authRespNodes.map { String(format: "0x%X(%dB)", $0.tag, $0.value.count) }.joined(separator: ", "))")
            if let errNode = authRespNodes.first(where: { $0.tag == 0xBF38 })?.first(tag: 0xA1) {
                throw EUICCError.downloadFailed("AuthenticateServer 失败：\(Self.hexPreview(errNode.value))")
            }

            // 6. ES9+ authenticateClient
            appendLog("5/7 SM-DP+ authenticateClient…")
            let authClient = try await es9Client.authenticateClient(
                smdpHost: lpa.smdpAddress,
                transactionId: initAuth.transactionId,
                authenticateServerResponse: authServerResp
            )

            // Parse smdpSigned2 for transactionId & ccRequiredFlag (tag 82)
            let smdpSigned2Nodes = BERTLV.parse(authClient.smdpSigned2)
            let signed2Root = smdpSigned2Nodes.first(where: { $0.tag == 0x30 }) ?? smdpSigned2Nodes.first
            let ccRequired = (signed2Root?.first(tag: 0x82)?.value.first ?? 0) != 0
            let txBytes = signed2Root?.first(tag: 0x80)?.value ?? Self.hexToData(authClient.transactionId)

            var prepareChildren: [Data] = [
                authClient.smdpSigned2,
                authClient.smdpSignature2
            ]
            if ccRequired {
                let cc = (confirmationCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cc.isEmpty else {
                    throw EUICCError.confirmationCodeRequired
                }
                let ccHash = Data(SHA256.hash(data: Data(cc.utf8)))
                var combined = Data()
                combined.append(ccHash)
                combined.append(txBytes)
                let finalHash = Data(SHA256.hash(data: combined))
                prepareChildren.append(BERTLV.encode(tag: 0x04, value: finalHash))
                appendLog("   已计算确认码哈希")
            }
            prepareChildren.append(authClient.smdpCertificate)

            // 7. ES10b PrepareDownload (BF21)
            appendLog("6/7 卡片准备下载 PrepareDownload…")
            let prepCmd = BERTLV.encode(tag: 0xBF21, children: prepareChildren)
            let prepResp = try await Self.sendES10(card: card, payload: prepCmd, label: "PrepDL", logs: &stepLogs)
            if let errNode = BERTLV.parse(prepResp).first(where: { $0.tag == 0xBF21 })?.first(tag: 0xA1) {
                throw EUICCError.downloadFailed("PrepareDownload 失败：\(Self.hexPreview(errNode.value))")
            }

            // 8. ES9+ getBoundProfilePackage
            appendLog("   从 SM-DP+ 拉取 Profile 数据包…")
            let bppResp = try await es9Client.getBoundProfilePackage(
                smdpHost: lpa.smdpAddress,
                transactionId: authClient.transactionId,
                prepareDownloadResponse: prepResp
            )
            appendLog("   BPP 大小: \(bppResp.boundProfilePackage.count) bytes")

            // 9. ES10b LoadBoundProfilePackage (BF36) streamed in SGP.22 §5.7.16 segments
            appendLog("7/7 写入 Profile 到 eSIM 芯片（请勿拔出读卡器）…")
            let loadResp = try await Self.streamBoundProfilePackage(
                card: card,
                bpp: bppResp.boundProfilePackage,
                appendLog: appendLog
            )

            // Inspect ProfileInstallationResult (BF37) -> ProfileInstallationResultData (BF27) -> finalResult (A2)
            let resNodes = BERTLV.parse(loadResp)
            let bf37 = resNodes.first(where: { $0.tag == 0xBF37 })
            let bf27 = bf37?.first(tag: 0xBF27) ?? bf37
            if let finalRes = bf27?.first(tag: 0xA2) {
                if finalRes.first(tag: 0xA0) != nil {
                    appendLog("✅ 下载并写入成功！")
                } else if let errRes = finalRes.first(tag: 0xA1) {
                    throw EUICCError.downloadFailed("卡片安装报错：\(Self.hexPreview(errRes.value))")
                }
            } else {
                appendLog("写入完成（len=\(loadResp.count)）")
            }

            self.debugLogs.append(contentsOf: stepLogs)
            // Release the download smartcard session BEFORE calling readCard() to avoid deadlocking on TKSmartCard!
            card.endSession()
            sessionActive = false
            self.downloadSuccess = true
            self.isDownloading = false
            await readCard(slotName: slotName)
            await refreshNotifications()
            let pending = pendingNotificationCount
            if pending > 0 {
                pendingNotificationPrompt = "下载写入成功，卡内有 \(pending) 条待发通知，建议发送给运营商同步状态"
            }
        } catch {
            appendLog("❌ \(error.localizedDescription)")
            self.downloadError = error.localizedDescription
            self.isDownloading = false
        }
    }

    /// Reads a raw BER-TLV element header at `offset` without re-encoding bytes.
    private static func readRawTLV(in data: Data, at offset: Int) -> (tag: UInt32, headerEnd: Int, totalEnd: Int)? {
        let count = data.count
        let b = [UInt8](data)
        guard offset < count else { return nil }
        var i = offset
        var tag: UInt32 = UInt32(b[i])
        i += 1
        if (tag & 0x1F) == 0x1F {
            while i < count {
                let next = b[i]
                i += 1
                tag = (tag << 8) | UInt32(next)
                if (next & 0x80) == 0 { break }
            }
        }
        guard i < count else { return nil }
        let lenByte = b[i]
        i += 1
        let valueLen: Int
        if (lenByte & 0x80) == 0 {
            valueLen = Int(lenByte)
        } else {
            let numLenBytes = Int(lenByte & 0x7F)
            guard numLenBytes > 0, numLenBytes <= 4, i + numLenBytes <= count else { return nil }
            var l = 0
            for _ in 0..<numLenBytes {
                l = (l << 8) | Int(b[i])
                i += 1
            }
            valueLen = l
        }
        let headerEnd = i
        let totalEnd = headerEnd + valueLen
        guard totalEnd <= count else { return nil }
        return (tag, headerEnd, totalEnd)
    }

    /// Streams a BoundProfilePackage (BF36) into the eUICC in exact GSMA SGP.22 §5.7.16 segments
    /// so the chip never runs out of APDU/RAM buffer (fixes SW=6A84).
    private static func streamBoundProfilePackage(
        card: TKSmartCard,
        bpp: Data,
        appendLog: (String) -> Void
    ) async throws -> Data {
        guard let root = readRawTLV(in: bpp, at: 0), root.tag == 0xBF36 else {
            throw EUICCError.downloadFailed("BPP 根节点不是 BF36")
        }

        // Collect direct children of BF36 with exact byte ranges
        var children: [(tag: UInt32, start: Int, headerEnd: Int, end: Int)] = []
        var cursor = root.headerEnd
        while cursor < root.totalEnd {
            guard let child = readRawTLV(in: bpp, at: cursor) else { break }
            children.append((child.tag, cursor, child.headerEnd, child.totalEnd))
            cursor = child.totalEnd
        }

        guard let initSC = children.first(where: { $0.tag == 0xBF23 }) else {
            throw EUICCError.downloadFailed("BPP 缺少 InitialiseSecureChannel (BF23)")
        }
        appendLog("   [BPP] 顶层段: " + children.map { String(format: "0x%X(%dB)", $0.tag, $0.end - $0.start) }.joined(separator: ", "))

        var dummyLogs: [String] = []
        var lastResult = Data()

        func sendSegment(_ seg: Data, label: String) async throws -> Data {
            dummyLogs.removeAll()
            do {
                // Use pure Case 3 (no Le) on BPP STORE DATA segments, matching lpac euicc.c exactly.
                let r = try await sendES10(card: card, payload: seg, label: label, logs: &dummyLogs, forceCase3: true)
                if !r.isEmpty { lastResult = r }
                return r
            } catch {
                appendLog("   [BPP] \(label) 失败 (\(seg.count)B) head=\(hexPreview(seg, maxBytes: 12)): \(dummyLogs.joined(separator: " | "))")
                throw error
            }
        }

        // 1. BF36 header + BF23
        let seg1 = bpp.subdata(in: 0..<initSC.end)
        let r1 = try await sendSegment(seg1, label: "BPP-BF23")
        appendLog("   [BPP] 1/5 BF23 完成 (\(seg1.count)B, resp=\(r1.count)B)")
        if !r1.isEmpty && BERTLV.parse(r1).contains(where: { $0.tag == 0xBF37 }) {
            return r1
        }

        // 2. A0: firstSequenceOf87 (sent whole)
        if let a0 = children.first(where: { $0.tag == 0xA0 }) {
            let seg = bpp.subdata(in: a0.start..<a0.end)
            let r = try await sendSegment(seg, label: "BPP-A0")
            appendLog("   [BPP] 2/5 A0 完成 (\(seg.count)B, resp=\(r.count)B)")
            if !r.isEmpty && BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                return r
            }
        }

        // 3. A1: sequenceOf88 (header first, then each 88 element individually)
        if let a1 = children.first(where: { $0.tag == 0xA1 }) {
            let hdr = bpp.subdata(in: a1.start..<a1.headerEnd)
            _ = try await sendSegment(hdr, label: "BPP-A1h")
            var c = a1.headerEnd
            var count88 = 0
            while c < a1.end {
                guard let elem = readRawTLV(in: bpp, at: c) else { break }
                let seg = bpp.subdata(in: c..<elem.totalEnd)
                let r = try await sendSegment(seg, label: "BPP-88")
                count88 += 1
                if !r.isEmpty && BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                    return r
                }
                c = elem.totalEnd
            }
            appendLog("   [BPP] 3/5 A1 完成 (\(count88) 个 88 段)")
        }

        // 4. A2: secondSequenceOf87 (optional, sent whole)
        if let a2 = children.first(where: { $0.tag == 0xA2 }) {
            let seg = bpp.subdata(in: a2.start..<a2.end)
            let r = try await sendSegment(seg, label: "BPP-A2")
            appendLog("   [BPP] 4/5 A2 完成 (\(seg.count)B, resp=\(r.count)B)")
            if !r.isEmpty && BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                return r
            }
        }

        // 5. A3: sequenceOf86 (header first, then each 86 element individually)
        if let a3 = children.first(where: { $0.tag == 0xA3 }) {
            let hdr = bpp.subdata(in: a3.start..<a3.headerEnd)
            _ = try await sendSegment(hdr, label: "BPP-A3h")
            var c = a3.headerEnd
            var count86 = 0
            while c < a3.end {
                guard let elem = readRawTLV(in: bpp, at: c) else { break }
                let seg = bpp.subdata(in: c..<elem.totalEnd)
                let r = try await sendSegment(seg, label: "BPP-86")
                count86 += 1
                if !r.isEmpty {
                    appendLog("   [BPP] 5/5 A3 第 \(count86) 段返回 resp=\(r.count)B")
                    if BERTLV.parse(r).contains(where: { $0.tag == 0xBF37 }) {
                        return r
                    }
                }
                c = elem.totalEnd
            }
            appendLog("   [BPP] 5/5 A3 完成 (共 \(count86) 段)")
        }

        return lastResult
    }

    private static func hexToData(_ hex: String) -> Data {
        let cleaned = hex.replacingOccurrences(of: " ", with: "")
        var data = Data()
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            if let byte = UInt8(cleaned[idx..<next], radix: 16) {
                data.append(byte)
            }
            idx = next
        }
        return data
    }

    // MARK: - USIM EAP-AKA AUTHENTICATE APDU (00 88 00 81)

    func performUSIMAuthenticate(rand: Data, autn: Data) async throws -> USIMAuthResult {
        guard let slotName = connectedSlotName ?? slots.first?.name else {
            throw EUICCError.slotUnavailable
        }
        return try await withCardSession(slotName: slotName) { card, _ in
            let sel = try await Self.transmit(
                card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.usimAID, le: nil
            )
            guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else {
                throw EUICCError.apduError(sel.sw)
            }

            var payload = Data([UInt8(rand.count)])
            payload.append(rand)
            payload.append(UInt8(autn.count))
            payload.append(autn)

            let resp = try await Self.transmit(
                card: card, cla: 0x00, ins: 0x88, p1: 0x00, p2: 0x81, data: payload, le: 0
            )
            guard resp.sw == 0x9000, let tag = resp.data.first else {
                throw EUICCError.apduError(resp.sw)
            }

            if tag == 0xDB {
                var idx = 1
                guard idx < resp.data.count else { throw EUICCError.es10Error("USIM AUTH 响应截断") }
                let resLen = Int(resp.data[idx]); idx += 1
                let res = resp.data.subdata(in: idx..<(idx + resLen)); idx += resLen
                let ckLen = Int(resp.data[idx]); idx += 1
                let ck = resp.data.subdata(in: idx..<(idx + ckLen)); idx += ckLen
                let ikLen = Int(resp.data[idx]); idx += 1
                let ik = resp.data.subdata(in: idx..<(idx + ikLen))
                return .success(res: res, ck: ck, ik: ik)
            } else if tag == 0xDC {
                let autsLen = Int(resp.data[1])
                let auts = resp.data.subdata(in: 2..<(2 + autsLen))
                return .syncFailure(auts: auts)
            } else {
                throw EUICCError.es10Error(String(format: "未知 USIM AUTH 标签 0x%02X", tag))
            }
        }
    }

    // MARK: - Session & APDU helpers

    private func withCardSession<T>(
        slotName: String,
        operation: @escaping (TKSmartCard, String?) async throws -> T
    ) async throws -> T {
        guard let manager = slotManager ?? TKSmartCardSlotManager.default else {
            throw EUICCError.noEntitlement
        }

        let slot: TKSmartCardSlot = try await withCheckedThrowingContinuation { cont in
            manager.getSlot(withName: slotName) { s in
                if let s {
                    cont.resume(returning: s)
                } else {
                    cont.resume(throwing: EUICCError.slotUnavailable)
                }
            }
        }

        let atr = slot.atr.map { $0.bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
        guard let card = slot.makeSmartCard() else {
            throw EUICCError.noCardInserted
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            card.beginSession { ok, err in
                if ok {
                    cont.resume()
                } else {
                    cont.resume(throwing: EUICCError.sessionFailed(err?.localizedDescription ?? "未知错误"))
                }
            }
        }

        defer { card.endSession() }
        return try await operation(card, atr)
    }

    private struct RawAPDUResponse {
        let data: Data
        let sw: UInt16
    }

    private static func transmit(
        card: TKSmartCard,
        cla: UInt8,
        ins: UInt8,
        p1: UInt8,
        p2: UInt8,
        data: Data?,
        le: Int?
    ) async throws -> RawAPDUResponse {
        card.cla = cla
        let first = try await sendSingle(card: card, ins: ins, p1: p1, p2: p2, data: data, le: le)
        var sw = first.sw
        var fullData = first.data

        // 6C XX: wrong Le -> retry immediately with exact Le
        if (sw & 0xFF00) == 0x6C00 {
            let exactLe = Int(sw & 0x00FF)
            let retry = try await sendSingle(card: card, ins: ins, p1: p1, p2: p2, data: data, le: exactLe == 0 ? 256 : exactLe)
            sw = retry.sw
            fullData = retry.data
        }

        // 61 XX: more response bytes available via GET RESPONSE (00 C0 00 00 XX)
        var safety = 0
        while (sw & 0xFF00) == 0x6100 && safety < 64 {
            safety += 1
            let avail = Int(sw & 0x00FF)
            card.cla = 0x00
            let next = try await sendSingle(card: card, ins: 0xC0, p1: 0x00, p2: 0x00, data: nil, le: avail == 0 ? 256 : avail)
            fullData.append(next.data)
            sw = next.sw
        }

        return RawAPDUResponse(data: fullData, sw: sw)
    }

    private static func sendSingle(
        card: TKSmartCard,
        ins: UInt8,
        p1: UInt8,
        p2: UInt8,
        data: Data?,
        le: Int?
    ) async throws -> RawAPDUResponse {
        try await withCheckedThrowingContinuation { cont in
            card.send(ins: ins, p1: p1, p2: p2, data: data, le: le) { respData, sw, err in
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: RawAPDUResponse(data: respData ?? Data(), sw: sw))
                }
            }
        }
    }

    private static func sendES10(card: TKSmartCard, payload: Data) async throws -> Data {
        var dummyLogs: [String] = []
        return try await sendES10(card: card, payload: payload, label: "ES10", logs: &dummyLogs)
    }

    private static func sendES10(
        card: TKSmartCard,
        payload: Data,
        label: String,
        logs: inout [String],
        forceCase3: Bool = false
    ) async throws -> Data {
        let maxChunk = 120 // Matches lpac default es10x_mss for broad eUICC compatibility
        var offset = 0
        var seq: UInt8 = 0
        var response = Data()

        repeat {
            let end = min(offset + maxChunk, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            let isLast = end >= payload.count
            let p1: UInt8 = isLast ? 0x91 : 0x11

            // Intermediate chunks (p1=0x11) must NOT carry Le (Case 3) per GSMA SGP.22;
            // only the final chunk (p1=0x91) requests response data unless forceCase3 is set (lpac BPP).
            var resp: RawAPDUResponse
            if isLast && !forceCase3 {
                do {
                    resp = try await transmit(
                        card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: 0
                    )
                    if resp.sw == 0x6700 || resp.sw == 0x6985 || resp.sw == 0x6A86 || resp.sw == 0x6E00 {
                        resp = try await transmit(
                            card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: nil
                        )
                    }
                } catch {
                    let msg = error.localizedDescription
                    if msg.contains("6700") || msg.contains("6985") || msg.contains("6a86") || msg.contains("6A86") || msg.contains("6E00") {
                        resp = try await transmit(
                            card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: nil
                        )
                    } else {
                        throw error
                    }
                }
            } else {
                do {
                    resp = try await transmit(
                        card: card, cla: 0x80, ins: 0xE2, p1: p1, p2: seq, data: chunk, le: nil
                    )
                } catch {
                    logs.append(String(format: "%@[%d] p1=%02X p2=%02X len=%d le=nil ERR=%@", label, seq, p1, seq, chunk.count, error.localizedDescription))
                    throw error
                }
            }
            logs.append(String(format: "%@[%d] p1=%02X p2=%02X len=%d: SW=%04X rlen=%d", label, seq, p1, seq, chunk.count, resp.sw, resp.data.count))
            response.append(resp.data)

            if resp.sw == 0x6310 {
                var moreSeq: UInt8 = 0
                var currentSW = resp.sw
                while currentSW == 0x6310 && moreSeq < 64 {
                    moreSeq &+= 1
                    let contResp = try await transmit(
                        card: card, cla: 0x80, ins: 0xE2, p1: 0x91, p2: moreSeq, data: nil, le: 0
                    )
                    response.append(contResp.data)
                    currentSW = contResp.sw
                }
                if currentSW != 0x9000 {
                    throw EUICCError.apduError(currentSW)
                }
            } else if resp.sw != 0x9000 {
                throw EUICCError.apduError(resp.sw)
            }

            offset = end
            seq &+= 1
        } while offset < payload.count

        return response
    }

    private static func hexPreview(_ data: Data, maxBytes: Int = 40) -> String {
        guard !data.isEmpty else { return "<empty>" }
        let slice = data.prefix(maxBytes)
        let hex = slice.map { String(format: "%02X", $0) }.joined(separator: " ")
        return data.count > maxBytes ? "\(hex) …" : hex
    }

    private static func parseProfilesInfo(_ data: Data) -> [EUICCProfile] {
        let root = BERTLV.parse(data)
        guard let bf2d = root.first(where: { $0.tag == 0xBF2D }),
              let listNode = bf2d.first(tag: 0xA0) else {
            return []
        }

        var result: [EUICCProfile] = []
        for entry in listNode.all(tag: 0xE3) {
            guard let iccidNode = entry.first(tag: 0x5A) else { continue }
            let iccidBytes = iccidNode.value
            let iccid = EUICCHelper.decodeICCID(iccidBytes)
            let stateByte = entry.first(tag: 0x9F70)?.value.first ?? 0
            let nickname = entry.first(tag: 0x90).flatMap { String(data: $0.value, encoding: .utf8) } ?? ""
            let spn = entry.first(tag: 0x91).flatMap { String(data: $0.value, encoding: .utf8) } ?? ""
            let profileName = entry.first(tag: 0x92).flatMap { String(data: $0.value, encoding: .utf8) } ?? ""
            let profileClass = entry.first(tag: 0x95)?.value.first

            result.append(EUICCProfile(
                iccid: iccid,
                iccidBytes: iccidBytes,
                isEnabled: stateByte == 0x01,
                nickname: nickname,
                serviceProviderName: spn,
                profileName: profileName,
                profileClass: profileClass
            ))
        }
        return result
    }

    private static func readEFICCID(card: TKSmartCard) async throws -> String? {
        let mf = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x3F, 0x00]), le: nil)
        guard mf.sw == 0x9000 else { return nil }
        let ef = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x2F, 0xE2]), le: nil)
        guard ef.sw == 0x9000 else { return nil }
        let bin = try await transmit(card: card, cla: 0x00, ins: 0xB0, p1: 0x00, p2: 0x00, data: nil, le: 10)
        guard bin.sw == 0x9000, bin.data.count >= 9 else { return nil }
        return EUICCHelper.decodeICCID(bin.data)
    }

    private static func readUSIMIdentity(card: TKSmartCard) async throws -> USIMIdentity? {
        let sel = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x04, data: Self.usimAID, le: nil)
        guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else { return nil }
        let imsiEF = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x6F, 0x07]), le: nil)
        guard imsiEF.sw == 0x9000 else { return nil }
        let bin = try await transmit(card: card, cla: 0x00, ins: 0xB0, p1: 0x00, p2: 0x00, data: nil, le: 9)
        guard bin.sw == 0x9000, bin.data.count >= 5 else { return nil }

        let byteLen = min(Int(bin.data[0]), bin.data.count - 1)
        guard byteLen >= 4 else { return nil }

        // First digit is high nibble of byte 1; remaining digits are swapped nibbles of bytes 2...byteLen
        var digits = ""
        digits.append(String((bin.data[1] >> 4) & 0x0F))
        for i in 2...byteLen {
            let low = bin.data[i] & 0x0F
            let high = (bin.data[i] >> 4) & 0x0F
            if low <= 9 { digits.append(String(low)) }
            if high <= 9 { digits.append(String(high)) }
        }
        guard digits.count >= 6 else { return nil }
        let mcc = String(digits.prefix(3))
        let mnc = String(digits.dropFirst(3).prefix(2))
        let smsc = (try? await readSMSC(card: card)) ?? ""
        return USIMIdentity(imsi: digits, mcc: mcc, mnc: mnc, smsc: smsc)
    }

    /// Reads the default SMSC address from USIM EF_SMSP (6F42, record 1) per 3GPP TS 31.102 §4.2.28.
    private static func readSMSC(card: TKSmartCard) async throws -> String {
        let sel = try await transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x00, p2: 0x04, data: Data([0x6F, 0x42]), le: nil)
        guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else { return "" }

        // Try to parse record length from FCP tag 0x82 inside 0x62
        var recordLen = 0
        if sel.data.count >= 6 {
            let b = [UInt8](sel.data)
            var i = 0
            while i + 2 < b.count {
                if b[i] == 0x82 {
                    let l = Int(b[i + 1])
                    if l >= 4 && i + 2 + l <= b.count {
                        recordLen = (Int(b[i + 4]) << 8) | Int(b[i + 5])
                    }
                    break
                }
                i += 1
            }
        }
        let tryLens: [UInt8] = recordLen >= 28 && recordLen <= 255
            ? [UInt8(recordLen)]
            : [0x28, 0x20, 0x1C]

        var rec = Data()
        for le in tryLens {
            let r = try await transmit(card: card, cla: 0x00, ins: 0xB2, p1: 0x01, p2: 0x04, data: nil, le: Int(le))
            if r.sw == 0x9000, r.data.count >= 28 {
                rec = r.data
                break
            }
        }
        guard rec.count >= 28 else { return "" }

        let b = [UInt8](rec)
        let base = b.count - 28
        let paramIndicators = b[base]
        // Bit 2 (0x02) == 0 means TP-Service Centre Address is present
        guard (paramIndicators & 0x02) == 0 else { return "" }
        let scStart = base + 13
        guard scStart + 2 <= b.count else { return "" }
        let scLen = Int(b[scStart])
        guard scLen >= 2 && scLen <= 11 && scStart + 1 + scLen <= b.count else { return "" }
        let toa = b[scStart + 1]
        var num = ""
        for i in (scStart + 2)..<(scStart + 1 + scLen) {
            let low = b[i] & 0x0F
            let high = (b[i] >> 4) & 0x0F
            if low <= 9 { num.append(String(low)) }
            if high <= 9 { num.append(String(high)) }
        }
        guard !num.isEmpty else { return "" }
        let isIntl = ((toa >> 4) & 0x07) == 0x01
        return isIntl ? "+\(num)" : num
    }

    // MARK: - SGP.22 ES10b Notifications (BF28 / BF2B / BF30)

    private func loadNotificationsFromStorage() {
        guard let data = UserDefaults.standard.data(forKey: notificationsStorageKey),
              let decoded = try? JSONDecoder().decode([EUICCNotificationRecord].self, from: data) else {
            return
        }
        notifications = decoded.sorted { $0.seqNumber > $1.seqNumber }
    }

    private func saveNotificationsToStorage() {
        guard let encoded = try? JSONEncoder().encode(notifications) else { return }
        UserDefaults.standard.set(encoded, forKey: notificationsStorageKey)
    }

    private static func encodeUnsignedInt(_ value: UInt64) -> Data {
        if value == 0 { return Data([0x00]) }
        var v = value
        var bytes: [UInt8] = []
        while v > 0 {
            bytes.append(UInt8(v & 0xFF))
            v >>= 8
        }
        return Data(bytes.reversed())
    }

    func refreshNotifications() async {
        guard let slotName = connectedSlotName, !euiccInfo.eid.isEmpty else { return }
        isRefreshingNotifications = true
        lastError = nil
        defer { isRefreshingNotifications = false }

        do {
            let eid = euiccInfo.eid
            let fetched: [EUICCNotificationRecord] = try await withCardSession(slotName: slotName) { card, _ in
                let sel = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: nil)
                guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else {
                    throw EUICCError.selectISDRFailed(sel.sw)
                }
                let req = BERTLV.encode(tag: 0xBF28, value: Data())
                let resp = try await Self.sendES10(card: card, payload: req)
                let rootNodes = BERTLV.parse(resp)
                let listNode = rootNodes.first(where: { $0.tag == 0xBF28 })
                let metaContainer = listNode?.children.first(where: { $0.tag == 0xA0 }) ?? listNode
                var items: [EUICCNotificationRecord] = []
                for child in metaContainer?.children ?? [] where child.tag == 0xBF2F {
                    var seq: UInt64?
                    var op: EUICCNotificationOperation = .other
                    var addr = ""
                    var iccid = ""
                    for field in child.children {
                        switch field.tag {
                        case 0x80: seq = BERTLV.parseUnsignedInt(field.value)
                        case 0x81: op = EUICCNotificationOperation.from(bitString: field.value)
                        case 0x0C: addr = String(data: field.value, encoding: .utf8) ?? ""
                        case 0x5A: iccid = EUICCHelper.decodeICCID(field.value)
                        default: break
                        }
                    }
                    if let seq {
                        items.append(EUICCNotificationRecord(
                            eid: eid,
                            seqNumber: seq,
                            operation: op,
                            address: addr,
                            iccid: iccid,
                            status: .pending,
                            lastError: nil,
                            timestamp: Date(),
                            isOnCard: true
                        ))
                    }
                }
                return items
            }

            // Merge card notifications with local history (preserve sent/timestamp status)
            var merged = notifications
            let onCardIDs = Set(fetched.map(\.id))
            for idx in merged.indices where merged[idx].eid == eid && !onCardIDs.contains(merged[idx].id) {
                merged[idx].isOnCard = false
            }
            for item in fetched {
                if let idx = merged.firstIndex(where: { $0.id == item.id }) {
                    merged[idx].isOnCard = true
                    merged[idx].operation = item.operation
                    if !item.address.isEmpty { merged[idx].address = item.address }
                    if !item.iccid.isEmpty { merged[idx].iccid = item.iccid }
                } else {
                    merged.append(item)
                }
            }
            notifications = merged.sorted {
                if $0.timestamp != $1.timestamp { return $0.seqNumber > $1.seqNumber }
                return $0.seqNumber > $1.seqNumber
            }
            saveNotificationsToStorage()
            debugLogs.append("通知记录刷新完成：卡内 \(fetched.count) 条，本地共 \(notifications.count) 条")
        } catch {
            lastError = "读取通知记录失败：\(error.localizedDescription)"
            debugLogs.append("❌ 读取通知记录失败：\(error.localizedDescription)")
        }
    }

    func clearDebugLogs() {
        debugLogs = []
    }

    private func appendDebugLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        debugLogs.append("[\(f.string(from: Date()))] \(line)")
    }

    func sendNotification(_ record: EUICCNotificationRecord) async {
        guard let slotName = connectedSlotName else {
            lastError = "未连接读卡器"
            return
        }
        guard !record.address.isEmpty else {
            lastError = "通知缺少 SM-DP+ 地址"
            return
        }
        activeNotificationID = record.id
        defer { activeNotificationID = nil }

        es9Client.setLogHandler { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendDebugLog(msg)
            }
        }
        appendDebugLog("开始发送通知 #\(record.seqNumber) (\(record.operation.rawValue)) → \(record.address)")

        do {
            let (pendingTLV, modeUsed): (Data, String) = try await withCardSession(slotName: slotName) { card, _ in
                let sel = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: nil)
                guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else {
                    throw EUICCError.selectISDRFailed(sel.sw)
                }
                let search = BERTLV.encode(tag: 0xA0, children: [
                    BERTLV.encode(tag: 0x80, value: Self.encodeUnsignedInt(record.seqNumber))
                ])
                let reqBySeq = BERTLV.encode(tag: 0xBF2B, children: [search])
                let resp = try await Self.sendES10(card: card, payload: reqBySeq)
                let nodes = BERTLV.parse(resp)
                if let root = nodes.first(where: { $0.tag == 0xBF2B }),
                   let listNode = root.children.first(where: { $0.tag == 0xA0 }),
                   let notifNode = listNode.children.first {
                    return (BERTLV.encode(tag: notifNode.tag, value: notifNode.value), "BF2B(bySeq)")
                }

                // Fallback: fetch all pending notifications via BF2B 00 and locate matching seqNumber
                let reqAll = BERTLV.encode(tag: 0xBF2B, value: Data())
                let respAll = try await Self.sendES10(card: card, payload: reqAll)
                let allNodes = BERTLV.parse(respAll)
                if let rootAll = allNodes.first(where: { $0.tag == 0xBF2B }),
                   let listAll = rootAll.children.first(where: { $0.tag == 0xA0 }) {
                    for notifNode in listAll.children {
                        if let seqNode = notifNode.deepFirst(tag: 0x80),
                           BERTLV.parseUnsignedInt(seqNode.value) == record.seqNumber {
                            return (BERTLV.encode(tag: notifNode.tag, value: notifNode.value), "BF2B(all)")
                        }
                    }
                }

                if let root = nodes.first(where: { $0.tag == 0xBF2B }),
                   let errNode = root.children.first(where: { $0.tag == 0x81 }) {
                    let code = errNode.value.first ?? 0
                    throw EUICCError.es10Error("卡内取不出完整内容 (错误码 \(code))")
                }
                throw EUICCError.es10Error("卡内未找到通知 #\(record.seqNumber)")
            }

            appendDebugLog("已取出通知 #\(record.seqNumber) 载荷 \(pendingTLV.count)B（\(modeUsed)）")
            try await es9Client.handleNotification(smdpHost: record.address, pendingNotification: pendingTLV) { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.appendDebugLog(msg)
                }
            }
            if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                notifications[idx].status = .sent
                notifications[idx].lastError = nil
                saveNotificationsToStorage()
            }
            appendDebugLog("✅ 通知 #\(record.seqNumber) (\(record.operation.rawValue)) 已发给 \(record.address)")
        } catch {
            if let idx = notifications.firstIndex(where: { $0.id == record.id }) {
                let msg = error.localizedDescription
                notifications[idx].status = msg.contains("取不出") ? .unretrievable : .failed
                notifications[idx].lastError = msg
                saveNotificationsToStorage()
            }
            lastError = "发送通知 #\(record.seqNumber) 失败：\(error.localizedDescription)"
            appendDebugLog("❌ 发送通知 #\(record.seqNumber) 失败：\(error.localizedDescription)")
        }
    }

    func removeNotification(_ record: EUICCNotificationRecord) async {
        activeNotificationID = record.id
        defer { activeNotificationID = nil }

        if record.isOnCard, let slotName = connectedSlotName {
            do {
                _ = try await withCardSession(slotName: slotName) { card, _ in
                    let sel = try await Self.transmit(card: card, cla: 0x00, ins: 0xA4, p1: 0x04, p2: 0x00, data: Self.isdrAID, le: nil)
                    guard sel.sw == 0x9000 || (sel.sw & 0xFF00) == 0x6100 else {
                        throw EUICCError.selectISDRFailed(sel.sw)
                    }
                    let req = BERTLV.encode(tag: 0xBF30, children: [
                        BERTLV.encode(tag: 0x80, value: Self.encodeUnsignedInt(record.seqNumber))
                    ])
                    return try await Self.sendES10(card: card, payload: req)
                }
                debugLogs.append("已从卡内删除通知 #\(record.seqNumber)")
            } catch {
                debugLogs.append("⚠️ 从卡内删除通知 #\(record.seqNumber) 失败（仍清理本地记录）：\(error.localizedDescription)")
            }
        }
        notifications.removeAll { $0.id == record.id }
        saveNotificationsToStorage()
    }
}

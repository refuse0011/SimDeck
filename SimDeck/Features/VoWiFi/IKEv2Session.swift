import Foundation
import CryptoKit
import Network
import Security

enum USIMAuthResult {
    case success(res: Data, ck: Data, ik: Data)
    case syncFailure(auts: Data)
}

enum IKEv2SessionError: LocalizedError {
    case invalidResponse(String)
    case notifyError(String)
    case unsupportedEAP(String)
    case timeout(String)
    case missingTunnelConfig

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let msg): return "IKEv2 响应异常：\(msg)"
        case .notifyError(let msg): return "ePDG 拒绝：\(msg)"
        case .unsupportedEAP(let msg): return "EAP-AKA 异常：\(msg)"
        case .timeout(let msg): return "等待 ePDG 响应超时：\(msg)"
        case .missingTunnelConfig: return "ePDG 未下发内网 IP 或 P-CSCF 地址"
        }
    }
}

final class IKEv2Session {
    typealias LogHandler = (String) -> Void
    typealias USIMAuthProvider = (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult

    private let serverIP: String
    private let port: UInt16
    private let identity: USIMIdentity
    private let customIMEI: String
    private let apn: String
    private let log: LogHandler
    private let usimAuth: USIMAuthProvider

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.example.simdeck.ikev2session")

    private var spiI = Data()
    private var spiR = Data(repeating: 0, count: 8)
    private var nonceI = Data()
    private var nonceR = Data()
    private var initRequestBytes = Data()
    private var initResponseBytes = Data()
    private var keys: IKEv2Keys?
    private var messageID: UInt32 = 0
    private var initiatorESPSPI = Data()

    private var lastIDiBody = Data()
    private var lastMSK = Data()

    // Single continuous ESP receive pump so timed-out calls never leave zombie receiveMessage callbacks
    private let espLock = NSLock()
    private var espPumpStarted = false
    private var espBuffer: [Data] = []
    private var espWaiter: ((Data) -> Void)?
    private var incomingESPHandler: (@Sendable (Data) -> Void)?
    private var onConnectionClosed: (@Sendable (String) -> Void)?

    func setConnectionClosedHandler(_ handler: (@Sendable (String) -> Void)?) {
        espLock.lock()
        onConnectionClosed = handler
        espLock.unlock()
    }

    func setIncomingESPHandler(_ handler: (@Sendable (Data) -> Void)?) {
        espLock.lock()
        incomingESPHandler = handler
        let pending = espBuffer
        if handler != nil {
            espBuffer.removeAll()
        }
        espLock.unlock()
        if let handler, !pending.isEmpty {
            for pkt in pending { handler(pkt) }
        }
        if let conn = self.connection, handler != nil {
            ensureESPPump(conn: conn)
        }
    }

    /// Sends an RFC 3948 NAT-T keepalive packet (single byte 0xFF) over UDP/4500.
    func sendNATKeepalive() {
        guard port == 4500, let conn = self.connection else { return }
        conn.send(content: Data([0xFF]), completion: .contentProcessed { _ in })
    }

    init(
        serverIP: String,
        port: UInt16 = 4500,
        identity: USIMIdentity,
        customIMEI: String = "",
        apn: String = "ims",
        usimAuth: @escaping USIMAuthProvider,
        log: @escaping LogHandler
    ) {
        self.serverIP = serverIP
        self.port = port
        self.identity = identity
        self.customIMEI = customIMEI.filter(\.isNumber)
        let cleanAPN = apn.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apn = cleanAPN.isEmpty ? "ims" : cleanAPN
        self.usimAuth = usimAuth
        self.log = log
    }

    func establishTunnel() async throws -> UserspaceESPTunnel {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw IKEv2SessionError.invalidResponse("无效端口 \(port)")
        }

        let conn = NWConnection(host: NWEndpoint.Host(serverIP), port: nwPort, using: .udp)
        self.connection = conn

        try await waitReady(conn: conn)

        // 1. IKE_SA_INIT with ECP-256 (DH Group 19)
        spiI = randomBytes(8)
        nonceI = randomBytes(32)
        initiatorESPSPI = randomBytes(4)

        let privKey = P256.KeyAgreement.PrivateKey()
        let pubRaw = privKey.publicKey.rawRepresentation // 64 bytes: X || Y

        let saInitPacket = buildSAInitRequest(publicKeyXY: pubRaw, dhGroup: 19)
        initRequestBytes = saInitPacket
        log("→ 发送 IKE_SA_INIT (宽套件: AES/3DES + SHA256/384/SHA1 + DH 19/20/14/5/2) 至 \(serverIP):\(port)")

        let saInitResp = try await exchange(conn: conn, packet: wrapNATT(saInitPacket), label: "IKE_SA_INIT")
        initResponseBytes = saInitResp

        guard saInitResp.count >= 28 else {
            throw IKEv2SessionError.invalidResponse("IKE_SA_INIT 长度不足 (\(saInitResp.count)B)")
        }

        spiR = saInitResp.subdata(in: 8..<16)
        var finalSAInitResp = saInitResp
        var activeDHGroup: UInt16 = 19
        var priv256: P256.KeyAgreement.PrivateKey? = privKey
        var priv384: P384.KeyAgreement.PrivateKey? = nil
        var privMODP: MODPDHKeyPair? = nil
        var activeCookie: Data? = nil
        var activePubBytes: Data = pubRaw

        var payloads = parsePayloads(from: finalSAInitResp)

        // Handle COOKIE (16390) and INVALID_KE_PAYLOAD (17) in any order (up to 3 retries)
        for _ in 0..<3 {
            var didRetry = false

            if let cookieNotify = payloads.first(where: { $0.type == 41 && $0.body.count >= 4 && readUInt16($0.body, at: 2) == 16390 }) {
                let cookieVal = cookieNotify.body.subdata(in: 4..<cookieNotify.body.count)
                if activeCookie != cookieVal {
                    activeCookie = cookieVal
                    log("ℹ️ ePDG 要求携带 COOKIE (16390, \(cookieVal.count)B)，自动重发 IKE_SA_INIT…")
                    let retryPkt = buildSAInitRequest(publicKeyXY: activePubBytes, dhGroup: activeDHGroup, cookie: activeCookie)
                    initRequestBytes = retryPkt
                    finalSAInitResp = try await exchange(conn: conn, packet: wrapNATT(retryPkt), label: "IKE_SA_INIT(COOKIE)")
                    initResponseBytes = finalSAInitResp
                    if finalSAInitResp.count >= 16 { spiR = finalSAInitResp.subdata(in: 8..<16) }
                    payloads = parsePayloads(from: finalSAInitResp)
                    didRetry = true
                }
            }

            if !didRetry,
               let invalidKE = payloads.first(where: { $0.type == 41 && $0.body.count >= 6 && readUInt16($0.body, at: 2) == 17 }) {
                let wantedDH = readUInt16(invalidKE.body, at: 4)
                log("ℹ️ ePDG 要求切换 DH Group \(wantedDH)")
                if wantedDH == 20 {
                    let p384 = P384.KeyAgreement.PrivateKey()
                    priv384 = p384; priv256 = nil; privMODP = nil
                    activeDHGroup = 20
                    activePubBytes = p384.publicKey.rawRepresentation
                } else if wantedDH == 2 || wantedDH == 5 || wantedDH == 14 {
                    guard let kp = MODPDHKeyPair.generate(group: wantedDH) else {
                        throw IKEv2SessionError.invalidResponse("生成 DH Group \(wantedDH) 密钥失败")
                    }
                    privMODP = kp; priv256 = nil; priv384 = nil
                    activeDHGroup = wantedDH
                    activePubBytes = kp.publicKeyBytes
                } else {
                    throw IKEv2SessionError.notifyError("INVALID_KE_PAYLOAD (17) — ePDG 要求 DH Group \(wantedDH)")
                }
                let retryPkt = buildSAInitRequest(publicKeyXY: activePubBytes, dhGroup: activeDHGroup, cookie: activeCookie)
                initRequestBytes = retryPkt
                log("→ 自动重试 IKE_SA_INIT (DH Group \(wantedDH))…")
                finalSAInitResp = try await exchange(conn: conn, packet: wrapNATT(retryPkt), label: "IKE_SA_INIT(DH\(wantedDH))")
                initResponseBytes = finalSAInitResp
                if finalSAInitResp.count >= 16 { spiR = finalSAInitResp.subdata(in: 8..<16) }
                payloads = parsePayloads(from: finalSAInitResp)
                didRetry = true
            }

            if !didRetry { break }
        }

        for p in payloads where p.type == 41 {
            if let errMsg = fatalNotifyDescription(p.body) {
                throw IKEv2SessionError.notifyError(errMsg)
            }
            if let note = infoNotifyDescription(p.body) {
                log("   Notify: \(note)")
            }
        }

        guard let kePayload = payloads.first(where: { $0.type == 34 }), kePayload.body.count >= 4 else {
            throw IKEv2SessionError.invalidResponse("缺少 KE 载荷")
        }
        let dhGroup = readUInt16(kePayload.body, at: 0)
        let peerPubRaw = kePayload.body.subdata(in: 4..<kePayload.body.count)

        guard let nrPayload = payloads.first(where: { $0.type == 40 }) else {
            throw IKEv2SessionError.invalidResponse("缺少 Nonce(Nr) 载荷")
        }
        nonceR = nrPayload.body

        let sharedBytes: Data
        if activeDHGroup == 19, dhGroup == 19, peerPubRaw.count == 64, let pk = priv256 {
            let peerPub = try P256.KeyAgreement.PublicKey(rawRepresentation: peerPubRaw)
            sharedBytes = try pk.sharedSecretFromKeyAgreement(with: peerPub).withUnsafeBytes { Data($0) }
        } else if activeDHGroup == 20, dhGroup == 20, peerPubRaw.count == 96, let pk = priv384 {
            let peerPub = try P384.KeyAgreement.PublicKey(rawRepresentation: peerPubRaw)
            sharedBytes = try pk.sharedSecretFromKeyAgreement(with: peerPub).withUnsafeBytes { Data($0) }
        } else if let kp = privMODP, activeDHGroup == dhGroup {
            sharedBytes = kp.computeSharedSecret(peerPublicBytes: peerPubRaw)
        } else {
            throw IKEv2SessionError.invalidResponse("ePDG 返回 DH Group \(dhGroup) (长度 \(peerPubRaw.count)B)，与请求不匹配")
        }

        guard let saPayload = payloads.first(where: { $0.type == 33 }) else {
            throw IKEv2SessionError.invalidResponse("缺少 SA 载荷")
        }
        let chosenSuite = parseChosenSASuite(from: saPayload.body)
        log("   协商套件: \(chosenSuite.summary)")

        let derived = IKEv2Keys.derive(
            suite: chosenSuite,
            sharedSecret: sharedBytes,
            nonceI: nonceI,
            nonceR: nonceR,
            spiI: spiI,
            spiR: spiR
        )
        self.keys = derived
        log("✅ IKE_SA_INIT 完成！SPIr=\(hex(spiR))，已完成 DH Group \(activeDHGroup) 密钥派生")

        // 2. IKE_AUTH #1 (IDi + IDr + CP + SAi2 + TSi + TSr)
        let nai = identity.eapAKANAI
        lastIDiBody = Data([0x03, 0x00, 0x00, 0x00]) + Data(nai.utf8) // ID_RFC822_ADDR
        let idrBody = Data([0x02, 0x00, 0x00, 0x00]) + Data(apn.utf8) // ID_FQDN = APN (default "ims")

        var auth1Inner: [(UInt8, Data)] = [
            (35, lastIDiBody),              // IDi
            (36, idrBody),                  // IDr
            (47, buildCFGRequest()),        // CP(CFG_REQUEST)
            (33, buildESPSAProposal()),     // SAi2
            (44, buildAllIPv4TS()),         // TSi
            (45, buildAllIPv4TS())          // TSr
        ]
        // Optional 3GPP DEVICE_IDENTITY (Notify 41101) with BCD IMEI if configured
        if customIMEI.count == 15, let devIdNotify = buildDeviceIdentityNotify(imei: customIMEI) {
            auth1Inner.append((41, devIdNotify))
            log("   附带 DEVICE_IDENTITY (IMEI …\(customIMEI.suffix(4)))")
        }
        var respPayloads = try await sendEncryptedIKEAuth(conn: conn, keys: derived, inner: auth1Inner, label: "IKE_AUTH #1")

        // 3. EAP-AKA challenge loop
        var akaKeys: EAPAKACrypto?
        var authLoop = 0
        var gotEAPSuccess = false

        while authLoop < 8 {
            authLoop += 1
            for p in respPayloads where p.type == 41 {
                if let errMsg = fatalNotifyDescription(p.body) {
                    throw IKEv2SessionError.notifyError(errMsg)
                }
            }

            guard let eapPayload = respPayloads.first(where: { $0.type == 48 }) else {
                throw IKEv2SessionError.invalidResponse("ePDG 未返回 EAP 载荷")
            }
            let eap = eapPayload.body
            guard eap.count >= 4 else {
                throw IKEv2SessionError.unsupportedEAP("EAP 报文过短")
            }

            let eapCode = eap[0]
            let eapId = eap[1]

            if eapCode == 3 {
                // EAP-Success
                log("✅ 收到 EAP-Success！")
                gotEAPSuccess = true
                break
            }
            if eapCode == 4 {
                throw IKEv2SessionError.unsupportedEAP("ePDG 返回 EAP-Failure")
            }
            guard eapCode == 1, eap.count >= 5 else {
                throw IKEv2SessionError.unsupportedEAP("未知 EAP code=\(eapCode) len=\(eap.count)")
            }

            let eapType = eap[4]
            // RFC 3748 EAP-Request/Identity (type=1) — used by Lebara UK (23487) etc.
            if eapType == 1 {
                log("→ 收到 EAP-Request/Identity，回复 NAI…")
                var idResp = Data([2, eapId])
                let totalLen = 5 + nai.utf8.count
                idResp.append(contentsOf: [UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF), 1])
                idResp.append(Data(nai.utf8))
                respPayloads = try await sendEncryptedIKEAuth(
                    conn: conn,
                    keys: derived,
                    inner: [(48, idResp)],
                    label: "IKE_AUTH #\(authLoop + 1) (EAP-Identity)"
                )
                continue
            }

            guard eap.count >= 8 else {
                throw IKEv2SessionError.unsupportedEAP("EAP-AKA 报文过短 (len=\(eap.count))")
            }
            let subtype = eap[5]
            guard eapType == 23 else {
                throw IKEv2SessionError.unsupportedEAP("期望 EAP-AKA (23)，实际收到 type=\(eapType)")
            }

            if subtype == 5 {
                // AKA-Identity (RFC 4187 §9.5): respond with AT_IDENTITY (type=14) containing NAI
                log("→ 收到 EAP-AKA Identity 请求，回复 AT_IDENTITY…")
                let idResp = buildAKAIdentityResponse(eapId: eapId, identity: nai)
                respPayloads = try await sendEncryptedIKEAuth(
                    conn: conn,
                    keys: derived,
                    inner: [(48, idResp)],
                    label: "IKE_AUTH #\(authLoop + 1) (AKA-Identity Resp)"
                )
            } else if subtype == 1 {
                // AKA-Challenge
                let attrs = parseEAPAttributes(from: eap.subdata(in: 8..<eap.count))
                let attrTypes = attrs.map { String($0.type) }.joined(separator: "/")
                log("→ 收到 EAP-AKA Challenge (属性 \(attrTypes))，正在调用 USB 卡槽 USIM AUTHENTICATE…")
                guard let randAttr = attrs.first(where: { $0.type == 1 }), randAttr.value.count >= 18,
                      let autnAttr = attrs.first(where: { $0.type == 2 }), autnAttr.value.count >= 18 else {
                    throw IKEv2SessionError.unsupportedEAP("AKA-Challenge 缺少 AT_RAND 或 AT_AUTN")
                }

                let rand = randAttr.value.subdata(in: 2..<18)
                let autn = autnAttr.value.subdata(in: 2..<18)
                let checkcodeAttr = attrs.first(where: { $0.type == 134 })

                let authRes = try await usimAuth(rand, autn)
                switch authRes {
                case .success(let res, let ck, let ik):
                    log("✅ USIM 鉴权成功！RES=\(res.count)B CK=\(ck.count)B IK=\(ik.count)B")
                    let derivedAKA = EAPAKACrypto.deriveKeys(identity: nai, ik: ik, ck: ck)
                    akaKeys = derivedAKA
                    lastMSK = derivedAKA.msk

                    let eapResp = buildAKAChallengeResponse(
                        eapId: eapId,
                        res: res,
                        kAut: derivedAKA.kAut,
                        checkcodeValue: checkcodeAttr?.value
                    )
                    if checkcodeAttr != nil {
                        log("   回传 AT_CHECKCODE (134)")
                    }
                    respPayloads = try await sendEncryptedIKEAuth(
                        conn: conn,
                        keys: derived,
                        inner: [(48, eapResp)],
                        label: "IKE_AUTH #\(authLoop + 1) (AKA-Challenge Resp)"
                    )
                case .syncFailure(let auts):
                    log("ℹ️ USIM SQN 不同步，发送 AKA-Synchronization-Failure (AUTS)…")
                    let syncResp = buildAKASyncFailure(eapId: eapId, auts: auts)
                    respPayloads = try await sendEncryptedIKEAuth(
                        conn: conn,
                        keys: derived,
                        inner: [(48, syncResp)],
                        label: "IKE_AUTH #\(authLoop + 1) (AKA-SyncFail)"
                    )
                }
            } else if subtype == 12 {
                // AKA-Notification (RFC 4187 §9.10)
                let attrs = parseEAPAttributes(from: eap.subdata(in: 8..<eap.count))
                let codeStr = attrs.first(where: { $0.type == 12 }).flatMap { attr -> String? in
                    guard attr.value.count >= 2 else { return nil }
                    let nCode = readUInt16(attr.value, at: 0)
                    return "\(nCode)"
                } ?? "unknown"
                throw IKEv2SessionError.unsupportedEAP("收到 AKA-Notification (code=\(codeStr))")
            } else {
                throw IKEv2SessionError.unsupportedEAP("未支持的 EAP-AKA subtype=\(subtype)")
            }
        }

        guard gotEAPSuccess, let _ = akaKeys, lastMSK.count >= 32 else {
            throw IKEv2SessionError.unsupportedEAP("未完成 EAP-AKA 认证")
        }

        // 4. Final IKE_AUTH with AUTH payload derived from MSK[0..<32]
        let authPayload = computeEAPAuthPayload(msk: lastMSK, skPi: derived.skPi, idiBody: lastIDiBody)
        let finalResp = try await sendEncryptedIKEAuth(
            conn: conn,
            keys: derived,
            inner: [(39, authPayload)],
            label: "IKE_AUTH (Final AUTH)"
        )

        for p in finalResp where p.type == 41 {
            let nCode = p.body.count >= 4 ? readUInt16(p.body, at: 2) : 0
            let nData = p.body.count > 4 ? hex(p.body.subdata(in: 4..<p.body.count)) : ""
            log("   Final Notify: code=\(nCode) data=\(nData.isEmpty ? "<empty>" : nData)")
        }
        for p in finalResp where p.type == 41 {
            if let errMsg = fatalNotifyDescription(p.body) {
                throw IKEv2SessionError.notifyError(errMsg)
            }
        }

        // 5. Parse CFG_REPLY (inner IPv4 + DNS + P-CSCF) and SAr2 (ESP SPI)
        var innerIPv4 = ""
        var innerIPv6 = ""
        var dns: [String] = []
        var pcscf: [String] = []
        var pcscf6: [String] = []
        var responderESPSPI = Data(repeating: 0, count: 4)

        if let cp = finalResp.first(where: { $0.type == 47 }) {
            let cfg = parseCFGReply(cp.body)
            innerIPv4 = cfg.innerIPv4
            innerIPv6 = cfg.innerIPv6
            dns = cfg.dns
            pcscf = cfg.pcscf
            pcscf6 = cfg.pcscf6
            log("   CP 属性: \(cfg.summary)")
        } else {
            log("   CP 属性: <missing>")
        }
        var espSuite = NegotiatedSuite(encrKeyBytes: chosenSuite.encrKeyBytes, prfAlg: chosenSuite.prfAlg, integAlg: chosenSuite.integAlg)
        if let sa2 = finalResp.first(where: { $0.type == 33 }), sa2.body.count >= 12 {
            log("   SAr2 raw: \(hex(sa2.body))")
            if sa2.body[6] == 4 {
                responderESPSPI = sa2.body.subdata(in: 8..<12)
            }
            espSuite = parseChosenSASuite(from: sa2.body)
        }
        if let tsi = finalResp.first(where: { $0.type == 44 }) {
            log("   TSi raw: \(hex(tsi.body))")
        }
        if let tsr = finalResp.first(where: { $0.type == 45 }) {
            log("   TSr raw: \(hex(tsr.body))")
        }

        let childKeys = derived.deriveChildSAKeys(
            nonceI: nonceI,
            nonceR: nonceR,
            espEncBytes: espSuite.encrKeyBytes,
            espIntBytes: espSuite.integKeyBytes
        )
        let espSuiteStr = "\(espSuite.encrKeyBytes == 16 ? "AES-128-CBC" : "AES-256-CBC") / \(espSuite.integAlg == 2 ? "HMAC-SHA1-96" : (espSuite.integAlg == 13 ? "HMAC-SHA384-192" : "HMAC-SHA256-128"))"
        log("✅ ESP 隧道建立成功！套件=\(espSuiteStr)  SPIout=\(hex(responderESPSPI)) SPIin=\(hex(initiatorESPSPI))")
        if !innerIPv4.isEmpty || !pcscf.isEmpty {
            log("   内网 IPv4=\(innerIPv4.isEmpty ? "—" : innerIPv4)  P-CSCF=\(pcscf.joined(separator: ", "))")
        }
        if !innerIPv6.isEmpty || !pcscf6.isEmpty {
            log("   内网 IPv6=\(innerIPv6.isEmpty ? "—" : innerIPv6)  P-CSCF6=\(pcscf6.joined(separator: ", "))")
        }

        return UserspaceESPTunnel(
            initiatorSPI: initiatorESPSPI,
            responderSPI: responderESPSPI,
            encKeyOut: childKeys.encI,
            intKeyOut: childKeys.intI,
            encKeyIn: childKeys.encR,
            intKeyIn: childKeys.intR,
            integAlg: espSuite.integAlg,
            innerIPv4: innerIPv4,
            innerIPv6: innerIPv6,
            pcscfAddresses: pcscf,
            pcscfIPv6Addresses: pcscf6,
            dnsAddresses: dns
        )
    }

    func sendESPPackets(tunnel: UserspaceESPTunnel, ipPackets: [Data], nextHeader: UInt8 = 4, label: String) async throws {
        guard let conn = self.connection else {
            throw IKEv2SessionError.invalidResponse("ESP UDP 通道已关闭")
        }
        for (i, pkt) in ipPackets.enumerated() {
            let espOut = try tunnel.encapsulate(ipPacket: pkt, nextHeader: nextHeader)
            log("   [ESP TX \(i + 1)/\(ipPackets.count)] \(label) raw=\(pkt.count)B esp=\(espOut.count)B nh=\(nextHeader)")
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                conn.send(content: espOut, completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: err) }
                    else { cont.resume() }
                })
            }
        }
    }

    /// Low-overhead, non-logging ESP sender for real-time RTP media frames (50 pkt/s).
    func sendESPDatagramQuiet(tunnel: UserspaceESPTunnel, ipPacket: Data, nextHeader: UInt8) {
        guard let conn = self.connection,
              let espOut = try? tunnel.encapsulate(ipPacket: ipPacket, nextHeader: nextHeader) else {
            return
        }
        conn.send(content: espOut, completion: .contentProcessed { _ in })
    }

    private func ensureESPPump(conn: NWConnection) {
        espLock.lock()
        let already = espPumpStarted
        espPumpStarted = true
        espLock.unlock()
        guard !already else { return }

        @Sendable func pumpNext() {
            conn.receiveMessage { [weak self] data, _, _, recvErr in
                guard let self else { return }
                if let recvErr {
                    self.log("   [ESP RX err] \(recvErr.localizedDescription)")
                    self.espLock.lock()
                    let cb = self.onConnectionClosed
                    self.onConnectionClosed = nil
                    self.espLock.unlock()
                    cb?(recvErr.localizedDescription)
                    return
                }
                guard let data else {
                    pumpNext()
                    return
                }
                // Skip IKE keepalive / non-ESP packets (4-byte zero marker or 1-byte 0xFF)
                if data.count <= 1 || (data.count >= 4 && data.prefix(4) == Data([0, 0, 0, 0])) {
                    pumpNext()
                    return
                }
                // Skip per-packet [ESP RX] logging for small RTP media frames (~100-200B, 50 pkt/s)
                if data.count > 220 {
                    self.log("   [ESP RX] len=\(data.count)B SPI=\(data.prefix(4).map { String(format: "%02X", $0) }.joined())")
                }
                self.espLock.lock()
                if let waiter = self.espWaiter {
                    self.espWaiter = nil
                    self.espLock.unlock()
                    waiter(data)
                } else if let handler = self.incomingESPHandler {
                    self.espLock.unlock()
                    handler(data)
                } else {
                    self.espBuffer.append(data)
                    self.espLock.unlock()
                }
                pumpNext()
            }
        }
        pumpNext()
    }

    func receiveESPPacket(tunnel: UserspaceESPTunnel, label: String, timeout: Double = 6.0) async throws -> Data {
        guard let conn = self.connection else {
            throw IKEv2SessionError.invalidResponse("ESP UDP 通道已关闭")
        }
        ensureESPPump(conn: conn)

        let espIn: Data = try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var done = false
            @Sendable func finish(_ res: Result<Data, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: res)
            }

            self.espLock.lock()
            if !self.espBuffer.isEmpty {
                let pkt = self.espBuffer.removeFirst()
                self.espLock.unlock()
                finish(.success(pkt))
                return
            }
            self.espWaiter = { pkt in
                finish(.success(pkt))
            }
            self.espLock.unlock()

            queue.asyncAfter(deadline: .now() + timeout) {
                self.espLock.lock()
                self.espWaiter = nil
                self.espLock.unlock()
                finish(.failure(IKEv2SessionError.timeout("\(label) (无回包)")))
            }
        }
        let decapped = try tunnel.decapsulate(espPacket: espIn)
        log("   [ESP OK] decap=\(decapped.payload.count)B nextHdr=\(decapped.nextHeader)")
        return decapped.payload
    }

    func exchangeESP(tunnel: UserspaceESPTunnel, ipPacket: Data, label: String, timeout: Double = 6.0) async throws -> Data {
        guard let conn = self.connection else {
            throw IKEv2SessionError.invalidResponse("ESP UDP 通道已关闭")
        }
        let espOut = try tunnel.encapsulate(ipPacket: ipPacket, nextHeader: 4)
        log("   [ESP TX] \(label) raw=\(ipPacket.count)B esp=\(espOut.count)B SPI=\(hex(tunnel.responderSPI))")
        let espIn = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let lock = NSLock()
            var done = false
            @Sendable func finish(_ res: Result<Data, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: res)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(IKEv2SessionError.timeout("\(label) (ESP TX \(espOut.count)B 无回包)")))
            }
            @Sendable func readNext() {
                conn.receiveMessage { data, _, _, recvErr in
                    if let recvErr { finish(.failure(recvErr)); return }
                    guard let data else {
                        finish(.failure(IKEv2SessionError.invalidResponse("收到空 ESP 响应")))
                        return
                    }
                    // Skip IKE keepalive / non-ESP packets (4-byte zero marker or 1-byte 0xFF)
                    if data.count <= 1 || (data.count >= 4 && data.prefix(4) == Data([0, 0, 0, 0])) {
                        self.log("   [ESP RX skip] len=\(data.count)B")
                        readNext()
                        return
                    }
                    // Skip per-packet [ESP RX] logging for small RTP media frames (~100-200B, 50 pkt/s)
                    if data.count > 220 {
                        self.log("   [ESP RX] len=\(data.count)B SPI=\(data.prefix(4).map { String(format: "%02X", $0) }.joined())")
                    }
                    finish(.success(data))
                }
            }
            conn.send(content: espOut, completion: .contentProcessed { sendErr in
                if let sendErr { finish(.failure(sendErr)); return }
                readNext()
            })
        }
        let decapped = try tunnel.decapsulate(espPacket: espIn)
        log("   [ESP OK] decap=\(decapped.payload.count)B nextHdr=\(decapped.nextHeader)")
        return decapped.payload
    }

    func close() {
        connection?.cancel()
        connection = nil
    }

    // MARK: - Encrypted IKE_AUTH helper

    private func sendEncryptedIKEAuth(
        conn: NWConnection,
        keys: IKEv2Keys,
        inner: [(UInt8, Data)],
        label: String
    ) async throws -> [(type: UInt8, body: Data)] {
        messageID &+= 1
        let firstType = inner.first?.0 ?? 0

        var plaintext = Data()
        for i in 0..<inner.count {
            let nextType: UInt8 = (i + 1 < inner.count) ? inner[i + 1].0 : 0
            let body = inner[i].1
            let len = 4 + body.count
            plaintext.append(contentsOf: [nextType, 0x00, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            plaintext.append(body)
        }

        // RFC 7296 padding
        let padLen = (16 - ((plaintext.count + 1) % 16)) % 16
        if padLen > 0 { plaintext.append(Data(repeating: 0, count: padLen)) }
        plaintext.append(UInt8(padLen))

        let iv = randomBytes(16)
        let cipher = try AESCBCHelper.encrypt(data: plaintext, key: keys.skEi, iv: iv)
        let icvLen = keys.suite.icvBytes

        let skPayloadLen = 4 + iv.count + cipher.count + icvLen
        let totalLen = 28 + skPayloadLen

        var msg = Data()
        msg.append(spiI)
        msg.append(spiR)
        msg.append(contentsOf: [
            46,   // SK
            0x20, // v2.0
            35,   // IKE_AUTH
            0x08, // Initiator
            UInt8((messageID >> 24) & 0xFF),
            UInt8((messageID >> 16) & 0xFF),
            UInt8((messageID >> 8) & 0xFF),
            UInt8(messageID & 0xFF),
            UInt8((totalLen >> 24) & 0xFF),
            UInt8((totalLen >> 16) & 0xFF),
            UInt8((totalLen >> 8) & 0xFF),
            UInt8(totalLen & 0xFF),
            firstType, 0x00,
            UInt8((skPayloadLen >> 8) & 0xFF),
            UInt8(skPayloadLen & 0xFF)
        ])
        msg.append(iv)
        msg.append(cipher)
        let icv = IKEv2Keys.computeICV(alg: keys.suite.integAlg, key: keys.skAi, data: msg)
        msg.append(icv)

        log("→ 发送 \(label) (mid=\(messageID), \(msg.count)B)")
        let resp = try await exchange(conn: conn, packet: wrapNATT(msg), label: label)
        return try decryptSKResponse(resp, keys: keys)
    }

    private func decryptSKResponse(_ packet: Data, keys: IKEv2Keys) throws -> [(type: UInt8, body: Data)] {
        let icvLen = keys.suite.icvBytes
        guard packet.count >= 28 + 4 + 16 + 16 + icvLen else {
            throw IKEv2SessionError.invalidResponse("SK 响应过短 (\(packet.count)B)")
        }
        guard packet[16] == 46 else {
            // Unencrypted error notify
            let plain = parsePayloads(from: packet)
            if let n = plain.first(where: { $0.type == 41 }), let err = fatalNotifyDescription(n.body) {
                throw IKEv2SessionError.notifyError(err)
            }
            let preview = packet.prefix(28).map { String(format: "%02X", $0) }.joined(separator: " ")
            throw IKEv2SessionError.invalidResponse("收到非加密载荷 next=\(packet[16]) hdr=\(preview)")
        }

        let authPart = packet.prefix(packet.count - icvLen)
        let icv = packet.suffix(icvLen)
        let expected = IKEv2Keys.computeICV(alg: keys.suite.integAlg, key: keys.skAr, data: authPart)
        guard icv == expected else {
            throw IKEv2CryptoError.icvMismatch
        }

        let firstInnerType = packet[28]
        let iv = authPart.subdata(in: 32..<48)
        let ciphertext = authPart.subdata(in: 48..<authPart.count)
        let plaintext = try AESCBCHelper.decrypt(data: ciphertext, key: keys.skEr, iv: iv)
        guard let padLen = plaintext.last else {
            throw IKEv2CryptoError.invalidPadding
        }
        let innerLen = plaintext.count - 1 - Int(padLen)
        guard innerLen >= 0 else {
            throw IKEv2CryptoError.invalidPadding
        }
        let innerBytes = plaintext.prefix(innerLen)
        return parsePayloadChain(firstType: firstInnerType, data: Data(innerBytes), startOffset: 0)
    }

    // MARK: - Packet builders

    private func buildSAInitRequest(publicKeyXY: Data, dhGroup: UInt16 = 19, cookie: Data? = nil) -> Data {
        // Broad 3GPP-compatible proposal #1: AES-256/128-CBC + 3DES + PRF-SHA256/384/SHA1 + INTEG-SHA256/384/SHA1 + DH 19/20/14/5/2
        let transforms: [[UInt8]] = [
            [0x03, 0x00, 0x00, 0x0C, 0x01, 0x00, 0x00, 0x0C, 0x80, 0x0E, 0x01, 0x00], // ENCR AES-CBC-256
            [0x03, 0x00, 0x00, 0x0C, 0x01, 0x00, 0x00, 0x0C, 0x80, 0x0E, 0x00, 0x80], // ENCR AES-CBC-128
            [0x03, 0x00, 0x00, 0x08, 0x01, 0x00, 0x00, 0x03],                         // ENCR 3DES
            [0x03, 0x00, 0x00, 0x08, 0x02, 0x00, 0x00, 0x05],                         // PRF HMAC-SHA2-256
            [0x03, 0x00, 0x00, 0x08, 0x02, 0x00, 0x00, 0x06],                         // PRF HMAC-SHA2-384
            [0x03, 0x00, 0x00, 0x08, 0x02, 0x00, 0x00, 0x02],                         // PRF HMAC-SHA1
            [0x03, 0x00, 0x00, 0x08, 0x03, 0x00, 0x00, 0x0C],                         // INTEG HMAC-SHA2-256-128
            [0x03, 0x00, 0x00, 0x08, 0x03, 0x00, 0x00, 0x0D],                         // INTEG HMAC-SHA2-384-192
            [0x03, 0x00, 0x00, 0x08, 0x03, 0x00, 0x00, 0x02],                         // INTEG HMAC-SHA1-96
            [0x03, 0x00, 0x00, 0x08, 0x04, 0x00, 0x00, 0x13],                         // DH Group 19 (ECP-256)
            [0x03, 0x00, 0x00, 0x08, 0x04, 0x00, 0x00, 0x14],                         // DH Group 20 (ECP-384)
            [0x03, 0x00, 0x00, 0x08, 0x04, 0x00, 0x00, 0x0E],                         // DH Group 14 (MODP-2048)
            [0x03, 0x00, 0x00, 0x08, 0x04, 0x00, 0x00, 0x05],                         // DH Group 5 (MODP-1536)
            [0x00, 0x00, 0x00, 0x08, 0x04, 0x00, 0x00, 0x02]                          // DH Group 2 (MODP-1024)
        ]
        var prop = Data()
        let propLen = 8 + transforms.reduce(0) { $0 + $1.count }
        prop.append(contentsOf: [0x00, 0x00, UInt8((propLen >> 8) & 0xFF), UInt8(propLen & 0xFF)])
        prop.append(contentsOf: [0x01, 0x01, 0x00, UInt8(transforms.count)])
        for t in transforms { prop.append(contentsOf: t) }

        var sa = Data()
        let saLen = 4 + prop.count
        sa.append(contentsOf: [34, 0x00, UInt8((saLen >> 8) & 0xFF), UInt8(saLen & 0xFF)])
        sa.append(prop)

        var ke = Data()
        let keLen = 8 + publicKeyXY.count
        ke.append(contentsOf: [40, 0x00, UInt8((keLen >> 8) & 0xFF), UInt8(keLen & 0xFF)])
        ke.append(contentsOf: [UInt8((dhGroup >> 8) & 0xFF), UInt8(dhGroup & 0xFF), 0x00, 0x00])
        ke.append(publicKeyXY)

        var ni = Data()
        let niLen = 4 + nonceI.count
        ni.append(contentsOf: [41, 0x00, UInt8((niLen >> 8) & 0xFF), UInt8(niLen & 0xFF)]) // next = Notify (41)
        ni.append(nonceI)

        // RFC 7296 §2.23 NAT_DETECTION_SOURCE_IP (16388) & NAT_DETECTION_DESTINATION_IP (16389)
        let natSrcHash = Data(Insecure.SHA1.hash(data: spiI + Data(repeating: 0, count: 8) + Data([10, 0, 0, 1, UInt8(port >> 8), UInt8(port & 0xFF)])))
        let natDstHash = Data(Insecure.SHA1.hash(data: spiI + Data(repeating: 0, count: 8) + Data([1, 1, 1, 1, UInt8(port >> 8), UInt8(port & 0xFF)])))
        let natSrcLen = 8 + natSrcHash.count
        var natSrc = Data([41, 0x00, UInt8((natSrcLen >> 8) & 0xFF), UInt8(natSrcLen & 0xFF), 0x00, 0x00, 0x40, 0x04])
        natSrc.append(natSrcHash)
        let natDstLen = 8 + natDstHash.count
        var natDst = Data([0x00, 0x00, UInt8((natDstLen >> 8) & 0xFF), UInt8(natDstLen & 0xFF), 0x00, 0x00, 0x40, 0x05])
        natDst.append(natDstHash)

        var body = Data()
        var firstNext: UInt8 = 33 // SA
        if let cookie {
            let cLen = 8 + cookie.count
            body.append(contentsOf: [33, 0x00, UInt8((cLen >> 8) & 0xFF), UInt8(cLen & 0xFF), 0x00, 0x00, 0x40, 0x06]) // COOKIE (16390), next=SA
            body.append(cookie)
            firstNext = 41 // Notify
        }
        body.append(sa + ke + ni + natSrc + natDst)
        let total = 28 + body.count
        var hdr = Data()
        hdr.append(spiI)
        hdr.append(Data(repeating: 0, count: 8))
        hdr.append(contentsOf: [
            firstNext, 0x20, 34, 0x08,
            0x00, 0x00, 0x00, 0x00,
            UInt8((total >> 24) & 0xFF),
            UInt8((total >> 16) & 0xFF),
            UInt8((total >> 8) & 0xFF),
            UInt8(total & 0xFF)
        ])
        return hdr + body
    }

    private func buildDeviceIdentityNotify(imei: String) -> Data? {
        // 3GPP TS 24.302 DEVICE_IDENTITY (Notify type = 41101 = 0xA08D)
        let digits = Array(imei).compactMap { UInt8(String($0)) }
        guard digits.count == 15 else { return nil }
        // Protocol ID=0, SPI size=0, Notify type=41101 (0xA08D)
        // Value: length(2), identity type=1 (IMEI), 8 bytes TBCD (odd digit first nibble + 0xF pad)
        var tbcd = Data()
        var i = 0
        while i < digits.count {
            let low = digits[i]
            let high = (i + 1 < digits.count) ? digits[i + 1] : 0x0F
            tbcd.append((high << 4) | low)
            i += 2
        }
        var body = Data([0x00, 0x00, 0xA0, 0x8D])
        body.append(contentsOf: [0x00, 0x09, 0x01])
        body.append(tbcd)
        return body
    }

    private func buildCFGRequest() -> Data {
        var data = Data([0x01, 0x00, 0x00, 0x00]) // CFG_REQUEST
        data.append(contentsOf: [0x00, 0x01, 0x00, 0x00]) // INTERNAL_IP4_ADDRESS (1)
        data.append(contentsOf: [0x00, 0x03, 0x00, 0x00]) // INTERNAL_IP4_DNS (3)
        data.append(contentsOf: [0x00, 0x08, 0x00, 0x00]) // INTERNAL_IP6_ADDRESS (8)
        data.append(contentsOf: [0x00, 0x0A, 0x00, 0x00]) // INTERNAL_IP6_DNS (10)
        data.append(contentsOf: [0x00, 0x14, 0x00, 0x00]) // P_CSCF_IP4_ADDRESS (20)
        data.append(contentsOf: [0x00, 0x15, 0x00, 0x00]) // P_CSCF_IP6_ADDRESS (21)
        data.append(contentsOf: [0x40, 0x00, 0x00, 0x00]) // 3GPP P_CSCF_IP4_ADDRESS (16384)
        data.append(contentsOf: [0x40, 0x02, 0x00, 0x00]) // 3GPP P_CSCF_IP6_ADDRESS (16386)
        return data
    }

    private func parseChosenSASuite(from saBody: Data) -> NegotiatedSuite {
        var suite = NegotiatedSuite()
        guard saBody.count >= 8 else { return suite }
        let numTransforms = Int(saBody[7])
        var offset = 8 + Int(saBody[6]) // skip header + SPI
        for _ in 0..<numTransforms {
            guard offset + 8 <= saBody.count else { break }
            let tLen = Int(readUInt16(saBody, at: offset + 2))
            guard tLen >= 8, offset + tLen <= saBody.count else { break }
            let tType = saBody[offset + 4]
            let tId = readUInt16(saBody, at: offset + 6)
            switch tType {
            case 1: // ENCR
                if tLen >= 12 && saBody[offset + 8] == 0x80 && saBody[offset + 9] == 0x0E {
                    let bits = Int(readUInt16(saBody, at: offset + 10))
                    suite.encrKeyBytes = (bits == 128) ? 16 : 32
                }
            case 2: // PRF
                suite.prfAlg = tId
            case 3: // INTEG
                suite.integAlg = tId
            default:
                break
            }
            offset += tLen
        }
        return suite
    }

    private func buildESPSAProposal() -> Data {
        let transforms: [[UInt8]] = [
            [0x03, 0x00, 0x00, 0x0C, 0x01, 0x00, 0x00, 0x0C, 0x80, 0x0E, 0x01, 0x00], // AES-CBC-256
            [0x03, 0x00, 0x00, 0x0C, 0x01, 0x00, 0x00, 0x0C, 0x80, 0x0E, 0x00, 0x80], // AES-CBC-128
            [0x03, 0x00, 0x00, 0x08, 0x03, 0x00, 0x00, 0x0C],                         // HMAC-SHA256-128
            [0x03, 0x00, 0x00, 0x08, 0x03, 0x00, 0x00, 0x02],                         // HMAC-SHA1-96
            [0x00, 0x00, 0x00, 0x08, 0x05, 0x00, 0x00, 0x00]                          // No ESN
        ]
        var prop = Data()
        let propLen = 8 + 4 + transforms.reduce(0) { $0 + $1.count }
        prop.append(contentsOf: [0x00, 0x00, UInt8((propLen >> 8) & 0xFF), UInt8(propLen & 0xFF)])
        prop.append(contentsOf: [0x01, 0x03, 0x04, UInt8(transforms.count)]) // ESP, spiSize=4
        prop.append(initiatorESPSPI)
        for t in transforms { prop.append(contentsOf: t) }
        return prop
    }

    private func buildAllIPv4TS() -> Data {
        // Dual-stack traffic selector: IPv4 all + IPv6 all
        return Data([
            0x02, 0x00, 0x00, 0x00,
            // TS_IPV4_ADDR_RANGE (7), len=16
            0x07, 0x00, 0x00, 0x10,
            0x00, 0x00, 0xFF, 0xFF,
            0x00, 0x00, 0x00, 0x00,
            0xFF, 0xFF, 0xFF, 0xFF,
            // TS_IPV6_ADDR_RANGE (8), len=40
            0x08, 0x00, 0x00, 0x28,
            0x00, 0x00, 0xFF, 0xFF,
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
            0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF
        ])
    }

    private func buildAKAIdentityResponse(eapId: UInt8, identity: String) -> Data {
        let idBytes = Data(identity.utf8)
        // AT_IDENTITY (type=14): type(1) + lenInWords(1) + actualIdLen(2) + idBytes + pad to 4B multiple
        let padCount = (4 - (idBytes.count % 4)) % 4
        let totalAttrLen = 4 + idBytes.count + padCount
        var attr = Data([14, UInt8(totalAttrLen / 4)])
        attr.append(contentsOf: [UInt8((idBytes.count >> 8) & 0xFF), UInt8(idBytes.count & 0xFF)])
        attr.append(idBytes)
        if padCount > 0 { attr.append(Data(repeating: 0, count: padCount)) }

        let totalLen = 8 + attr.count
        var eap = Data([
            2, eapId,
            UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
            23, 5, 0, 0 // EAP-AKA, AKA-Identity
        ])
        eap.append(attr)
        return eap
    }

    private func buildAKAChallengeResponse(eapId: UInt8, res: Data, kAut: Data, checkcodeValue: Data? = nil) -> Data {
        // AT_RES (type=3): type(1) + lenInWords(1) + bitLen(2) + res + pad to 4B multiple
        let padCount = (4 - (res.count % 4)) % 4
        let totalResAttrLen = 4 + res.count + padCount
        var atRes = Data([3, UInt8(totalResAttrLen / 4)])
        let bitLen = UInt16(res.count * 8)
        atRes.append(contentsOf: [UInt8((bitLen >> 8) & 0xFF), UInt8(bitLen & 0xFF)])
        atRes.append(res)
        if padCount > 0 { atRes.append(Data(repeating: 0, count: padCount)) }

        var extra = Data()
        if let ccVal = checkcodeValue, (2 + ccVal.count) % 4 == 0 {
            extra.append(contentsOf: [134, UInt8((2 + ccVal.count) / 4)])
            extra.append(ccVal)
        }

        // AT_MAC (type=11): 5 words = 20 bytes (type(1), len(1), reserved(2), mac(16))
        let atMacZero = Data([11, 5, 0, 0]) + Data(repeating: 0, count: 16)

        let totalLen = 8 + atRes.count + extra.count + atMacZero.count
        var eap = Data([
            2, eapId, // EAP-Response
            UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF),
            23, 1, 0, 0 // EAP-AKA, AKA-Challenge
        ])
        eap.append(atRes)
        eap.append(extra)
        let macOffset = eap.count + 4
        eap.append(atMacZero)

        let mac = EAPAKACrypto.hmacSHA1_128(kAut: kAut, data: eap)
        eap.replaceSubrange(macOffset..<(macOffset + 16), with: mac)
        return eap
    }

    private func buildAKASyncFailure(eapId: UInt8, auts: Data) -> Data {
        // AT_AUTS (type=4): 4 words = 16 bytes (type, len=4, 14-byte AUTS)
        var autsAttr = Data([4, 4])
        autsAttr.append(auts.prefix(14))
        if autsAttr.count < 16 { autsAttr.append(Data(repeating: 0, count: 16 - autsAttr.count)) }
        let totalLen = 8 + autsAttr.count
        var eap = Data([2, eapId, UInt8((totalLen >> 8) & 0xFF), UInt8(totalLen & 0xFF), 23, 4, 0, 0])
        eap.append(autsAttr)
        return eap
    }

    private func computeEAPAuthPayload(msk: Data, skPi: Data, idiBody: Data) -> Data {
        let prfAlg = keys?.suite.prfAlg ?? 5
        var signedOctets = initRequestBytes
        signedOctets.append(nonceR)
        signedOctets.append(IKEv2Keys.prf(alg: prfAlg, key: skPi, data: idiBody))

        let keyPad = Data("Key Pad for IKEv2".utf8)
        // RFC 7296 §2.16: use the full 64-byte MSK as Shared Secret for EAP AUTH payload
        let authKey = IKEv2Keys.prf(alg: prfAlg, key: msk, data: keyPad)
        let mac = IKEv2Keys.prf(alg: prfAlg, key: authKey, data: signedOctets)
        return Data([0x02, 0x00, 0x00, 0x00]) + mac // AUTH_METHOD = 2 (Shared Key MIC)
    }

    // MARK: - Transport & parsing

    private func wrapNATT(_ ike: Data) -> Data {
        port == 4500 ? (Data([0, 0, 0, 0]) + ike) : ike
    }

    private func waitReady(conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var done = false
            @Sendable func finish(_ res: Result<Void, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: res)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(e))
                default: break
                }
            }
            conn.start(queue: queue)
        }
    }

    private func exchange(conn: NWConnection, packet: Data, label: String, timeout: Double = 7.5) async throws -> Data {
        let isNATT = (self.port == 4500)
        return try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var done = false
            @Sendable func isDone() -> Bool {
                lock.lock(); defer { lock.unlock() }
                return done
            }
            @Sendable func finish(_ res: Result<Data, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: res)
            }
            for (idx, delay) in [2.0, 4.5].enumerated() where delay < timeout {
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard !isDone() else { return }
                    self?.log("→ \(label) 第 \(idx + 1) 次无响应，自动重传…")
                    conn.send(content: packet, completion: .contentProcessed { _ in })
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(IKEv2SessionError.timeout(label)))
            }
            @Sendable func readNext() {
                conn.receiveMessage { data, _, _, recvErr in
                    if let recvErr { finish(.failure(recvErr)); return }
                    guard let data else {
                        finish(.failure(IKEv2SessionError.invalidResponse("收到空响应")))
                        return
                    }
                    let ike: Data
                    if isNATT && data.count >= 4 && data.prefix(4) == Data([0, 0, 0, 0]) {
                        ike = data.subdata(in: 4..<data.count)
                    } else if isNATT && data.count <= 1 {
                        // NAT-T keepalive
                        readNext()
                        return
                    } else {
                        ike = data
                    }
                    // Skip stray non-IKEv2 packets (e.g. leftover ESP datagrams on UDP/4500)
                    guard ike.count >= 28 && ike[17] == 0x20 else {
                        readNext()
                        return
                    }
                    finish(.success(ike))
                }
            }
            conn.send(content: packet, completion: .contentProcessed { sendErr in
                if let sendErr { finish(.failure(sendErr)); return }
                readNext()
            })
        }
    }

    private func parsePayloads(from ike: Data) -> [(type: UInt8, body: Data)] {
        guard ike.count >= 28 else { return [] }
        return parsePayloadChain(firstType: ike[16], data: ike, startOffset: 28)
    }

    private func parsePayloadChain(firstType: UInt8, data: Data, startOffset: Int) -> [(type: UInt8, body: Data)] {
        var result: [(type: UInt8, body: Data)] = []
        var nextType = firstType
        var offset = startOffset
        var guardCount = 0
        while nextType != 0 && offset + 4 <= data.count && guardCount < 32 {
            guardCount += 1
            let following = data[offset]
            let len = Int(readUInt16(data, at: offset + 2))
            guard len >= 4, offset + len <= data.count else { break }
            let body = data.subdata(in: (offset + 4)..<(offset + len))
            result.append((nextType, body))
            nextType = following
            offset += len
        }
        return result
    }

    private func parseEAPAttributes(from data: Data) -> [(type: UInt8, value: Data)] {
        var out: [(UInt8, Data)] = []
        var offset = 0
        while offset + 2 <= data.count {
            let type = data[offset]
            let len = Int(data[offset + 1]) * 4
            guard len >= 4, offset + len <= data.count else { break }
            out.append((type, data.subdata(in: (offset + 2)..<(offset + len))))
            offset += len
        }
        return out
    }

    private func parseCFGReply(_ data: Data) -> (innerIPv4: String, innerIPv6: String, dns: [String], pcscf: [String], pcscf6: [String], summary: String) {
        var inner = ""
        var inner6 = ""
        var dns: [String] = []
        var pcscf: [String] = []
        var pcscf6: [String] = []
        var desc: [String] = []
        var offset = 4 // skip CFG_REPLY header
        while offset + 4 <= data.count {
            let type = readUInt16(data, at: offset)
            let len = Int(readUInt16(data, at: offset + 2))
            offset += 4
            guard offset + len <= data.count else { break }
            let val = data.subdata(in: offset..<(offset + len))
            offset += len
            if len == 4 {
                let ip = val.map { String($0) }.joined(separator: ".")
                desc.append("\(type)=\(ip)")
                if type == 1 { inner = ip }
                else if type == 3 { dns.append(ip) }
                else if type == 16384 || type == 20 { pcscf.append(ip) }
            } else if len == 16 {
                let ip6 = IPv6UDPPacket.formatIPv6(val)
                desc.append("\(type)=\(ip6)")
                if type == 21 || type == 16386 { pcscf6.append(ip6) }
            } else if len == 17 && type == 8 {
                let ip6 = IPv6UDPPacket.formatIPv6(val.prefix(16))
                desc.append("8=\(ip6)/\(val[16])")
                inner6 = ip6
            } else {
                desc.append("\(type)(\(len)B)=\(hex(val))")
            }
        }
        return (inner, inner6, dns, pcscf, pcscf6, desc.isEmpty ? "<empty>" : desc.joined(separator: ", "))
    }

    private func fatalNotifyDescription(_ body: Data) -> String? {
        guard body.count >= 4 else { return nil }
        let code = readUInt16(body, at: 2)
        switch code {
        case 7: return "INVALID_SYNTAX (7)"
        case 14: return "NO_PROPOSAL_CHOSEN (14) — ePDG 不接受当前加密套件"
        case 17:
            let dh = body.count >= 6 ? readUInt16(body, at: 4) : 0
            return "INVALID_KE_PAYLOAD (17) — ePDG 要求 DH Group \(dh)"
        case 24: return "AUTHENTICATION_FAILED (24)"
        case 35: return "NO_ADDITIONAL_SAS (35)"
        case 43: return "TEMPORARY_FAILURE (43)"
        case 8192: return "3GPP PDN_CONNECTION_REJECTION (8192) — 核心网拒绝该 APN/PDN 连接（请检查套餐、IP 归属地或 APN）"
        case 9000..<9100: return "3GPP 错误 Notify(\(code))"
        case 10500: return "3GPP NETWORK_FAILURE (10500) — ePDG/AAA 后端拒绝或身份格式异常"
        default:
            return code < 16384 ? "Notify Error(\(code))" : nil
        }
    }

    private func infoNotifyDescription(_ body: Data) -> String? {
        guard body.count >= 4 else { return nil }
        let code = readUInt16(body, at: 2)
        switch code {
        case 16388: return "NAT_DETECTION_SOURCE_IP (16388)"
        case 16389: return "NAT_DETECTION_DESTINATION_IP (16389)"
        case 16390: return "COOKIE (16390)"
        case 16406: return "REDIRECT (16406)"
        default:
            return code >= 16384 ? "Notify(\(code))" : nil
        }
    }

    private func readUInt16(_ data: Data, at idx: Int) -> UInt16 {
        (UInt16(data[idx]) << 8) | UInt16(data[idx + 1])
    }

    private func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }
}

import Foundation
import CryptoKit
import Security

struct IMSRegistrationResult {
    let statusCode: Int
    let reason: String
    let associatedURI: String?
    let pcscfIP: String
}

enum IMSClientError: LocalizedError {
    case missingConfig(String)
    case rejected(Int, String)
    case invalidChallenge(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig(let msg): return "IMS 配置不足：\(msg)"
        case .rejected(let code, let reason): return "SIP REGISTER 被拒绝：\(code) \(reason)"
        case .invalidChallenge(let msg): return "IMS 鉴权质询解析失败：\(msg)"
        }
    }
}

private struct GmIPsecParams {
    let serverSPI: UInt32
    let clientSPI: UInt32
    let serverPortS: UInt16
    let serverPortC: UInt16
    let ealgNull: Bool
    let algSHA1: Bool
    let ikKey: Data
    let ckKey: Data
    var seq: UInt32 = 0

    mutating func wrapESP(udpDatagram: Data) throws -> Data {
        seq &+= 1
        var esp = Data([
            UInt8((serverSPI >> 24) & 0xFF),
            UInt8((serverSPI >> 16) & 0xFF),
            UInt8((serverSPI >> 8) & 0xFF),
            UInt8(serverSPI & 0xFF),
            UInt8((seq >> 24) & 0xFF),
            UInt8((seq >> 16) & 0xFF),
            UInt8((seq >> 8) & 0xFF),
            UInt8(seq & 0xFF)
        ])

        if ealgNull {
            // RFC 4303 ESP-NULL: align payload + padLen(1) + nextHeader(1) to 4-byte boundary
            let rawLen = udpDatagram.count + 2
            let padLen = (4 - (rawLen % 4)) % 4
            esp.append(udpDatagram)
            if padLen > 0 {
                for i in 1...padLen { esp.append(UInt8(i)) }
            }
            esp.append(UInt8(padLen))
            esp.append(17) // nextHeader = UDP
        } else {
            var iv = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, 16, &iv)
            let ivData = Data(iv)
            let rawLen = udpDatagram.count + 2
            let padLen = (16 - (rawLen % 16)) % 16
            var plaintext = udpDatagram
            if padLen > 0 {
                for i in 1...padLen { plaintext.append(UInt8(i)) }
            }
            plaintext.append(UInt8(padLen))
            plaintext.append(17)
            let cipher = try AESCBCHelper.encrypt(data: plaintext, key: ckKey.prefix(16), iv: ivData)
            esp.append(ivData)
            esp.append(cipher)
        }

        // RFC 3329 3GPP Gm IPsec uses expanded IK key (20B for SHA1-96)
        let macKey = algSHA1 ? (ikKey + Data(repeating: 0, count: max(0, 20 - ikKey.count))) : ikKey
        let icv = IKEv2Keys.computeICV(alg: algSHA1 ? 2 : 12, key: macKey, data: esp)
        esp.append(icv)
        return esp
    }

    func unwrapESP(espPacket: Data) throws -> Data {
        let icvLen = algSHA1 ? 12 : 16
        guard espPacket.count >= 8 + 2 + icvLen else {
            throw IKEv2CryptoError.invalidPadding
        }
        let body = espPacket.subdata(in: 8..<(espPacket.count - icvLen))
        if ealgNull {
            guard body.count >= 2 else { throw IKEv2CryptoError.invalidPadding }
            let padLen = Int(body[body.count - 2])
            guard padLen + 2 <= body.count else { throw IKEv2CryptoError.invalidPadding }
            return body.prefix(body.count - padLen - 2)
        } else {
            guard body.count >= 32 else { throw IKEv2CryptoError.invalidPadding }
            let iv = body.prefix(16)
            let cipher = body.subdata(in: 16..<body.count)
            let plain = try AESCBCHelper.decrypt(data: cipher, key: ckKey.prefix(16), iv: iv)
            guard plain.count >= 2 else { throw IKEv2CryptoError.invalidPadding }
            let padLen = Int(plain[plain.count - 2])
            guard padLen + 2 <= plain.count else { throw IKEv2CryptoError.invalidPadding }
            return plain.prefix(plain.count - padLen - 2)
        }
    }
}

final class IMSClient: @unchecked Sendable {
    typealias LogHandler = (String) -> Void
    typealias USIMAuthProvider = (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult

    private let session: IKEv2Session
    private let tunnel: UserspaceESPTunnel
    private let identity: USIMIdentity
    private let homeDomainOverride: String?
    private let customIMEI: String?
    private let customSMSC: String?
    private let usimAuth: USIMAuthProvider
    private let log: LogHandler

    private let localPort: UInt16 = 5060
    private let remotePort: UInt16 = 5060
    private let clientPortC: UInt16 = UInt16.random(in: 25000...35000)
    private let clientPortS: UInt16 = UInt16.random(in: 35001...45000)
    private let clientSPIC: UInt32 = UInt32.random(in: 0x10000...0xFFFF_FFFE)
    private let clientSPIS: UInt32 = UInt32.random(in: 0x10000...0xFFFF_FFFE)

    private let iWlanNodeID: String = {
        let b = (0..<5).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        return "02" + b
    }()
    private var callID = UUID().uuidString.lowercased()
    private var fromTag = String(UUID().uuidString.prefix(8)).lowercased()
    private var cseq = 1

    // Saved registered session state for SMS over IP / SUBSCRIBE / keepalive
    private var activeGm: GmIPsecParams?
    private var activeLocalIP: String = ""
    private var activePCSCFIP: String = ""
    private var activeUseIPv6: Bool = false
    private var activeHomeDomain: String = ""
    private var activeIMPU: String = ""
    private var activeAssociatedURI: String?
    private var activeServiceRoute: String?
    private var activeSecurityVerify: String?
    private var rpMsgRef: UInt8 = 0
    private var onIncomingSMS: (@Sendable (String, String) -> Void)?
    private var onCallStateChanged: (@Sendable (VoWiFiCallState) -> Void)?
    private var ipv6FragBuffers: [UInt32: (nextHeader: UInt8, parts: [Int: Data], totalLen: Int?)] = [:]
    private var recentSMSFingerprints: [String: Date] = [:]

    // Active VoWiFi voice call state (SIP INVITE + SDP + G.711 RTP)
    private let callLock = NSLock()
    private let rtpEngine = G711RTPEngine()
    private var activeCallID: String?
    private var activeCallFromTag: String = ""
    private var activeCallToTag: String?
    private var activeCallFromHeader: String = ""
    private var activeCallToHeader: String = ""
    private var activeCallRemoteTarget: String = ""
    private var activeCallRemoteIP: String = ""
    private var activeCallRemoteRTPPort: UInt16 = 0
    private var activeCallCodec: VoWiFiAudioCodec = .defaultPCMU
    private var activeCallLocalRTPPort: UInt16 = 0
    private var activeCallCSeq: Int = 1
    private var activeCallBranch: String = ""
    private var activeCallNumber: String = ""
    private var activeCallConnected: Bool = false
    private var activeCallIsIncoming: Bool = false
    private var activeCallRecordRoute: String?
    private var activeIncomingInviteHeaders: [String: String]?
    private var activeCallProbeIndex: Int = 0
    private var activeCallAutoProbeEnabled: Bool = false
    private var activeCallDTMFPT: UInt8 = 101
    private var activeCallDTMFRate: Int = 8000
    private var activeCallEarlyMediaStarted: Bool = false
    private var activeCallMediaKey: String = ""
    private var rtpTxCount: Int = 0
    private var rtpRxCount: Int = 0

    private enum SDPProbeProfile: Int, CaseIterable {
        case oa0 = 0
        case oa1Mode = 1
        case avpfOA0 = 2
        case amrNBOA0 = 3
        case savpProbe = 4

        var label: String {
            switch self {
            case .oa0: return "AMR-WB/AMR (oa=0)"
            case .oa1Mode: return "AMR-WB/AMR (oa=1, mcc=2)"
            case .avpfOA0: return "RTP/AVPF (oa=0)"
            case .amrNBOA0: return "AMR-NB only (oa=0)"
            case .savpProbe: return "RTP/SAVP SRTP探测"
            }
        }

        static func ordered(forPLMN plmn: String) -> [SDPProbeProfile] {
            let key = "simdeck.sdp_profile.\(plmn)"
            if let savedRaw = UserDefaults.standard.object(forKey: key) as? Int,
               let preferred = SDPProbeProfile(rawValue: savedRaw) {
                return [preferred] + allCases.filter { $0 != preferred }
            }
            return Array(allCases)
        }

        static func savePreferred(_ profile: SDPProbeProfile, forPLMN plmn: String) {
            guard !plmn.isEmpty else { return }
            UserDefaults.standard.set(profile.rawValue, forKey: "simdeck.sdp_profile.\(plmn)")
        }
    }

    init(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        identity: USIMIdentity,
        homeDomainOverride: String? = nil,
        customIMEI: String? = nil,
        customSMSC: String? = nil,
        usimAuth: @escaping USIMAuthProvider,
        log: @escaping LogHandler
    ) {
        self.session = session
        self.tunnel = tunnel
        self.identity = identity
        self.homeDomainOverride = homeDomainOverride
        self.customIMEI = customIMEI
        self.customSMSC = customSMSC
        self.usimAuth = usimAuth
        self.log = log
    }

    private func sipInstanceParam() -> String? {
        guard let raw = customIMEI else { return nil }
        let digits = raw.filter { $0.isNumber }
        guard digits.count >= 14 else { return nil }
        let tac = digits.prefix(8)
        let snr = digits.dropFirst(8).prefix(6)
        return "+sip.instance=\"<urn:gsma:imei:\(tac)-\(snr)-0>\""
    }

    func register() async throws -> IMSRegistrationResult {
        let hasIPv4 = !tunnel.innerIPv4.isEmpty && !tunnel.pcscfAddresses.isEmpty
        let hasIPv6 = !tunnel.innerIPv6.isEmpty && !tunnel.pcscfIPv6Addresses.isEmpty
        guard hasIPv4 || hasIPv6 else {
            throw IMSClientError.missingConfig("未分配可用的内网 IP 或 P-CSCF 地址")
        }

        let trimmedOverride = homeDomainOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let homeDomain = trimmedOverride.isEmpty ? identity.defaultIMSDomain : trimmedOverride
        let impi = "\(identity.imsi)@\(homeDomain)"
        let impu = "sip:\(identity.imsi)@\(homeDomain)"

        let useIPv6 = !hasIPv4 && hasIPv6
        let localIP = useIPv6 ? tunnel.innerIPv6 : tunnel.innerIPv4
        let candidates = useIPv6 ? tunnel.pcscfIPv6Addresses : tunnel.pcscfAddresses

        let cacheKey = "simdeck.last_pcscf.\(identity.plmn).\(useIPv6 ? "v6" : "v4")"
        var orderedPCSCF = candidates
        if let preferred = UserDefaults.standard.string(forKey: cacheKey),
           let idx = orderedPCSCF.firstIndex(of: preferred), idx > 0 {
            orderedPCSCF.remove(at: idx)
            orderedPCSCF.insert(preferred, at: 0)
        }

        if let inst = sipInstanceParam() {
            let suffix = customIMEI.map { String($0.filter(\.isNumber).suffix(4)) } ?? ""
            log("   IMS Contact 附带 +sip.instance (IMEI …\(suffix))")
            _ = inst
        }

        var lastError: Error?
        for pcscfIP in orderedPCSCF {
            callID = UUID().uuidString.lowercased()
            fromTag = String(UUID().uuidString.prefix(8)).lowercased()
            cseq = 1
            do {
                let res = try await registerWithPCSCF(
                    localIP: localIP,
                    pcscfIP: pcscfIP,
                    useIPv6: useIPv6,
                    homeDomain: homeDomain,
                    impi: impi,
                    impu: impu
                )
                UserDefaults.standard.set(pcscfIP, forKey: cacheKey)
                return res
            } catch {
                lastError = error
                log("⚠️ P-CSCF \(pcscfIP) 失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? IMSClientError.missingConfig("所有 P-CSCF 均无法响应")
    }

    private func securityClientHeader() -> String {
        let base = "alg=hmac-sha-1-96;prot=esp;mod=trans;spi-c=\(clientSPIC);spi-s=\(clientSPIS);port-c=\(clientPortC);port-s=\(clientPortS)"
        return "ipsec-3gpp;q=0.1;ealg=null;\(base),ipsec-3gpp;q=0.2;ealg=aes-cbc;\(base)"
    }

    private func registerWithPCSCF(localIP: String, pcscfIP: String, useIPv6: Bool, homeDomain: String, impi: String, impu: String) async throws -> IMSRegistrationResult {
        // 1. Initial SIP REGISTER (unprotected, advertising Security-Client: ipsec-3gpp)
        let req1 = buildRegister(
            localIP: localIP,
            useIPv6: useIPv6,
            homeDomain: homeDomain,
            impu: impu,
            viaPort: localPort,
            contactPort: localPort,
            authHeader: "Digest username=\"\(impi)\", realm=\"\(homeDomain)\", nonce=\"\", uri=\"sip:\(homeDomain)\", response=\"\"",
            securityClient: securityClientHeader(),
            securityVerify: nil
        )
        log("→ ESP 发送 SIP REGISTER #1 (\(req1.utf8.count)B) 至 \(pcscfIP):\(remotePort) [\(useIPv6 ? "IPv6" : "IPv4")]")
        let resp1 = try await sendAndReceiveSIPPlain(req1, localIP: localIP, to: pcscfIP, useIPv6: useIPv6, label: "SIP REGISTER #1")
        let parsed1 = parseSIPResponse(resp1)
        log("← SIP 响应 #1: \(parsed1.statusCode) \(parsed1.reason)")

        if parsed1.statusCode == 200 {
            return IMSRegistrationResult(
                statusCode: 200,
                reason: parsed1.reason,
                associatedURI: parsed1.headers["p-associated-uri"],
                pcscfIP: pcscfIP
            )
        }

        guard parsed1.statusCode == 401,
              let wwwAuth = parsed1.headers["www-authenticate"] else {
            throw IMSClientError.rejected(parsed1.statusCode, parsed1.reason)
        }

        // 2. Parse WWW-Authenticate digest challenge (AKAv1-MD5)
        let params = parseDigestParams(wwwAuth)
        var rawNonce = params["nonce"] ?? ""
        rawNonce = rawNonce.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "")
        while rawNonce.count % 4 != 0 { rawNonce.append("=") }
        guard !rawNonce.isEmpty,
              let nonceBytes = Data(base64Encoded: rawNonce, options: .ignoreUnknownCharacters),
              nonceBytes.count >= 32 else {
            log("   WWW-Authenticate raw: \(wwwAuth)")
            throw IMSClientError.invalidChallenge("nonce 缺失或不足 32 字节 (raw len=\(rawNonce.count))")
        }
        let nonceB64 = params["nonce"] ?? rawNonce
        let realm = params["realm"] ?? homeDomain
        let qop = params["qop"]
        let opaque = params["opaque"]
        let rand = nonceBytes.subdata(in: 0..<16)
        let autn = nonceBytes.subdata(in: 16..<32)

        log("→ 收到 401 AKAv1-MD5 质询，正在调用 USB 卡槽 USIM AUTHENTICATE…")
        let authResult = try await usimAuth(rand, autn)

        switch authResult {
        case .syncFailure(let auts):
            let autsB64 = auts.base64EncodedString()
            log("ℹ️ IMS USIM SQN 不同步，发送带 auts 的 resync REGISTER…")
            cseq += 1
            let resyncAuth = "Digest username=\"\(impi)\", realm=\"\(realm)\", nonce=\"\(nonceB64)\", uri=\"sip:\(homeDomain)\", response=\"\", auts=\"\(autsB64)\""
            let reqSync = buildRegister(
                localIP: localIP,
                useIPv6: useIPv6,
                homeDomain: homeDomain,
                impu: impu,
                viaPort: localPort,
                contactPort: localPort,
                authHeader: resyncAuth,
                securityClient: securityClientHeader(),
                securityVerify: nil
            )
            let respSync = try await sendAndReceiveSIPPlain(reqSync, localIP: localIP, to: pcscfIP, useIPv6: useIPv6, label: "SIP REGISTER (resync)")
            let parsedSync = parseSIPResponse(respSync)
            log("← SIP resync 响应: \(parsedSync.statusCode) \(parsedSync.reason)")
            throw IMSClientError.rejected(parsedSync.statusCode, "\(parsedSync.reason) (已完成 AUTS 同步，请重试)")

        case .success(let res, let ck, let ik):
            log("✅ IMS USIM 鉴权成功！RES=\(res.count)B CK=\(ck.count)B IK=\(ik.count)B")
            let digestURI = "sip:\(homeDomain)"
            let nc = "00000001"
            let cnonce = String(UUID().uuidString.prefix(8)).lowercased()
            let responseHex = computeAKAv1MD5Response(
                username: impi,
                realm: realm,
                resBytes: res,
                method: "REGISTER",
                uri: digestURI,
                nonce: nonceB64,
                qop: qop,
                nc: nc,
                cnonce: cnonce
            )

            var authParts = [
                "username=\"\(impi)\"",
                "realm=\"\(realm)\"",
                "nonce=\"\(nonceB64)\"",
                "uri=\"\(digestURI)\"",
                "response=\"\(responseHex)\"",
                "algorithm=AKAv1-MD5"
            ]
            if let qop, qop.contains("auth") {
                authParts.append("qop=auth")
                authParts.append("nc=\(nc)")
                authParts.append("cnonce=\"\(cnonce)\"")
            }
            if let opaque {
                authParts.append("opaque=\"\(opaque)\"")
            }

            let authHeader = "Digest " + authParts.joined(separator: ", ")
            let secServerHeader = parsed1.headers["security-server"]
            log("   401 qop=\(qop ?? "none") alg=\(params["algorithm"] ?? "none") opaque=\(opaque != nil ? "yes" : "no") realm=\(realm) secServer=\(secServerHeader ?? "<none>")")
            cseq += 1

            if let secServerHeader, var gm = parseSecurityServer(secServerHeader, ik: ik, ck: ck) {
                log("   Gm IPsec 就绪: ealg=\(gm.ealgNull ? "null" : "aes-cbc") port-s=\(gm.serverPortS) spi-s=\(gm.serverSPI)")
                let req2 = buildRegister(
                    localIP: localIP,
                    useIPv6: useIPv6,
                    homeDomain: homeDomain,
                    impu: impu,
                    viaPort: clientPortS,
                    contactPort: clientPortS,
                    authHeader: authHeader,
                    securityClient: securityClientHeader(),
                    securityVerify: secServerHeader
                )
                let resp2 = try await sendAndReceiveSIPGmIPsec(req2, localIP: localIP, to: pcscfIP, useIPv6: useIPv6, gm: &gm, label: "SIP REGISTER #2 [IPsec]")
                let parsed2 = parseSIPResponse(resp2)
                log("← SIP 响应 #2: \(parsed2.statusCode) \(parsed2.reason)")
                if parsed2.statusCode == 200 {
                    let assoc = parsed2.headers["p-associated-uri"]
                    let sroute = parsed2.headers["service-route"]
                    saveActiveContext(localIP: localIP, pcscfIP: pcscfIP, useIPv6: useIPv6, homeDomain: homeDomain, impu: impu, associatedURI: assoc, serviceRoute: sroute, securityVerify: secServerHeader, gm: gm)
                    return IMSRegistrationResult(
                        statusCode: 200,
                        reason: parsed2.reason,
                        associatedURI: assoc,
                        pcscfIP: pcscfIP
                    )
                }
                log("   SIP #2 详情: \(resp2.replacingOccurrences(of: "\r\n", with: " | ").prefix(360))")
                log("   REQ #2 auth: \(authHeader)")
                throw IMSClientError.rejected(parsed2.statusCode, parsed2.reason)
            } else {
                let req2 = buildRegister(
                    localIP: localIP,
                    useIPv6: useIPv6,
                    homeDomain: homeDomain,
                    impu: impu,
                    viaPort: localPort,
                    contactPort: localPort,
                    authHeader: authHeader,
                    securityClient: nil,
                    securityVerify: nil
                )
                log("→ ESP 发送 SIP REGISTER #2 (AKAv1-MD5)…")
                let resp2 = try await sendAndReceiveSIPPlain(req2, localIP: localIP, to: pcscfIP, useIPv6: useIPv6, label: "SIP REGISTER #2")
                let parsed2 = parseSIPResponse(resp2)
                log("← SIP 响应 #2: \(parsed2.statusCode) \(parsed2.reason)")
                if parsed2.statusCode == 200 {
                    let assoc = parsed2.headers["p-associated-uri"]
                    let sroute = parsed2.headers["service-route"]
                    saveActiveContext(localIP: localIP, pcscfIP: pcscfIP, useIPv6: useIPv6, homeDomain: homeDomain, impu: impu, associatedURI: assoc, serviceRoute: sroute, securityVerify: nil, gm: nil)
                    return IMSRegistrationResult(
                        statusCode: 200,
                        reason: parsed2.reason,
                        associatedURI: assoc,
                        pcscfIP: pcscfIP
                    )
                }
                log("   SIP #2 详情: \(resp2.replacingOccurrences(of: "\r\n", with: " | ").prefix(360))")
                log("   REQ #2 auth: \(authHeader)")
                throw IMSClientError.rejected(parsed2.statusCode, parsed2.reason)
            }
        }
    }

    private func sendAndReceiveSIPPlain(_ sipText: String, localIP: String, to pcscfIP: String, useIPv6: Bool, label: String) async throws -> String {
        let sipData = Data(sipText.utf8)
        let frags: [Data]
        let outerNH: UInt8 = useIPv6 ? 41 : 4
        if useIPv6 {
            guard let udp = IPv6UDPPacket.buildUDP(srcIP: localIP, srcPort: localPort, dstIP: pcscfIP, dstPort: remotePort, payload: sipData) else {
                throw IMSClientError.missingConfig("构造 IPv6/UDP 包失败")
            }
            frags = IPv6UDPPacket.buildFragments(srcIP: localIP, dstIP: pcscfIP, nextHeader: 17, payload: udp, maxPacketBytes: 1280)
        } else {
            frags = IPv4UDPPacket.buildFragments(srcIP: localIP, srcPort: localPort, dstIP: pcscfIP, dstPort: remotePort, payload: sipData)
        }
        guard !frags.isEmpty else {
            throw IMSClientError.missingConfig("构造 IP/UDP 包失败")
        }
        try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
        let inboundIP = try await session.receiveESPPacket(tunnel: tunnel, label: label, timeout: 6.0)
        if useIPv6 {
            guard let p6 = IPv6UDPPacket.parsePacket(inboundIP), p6.nextHeader == 17, p6.payload.count > 8,
                  let text = String(data: p6.payload.subdata(in: 8..<p6.payload.count), encoding: .utf8) else {
                throw IMSClientError.invalidChallenge("收到非 IPv6/UDP 响应 (\(inboundIP.count)B)")
            }
            return text
        }
        guard let udp = IPv4UDPPacket.parse(inboundIP),
              let text = String(data: udp.payload, encoding: .utf8) else {
            throw IMSClientError.invalidChallenge("收到非 UDP/UTF-8 响应 (\(inboundIP.count)B)")
        }
        return text
    }

    private func sendAndReceiveSIPGmIPsec(_ sipText: String, localIP: String, to pcscfIP: String, useIPv6: Bool, gm: inout GmIPsecParams, label: String) async throws -> String {
        let sipData = Data(sipText.utf8)
        let udp: Data
        if useIPv6 {
            guard let u6 = IPv6UDPPacket.buildUDP(srcIP: localIP, srcPort: clientPortC, dstIP: pcscfIP, dstPort: gm.serverPortS, payload: sipData) else {
                throw IMSClientError.missingConfig("构造 Gm IPv6/UDP 失败")
            }
            udp = u6
        } else {
            let udpLen = UInt16(8 + sipData.count)
            udp = Data([
                UInt8(clientPortC >> 8), UInt8(clientPortC & 0xFF),
                UInt8(gm.serverPortS >> 8), UInt8(gm.serverPortS & 0xFF),
                UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
                0x00, 0x00
            ]) + sipData
        }
        let gmESP = try gm.wrapESP(udpDatagram: udp)
        let outerNH: UInt8 = useIPv6 ? 41 : 4
        let frags: [Data]
        if useIPv6 {
            frags = IPv6UDPPacket.buildFragments(srcIP: localIP, dstIP: pcscfIP, nextHeader: 50, payload: gmESP, maxPacketBytes: 1280)
        } else {
            guard let rawIP = IPv4UDPPacket.buildRawIPv4(srcIP: localIP, dstIP: pcscfIP, proto: 50, payload: gmESP) else {
                throw IMSClientError.missingConfig("构造 Gm IPsec IPv4 包失败")
            }
            frags = IPv4UDPPacket.fragmentIPv4(rawIP, maxBytesPerFragment: 1276)
        }
        log("→ \(label) \(sipData.count)B :\(clientPortC) → \(pcscfIP):\(gm.serverPortS) (\(frags.count) 片, \(useIPv6 ? "IPv6" : "IPv4"))")
        var lastErr: Error?
        var inboundIP: Data?
        for attempt in 1...2 {
            if attempt > 1 {
                log("→ 重传 \(label) (第 \(attempt) 次)…")
            }
            try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
            do {
                inboundIP = try await session.receiveESPPacket(tunnel: tunnel, label: label, timeout: 3.0)
                break
            } catch {
                lastErr = error
            }
        }
        guard let inboundIP else {
            throw lastErr ?? IMSClientError.invalidChallenge("\(label) 无回包")
        }
        if useIPv6, let p6 = IPv6UDPPacket.parsePacket(inboundIP) {
            if p6.nextHeader == 50 {
                let innerUDP = try gm.unwrapESP(espPacket: p6.payload)
                guard innerUDP.count > 8, let text = String(data: innerUDP.subdata(in: 8..<innerUDP.count), encoding: .utf8) else {
                    throw IMSClientError.invalidChallenge("Gm IPv6 解包后 UDP 无效")
                }
                let srcP = (UInt16(innerUDP[0]) << 8) | UInt16(innerUDP[1])
                let dstP = (UInt16(innerUDP[2]) << 8) | UInt16(innerUDP[3])
                log("   [Gm RX] IPv6 ESP(50) :\(srcP) → :\(dstP) (\(innerUDP.count - 8)B)")
                return text
            } else if p6.nextHeader == 17, p6.payload.count > 8,
                      let text = String(data: p6.payload.subdata(in: 8..<p6.payload.count), encoding: .utf8) {
                let srcP = (UInt16(p6.payload[0]) << 8) | UInt16(p6.payload[1])
                let dstP = (UInt16(p6.payload[2]) << 8) | UInt16(p6.payload[3])
                log("   [Gm RX] IPv6 UDP(17,明文) :\(srcP) → :\(dstP) (\(p6.payload.count - 8)B)")
                return text
            }
        }
        if let raw = IPv4UDPPacket.parseRawIPv4(inboundIP), raw.proto == 50 {
            let innerUDP = try gm.unwrapESP(espPacket: raw.payload)
            guard innerUDP.count > 8, let text = String(data: innerUDP.subdata(in: 8..<innerUDP.count), encoding: .utf8) else {
                throw IMSClientError.invalidChallenge("Gm IPsec 解包后 UDP 无效")
            }
            return text
        } else if let udp = IPv4UDPPacket.parse(inboundIP), let text = String(data: udp.payload, encoding: .utf8) {
            return text
        }
        throw IMSClientError.invalidChallenge("收到无法识别的响应 (\(inboundIP.count)B)")
    }

    private func buildRegister(
        localIP: String,
        useIPv6: Bool,
        homeDomain: String,
        impu: String,
        viaPort: UInt16,
        contactPort: UInt16,
        authHeader: String,
        securityClient: String?,
        securityVerify: String?
    ) -> String {
        let hostToken = useIPv6 ? "[\(localIP)]" : localIP
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let contactSuffix: String
        if let inst = sipInstanceParam() {
            contactSuffix = ";\(inst);+g.3gpp.smsip"
        } else {
            contactSuffix = ";+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\";+g.3gpp.smsip"
        }
        var lines = [
            "REGISTER sip:\(homeDomain) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(impu)>;tag=\(fromTag)",
            "To: <\(impu)>",
            "Call-ID: \(callID)",
            "CSeq: \(cseq) REGISTER",
            "Contact: <sip:\(identity.imsi)@\(hostToken):\(contactPort)>\(contactSuffix)",
            "Expires: 3600",
            "Supported: \(securityVerify != nil ? "path, gruu, sec-agree" : "sec-agree")",
            "Require: sec-agree",
            "Proxy-Require: sec-agree",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Authorization: \(authHeader)"
        ]
        if let securityClient {
            lines.append("Security-Client: \(securityClient)")
        }
        if let securityVerify {
            lines.append("Security-Verify: \(securityVerify)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private func parseSecurityServer(_ header: String, ik: Data, ck: Data) -> GmIPsecParams? {
        // Choose the first ipsec-3gpp clause with ealg=null or aes-cbc
        let clauses = header.split(separator: ",")
        for clause in clauses {
            let parts = clause.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard parts.first == "ipsec-3gpp" else { continue }
            var map: [String: String] = [:]
            for p in parts.dropFirst() {
                if let eq = p.firstIndex(of: "=") {
                    map[String(p[..<eq]).trimmingCharacters(in: .whitespaces)] = String(p[p.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            guard let spiSStr = map["spi-s"], let spiS = UInt32(spiSStr),
                  let spiCStr = map["spi-c"], let spiC = UInt32(spiCStr),
                  let portSStr = map["port-s"], let portS = UInt16(portSStr),
                  let portCStr = map["port-c"], let portC = UInt16(portCStr) else {
                continue
            }
            let ealg = map["ealg"] ?? "null"
            let alg = map["alg"] ?? "hmac-sha-1-96"
            return GmIPsecParams(
                serverSPI: spiS,
                clientSPI: spiC,
                serverPortS: portS,
                serverPortC: portC,
                ealgNull: ealg == "null",
                algSHA1: alg.contains("sha-1"),
                ikKey: ik,
                ckKey: ck
            )
        }
        return nil
    }

    private func parseSIPResponse(_ text: String) -> (statusCode: Int, reason: String, headers: [String: String]) {
        let lines = text.components(separatedBy: "\r\n")
        var code = 0
        var reason = ""
        if let first = lines.first {
            let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            if parts.count >= 2 { code = Int(parts[1]) ?? 0 }
            if parts.count >= 3 { reason = String(parts[2]) }
        }
        var headers: [String: String] = [:]
        var lastKey: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            // RFC 3261 §7.3.1: unfold multi-line SIP headers starting with SP/HTAB
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let key = lastKey {
                headers[key] = (headers[key] ?? "") + " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
                lastKey = k
            }
        }
        return (code, reason, headers)
    }

    private func parseDigestParams(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned: String
        if trimmed.lowercased().hasPrefix("digest ") {
            cleaned = String(trimmed.dropFirst(7))
        } else {
            cleaned = trimmed
        }
        // Split on commas outside double quotes
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in cleaned {
            if ch == "\"" { inQuotes.toggle() }
            if ch == "," && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }

        for rawPair in parts {
            let pair = rawPair.trimmingCharacters(in: .whitespaces)
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            result[key] = val
        }
        return result
    }

    private func saveActiveContext(
        localIP: String,
        pcscfIP: String,
        useIPv6: Bool,
        homeDomain: String,
        impu: String,
        associatedURI: String?,
        serviceRoute: String?,
        securityVerify: String?,
        gm: GmIPsecParams?
    ) {
        activeLocalIP = localIP
        activePCSCFIP = pcscfIP
        activeUseIPv6 = useIPv6
        activeHomeDomain = homeDomain
        activeIMPU = impu
        activeAssociatedURI = associatedURI
        activeServiceRoute = serviceRoute
        activeSecurityVerify = securityVerify
        activeGm = gm
    }

    /// Best-effort SIP SUBSCRIBE (Event: reg) after REGISTER 200 OK so P-CSCF keeps the registration & pushes SMS/NOTIFY.
    func sendSubscribeReg() async {
        guard !activePCSCFIP.isEmpty else { return }
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let prefURI = preferredIdentityURI()
        var lines = [
            "SUBSCRIBE \(prefURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(prefURI)>;tag=\(String(UUID().uuidString.prefix(8)).lowercased())",
            "To: <\(prefURI)>",
            "Call-ID: \(UUID().uuidString.lowercased())",
            "CSeq: 1 SUBSCRIBE",
            "Event: reg",
            "Expires: 3600",
            "Contact: <sip:\(identity.imsi)@\(hostToken):\(viaPort)>",
            "Accept: application/reginfo+xml",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)"
        ]
        if let sr = activeServiceRoute, !sr.isEmpty {
            lines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            lines.append("Require: sec-agree")
            lines.append("Proxy-Require: sec-agree")
            lines.append("Security-Verify: \(sv)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        let sipData = Data(lines.joined(separator: "\r\n").utf8)
        do {
            try await sendSIPDatagram(sipData, label: "SIP SUBSCRIBE reg")
            log("→ 已发送 SIP SUBSCRIBE reg (\(prefURI))")
        } catch {
            log("⚠️ SUBSCRIBE reg 发送失败（忽略）：\(error.localizedDescription)")
        }
    }

    /// Starts listening for unsolicited inbound SIP MESSAGE (SMS) and NOTIFY packets over the ESP tunnel.
    func startIncomingListener(onIncomingSMS: @escaping @Sendable (String, String) -> Void) {
        self.onIncomingSMS = onIncomingSMS
        session.setIncomingESPHandler { [weak self] espIn in
            guard let self else { return }
            self.handleInboundESPPacket(espIn)
        }
    }

    func stopIncomingListener() {
        self.onIncomingSMS = nil
        self.onCallStateChanged = nil
        clearCallState()
        session.setIncomingESPHandler(nil)
    }

    private func withCallLock<T>(_ body: () -> T) -> T {
        callLock.lock()
        defer { callLock.unlock() }
        return body()
    }

    func setCallStateHandler(_ handler: (@Sendable (VoWiFiCallState) -> Void)?) {
        withCallLock {
            onCallStateChanged = handler
        }
    }

    func setCallMuted(_ muted: Bool) {
        rtpEngine.setMuted(muted)
    }

    func setCallSpeaker(_ enabled: Bool) {
        rtpEngine.setSpeaker(enabled)
    }

    func sendDTMF(_ digit: Character) {
        let info: (pt: UInt8, rate: Int, connected: Bool) = withCallLock {
            (activeCallDTMFPT, activeCallDTMFRate, activeCallConnected)
        }
        guard info.connected else { return }
        log("🔢 发送 DTMF: \(digit) (PT=\(info.pt), \(info.rate)Hz)")
        rtpEngine.sendDTMF(digit, payloadType: info.pt, clockRate: info.rate)
    }

    /// Initiates an outgoing VoWiFi voice call (SIP INVITE + SDP AMR-WB/AMR/G.711 with 488 auto-probe).
    func makeCall(to destination: String) async throws {
        try await sendInvite(to: destination, probeIndex: 0)
    }

    private func sendInvite(to destination: String, probeIndex: Int) async throws {
        guard !activePCSCFIP.isEmpty else {
            throw IMSClientError.missingConfig("IMS 尚未注册就绪")
        }
        let cleanDest = destination.trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0.isNumber || $0 == "+" || $0 == "*" || $0 == "#" }
        guard !cleanDest.isEmpty else {
            throw IMSClientError.missingConfig("请输入有效的拨号号码")
        }

        let profiles = SDPProbeProfile.ordered(forPLMN: identity.plmn)
        let profile = profiles[min(max(0, probeIndex), profiles.count - 1)]

        let newCallID = UUID().uuidString.lowercased()
        let newFromTag = String(UUID().uuidString.prefix(8)).lowercased()
        let newBranch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let rtpPort = UInt16(Int.random(in: 16384...32760) & ~1)
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort
        let prefURI = preferredSMSIdentityURI()
        let reqURI = "sip:\(cleanDest)@\(activeHomeDomain);user=phone"
        let fromHeader = "<\(prefURI)>;tag=\(newFromTag)"
        let toHeader = "<\(reqURI)>"

        let sdp = buildSDP(localIP: activeLocalIP, useIPv6: activeUseIPv6, rtpPort: rtpPort, answerCodec: nil, probeProfile: profile)
        let sdpData = Data(sdp.utf8)

        var lines = [
            "INVITE \(reqURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(newBranch);rport",
            "Max-Forwards: 70",
            "From: \(fromHeader)",
            "To: \(toHeader)",
            "Call-ID: \(newCallID)",
            "CSeq: 1 INVITE",
            "Contact: <sip:\(identity.imsi)@\(hostToken):\(viaPort)>;+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\"",
            "P-Preferred-Service: urn:urn-7:3gpp-service.ims.icsi.mmtel",
            "P-Preferred-Identity: <\(prefURI)>",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Content-Type: application/sdp",
            "Content-Length: \(sdpData.count)"
        ]
        if let sr = activeServiceRoute, !sr.isEmpty {
            lines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            lines.append("Require: sec-agree")
            lines.append("Proxy-Require: sec-agree")
            lines.append("Security-Verify: \(sv)")
        }
        lines.append("")
        lines.append("")
        var packet = Data(lines.joined(separator: "\r\n").utf8)
        packet.append(sdpData)

        let cb: (@Sendable (VoWiFiCallState) -> Void)? = withCallLock {
            activeCallID = newCallID
            activeCallFromTag = newFromTag
            activeCallToTag = nil
            activeCallFromHeader = fromHeader
            activeCallToHeader = toHeader
            activeCallRemoteTarget = reqURI
            activeCallRemoteIP = ""
            activeCallRemoteRTPPort = 0
            activeCallCodec = .defaultPCMU
            activeCallDTMFPT = 101
            activeCallDTMFRate = (profile == .avpfOA0) ? 16000 : 8000
            activeCallLocalRTPPort = rtpPort
            activeCallCSeq = 1
            activeCallBranch = newBranch
            activeCallNumber = cleanDest
            activeCallConnected = false
            activeCallIsIncoming = false
            activeCallEarlyMediaStarted = false
            activeCallMediaKey = ""
            activeCallRecordRoute = nil
            activeIncomingInviteHeaders = nil
            activeCallProbeIndex = probeIndex
            activeCallAutoProbeEnabled = true
            return onCallStateChanged
        }

        log("📞 呼叫 \(cleanDest) [\(probeIndex + 1)/\(profiles.count): \(profile.label)] (INVITE \(packet.count)B, SDP \(sdpData.count)B, RTP :\(rtpPort))")
        if probeIndex == 0 {
            cb?(.calling(cleanDest))
        }
        do {
            try await sendSIPDatagram(packet, label: "SIP INVITE #\(probeIndex + 1)")
        } catch {
            clearCallState()
            cb?(.ended("呼叫发送失败"))
            throw error
        }
    }

    /// Answers a pending incoming SIP INVITE with 200 OK + SDP and starts bidirectional RTP.
    func answerIncomingCall() async throws {
        guard let snap = withCallLock({ () -> (headers: [String: String], callID: String, localRTP: UInt16, codec: VoWiFiAudioCodec, remoteIP: String, remotePort: UInt16, toTag: String, number: String, cb: (@Sendable (VoWiFiCallState) -> Void)?)? in
            guard let headers = activeIncomingInviteHeaders,
                  let callIDVal = activeCallID,
                  !activeCallConnected else {
                return nil
            }
            let toTag = activeCallToTag ?? String(UUID().uuidString.prefix(8)).lowercased()
            activeCallToTag = toTag
            activeCallConnected = true
            return (headers, callIDVal, activeCallLocalRTPPort, activeCallCodec, activeCallRemoteIP, activeCallRemoteRTPPort, toTag, activeCallNumber, onCallStateChanged)
        }) else {
            throw IMSClientError.missingConfig("当前无待接听来电")
        }
        let headers = snap.headers
        let callIDVal = snap.callID
        let localRTP = snap.localRTP
        let codec = snap.codec
        let remoteIP = snap.remoteIP
        let remotePort = snap.remotePort
        let toTag = snap.toTag
        let number = snap.number
        let cb = snap.cb

        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort
        let sdp = buildSDP(localIP: activeLocalIP, useIPv6: activeUseIPv6, rtpPort: localRTP, answerCodec: codec)
        let sdpData = Data(sdp.utf8)

        var toHdr = headers["to"] ?? "<\(activeIMPU)>"
        if !toHdr.lowercased().contains("tag=") {
            toHdr += ";tag=\(toTag)"
        }

        var lines = ["SIP/2.0 200 OK"]
        for key in ["via", "record-route", "from"] {
            if let val = headers[key] {
                let title = key.split(separator: "-").map { $0.capitalized }.joined(separator: "-")
                lines.append("\(title): \(val)")
            }
        }
        lines.append("To: \(toHdr)")
        lines.append("Call-ID: \(callIDVal)")
        if let cs = headers["cseq"] {
            lines.append("CSeq: \(cs)")
        }
        lines.append("Contact: <sip:\(identity.imsi)@\(hostToken):\(viaPort)>;+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\"")
        lines.append("Content-Type: application/sdp")
        lines.append("Content-Length: \(sdpData.count)")
        lines.append("")
        lines.append("")
        var packet = Data(lines.joined(separator: "\r\n").utf8)
        packet.append(sdpData)

        try await sendSIPDatagram(packet, label: "SIP 200 OK (INVITE)")
        log("✅ 已接听来电 \(number)，启动 \(codec.displayName) RTP (\(remoteIP):\(remotePort))")
        startRTPMedia(remoteIP: remoteIP, remotePort: remotePort, codec: codec)
        cb?(.connected(number, Date()))
    }

    /// Rejects an incoming call, cancels an outgoing call, or terminates a connected call with BYE.
    func hangupCall() async {
        guard let snap = withCallLock({ () -> (callID: String, connected: Bool, isIncoming: Bool, incomingHeaders: [String: String]?, remoteTarget: String, fromHdr: String, toHdr: String, branch: String, origCSeq: Int, nextCSeq: Int, recRoute: String?, cb: (@Sendable (VoWiFiCallState) -> Void)?)? in
            guard let callIDVal = activeCallID else { return nil }
            var toHdr = activeCallToHeader
            if let t = activeCallToTag, !toHdr.lowercased().contains("tag=") {
                toHdr += ";tag=\(t)"
            }
            let origCSeq = activeCallCSeq
            let nextCSeq = origCSeq + 1
            activeCallCSeq = nextCSeq
            return (callIDVal, activeCallConnected, activeCallIsIncoming, activeIncomingInviteHeaders, activeCallRemoteTarget, activeCallFromHeader, toHdr, activeCallBranch, origCSeq, nextCSeq, activeCallRecordRoute, onCallStateChanged)
        }) else {
            return
        }
        let callIDVal = snap.callID
        let connected = snap.connected
        let isIncoming = snap.isIncoming
        let incomingHeaders = snap.incomingHeaders
        let remoteTarget = snap.remoteTarget
        let fromHdr = snap.fromHdr
        let toHdr = snap.toHdr
        let branch = snap.branch
        let origCSeq = snap.origCSeq
        let nextCSeq = snap.nextCSeq
        let recRoute = snap.recRoute
        let cb = snap.cb

        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort

        if isIncoming && !connected, let incomingHeaders {
            var lines = ["SIP/2.0 486 Busy Here"]
            for key in ["via", "from", "call-id", "cseq"] {
                if let val = incomingHeaders[key] {
                    let title = key.split(separator: "-").map { $0.capitalized }.joined(separator: "-")
                    lines.append("\(title): \(val)")
                }
            }
            lines.append("To: \(toHdr)")
            lines.append("Content-Length: 0")
            lines.append("")
            lines.append("")
            try? await sendSIPDatagram(Data(lines.joined(separator: "\r\n").utf8), label: "SIP 486 Busy Here")
            log("📵 已拒接来电")
        } else if connected {
            var lines = [
                "BYE \(remoteTarget) SIP/2.0",
                "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=z9hG4bK-\(UUID().uuidString.prefix(8).lowercased());rport",
                "Max-Forwards: 70",
                "From: \(isIncoming ? toHdr : fromHdr)",
                "To: \(isIncoming ? fromHdr : toHdr)",
                "Call-ID: \(callIDVal)",
                "CSeq: \(nextCSeq) BYE"
            ]
            if let rr = recRoute ?? activeServiceRoute, !rr.isEmpty {
                lines.append("Route: \(rr)")
            }
            if let sv = activeSecurityVerify, !sv.isEmpty {
                lines.append("Require: sec-agree")
                lines.append("Proxy-Require: sec-agree")
                lines.append("Security-Verify: \(sv)")
            }
            lines.append("Content-Length: 0")
            lines.append("")
            lines.append("")
            try? await sendSIPDatagram(Data(lines.joined(separator: "\r\n").utf8), label: "SIP BYE")
            log("📞 已发送 BYE 挂断通话")
        } else {
            var lines = [
                "CANCEL \(remoteTarget) SIP/2.0",
                "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
                "Max-Forwards: 70",
                "From: \(fromHdr)",
                "To: \(toHdr)",
                "Call-ID: \(callIDVal)",
                "CSeq: \(origCSeq) CANCEL"
            ]
            if let sr = activeServiceRoute, !sr.isEmpty {
                lines.append("Route: \(sr)")
            }
            if let sv = activeSecurityVerify, !sv.isEmpty {
                lines.append("Require: sec-agree")
                lines.append("Proxy-Require: sec-agree")
                lines.append("Security-Verify: \(sv)")
            }
            lines.append("Content-Length: 0")
            lines.append("")
            lines.append("")
            try? await sendSIPDatagram(Data(lines.joined(separator: "\r\n").utf8), label: "SIP CANCEL")
            log("📞 已发送 CANCEL 取消呼叫")
            // Keep dialog briefly to ACK the expected 487 Request Terminated (prevents 3x SBC retransmits)
            clearCallState(keepFor487: true)
            cb?(.ended("已挂断"))
            return
        }

        clearCallState()
        cb?(.ended("已挂断"))
    }

    private func clearCallState(keepFor487: Bool = false) {
        rtpEngine.stop()
        let stats: (tx: Int, rx: Int, hadCall: Bool, cancelledID: String?) = withCallLock {
            let had = (activeCallID != nil)
            let tx = rtpTxCount
            let rx = rtpRxCount
            let cancelledID = keepFor487 ? activeCallID : nil
            rtpTxCount = 0
            rtpRxCount = 0
            if !keepFor487 {
                activeCallID = nil
                activeCallFromTag = ""
                activeCallToTag = nil
                activeCallFromHeader = ""
                activeCallToHeader = ""
                activeCallRemoteTarget = ""
                activeCallRecordRoute = nil
            }
            activeCallRemoteIP = ""
            activeCallRemoteRTPPort = 0
            activeCallLocalRTPPort = 0
            activeCallConnected = false
            activeCallIsIncoming = false
            activeCallEarlyMediaStarted = false
            activeCallMediaKey = ""
            activeIncomingInviteHeaders = nil
            activeCallAutoProbeEnabled = false
            return (tx, rx, had, cancelledID)
        }
        if stats.hadCall && (stats.tx > 0 || stats.rx > 0) {
            log("   [RTP 统计] 发送=\(stats.tx) 包, 接收=\(stats.rx) 包")
        }
        if let cid = stats.cancelledID {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                self.withCallLock {
                    if self.activeCallID == cid && !self.activeCallConnected {
                        self.activeCallID = nil
                    }
                }
            }
        }
    }

    private func startRTPMedia(remoteIP: String, remotePort: UInt16, codec: VoWiFiAudioCodec) {
        guard !remoteIP.isEmpty, remotePort > 0 else {
            log("⚠️ SDP 缺少远端 RTP 地址，跳过音频启动")
            return
        }
        let params: (localRTP: UInt16, localIP: String, useIPv6: Bool) = withCallLock {
            rtpTxCount = 0
            rtpRxCount = 0
            return (activeCallLocalRTPPort, activeLocalIP, activeUseIPv6)
        }

        rtpEngine.stop()
        rtpEngine.start(codec: codec) { [weak self] rtpPacket in
            guard let self else { return }
            self.sendRTPPacket(rtpPacket, localIP: params.localIP, localPort: params.localRTP, remoteIP: remoteIP, remotePort: remotePort, useIPv6: params.useIPv6)
        }
    }

    private func sendRTPPacket(_ rtpData: Data, localIP: String, localPort: UInt16, remoteIP: String, remotePort: UInt16, useIPv6: Bool) {
        let count = withCallLock { () -> Int in
            rtpTxCount += 1
            return rtpTxCount
        }
        if count == 1 {
            log("   [RTP TX] 首包已发 → \(remoteIP):\(remotePort) (\(rtpData.count)B)")
        }
        if useIPv6 {
            guard let udp = IPv6UDPPacket.buildUDP(srcIP: localIP, srcPort: localPort, dstIP: remoteIP, dstPort: remotePort, payload: rtpData),
                  let pkt = IPv6UDPPacket.buildPacket(srcIP: localIP, dstIP: remoteIP, nextHeader: 17, payload: udp) else {
                return
            }
            session.sendESPDatagramQuiet(tunnel: tunnel, ipPacket: pkt, nextHeader: 41)
        } else {
            guard let pkt = IPv4UDPPacket.build(srcIP: localIP, srcPort: localPort, dstIP: remoteIP, dstPort: remotePort, payload: rtpData) else {
                return
            }
            session.sendESPDatagramQuiet(tunnel: tunnel, ipPacket: pkt, nextHeader: 4)
        }
    }

    private func buildSDP(
        localIP: String,
        useIPv6: Bool,
        rtpPort: UInt16,
        answerCodec: VoWiFiAudioCodec?,
        probeProfile: SDPProbeProfile = .oa0
    ) -> String {
        let addrType = useIPv6 ? "IP6" : "IP4"
        var lines = [
            "v=0",
            "o=- \(UInt32.random(in: 10000...999999)) 1 IN \(addrType) \(localIP)",
            "s=-",
            "c=IN \(addrType) \(localIP)",
            "t=0 0"
        ]
        if let c = answerCodec {
            let rate = Int(c.kind.sampleRate)
            lines.append("m=audio \(rtpPort) RTP/AVP \(c.payloadType) 101")
            lines.append("b=AS:\(c.kind == .amrWB ? 49 : (c.kind == .amrNB ? 37 : 80))")
            lines.append("a=rtpmap:\(c.payloadType) \(c.kind.rawValue)/\(rate)")
            if c.kind == .amrWB || c.kind == .amrNB {
                lines.append("a=fmtp:\(c.payloadType) octet-align=\(c.octetAligned ? 1 : 0)")
            }
            lines.append("a=rtpmap:101 telephone-event/8000")
        } else {
            switch probeProfile {
            case .oa0:
                lines.append("m=audio \(rtpPort) RTP/AVP 104 102 8 101")
                lines.append("b=AS:49")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 octet-align=0")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:8 PCMA/8000")
                lines.append("a=rtpmap:101 telephone-event/8000")
            case .oa1Mode:
                lines.append("m=audio \(rtpPort) RTP/AVP 104 102 101")
                lines.append("b=AS:49")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 mode-change-capability=2;max-red=0;octet-align=1")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 mode-change-capability=2;max-red=0;octet-align=1")
                lines.append("a=rtpmap:101 telephone-event/8000")
            case .avpfOA0:
                lines.append("m=audio \(rtpPort) RTP/AVPF 104 102 101")
                lines.append("b=AS:49")
                lines.append("b=RS:0")
                lines.append("b=RR:0")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 octet-align=0")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:101 telephone-event/16000")
            case .amrNBOA0:
                lines.append("m=audio \(rtpPort) RTP/AVP 102 8 0 101")
                lines.append("b=AS:37")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:8 PCMA/8000")
                lines.append("a=rtpmap:0 PCMU/8000")
                lines.append("a=rtpmap:101 telephone-event/8000")
            case .savpProbe:
                var key = [UInt8](repeating: 0, count: 30)
                _ = SecRandomCopyBytes(kSecRandomDefault, 30, &key)
                let keyB64 = Data(key).base64EncodedString()
                lines.append("m=audio \(rtpPort) RTP/SAVP 104 102 101")
                lines.append("b=AS:49")
                lines.append("a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\(keyB64)")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 octet-align=0")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:101 telephone-event/8000")
            }
        }
        lines.append("a=ptime:20")
        lines.append("a=sendrecv")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private func parseSDP(_ sdp: String) -> (ip: String, port: UInt16, codec: VoWiFiAudioCodec, dtmfPT: UInt8, dtmfRate: Int)? {
        var sessionIP: String?
        var mediaIP: String?
        var audioPort: UInt16 = 0
        var offeredPTs: [UInt8] = []
        var rtpmap: [UInt8: String] = [:]
        var fmtp: [UInt8: String] = [:]
        var inAudio = false

        for rawLine in sdp.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("c=IN IP4 ") || line.hasPrefix("c=IN IP6 ") {
                let parts = line.split(separator: " ")
                if parts.count >= 3 {
                    let addr = String(parts[2])
                    if inAudio { mediaIP = addr } else { sessionIP = addr }
                }
            } else if line.hasPrefix("m=") {
                if line.hasPrefix("m=audio ") {
                    inAudio = true
                    let parts = line.split(separator: " ")
                    if parts.count >= 4, let p = UInt16(parts[1]) {
                        audioPort = p
                        offeredPTs = parts[3...].compactMap { UInt8($0) }
                    }
                } else {
                    inAudio = false
                }
            } else if inAudio, line.hasPrefix("a=rtpmap:") {
                let body = line.dropFirst("a=rtpmap:".count)
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2, let pt = UInt8(parts[0]) {
                    rtpmap[pt] = String(parts[1]).uppercased()
                }
            } else if inAudio, line.hasPrefix("a=fmtp:") {
                let body = line.dropFirst("a=fmtp:".count)
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2, let pt = UInt8(parts[0]) {
                    fmtp[pt] = String(parts[1]).lowercased()
                }
            }
        }
        guard let ip = mediaIP ?? sessionIP, audioPort > 0 else { return nil }

        func makeCodec(pt: UInt8) -> VoWiFiAudioCodec? {
            if let mapping = rtpmap[pt] {
                let aligned = (fmtp[pt] ?? "").contains("octet-align=1")
                if mapping.hasPrefix("AMR-WB/") {
                    return VoWiFiAudioCodec(kind: .amrWB, payloadType: pt, octetAligned: aligned)
                }
                if mapping.hasPrefix("AMR/") {
                    return VoWiFiAudioCodec(kind: .amrNB, payloadType: pt, octetAligned: aligned)
                }
                if mapping.hasPrefix("PCMA/") {
                    return VoWiFiAudioCodec(kind: .pcma, payloadType: pt, octetAligned: true)
                }
                if mapping.hasPrefix("PCMU/") {
                    return VoWiFiAudioCodec(kind: .pcmu, payloadType: pt, octetAligned: true)
                }
            } else if pt == 8 {
                return VoWiFiAudioCodec(kind: .pcma, payloadType: 8, octetAligned: true)
            } else if pt == 0 {
                return VoWiFiAudioCodec(kind: .pcmu, payloadType: 0, octetAligned: true)
            }
            return nil
        }

        let candidates = offeredPTs.compactMap { makeCodec(pt: $0) }
        let priority: [VoWiFiCodecKind] = [.amrWB, .amrNB, .pcma, .pcmu]
        let chosen = priority.compactMap { kind in candidates.first(where: { $0.kind == kind }) }.first ?? .defaultPCMU

        var dtmfPT: UInt8 = 101
        var dtmfRate: Int = 8000
        for pt in offeredPTs {
            if let map = rtpmap[pt], map.hasPrefix("TELEPHONE-EVENT/") {
                dtmfPT = pt
                if let rStr = map.split(separator: "/").last, let r = Int(rStr) {
                    dtmfRate = r
                }
                break
            }
        }
        return (ip, audioPort, chosen, dtmfPT, dtmfRate)
    }

    /// Sends an SMS over IP (3GPP TS 24.011 RP-DATA wrapping TS 23.040 SMS-SUBMIT).
    func sendSMS(to destination: String, text: String) async throws {
        guard !activePCSCFIP.isEmpty else {
            throw IMSClientError.missingConfig("IMS 尚未注册就绪")
        }
        let cleanDest = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDest.isEmpty, !text.isEmpty else {
            throw IMSClientError.missingConfig("收件人或短信内容为空")
        }

        rpMsgRef &+= 1
        let overrideSMSC = customSMSC?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let smscSource: String
        let smsc: String
        if !overrideSMSC.isEmpty {
            smsc = overrideSMSC
            smscSource = "手动"
        } else if !identity.smsc.isEmpty {
            smsc = identity.smsc
            smscSource = "卡内EF_SMSP"
        } else {
            smsc = SMSPDU.presetSMSC(for: identity.plmn)
            smscSource = smsc.isEmpty ? "默认" : "预设"
        }
        let tpdu = SMSPDU.encodeSubmit(destination: cleanDest, text: text, msgRef: rpMsgRef)
        let rpData = SMSPDU.buildRPDataMS2Net(msgRef: rpMsgRef, tpdu: tpdu, smsc: smsc)

        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let prefURI = preferredSMSIdentityURI()
        let reqURI = smsc.isEmpty ? "sip:\(activeHomeDomain)" : "sip:\(smsc)@\(activeHomeDomain);user=phone"

        var headerLines = [
            "MESSAGE \(reqURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(prefURI)>;tag=\(String(UUID().uuidString.prefix(8)).lowercased())",
            "To: <\(reqURI)>",
            "Call-ID: \(UUID().uuidString.lowercased())",
            "CSeq: 1 MESSAGE",
            "P-Preferred-Identity: <\(prefURI)>",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Request-Disposition: no-fork",
            "Content-Type: application/vnd.3gpp.sms",
            "Content-Length: \(rpData.count)"
        ]
        if let sr = activeServiceRoute, !sr.isEmpty {
            headerLines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            headerLines.append("Require: sec-agree")
            headerLines.append("Proxy-Require: sec-agree")
            headerLines.append("Security-Verify: \(sv)")
        }
        headerLines.append("")
        headerLines.append("")
        var packet = Data(headerLines.joined(separator: "\r\n").utf8)
        packet.append(rpData)

        log("→ 发送 SMS over IP 至 \(cleanDest) (\(text.count) 字, SMSC=\(smsc.isEmpty ? "默认" : smsc) [\(smscSource)], RP-DATA \(rpData.count)B)")
        try await sendSIPDatagram(packet, label: "SIP MESSAGE (SMS)")
    }

    /// For MO SMS over IP (3GPP TS 24.341), prefer the `tel:` URI from P-Associated-URI
    /// (proven required on Lebara UK & VOXI; falling back to `sip:+...` then `activeIMPU`).
    private func preferredSMSIdentityURI() -> String {
        if let assoc = activeAssociatedURI {
            for part in assoc.split(separator: ",") {
                let s = part.trimmingCharacters(in: .whitespaces)
                if let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r {
                    let candidate = String(s[s.index(after: l)..<r])
                    if candidate.lowercased().hasPrefix("tel:") {
                        return candidate
                    }
                }
            }
        }
        return preferredIdentityURI()
    }

    private func preferredIdentityURI() -> String {
        if let assoc = activeAssociatedURI {
            let parts = assoc.split(separator: ",")
            var sipCandidate: String?
            var telCandidate: String?
            for part in parts {
                let s = part.trimmingCharacters(in: .whitespaces)
                if let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r {
                    let candidate = String(s[s.index(after: l)..<r])
                    let lower = candidate.lowercased()
                    if lower.hasPrefix("sip:+") && sipCandidate == nil {
                        sipCandidate = candidate
                    } else if lower.hasPrefix("tel:") && telCandidate == nil {
                        telCandidate = candidate
                    } else if lower.hasPrefix("sip:") && sipCandidate == nil {
                        sipCandidate = candidate
                    }
                }
            }
            // Prefer sip:+number, then tel:+number (Vodafone DE bars sip:IMSI@...), then any sip:
            if let sip = sipCandidate, sip.lowercased().hasPrefix("sip:+") { return sip }
            if let tel = telCandidate { return tel }
            if let sip = sipCandidate { return sip }
        }
        return activeIMPU
    }

    private func sendSIPDatagram(_ sipData: Data, label: String) async throws {
        let outerNH: UInt8 = activeUseIPv6 ? 41 : 4
        if var gm = activeGm {
            let udp: Data
            if activeUseIPv6 {
                guard let u6 = IPv6UDPPacket.buildUDP(srcIP: activeLocalIP, srcPort: clientPortC, dstIP: activePCSCFIP, dstPort: gm.serverPortS, payload: sipData) else {
                    throw IMSClientError.missingConfig("构造 Gm IPv6/UDP 失败")
                }
                udp = u6
            } else {
                let udpLen = UInt16(8 + sipData.count)
                udp = Data([
                    UInt8(clientPortC >> 8), UInt8(clientPortC & 0xFF),
                    UInt8(gm.serverPortS >> 8), UInt8(gm.serverPortS & 0xFF),
                    UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
                    0x00, 0x00
                ]) + sipData
            }
            let gmESP = try gm.wrapESP(udpDatagram: udp)
            activeGm = gm
            let frags: [Data]
            if activeUseIPv6 {
                frags = IPv6UDPPacket.buildFragments(srcIP: activeLocalIP, dstIP: activePCSCFIP, nextHeader: 50, payload: gmESP, maxPacketBytes: 1280)
            } else {
                guard let rawIP = IPv4UDPPacket.buildRawIPv4(srcIP: activeLocalIP, dstIP: activePCSCFIP, proto: 50, payload: gmESP) else {
                    throw IMSClientError.missingConfig("构造 Gm IPsec IPv4 包失败")
                }
                frags = IPv4UDPPacket.fragmentIPv4(rawIP, maxBytesPerFragment: 1276)
            }
            try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
        } else {
            let frags: [Data]
            if activeUseIPv6 {
                guard let udp = IPv6UDPPacket.buildUDP(srcIP: activeLocalIP, srcPort: localPort, dstIP: activePCSCFIP, dstPort: remotePort, payload: sipData) else {
                    throw IMSClientError.missingConfig("构造 IPv6/UDP 失败")
                }
                frags = IPv6UDPPacket.buildFragments(srcIP: activeLocalIP, dstIP: activePCSCFIP, nextHeader: 17, payload: udp, maxPacketBytes: 1280)
            } else {
                frags = IPv4UDPPacket.buildFragments(srcIP: activeLocalIP, srcPort: localPort, dstIP: activePCSCFIP, dstPort: remotePort, payload: sipData)
            }
            try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
        }
    }

    private func reassembleIPv6IfNeeded(_ p6: (nextHeader: UInt8, payload: Data)) -> (nextHeader: UInt8, payload: Data)? {
        guard p6.nextHeader == 44, p6.payload.count >= 8 else { return p6 }
        let b = [UInt8](p6.payload)
        let origNH = b[0]
        let offField = (UInt16(b[2]) << 8) | UInt16(b[3])
        let offset = Int(offField >> 3) * 8
        let more = (offField & 1) != 0
        let ident = (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7])
        let chunk = p6.payload.subdata(in: 8..<p6.payload.count)

        var entry = ipv6FragBuffers[ident] ?? (nextHeader: origNH, parts: [:], totalLen: nil)
        entry.parts[offset] = chunk
        if !more {
            entry.totalLen = offset + chunk.count
        }
        ipv6FragBuffers[ident] = entry

        guard let totalLen = entry.totalLen else { return nil }
        var combined = Data(count: totalLen)
        var cursor = 0
        while cursor < totalLen {
            guard let part = entry.parts[cursor] else { return nil }
            combined.replaceSubrange(cursor..<(cursor + part.count), with: part)
            cursor += part.count
        }
        ipv6FragBuffers.removeValue(forKey: ident)
        return (entry.nextHeader, combined)
    }

    private func handleInboundESPPacket(_ espIn: Data) {
        guard let decapped = try? tunnel.decapsulate(espPacket: espIn) else {
            log("   [IMS RX] ESP 解封失败 (\(espIn.count)B)")
            return
        }
        callLock.lock()
        let localRTP = activeCallLocalRTPPort
        callLock.unlock()

        let innerIP = decapped.payload
        let rawSIP: Data?
        if activeUseIPv6, let parsed6 = IPv6UDPPacket.parsePacket(innerIP) {
            guard let p6 = reassembleIPv6IfNeeded(parsed6) else { return }
            if p6.nextHeader == 50, let gm = activeGm, let innerUDP = try? gm.unwrapESP(espPacket: p6.payload), innerUDP.count > 8 {
                rawSIP = innerUDP.subdata(in: 8..<innerUDP.count)
            } else if p6.nextHeader == 17, p6.payload.count > 8 {
                let dstP = (UInt16(p6.payload[2]) << 8) | UInt16(p6.payload[3])
                if localRTP != 0 && dstP == localRTP {
                    let rtp = p6.payload.subdata(in: 8..<p6.payload.count)
                    let rxCount = withCallLock { () -> Int in
                        rtpRxCount += 1
                        return rtpRxCount
                    }
                    if rxCount == 1 {
                        log("   [RTP RX] 首包已收 [IPv6] :\(dstP) (\(rtp.count)B)")
                    }
                    rtpEngine.playInboundRTP(rtp)
                    return
                }
                rawSIP = p6.payload.subdata(in: 8..<p6.payload.count)
            } else {
                log("   [IMS RX] 未处理的 IPv6 nextHeader=\(p6.nextHeader) (\(p6.payload.count)B)")
                rawSIP = nil
            }
        } else if let raw = IPv4UDPPacket.parseRawIPv4(innerIP), raw.proto == 50, let gm = activeGm,
                  let innerUDP = try? gm.unwrapESP(espPacket: raw.payload), innerUDP.count > 8 {
            rawSIP = innerUDP.subdata(in: 8..<innerUDP.count)
        } else if let udp = IPv4UDPPacket.parse(innerIP) {
            if localRTP != 0 && udp.dstPort == localRTP {
                let rxCount = withCallLock { () -> Int in
                    rtpRxCount += 1
                    return rtpRxCount
                }
                if rxCount == 1 {
                    log("   [RTP RX] 首包已收 [IPv4] :\(udp.dstPort) (\(udp.payload.count)B)")
                }
                rtpEngine.playInboundRTP(udp.payload)
                return
            }
            rawSIP = udp.payload
        } else {
            log("   [IMS RX] 未识别的内层包 (\(innerIP.count)B, nh=\(decapped.nextHeader))")
            rawSIP = nil
        }

        guard let sipBytes = rawSIP, !sipBytes.isEmpty else { return }
        let sep = Data("\r\n\r\n".utf8)
        guard let range = sipBytes.range(of: sep),
              let headerText = String(data: sipBytes.subdata(in: 0..<range.lowerBound), encoding: .utf8) else {
            return
        }
        let bodyData = sipBytes.subdata(in: range.upperBound..<sipBytes.count)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return }

        var headers: [String: String] = [:]
        var lastHeaderKey: String?
        for line in lines.dropFirst() {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let k = lastHeaderKey {
                headers[k] = (headers[k] ?? "") + " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
                lastHeaderKey = k
            }
        }

        if firstLine.hasPrefix("SIP/2.0 ") {
            let parts = firstLine.split(separator: " ", maxSplits: 2)
            let code = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
            let reason = parts.count >= 3 ? String(parts[2]) : ""
            if code > 0 {
                log("← [IMS RX] \(code) \(reason)")
                if code >= 400 {
                    let preview = headerText.replacingOccurrences(of: "\r\n", with: " | ").prefix(1000)
                    log("   [IMS 详情] \(preview)")
                    if !bodyData.isEmpty, let bodyText = String(data: bodyData, encoding: .utf8) {
                        log("   [IMS 体] \(bodyText.replacingOccurrences(of: "\r\n", with: " | ").prefix(400))")
                    }
                }
            }
            handleCallSIPResponse(code: code, reason: reason, headers: headers, bodyData: bodyData)
            return
        }

        if firstLine.hasPrefix("OPTIONS ") {
            sendSimple200OK(headers: headers)
            return
        }

        if firstLine.hasPrefix("INVITE ") {
            handleIncomingInvite(headers: headers, bodyData: bodyData)
            return
        }

        if firstLine.hasPrefix("ACK ") {
            return
        }

        if firstLine.hasPrefix("BYE ") {
            sendSimple200OK(headers: headers)
            callLock.lock()
            let matches = (headers["call-id"] == activeCallID)
            let cb = onCallStateChanged
            callLock.unlock()
            if matches {
                log("📞 对方已挂断 (BYE)")
                clearCallState()
                cb?(.ended("对方已挂断"))
            }
            return
        }

        if firstLine.hasPrefix("CANCEL ") {
            sendSimple200OK(headers: headers)
            callLock.lock()
            let matches = (headers["call-id"] == activeCallID && !activeCallConnected)
            let inviteHdrs = activeIncomingInviteHeaders
            let cb = onCallStateChanged
            callLock.unlock()
            if matches {
                if let inviteHdrs {
                    sendStatusResponse(code: 487, reason: "Request Terminated", headers: inviteHdrs)
                }
                log("📞 对方已取消呼叫 (CANCEL)")
                clearCallState()
                cb?(.ended("对方已取消"))
            }
            return
        }

        if firstLine.hasPrefix("NOTIFY ") {
            log("← [IMS RX] NOTIFY")
            sendSimple200OK(headers: headers)
            return
        }

        if firstLine.hasPrefix("MESSAGE ") {
            sendSimple200OK(headers: headers)
            let contentType = headers["content-type"]?.lowercased() ?? ""
            if contentType.contains("vnd.3gpp.sms"), let rp = SMSPDU.parseRP(bodyData) {
                switch rp.mti {
                case 0x01:
                    if let sms = SMSPDU.decodeDeliver(tpdu: rp.tpdu) {
                        let fp = "\(rp.msgRef)|\(sms.sender)|\(sms.text)"
                        let now = Date()
                        let isDuplicate = recentSMSFingerprints[fp].map { now.timeIntervalSince($0) < 300 } ?? false
                        recentSMSFingerprints[fp] = now
                        if !isDuplicate {
                            log("📩 收到短信来自 \(sms.sender)：\(sms.text)")
                            onIncomingSMS?(sms.sender, sms.text)
                        } else {
                            log("ℹ️ 忽略重复推送的短信 (msgRef=\(rp.msgRef), \(sms.sender))")
                        }
                        sendRPAck(msgRef: rp.msgRef, replyToHeader: headers["from"], callIDHeader: headers["call-id"])
                    } else {
                        log("⚠️ 收到 RP-DATA (msgRef=\(rp.msgRef)) 但 SMS-DELIVER 解码失败 (\(rp.tpdu.count)B)")
                    }
                case 0x03:
                    log("✅ 短信已送达 SMSC (RP-ACK msgRef=\(rp.msgRef))")
                case 0x05:
                    let c = rp.cause
                    let desc = c.map { "\($0) \(SMSPDU.rpCauseDescription($0))" } ?? "unknown"
                    let hexBody = bodyData.map { String(format: "%02X", $0) }.joined()
                    let fromH = headers["from"] ?? "<none>"
                    log("❌ 短信被 SMSC 拒绝 (RP-ERROR msgRef=\(rp.msgRef), cause=\(desc))")
                    log("   [RP-ERROR] from=\(fromH) raw=\(hexBody)")
                default:
                    log("ℹ️ 收到 3GPP SMS 控制帧 mti=0x\(String(format: "%02X", rp.mti)) ref=\(rp.msgRef) (\(bodyData.count)B)")
                }
            } else if contentType.contains("text/plain"), let text = String(data: bodyData, encoding: .utf8), !text.isEmpty {
                let from = extractSIPUser(headers["from"]) ?? "未知号码"
                log("📩 收到文本消息来自 \(from)：\(text)")
                onIncomingSMS?(from, text)
            } else {
                log("ℹ️ 收到未识别 MESSAGE ct=\(contentType) len=\(bodyData.count)B")
            }
        }
    }

    private func handleCallSIPResponse(code: Int, reason: String, headers: [String: String], bodyData: Data) {
        callLock.lock()
        guard let callIDVal = activeCallID, headers["call-id"] == callIDVal else {
            callLock.unlock()
            return
        }
        let cseqHeader = headers["cseq"]?.uppercased() ?? ""
        guard cseqHeader.contains("INVITE") else {
            callLock.unlock()
            return
        }
        let number = activeCallNumber
        let cb = onCallStateChanged

        if let toHdr = headers["to"] {
            activeCallToHeader = toHdr
            if let tagRange = toHdr.lowercased().range(of: "tag=") {
                let rest = toHdr[tagRange.upperBound...]
                activeCallToTag = String(rest.prefix(while: { $0 != ";" && $0 != " " && $0 != ">" }))
            }
        }
        if let contact = headers["contact"],
           let l = contact.firstIndex(of: "<"),
           let r = contact.firstIndex(of: ">"), l < r {
            activeCallRemoteTarget = String(contact[contact.index(after: l)..<r])
        }
        if let rr = headers["record-route"], !rr.isEmpty {
            activeCallRecordRoute = rr
        }

        if let sdpText = String(data: bodyData, encoding: .utf8), !sdpText.isEmpty, let parsedSDP = parseSDP(sdpText) {
            activeCallRemoteIP = parsedSDP.ip
            activeCallRemoteRTPPort = parsedSDP.port
            activeCallCodec = parsedSDP.codec
            activeCallDTMFPT = parsedSDP.dtmfPT
            activeCallDTMFRate = parsedSDP.dtmfRate
        }
        let remoteIP = activeCallRemoteIP
        let remotePort = activeCallRemoteRTPPort
        let codec = activeCallCodec
        let remoteTarget = activeCallRemoteTarget
        let fromHdr = activeCallFromHeader
        let toHdr = activeCallToHeader
        let recRoute = activeCallRecordRoute
        let origCSeq = activeCallCSeq
        let origBranch = activeCallBranch
        let alreadyConnected = activeCallConnected
        let earlyMediaStarted = activeCallEarlyMediaStarted
        let mediaKey = activeCallMediaKey
        let probeIdx = activeCallProbeIndex
        let autoProbe = activeCallAutoProbeEnabled
        let orderedProfiles = SDPProbeProfile.ordered(forPLMN: identity.plmn)
        let curProfile = orderedProfiles[min(probeIdx, orderedProfiles.count - 1)]
        let nextMediaKey = "\(remoteIP):\(remotePort):\(codec.kind.rawValue):\(codec.payloadType):\(codec.octetAligned)"

        if code == 200 && !alreadyConnected {
            activeCallConnected = true
        }
        let shouldStartEarly = (code == 183 || code == 180) && !remoteIP.isEmpty && remotePort > 0 && (!earlyMediaStarted || mediaKey != nextMediaKey)
        let shouldStartConnected = (code == 200 && !alreadyConnected) && (!earlyMediaStarted || mediaKey != nextMediaKey)
        if shouldStartEarly || shouldStartConnected {
            activeCallEarlyMediaStarted = true
            activeCallMediaKey = nextMediaKey
        }
        callLock.unlock()

        if code == 180 || code == 183 {
            SDPProbeProfile.savePreferred(curProfile, forPLMN: identity.plmn)
            let sdpInfo = !remoteIP.isEmpty ? " SDP=\(remoteIP):\(remotePort) \(codec.displayName)" : ""
            let reqHdr = headers["require"].map { " Require=\($0)" } ?? ""
            log("📞 对方振铃中 (\(code) \(reason)) [命中: \(curProfile.label)]\(sdpInfo)\(reqHdr)")
            if shouldStartEarly {
                log("   🔊 启动早媒体回铃音 (\(codec.displayName))")
                startRTPMedia(remoteIP: remoteIP, remotePort: remotePort, codec: codec)
            }
            cb?(.ringing(number))
            return
        }

        if code == 200 && !alreadyConnected {
            SDPProbeProfile.savePreferred(curProfile, forPLMN: identity.plmn)
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: nil)
            if shouldStartConnected {
                log("✅ 呼叫已接通，启动 \(codec.displayName) RTP (\(remoteIP):\(remotePort))")
                startRTPMedia(remoteIP: remoteIP, remotePort: remotePort, codec: codec)
            } else {
                log("✅ 呼叫已接通（无缝衔接早媒体 RTP \(remoteIP):\(remotePort)）")
            }
            cb?(.connected(number, Date()))
            return
        }

        if code == 488 && autoProbe && probeIdx + 1 < orderedProfiles.count {
            let shouldRetry = withCallLock { () -> Bool in
                guard activeCallID == callIDVal && activeCallAutoProbeEnabled else { return false }
                activeCallAutoProbeEnabled = false
                return true
            }
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: origBranch)
            guard shouldRetry else { return }
            log("ℹ️ 探测 [\(curProfile.label)] 返回 488，自动切换下一种 SDP 配置重试…")
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { return }
                let stillSame = self.withCallLock { self.activeCallID == callIDVal }
                guard stillSame else { return }
                try? await self.sendInvite(to: number, probeIndex: probeIdx + 1)
            }
            return
        }

        if code >= 400 {
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: origBranch)
            var diagParts: [String] = []
            for k in ["reason", "warning", "require", "unsupported", "retry-after"] {
                if let v = headers[k], !v.isEmpty {
                    diagParts.append("\(k)=\(v)")
                }
            }
            let diagText = diagParts.isEmpty ? "" : " [\(diagParts.joined(separator: "; "))]"
            log("❌ 呼叫被拒绝或失败：\(code) \(reason)\(diagText)")
            clearCallState()
            cb?(.ended("呼叫失败 (\(code))"))
        }
    }

    private func handleIncomingInvite(headers: [String: String], bodyData: Data) {
        callLock.lock()
        let busy = (activeCallID != nil)
        callLock.unlock()
        if busy {
            sendStatusResponse(code: 486, reason: "Busy Here", headers: headers)
            return
        }
        guard let callIDVal = headers["call-id"] else { return }
        let caller = extractSIPUser(headers["from"]) ?? "未知来电"
        let toTag = String(UUID().uuidString.prefix(8)).lowercased()
        let localRTP = UInt16(Int.random(in: 16384...32760) & ~1)
        let sdpText = String(data: bodyData, encoding: .utf8) ?? ""
        let parsedSDP = parseSDP(sdpText)

        var toHdr = headers["to"] ?? "<\(activeIMPU)>"
        if !toHdr.lowercased().contains("tag=") {
            toHdr += ";tag=\(toTag)"
        }
        var remoteTarget = activeIMPU
        if let contact = headers["contact"],
           let l = contact.firstIndex(of: "<"),
           let r = contact.firstIndex(of: ">"), l < r {
            remoteTarget = String(contact[contact.index(after: l)..<r])
        }

        callLock.lock()
        activeCallID = callIDVal
        activeCallToTag = toTag
        activeCallFromHeader = headers["from"] ?? ""
        activeCallToHeader = toHdr
        activeCallRemoteTarget = remoteTarget
        activeCallRemoteIP = parsedSDP?.ip ?? ""
        activeCallRemoteRTPPort = parsedSDP?.port ?? 0
        activeCallCodec = parsedSDP?.codec ?? .defaultPCMU
        activeCallLocalRTPPort = localRTP
        activeCallNumber = caller
        activeCallConnected = false
        activeCallIsIncoming = true
        activeCallRecordRoute = headers["record-route"]
        activeIncomingInviteHeaders = headers
        let cb = onCallStateChanged
        callLock.unlock()

        log("📲 收到来电：\(caller) (RTP \(parsedSDP?.ip ?? "—"):\(parsedSDP?.port ?? 0), \(parsedSDP?.codec.displayName ?? "—"))")
        var ringingHeaders = headers
        ringingHeaders["to"] = toHdr
        sendStatusResponse(code: 180, reason: "Ringing", headers: ringingHeaders)
        cb?(.incoming(caller))
    }

    private func sendCallACK(callID: String, remoteTarget: String, fromHdr: String, toHdr: String, cseq: Int, route: String?, branch: String? = nil) {
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort
        let viaBranch = (branch?.isEmpty == false) ? branch! : "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        var lines = [
            "ACK \(remoteTarget) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(viaBranch);rport",
            "Max-Forwards: 70",
            "From: \(fromHdr)",
            "To: \(toHdr)",
            "Call-ID: \(callID)",
            "CSeq: \(cseq) ACK"
        ]
        if let rr = route ?? activeServiceRoute, !rr.isEmpty {
            lines.append("Route: \(rr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            lines.append("Require: sec-agree")
            lines.append("Proxy-Require: sec-agree")
            lines.append("Security-Verify: \(sv)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        let data = Data(lines.joined(separator: "\r\n").utf8)
        Task {
            try? await sendSIPDatagram(data, label: "SIP ACK")
        }
    }

    private func sendStatusResponse(code: Int, reason: String, headers: [String: String]) {
        var lines = ["SIP/2.0 \(code) \(reason)"]
        for key in ["via", "from", "to", "call-id", "cseq"] {
            if let val = headers[key] {
                let title = key.split(separator: "-").map { $0.capitalized }.joined(separator: "-")
                lines.append("\(title): \(val)")
            }
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        let data = Data(lines.joined(separator: "\r\n").utf8)
        Task {
            try? await sendSIPDatagram(data, label: "SIP \(code) \(reason)")
        }
    }

    private func sendSimple200OK(headers: [String: String]) {
        sendStatusResponse(code: 200, reason: "OK", headers: headers)
    }

    private func sendRPAck(msgRef: UInt8, replyToHeader: String?, callIDHeader: String?) {
        let ack = SMSPDU.buildRPAckMS2Net(msgRef: msgRef)
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = activeGm != nil ? clientPortS : localPort
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let prefURI = preferredIdentityURI()
        let reqURI: String
        if let from = replyToHeader, let l = from.firstIndex(of: "<"), let r = from.firstIndex(of: ">"), l < r {
            reqURI = String(from[from.index(after: l)..<r])
        } else {
            reqURI = "sip:\(activeHomeDomain)"
        }
        var headerLines = [
            "MESSAGE \(reqURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(prefURI)>;tag=\(String(UUID().uuidString.prefix(8)).lowercased())",
            "To: <\(reqURI)>",
            "Call-ID: \(callIDHeader ?? UUID().uuidString.lowercased())",
            "CSeq: 1 MESSAGE",
            "P-Preferred-Identity: <\(prefURI)>",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Request-Disposition: no-fork",
            "Content-Type: application/vnd.3gpp.sms",
            "Content-Length: \(ack.count)"
        ]
        if let sr = activeServiceRoute, !sr.isEmpty {
            headerLines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            headerLines.append("Require: sec-agree")
            headerLines.append("Proxy-Require: sec-agree")
            headerLines.append("Security-Verify: \(sv)")
        }
        headerLines.append("")
        headerLines.append("")
        var packet = Data(headerLines.joined(separator: "\r\n").utf8)
        packet.append(ack)
        Task {
            try? await sendSIPDatagram(packet, label: "SIP MESSAGE (RP-ACK)")
        }
    }

    private func extractSIPUser(_ fromHeader: String?) -> String? {
        guard let fromHeader else { return nil }
        let lower = fromHeader.lowercased()
        if let start = lower.range(of: "tel:")?.upperBound {
            let idx = fromHeader.index(fromHeader.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: start))
            let rest = fromHeader[idx...]
            let user = rest.prefix(while: { $0 != ";" && $0 != ">" && $0 != " " })
            if !user.isEmpty { return String(user) }
        }
        if let start = lower.range(of: "sip:")?.upperBound {
            let idx = fromHeader.index(fromHeader.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: start))
            let rest = fromHeader[idx...]
            if let end = rest.firstIndex(of: "@") {
                return String(rest[..<end])
            }
        }
        return nil
    }

    private func computeAKAv1MD5Response(
        username: String,
        realm: String,
        resBytes: Data,
        method: String,
        uri: String,
        nonce: String,
        qop: String?,
        nc: String,
        cnonce: String
    ) -> String {
        func md5Hex(_ data: Data) -> String {
            Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        var ha1Input = Data("\(username):\(realm):".utf8)
        ha1Input.append(resBytes)
        let ha1 = md5Hex(ha1Input)
        let ha2 = md5Hex(Data("\(method):\(uri)".utf8))
        if let qop, qop.contains("auth") {
            return md5Hex(Data("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)".utf8))
        } else {
            return md5Hex(Data("\(ha1):\(nonce):\(ha2)".utf8))
        }
    }
}

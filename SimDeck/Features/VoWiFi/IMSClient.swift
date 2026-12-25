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
    private var ipv6FragBuffers: [UInt32: (nextHeader: UInt8, parts: [Int: Data], totalLen: Int?)] = [:]
    private var recentSMSFingerprints: [String: Date] = [:]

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
        session.setIncomingESPHandler(nil)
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
        let innerIP = decapped.payload
        let rawSIP: Data?
        if activeUseIPv6, let parsed6 = IPv6UDPPacket.parsePacket(innerIP) {
            guard let p6 = reassembleIPv6IfNeeded(parsed6) else { return }
            if p6.nextHeader == 50, let gm = activeGm, let innerUDP = try? gm.unwrapESP(espPacket: p6.payload), innerUDP.count > 8 {
                rawSIP = innerUDP.subdata(in: 8..<innerUDP.count)
            } else if p6.nextHeader == 17, p6.payload.count > 8 {
                rawSIP = p6.payload.subdata(in: 8..<p6.payload.count)
            } else {
                log("   [IMS RX] 未处理的 IPv6 nextHeader=\(p6.nextHeader) (\(p6.payload.count)B)")
                rawSIP = nil
            }
        } else if let raw = IPv4UDPPacket.parseRawIPv4(innerIP), raw.proto == 50, let gm = activeGm,
                  let innerUDP = try? gm.unwrapESP(espPacket: raw.payload), innerUDP.count > 8 {
            rawSIP = innerUDP.subdata(in: 8..<innerUDP.count)
        } else if let udp = IPv4UDPPacket.parse(innerIP) {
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

        if firstLine.hasPrefix("SIP/2.0 ") {
            let parts = firstLine.split(separator: " ", maxSplits: 2)
            let code = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
            let reason = parts.count >= 3 ? String(parts[2]) : ""
            if code > 0 {
                log("← [IMS RX] \(code) \(reason)")
                if code >= 400 {
                    let preview = headerText.replacingOccurrences(of: "\r\n", with: " | ").prefix(260)
                    log("   [IMS 详情] \(preview)")
                }
            }
            return
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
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

    private func sendSimple200OK(headers: [String: String]) {
        var lines = ["SIP/2.0 200 OK"]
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
            try? await sendSIPDatagram(data, label: "SIP 200 OK")
        }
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
        if let start = fromHeader.range(of: "sip:")?.upperBound {
            let rest = fromHeader[start...]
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

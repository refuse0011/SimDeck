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

final class IMSClient {
    typealias LogHandler = (String) -> Void
    typealias USIMAuthProvider = (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult

    private let session: IKEv2Session
    private let tunnel: UserspaceESPTunnel
    private let identity: USIMIdentity
    private let homeDomainOverride: String?
    private let customIMEI: String?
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

    init(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        identity: USIMIdentity,
        homeDomainOverride: String? = nil,
        customIMEI: String? = nil,
        usimAuth: @escaping USIMAuthProvider,
        log: @escaping LogHandler
    ) {
        self.session = session
        self.tunnel = tunnel
        self.identity = identity
        self.homeDomainOverride = homeDomainOverride
        self.customIMEI = customIMEI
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
                    return IMSRegistrationResult(
                        statusCode: 200,
                        reason: parsed2.reason,
                        associatedURI: parsed2.headers["p-associated-uri"],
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
                    return IMSRegistrationResult(
                        statusCode: 200,
                        reason: parsed2.reason,
                        associatedURI: parsed2.headers["p-associated-uri"],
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

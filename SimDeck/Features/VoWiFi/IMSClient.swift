import Foundation
import CryptoKit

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

final class IMSClient {
    typealias LogHandler = (String) -> Void
    typealias USIMAuthProvider = (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult

    private let session: IKEv2Session
    private let tunnel: UserspaceESPTunnel
    private let identity: USIMIdentity
    private let homeDomainOverride: String?
    private let usimAuth: USIMAuthProvider
    private let log: LogHandler

    private let localPort: UInt16 = 5060
    private let remotePort: UInt16 = 5060
    private let callID = UUID().uuidString.lowercased()
    private let fromTag = String(UUID().uuidString.prefix(8)).lowercased()
    private var cseq = 1

    init(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        identity: USIMIdentity,
        homeDomainOverride: String? = nil,
        usimAuth: @escaping USIMAuthProvider,
        log: @escaping LogHandler
    ) {
        self.session = session
        self.tunnel = tunnel
        self.identity = identity
        self.homeDomainOverride = homeDomainOverride
        self.usimAuth = usimAuth
        self.log = log
    }

    func register() async throws -> IMSRegistrationResult {
        guard !tunnel.innerIPv4.isEmpty else {
            throw IMSClientError.missingConfig("未分配内网 IPv4")
        }
        guard !tunnel.pcscfAddresses.isEmpty else {
            throw IMSClientError.missingConfig("未下发 P-CSCF 地址")
        }

        let trimmedOverride = homeDomainOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let homeDomain = trimmedOverride.isEmpty ? identity.defaultIMSDomain : trimmedOverride
        let impi = "\(identity.imsi)@\(homeDomain)"
        let impu = "sip:\(identity.imsi)@\(homeDomain)"

        var lastError: Error?
        for pcscfIP in tunnel.pcscfAddresses {
            do {
                return try await registerWithPCSCF(pcscfIP: pcscfIP, homeDomain: homeDomain, impi: impi, impu: impu)
            } catch {
                lastError = error
                log("⚠️ P-CSCF \(pcscfIP) 失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? IMSClientError.missingConfig("所有 P-CSCF 均无法响应")
    }

    private func registerWithPCSCF(pcscfIP: String, homeDomain: String, impi: String, impu: String) async throws -> IMSRegistrationResult {
        // 1. Initial SIP REGISTER (unauthenticated)
        let req1 = buildRegister(
            homeDomain: homeDomain,
            impi: impi,
            impu: impu,
            pcscfIP: pcscfIP,
            authHeader: "Digest username=\"\(impi)\", realm=\"\(homeDomain)\", nonce=\"\", uri=\"sip:\(homeDomain)\", response=\"\""
        )
        log("→ ESP 发送 SIP REGISTER #1 至 \(pcscfIP):\(remotePort) (domain=\(homeDomain))")
        let resp1 = try await sendAndReceiveSIP(req1, to: pcscfIP, label: "SIP REGISTER #1")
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
        guard let nonceB64 = params["nonce"],
              let nonceBytes = Data(base64Encoded: nonceB64),
              nonceBytes.count >= 32 else {
            throw IMSClientError.invalidChallenge("nonce 缺失或不足 32 字节（非 AKAv1-MD5 质询）")
        }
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
            let reqSync = buildRegister(homeDomain: homeDomain, impi: impi, impu: impu, pcscfIP: pcscfIP, authHeader: resyncAuth)
            let respSync = try await sendAndReceiveSIP(reqSync, to: pcscfIP, label: "SIP REGISTER (resync)")
            let parsedSync = parseSIPResponse(respSync)
            log("← SIP resync 响应: \(parsedSync.statusCode) \(parsedSync.reason)")
            throw IMSClientError.rejected(parsedSync.statusCode, "\(parsedSync.reason) (已完成 AUTS 同步，请重试)")

        case .success(let res, _, _):
            log("✅ IMS USIM 鉴权成功！RES=\(res.count)B")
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

            cseq += 1
            let req2 = buildRegister(
                homeDomain: homeDomain,
                impi: impi,
                impu: impu,
                pcscfIP: pcscfIP,
                authHeader: "Digest " + authParts.joined(separator: ", ")
            )
            log("→ ESP 发送 SIP REGISTER #2 (AKAv1-MD5)…")
            let resp2 = try await sendAndReceiveSIP(req2, to: pcscfIP, label: "SIP REGISTER #2")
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
            throw IMSClientError.rejected(parsed2.statusCode, parsed2.reason)
        }
    }

    private func sendAndReceiveSIP(_ sipText: String, to pcscfIP: String, label: String) async throws -> String {
        let sipData = Data(sipText.utf8)
        guard let ipPacket = IPv4UDPPacket.build(
            srcIP: tunnel.innerIPv4,
            srcPort: localPort,
            dstIP: pcscfIP,
            dstPort: remotePort,
            payload: sipData
        ) else {
            throw IMSClientError.missingConfig("构造 IPv4/UDP 包失败")
        }

        let inboundIP = try await session.exchangeESP(tunnel: tunnel, ipPacket: ipPacket, label: label, timeout: 6.0)
        guard let udp = IPv4UDPPacket.parse(inboundIP),
              let text = String(data: udp.payload, encoding: .utf8) else {
            throw IMSClientError.invalidChallenge("收到非 UDP/UTF-8 响应 (\(inboundIP.count)B)")
        }
        return text
    }

    private func buildRegister(
        homeDomain: String,
        impi: String,
        impu: String,
        pcscfIP: String,
        authHeader: String
    ) -> String {
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(12).lowercased())"
        let lines = [
            "REGISTER sip:\(homeDomain) SIP/2.0",
            "Via: SIP/2.0/UDP \(tunnel.innerIPv4):\(localPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(impu)>;tag=\(fromTag)",
            "To: <\(impu)>",
            "Call-ID: \(callID)",
            "CSeq: \(cseq) REGISTER",
            "Contact: <sip:\(identity.imsi)@\(tunnel.innerIPv4):\(localPort)>;+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\";+g.3gpp.smsip",
            "Expires: 600000",
            "Supported: path, gruu",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=000000000000",
            "User-Agent: SimDeck-IMS/1.0",
            "Authorization: \(authHeader)",
            "Content-Length: 0",
            "",
            ""
        ]
        return lines.joined(separator: "\r\n")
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
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return (code, reason, headers)
    }

    private func parseDigestParams(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        let cleaned = header.replacingOccurrences(of: "Digest ", with: "")
        let pairs = cleaned.split(separator: ",")
        for rawPair in pairs {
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
        ha1Input.append(resBytes) // RFC 3310: raw RES bytes as password
        let ha1 = md5Hex(ha1Input)
        let ha2 = md5Hex(Data("\(method):\(uri)".utf8))
        if let qop, qop.contains("auth") {
            return md5Hex(Data("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)".utf8))
        } else {
            return md5Hex(Data("\(ha1):\(nonce):\(ha2)".utf8))
        }
    }
}

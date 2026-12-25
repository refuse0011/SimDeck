import Foundation
import Network
import Darwin

enum VoWiFiStage: Int, CaseIterable {
    case resolve = 0
    case ike = 1
    case auth = 2
    case tunnel = 3
    case ims = 4
    case ready = 5

    var shortLabel: String {
        switch self {
        case .resolve: return "解析"
        case .ike: return "IKE"
        case .auth: return "认证"
        case .tunnel: return "隧道"
        case .ims: return "IMS"
        case .ready: return "就绪"
        }
    }
}

struct USIMIdentity: Equatable {
    let imsi: String
    let mcc: String
    let mnc: String
    var smsc: String = ""

    var plmn: String { "\(mcc)\(mnc)" }

    var defaultEPDGHost: String {
        let paddedMNC = mnc.count == 2 ? "0\(mnc)" : mnc
        return "epdg.epc.mnc\(paddedMNC).mcc\(mcc).pub.3gppnetwork.org"
    }

    var defaultIMSDomain: String {
        let paddedMNC = mnc.count == 2 ? "0\(mnc)" : mnc
        return "ims.mnc\(paddedMNC).mcc\(mcc).3gppnetwork.org"
    }

    var eapAKANAI: String {
        let paddedMNC = mnc.count == 2 ? "0\(mnc)" : mnc
        return "0\(imsi)@nai.epc.mnc\(paddedMNC).mcc\(mcc).3gppnetwork.org"
    }
}

struct EPDGResolveResult {
    let host: String
    let ipv4Addresses: [String]
    let ipv6Addresses: [String]
    let latencyMs: Int

    var allAddresses: [String] { ipv4Addresses + ipv6Addresses }
    var primaryAddress: String? { ipv4Addresses.first ?? ipv6Addresses.first }
}

enum EPDGResolver {
    static func isFakeIP(_ ip: String) -> Bool {
        ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") || ip.contains("c612:") || ip.contains("c613:")
    }

    /// Resolves real IPv4 addresses via DNS-over-HTTPS (Cloudflare / Google) to bypass system Fake-IP.
    static func resolveRealViaDoH(host: String) async throws -> [String] {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return [] }

        let endpoints = [
            "https://1.1.1.1/dns-query?name=\(cleanHost)&type=A",
            "https://dns.google/resolve?name=\(cleanHost)&type=A"
        ]

        for urlStr in endpoints {
            guard let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 5)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let answers = json["Answer"] as? [[String: Any]] else {
                    continue
                }
                let ips = answers.compactMap { ans -> String? in
                    guard (ans["type"] as? Int) == 1, let ip = ans["data"] as? String else { return nil }
                    return isFakeIP(ip) ? nil : ip
                }
                if !ips.isEmpty {
                    return Array(NSOrderedSet(array: ips)) as? [String] ?? ips
                }
            } catch {
                continue
            }
        }
        return []
    }

    static func resolve(host: String) async throws -> EPDGResolveResult {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            throw NSError(domain: "EPDGResolver", code: -1, userInfo: [NSLocalizedDescriptionKey: "ePDG 域名为空"])
        }

        let start = Date()
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_DGRAM
                hints.ai_protocol = IPPROTO_UDP

                var res: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(cleanHost, "500", &hints, &res)
                guard status == 0, let first = res else {
                    let msg = String(cString: gai_strerror(status))
                    cont.resume(throwing: NSError(
                        domain: "EPDGResolver",
                        code: Int(status),
                        userInfo: [NSLocalizedDescriptionKey: "DNS 解析失败：\(msg)"]
                    ))
                    return
                }
                defer { freeaddrinfo(res) }

                var v4: [String] = []
                var v6: [String] = []
                var ptr: UnsafeMutablePointer<addrinfo>? = first

                while let info = ptr?.pointee {
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if info.ai_family == AF_INET, let sa = info.ai_addr {
                        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                            var addr = sin.pointee.sin_addr
                            if inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil {
                                let ip = String(cString: buffer)
                                if !v4.contains(ip) { v4.append(ip) }
                            }
                        }
                    } else if info.ai_family == AF_INET6, let sa = info.ai_addr {
                        sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                            var addr = sin6.pointee.sin6_addr
                            if inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count)) != nil {
                                let ip = String(cString: buffer)
                                if !v6.contains(ip) { v6.append(ip) }
                            }
                        }
                    }
                    ptr = info.ai_next
                }

                let latency = Int(Date().timeIntervalSince(start) * 1000)
                cont.resume(returning: EPDGResolveResult(
                    host: cleanHost,
                    ipv4Addresses: v4,
                    ipv6Addresses: v6,
                    latencyMs: latency
                ))
            }
        }
    }
}

struct IKEv2InitProbeResult {
    let responderSPI: String
    let exchangeType: UInt8
    let nextPayload: UInt8
    let responseBytes: Int
    let latencyMs: Int
    let port: UInt16
    let rawPreviewHex: String
    let notifySummary: String?
}

enum IKEv2Probe {
    /// Sends a minimal RFC 7296 IKE_SA_INIT datagram (NAT-T UDP/4500 or UDP/500)
    /// to verify that the operator ePDG responds to IKEv2 negotiation.
    static func sendSAInitProbe(
        to host: String,
        port: UInt16 = 500,
        timeoutSeconds: Double = 5.0
    ) async throws -> IKEv2InitProbeResult {
        let packet = buildMinimalSAInitPacket(useNonESPMarker: port == 4500)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "IKEv2Probe", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效端口 \(port)"])
        }

        let start = Date()
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .udp)

        return try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var finished = false

            func finish(_ result: Result<IKEv2InitProbeResult, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                connection.cancel()
                cont.resume(with: result)
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(.failure(NSError(
                    domain: "IKEv2Probe",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "UDP \(port) 等待 ePDG IKE_SA_INIT 响应超时 (\(Int(timeoutSeconds))s)"]
                )))
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: packet, completion: .contentProcessed { sendErr in
                        if let sendErr {
                            finish(.failure(sendErr))
                            return
                        }
                        connection.receiveMessage { data, _, _, recvErr in
                            if let recvErr {
                                finish(.failure(recvErr))
                                return
                            }
                            guard let data, data.count >= 28 else {
                                finish(.failure(NSError(
                                    domain: "IKEv2Probe",
                                    code: -3,
                                    userInfo: [NSLocalizedDescriptionKey: "收到无效/过短的响应（\(data?.count ?? 0)B）"]
                                )))
                                return
                            }

                            var offset = 0
                            // Strip 4-byte non-ESP marker on UDP/4500
                            if port == 4500 && data.count >= 32 && data.prefix(4) == Data([0, 0, 0, 0]) {
                                offset = 4
                            }

                            let ike = data.subdata(in: offset..<data.count)
                            guard ike.count >= 28 else {
                                finish(.failure(NSError(
                                    domain: "IKEv2Probe",
                                    code: -4,
                                    userInfo: [NSLocalizedDescriptionKey: "IKEv2 头部长度不足"]
                                )))
                                return
                            }

                            let responderSPI = ike.subdata(in: 8..<16).map { String(format: "%02X", $0) }.joined()
                            let nextPayload = ike[16]
                            let exchangeType = ike[18]
                            let latency = Int(Date().timeIntervalSince(start) * 1000)
                            let preview = ike.prefix(48).map { String(format: "%02X", $0) }.joined(separator: " ")
                            let notify = Self.parseNotifySummary(from: ike)

                            finish(.success(IKEv2InitProbeResult(
                                responderSPI: responderSPI,
                                exchangeType: exchangeType,
                                nextPayload: nextPayload,
                                responseBytes: ike.count,
                                latencyMs: latency,
                                port: port,
                                rawPreviewHex: preview,
                                notifySummary: notify
                            )))
                        }
                    })
                case .failed(let err):
                    finish(.failure(err))
                default:
                    break
                }
            }

            connection.start(queue: DispatchQueue(label: "com.example.simdeck.ikeprobe"))
        }
    }

    private static func buildMinimalSAInitPacket(useNonESPMarker: Bool) -> Data {
        func randomBytes(_ count: Int) -> Data {
            var bytes = [UInt8](repeating: 0, count: count)
            _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
            return Data(bytes)
        }

        // Proposal 1: IKE, AES-CBC-256 + HMAC-SHA256-128 + PRF-HMAC-SHA256 + DH Group 14 (2048-bit MODP)
        let transforms: [[UInt8]] = [
            // Transform 1: ENCR AES-CBC (12), Key Length 256 (0x800E0100)
            [0x03, 0x00, 0x00, 0x0C, 0x01, 0x00, 0x00, 0x0C, 0x80, 0x0E, 0x01, 0x00],
            // Transform 2: PRF HMAC-SHA2-256 (5)
            [0x03, 0x00, 0x00, 0x08, 0x02, 0x00, 0x00, 0x05],
            // Transform 3: INTEG HMAC-SHA2-256-128 (12)
            [0x03, 0x00, 0x00, 0x08, 0x03, 0x00, 0x00, 0x0C],
            // Transform 4: DH Group 14 (MODP 2048) (last transform = 0x00)
            [0x00, 0x00, 0x00, 0x08, 0x04, 0x00, 0x00, 0x0E]
        ]

        var proposal = Data()
        let propLen = 8 + transforms.reduce(0) { $0 + $1.count }
        proposal.append(contentsOf: [0x00, 0x00, UInt8((propLen >> 8) & 0xFF), UInt8(propLen & 0xFF)])
        proposal.append(contentsOf: [0x01, 0x01, 0x00, UInt8(transforms.count)]) // Prop #1, IKE, no SPI, 4 transforms
        for t in transforms { proposal.append(contentsOf: t) }

        // SA payload (Next = KE = 34)
        var sa = Data()
        let saLen = 4 + proposal.count
        sa.append(contentsOf: [34, 0x00, UInt8((saLen >> 8) & 0xFF), UInt8(saLen & 0xFF)])
        sa.append(proposal)

        // KE payload (Next = Nonce = 40, DH Group 14, 256-byte placeholder pubkey for reachability probe)
        let kePub = randomBytes(256)
        var ke = Data()
        let keLen = 8 + kePub.count
        ke.append(contentsOf: [40, 0x00, UInt8((keLen >> 8) & 0xFF), UInt8(keLen & 0xFF)])
        ke.append(contentsOf: [0x00, 0x0E, 0x00, 0x00])
        ke.append(kePub)

        // Nonce payload (Next = 0, 32 bytes)
        let nonceBytes = randomBytes(32)
        var ni = Data()
        let niLen = 4 + nonceBytes.count
        ni.append(contentsOf: [0x00, 0x00, UInt8((niLen >> 8) & 0xFF), UInt8(niLen & 0xFF)])
        ni.append(nonceBytes)

        let body = sa + ke + ni
        let totalLen = 28 + body.count

        // IKEv2 header
        var header = Data()
        header.append(randomBytes(8)) // Initiator SPI
        header.append(Data(repeating: 0, count: 8)) // Responder SPI
        header.append(contentsOf: [
            33,   // Next payload: SA
            0x20, // Version: 2.0
            34,   // Exchange type: IKE_SA_INIT
            0x08, // Flags: Initiator
            0x00, 0x00, 0x00, 0x00, // Message ID = 0
            UInt8((totalLen >> 24) & 0xFF),
            UInt8((totalLen >> 16) & 0xFF),
            UInt8((totalLen >> 8) & 0xFF),
            UInt8(totalLen & 0xFF)
        ])

        var packet = Data()
        if useNonESPMarker {
            packet.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        }
        packet.append(header)
        packet.append(body)
        return packet
    }

    private static func parseNotifySummary(from ike: Data) -> String? {
        guard ike.count >= 28 else { return nil }
        var nextType = ike[16]
        var offset = 28
        var notes: [String] = []
        var safety = 0

        while nextType != 0 && offset + 4 <= ike.count && safety < 24 {
            safety += 1
            let currType = nextType
            let followingType = ike[offset]
            let payloadLen = (Int(ike[offset + 2]) << 8) | Int(ike[offset + 3])
            guard payloadLen >= 4, offset + payloadLen <= ike.count else { break }

            // Notify payload = 41
            if currType == 41 && payloadLen >= 8 {
                let notifyType = (UInt16(ike[offset + 6]) << 8) | UInt16(ike[offset + 7])
                let spiLen = Int(ike[offset + 5])
                let dataStart = offset + 8 + spiLen
                let dataEnd = offset + payloadLen
                let notifyData = (dataStart <= dataEnd) ? ike.subdata(in: dataStart..<dataEnd) : Data()

                let desc = describeNotifyType(notifyType, data: notifyData)
                notes.append(desc)
            }

            nextType = followingType
            offset += payloadLen
        }

        return notes.isEmpty ? nil : notes.joined(separator: "; ")
    }

    private static func describeNotifyType(_ type: UInt16, data: Data) -> String {
        switch type {
        case 7: return "INVALID_SYNTAX (7)"
        case 14: return "NO_PROPOSAL_CHOSEN (14) — 运营商不接受当前加密套件"
        case 17:
            if data.count >= 2 {
                let dh = (UInt16(data[0]) << 8) | UInt16(data[1])
                return "INVALID_KE_PAYLOAD (17) — 运营商要求 DH Group \(dh)"
            }
            return "INVALID_KE_PAYLOAD (17)"
        case 24: return "AUTHENTICATION_FAILED (24)"
        case 35: return "NO_ADDITIONAL_SAS (35)"
        case 43: return "TEMPORARY_FAILURE (43)"
        case 16388: return "NAT_DETECTION_SOURCE_IP (16388)"
        case 16389: return "NAT_DETECTION_DESTINATION_IP (16389)"
        case 16396: return "COOKIE (16396)"
        case 16406: return "REDIRECT (16406)"
        case 16418: return "IKEV2_FRAGMENTATION_SUPPORTED (16418)"
        case 16430: return "SIGNATURE_HASH_ALGORITHMS (16430)"
        default: return "Notify(\(type))"
        }
    }
}

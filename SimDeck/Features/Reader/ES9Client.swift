import Foundation

enum ES9Error: LocalizedError {
    case invalidURL(String)
    case httpError(Int, String)
    case serverStatusError(String, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "无效的 SM-DP+ 地址：\(url)"
        case .httpError(let code, let body):
            return "SM-DP+ HTTP 错误 \(code)：\(body)"
        case .serverStatusError(let code, let msg):
            return "SM-DP+ 返回错误 [\(code)]：\(msg)"
        case .invalidResponse(let detail):
            return "SM-DP+ 响应格式异常：\(detail)"
        }
    }
}

struct ES9InitiateAuthResponse {
    let transactionId: String
    let serverSigned1: Data
    let serverSignature1: Data
    let euiccCiPKIdToBeUsed: Data
    let serverCertificate: Data
}

struct ES9AuthenticateClientResponse {
    let transactionId: String
    let profileMetadata: Data?
    let smdpSigned2: Data
    let smdpSignature2: Data
    let smdpCertificate: Data
}

struct ES9GetBPPResponse {
    let transactionId: String
    let boundProfilePackage: Data
}

private final class ES9SessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    var logHandler: ((String) -> Void)?

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        let host = challenge.protectionSpace.host
        logHandler?("ES9 TLS challenge: host=\(host) method=\(method)")
        // GSMA SM-DP+ servers often present certificates signed by the GSMA RSP CI rather than
        // a public web CA in the iOS system trust store. SGP.22 performs hardware certificate
        // verification inside the eUICC during authentication/download; notifications are already
        // eUICC-signed payloads.
        if method == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }
}

final class ES9Client {
    private let session: URLSession
    private let delegate = ES9SessionDelegate()

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.tlsMinimumSupportedProtocolVersion = .TLSv12
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }
    }

    func setLogHandler(_ handler: ((String) -> Void)?) {
        delegate.logHandler = handler
    }

    func initiateAuthentication(
        smdpHost: String,
        euiccChallenge: Data,
        euiccInfo1: Data
    ) async throws -> ES9InitiateAuthResponse {
        let body: [String: Any] = [
            "euiccChallenge": euiccChallenge.base64EncodedString(),
            "euiccInfo1": euiccInfo1.base64EncodedString(),
            "smdpAddress": smdpHost
        ]
        let json = try await post(smdpHost: smdpHost, path: "/gsma/rsp2/es9plus/initiateAuthentication", body: body)

        guard let tx = json["transactionId"] as? String,
              let ss1 = (json["serverSigned1"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let sig1 = (json["serverSignature1"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let ciPK = (json["euiccCiPKIdToBeUsed"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let cert = (json["serverCertificate"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            throw ES9Error.invalidResponse("initiateAuthentication 缺少必要字段")
        }

        return ES9InitiateAuthResponse(
            transactionId: tx,
            serverSigned1: ss1,
            serverSignature1: sig1,
            euiccCiPKIdToBeUsed: ciPK,
            serverCertificate: cert
        )
    }

    func authenticateClient(
        smdpHost: String,
        transactionId: String,
        authenticateServerResponse: Data
    ) async throws -> ES9AuthenticateClientResponse {
        let body: [String: Any] = [
            "transactionId": transactionId,
            "authenticateServerResponse": authenticateServerResponse.base64EncodedString()
        ]
        let json = try await post(smdpHost: smdpHost, path: "/gsma/rsp2/es9plus/authenticateClient", body: body)

        guard let s2 = (json["smdpSigned2"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let sig2 = (json["smdpSignature2"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let cert = (json["smdpCertificate"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            throw ES9Error.invalidResponse("authenticateClient 缺少必要字段")
        }

        let meta = (json["profileMetadata"] as? String).flatMap { Data(base64Encoded: $0) }
        return ES9AuthenticateClientResponse(
            transactionId: (json["transactionId"] as? String) ?? transactionId,
            profileMetadata: meta,
            smdpSigned2: s2,
            smdpSignature2: sig2,
            smdpCertificate: cert
        )
    }

    func getBoundProfilePackage(
        smdpHost: String,
        transactionId: String,
        prepareDownloadResponse: Data
    ) async throws -> ES9GetBPPResponse {
        let body: [String: Any] = [
            "transactionId": transactionId,
            "prepareDownloadResponse": prepareDownloadResponse.base64EncodedString()
        ]
        let json = try await post(smdpHost: smdpHost, path: "/gsma/rsp2/es9plus/getBoundProfilePackage", body: body)

        guard let bpp = (json["boundProfilePackage"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            throw ES9Error.invalidResponse("getBoundProfilePackage 缺少 boundProfilePackage")
        }

        return ES9GetBPPResponse(
            transactionId: (json["transactionId"] as? String) ?? transactionId,
            boundProfilePackage: bpp
        )
    }

    func handleNotification(
        smdpHost: String,
        pendingNotification: Data,
        log: ((String) -> Void)? = nil
    ) async throws {
        let cleanHost = smdpHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let urlString = "https://\(cleanHost)/gsma/rsp2/es9plus/handleNotification"
        guard let url = URL(string: urlString) else {
            throw ES9Error.invalidURL(urlString)
        }

        let body: [String: Any] = [
            "pendingNotification": pendingNotification.base64EncodedString()
        ]
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gsma-rsp-lpad", forHTTPHeaderField: "User-Agent")
        request.setValue("gsma/rsp/v2.2.0", forHTTPHeaderField: "X-Admin-Protocol")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        log?("ES9 POST \(urlString) (pendingNotification=\(pendingNotification.count)B)")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let ns = error as NSError
            let under = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)
            let cfCode = ns.userInfo["_kCFStreamErrorCodeKey"] ?? under?.userInfo["_kCFStreamErrorCodeKey"] ?? "nil"
            let cfDomain = ns.userInfo["_kCFStreamErrorDomainKey"] ?? under?.userInfo["_kCFStreamErrorDomainKey"] ?? "nil"
            log?("ES9 ERR domain=\(ns.domain) code=\(ns.code) cfDomain=\(cfDomain) cfCode=\(cfCode) desc=\(ns.localizedDescription)")
            if let under {
                log?("ES9 UNDERLYING domain=\(under.domain) code=\(under.code) desc=\(under.localizedDescription)")
            }
            throw error
        }
        if let http = response as? HTTPURLResponse {
            let preview = String(data: data.prefix(240), encoding: .utf8) ?? ""
            log?("ES9 HTTP \(http.statusCode) bodyLen=\(data.count) \(preview)")
            if !(200...299).contains(http.statusCode) {
                throw ES9Error.httpError(http.statusCode, preview)
            }
        }
    }

    func cancelSession(
        smdpHost: String,
        transactionId: String,
        cancelSessionResponse: Data
    ) async {
        let body: [String: Any] = [
            "transactionId": transactionId,
            "cancelSessionResponse": cancelSessionResponse.base64EncodedString()
        ]
        _ = try? await post(smdpHost: smdpHost, path: "/gsma/rsp2/es9plus/cancelSession", body: body)
    }

    private func post(smdpHost: String, path: String, body: [String: Any]) async throws -> [String: Any] {
        let cleanHost = smdpHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let urlString = "https://\(cleanHost)\(path)"
        guard let url = URL(string: urlString) else {
            throw ES9Error.invalidURL(urlString)
        }

        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gsma-rsp-lpad", forHTTPHeaderField: "User-Agent")
        request.setValue("gsma/rsp/v2.2.0", forHTTPHeaderField: "X-Admin-Protocol")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data.prefix(256), encoding: .utf8) ?? ""
            throw ES9Error.httpError(http.statusCode, text)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ES9Error.invalidResponse("非 JSON 响应")
        }

        if let header = json["header"] as? [String: Any],
           let fes = header["functionExecutionStatus"] as? [String: Any],
           let status = fes["status"] as? String,
           status != "Executed-Success" {
            let sd = fes["statusCodeData"] as? [String: Any]
            let reason = (sd?["reasonCode"] as? String) ?? status
            let msg = (sd?["message"] as? String) ?? (sd?["subjectCode"] as? String) ?? "未知错误"
            throw ES9Error.serverStatusError(reason, msg)
        }

        return json
    }
}

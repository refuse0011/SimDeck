import Foundation

struct GatewayHealthResult {
    let isReachable: Bool
    let statusCode: Int?
    let latencyMs: Int
    let message: String
}

final class GatewayClient {
    private let session: URLSession
    private let keychain: KeychainStore

    init(keychain: KeychainStore, session: URLSession = .shared) {
        self.keychain = keychain
        self.session = session
    }

    func tokenKey(for endpointID: UUID) -> String {
        "gateway.token.\(endpointID.uuidString)"
    }

    func saveToken(_ token: String, for endpointID: UUID) {
        if token.isEmpty {
            keychain.delete(for: tokenKey(for: endpointID))
        } else {
            keychain.set(token, for: tokenKey(for: endpointID))
        }
    }

    func loadToken(for endpointID: UUID) -> String? {
        keychain.get(for: tokenKey(for: endpointID))
    }

    func probe(endpoint: GatewayEndpoint) async -> GatewayHealthResult {
        guard let url = URL(string: endpoint.baseURLString) else {
            return GatewayHealthResult(isReachable: false, statusCode: nil, latencyMs: 0, message: "无效的 URL 地址")
        }

        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "GET"
        if endpoint.requiresToken, let token = loadToken(for: endpoint.id), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let start = Date()
        do {
            let (_, response) = try await session.data(for: request)
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            let code = (response as? HTTPURLResponse)?.statusCode
            let ok = (code.map { (200...499).contains($0) }) ?? true
            return GatewayHealthResult(
                isReachable: ok,
                statusCode: code,
                latencyMs: latency,
                message: code.map { "HTTP \($0) · \(latency) ms" } ?? "已连通 · \(latency) ms"
            )
        } catch {
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            return GatewayHealthResult(
                isReachable: false,
                statusCode: nil,
                latencyMs: latency,
                message: error.localizedDescription
            )
        }
    }
}

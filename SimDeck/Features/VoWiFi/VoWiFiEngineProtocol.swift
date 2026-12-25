import Foundation

enum VoWiFiState: String {
    case idle = "未启动"
    case preparing = "准备中"
    case connectingEPDG = "正在连接 ePDG"
    case registeringIMS = "正在注册 IMS"
    case registered = "已注册"
    case unavailable = "未实现引擎（阶段 3）"
    case failed = "失败"
}

struct VoWiFiProfileConfig {
    var carrierName: String
    var mcc: String
    var mnc: String
    var epdgHost: String
    var useGatewayAuth: Bool
}

protocol VoWiFiEngineProtocol: AnyObject {
    var state: VoWiFiState { get }
    var lastMessage: String { get }
    func start(with config: VoWiFiProfileConfig) async throws
    func stop() async
    func sendSMS(to recipient: String, text: String) async throws
}

enum VoWiFiEngineError: LocalizedError {
    case notImplemented

    var errorDescription: String? {
        switch self {
        case .notImplemented:
            return "当前为骨架阶段：VoWiFi (ePDG/IKEv2 + IMS) 协议栈将在后续阶段接入。"
        }
    }
}

final class StubVoWiFiEngine: VoWiFiEngineProtocol {
    private(set) var state: VoWiFiState = .unavailable
    private(set) var lastMessage: String = "协议接口已就绪，等待后续接入 ePDG/IKEv2 与 IMS 实现。"

    func start(with config: VoWiFiProfileConfig) async throws {
        throw VoWiFiEngineError.notImplemented
    }

    func stop() async {
        state = .unavailable
    }

    func sendSMS(to recipient: String, text: String) async throws {
        throw VoWiFiEngineError.notImplemented
    }
}

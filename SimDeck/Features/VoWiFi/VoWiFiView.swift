import SwiftUI

struct VoWiFiView: View {
    @EnvironmentObject private var container: AppContainer

    var body: some View {
        NavigationStack {
            List {
                Section("引擎状态") {
                    LabeledContent("当前状态", value: container.voWiFiEngine.state.rawValue)
                    Text(container.voWiFiEngine.lastMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("架构预留接口") {
                    Label("IKEv2 / ePDG 隧道接口（待接入）", systemImage: "lock.shield")
                    Label("EAP-AKA 鉴权桥接（BLE / 网关）", systemImage: "key.horizontal")
                    Label("SIP / IMS 短信与语音模块（待接入）", systemImage: "message")
                }

                Section("签名兼容性说明") {
                    Text("当前版本未启用 NetworkExtension、App Groups 或 iCloud 等受限权限，确保 GitHub Actions 生成的未签名 .ipa 可直接通过全能签或个人证书签名安装。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("VoWiFi")
        }
    }
}

import SwiftUI

struct VoWiFiConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var voWiFiManager: VoWiFiManager
    let identity: USIMIdentity?
    @State private var showEPDGChecker = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("可选：自定义 IMEI（仅存本机，留空使用默认）", text: $voWiFiManager.customIMEI)
                        .keyboardType(.numberPad)
                        .font(.footnote.monospaced())
                } header: {
                    Text("设备标识 (IMEI)")
                } footer: {
                    Text("部分运营商在认证阶段会核对设备标识；如不需要可留空，仅保存在本机。")
                }

                Section("IMS") {
                    LabeledContent("Domain") {
                        TextField(identity?.defaultIMSDomain ?? "自动按 PLMN 推导", text: $voWiFiManager.customIMSDomain)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    LabeledContent("APN (IDr)") {
                        TextField("ims", text: $voWiFiManager.customAPN)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    LabeledContent("ePDG") {
                        TextField(identity?.defaultEPDGHost ?? "自动按 PLMN 推导", text: $voWiFiManager.customEPDGOverride)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    Toggle("连接时自动用 DoH 绕过 Fake-IP", isOn: $voWiFiManager.useDoHBypassFakeIP)
                        .font(.caption)
                    HStack {
                        Text("真实 ePDG IP (DoH)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if voWiFiManager.isRefreshingEPDG {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(voWiFiManager.cachedRealEPDGIP.isEmpty ? "未获取" : voWiFiManager.cachedRealEPDGIP)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Button("更新") {
                                Task { await voWiFiManager.refreshRealEPDGIP(for: identity) }
                            }
                            .font(.caption)
                            .disabled(identity == nil)
                        }
                    }
                    Button {
                        showEPDGChecker = true
                    } label: {
                        Label("检测号码能否拉起 Wi-Fi Calling (ePDG)", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.caption)
                    }
                    LabeledContent("P-CSCF") {
                        TextField("留空自动获取", text: $voWiFiManager.customPCSCFOverride)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    LabeledContent("SMSC") {
                        TextField(identity.flatMap { $0.smsc.isEmpty ? nil : $0.smsc } ?? "自动读取卡内/预设", text: $voWiFiManager.customSMSC)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.phonePad)
                            .font(.caption.monospaced())
                    }
                    LabeledContent("IP", value: "ipv4")
                    LabeledContent("IPsec", value: "on")
                    if let identity {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("NAI").font(.caption).foregroundStyle(.secondary)
                            Text(identity.eapAKANAI)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("IKE / ESP") {
                    LabeledContent("IKE", value: voWiFiManager.negotiatedIKESummary)
                        .font(.caption.monospaced())
                    LabeledContent("ESP", value: voWiFiManager.negotiatedESPSummary)
                        .font(.caption.monospaced())
                    Stepper("Keepalive: \(voWiFiManager.keepaliveSeconds)s", value: $voWiFiManager.keepaliveSeconds, in: 10...60, step: 5)
                    Toggle("后台保活（切后台不掉线）", isOn: $voWiFiManager.enableBackgroundKeepAlive)
                    Text("开启后在 VoWiFi 运行期间使用静音混音维持 UDP 隧道，不打断音乐/视频；断开 VoWiFi 后自动释放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let tunnel = voWiFiManager.espTunnel {
                    Section("当前隧道信息") {
                        LabeledContent("内网 IPv4", value: tunnel.innerIPv4)
                        LabeledContent("P-CSCF", value: tunnel.pcscfAddresses.joined(separator: ", "))
                        LabeledContent("ESP Out SPI", value: tunnel.responderSPI.map { String(format: "%02X", $0) }.joined())
                        LabeledContent("ESP In SPI", value: tunnel.initiatorSPI.map { String(format: "%02X", $0) }.joined())
                    }
                }
            }
            .navigationTitle("查看 / 修改配置")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showEPDGChecker) {
                EPDGCheckSheet(voWiFiManager: voWiFiManager, activeIdentity: identity)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

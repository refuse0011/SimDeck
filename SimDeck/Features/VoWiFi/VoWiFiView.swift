import SwiftUI

struct VoWiFiView: View {
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager

    var body: some View {
        List {
                Section("当前卡身份 (USIM)") {
                    if let identity = usbReader.usimIdentity {
                        LabeledContent("PLMN", value: identity.plmn)
                        LabeledContent("MCC / MNC", value: "\(identity.mcc) / \(identity.mnc)")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("默认 ePDG 域名").font(.caption).foregroundStyle(.secondary)
                            Text(identity.defaultEPDGHost)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("EAP-AKA NAI").font(.caption).foregroundStyle(.secondary)
                            Text(maskNAI(identity.eapAKANAI))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } else {
                        Text("尚未读取到活跃 USIM，请先在「读卡器」连接 USB 读卡器。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("ePDG 域名设置") {
                    TextField("留空自动按 PLMN 推导", text: $voWiFiManager.customEPDGOverride)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                }

                Section("IKEv2 + EAP-AKA 真鉴权与 ESP 隧道") {
                    Button {
                        voWiFiManager.toggle(
                            enabled: !(voWiFiManager.isEnabled || voWiFiManager.isRunning),
                            identity: usbReader.usimIdentity,
                            usimAuth: { rand, autn in
                                try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                            }
                        )
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if voWiFiManager.isRunning {
                                ProgressView().tint(.white)
                                Text("点击立即停止")
                                    .fontWeight(.semibold)
                            } else {
                                Image(systemName: voWiFiManager.isEnabled ? "wifi.slash" : "wifi")
                                Text(voWiFiManager.isEnabled ? "断开隧道" : "拉起 Wi-Fi 通话")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(voWiFiManager.isEnabled || voWiFiManager.isRunning ? .red : .accentColor)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .disabled(!voWiFiManager.isEnabled && !voWiFiManager.isRunning && usbReader.usimIdentity == nil)

                    Text(voWiFiManager.statusSummary)
                        .font(.footnote)
                        .foregroundStyle(voWiFiManager.failedStage != nil ? .red : .secondary)

                    if let resolved = voWiFiManager.resolvedResult {
                        LabeledContent("DNS 耗时", value: "\(resolved.latencyMs) ms")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("解析 IP").font(.caption).foregroundStyle(.secondary)
                            Text(resolved.allAddresses.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }

                    if let tunnel = voWiFiManager.espTunnel {
                        LabeledContent("内网 IPv4", value: tunnel.innerIPv4.isEmpty ? "—" : tunnel.innerIPv4)
                        LabeledContent("P-CSCF", value: tunnel.pcscfAddresses.isEmpty ? "—" : tunnel.pcscfAddresses.joined(separator: ", "))
                        LabeledContent("DNS", value: tunnel.dnsAddresses.isEmpty ? "—" : tunnel.dnsAddresses.joined(separator: ", "))
                    }
                }

                if !voWiFiManager.logs.isEmpty {
                    Section {
                        ForEach(Array(voWiFiManager.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } header: {
                        HStack {
                            Text("开启过程日志 (\(voWiFiManager.logs.count))")
                            Spacer()
                            Button("复制") {
                                UIPasteboard.general.string = voWiFiManager.formattedLogs()
                            }
                            .font(.caption)
                            Button("清空") {
                                voWiFiManager.clearLogs()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("后续里程碑") {
                    Label("阶段 1：ePDG DNS 解析 + RFC 7296 IKE_SA_INIT", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 2：DH (ECP-256) + USIM EAP-AKA (00 88 00 81) 鉴权", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 3：用户态 IPsec ESP 隧道（免 VPN 权限）", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 4：ESP 内 SIP REGISTER 与 SMS over IP 收发", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 5：Wi-Fi Calling 语音通话 (SIP INVITE + AMR-WB/NB RTP)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            .navigationTitle("VoWiFi 诊断")
            .navigationBarTitleDisplayMode(.inline)
    }

    private func maskNAI(_ nai: String) -> String {
        guard let atIdx = nai.firstIndex(of: "@") else { return nai }
        let user = String(nai[..<atIdx])
        let domain = String(nai[atIdx...])
        guard user.count >= 8 else { return nai }
        return "\(user.prefix(6))••••\(user.suffix(3))\(domain)"
    }
}

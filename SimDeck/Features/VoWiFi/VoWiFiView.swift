import SwiftUI

struct VoWiFiView: View {
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager

    var body: some View {
        NavigationStack {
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

                Section("阶段 1：ePDG 解析与 IKEv2 链路探测") {
                    Button {
                        if voWiFiManager.isEnabled {
                            voWiFiManager.stop()
                        } else {
                            Task {
                                await voWiFiManager.startHandshake(identity: usbReader.usimIdentity)
                            }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if voWiFiManager.isRunning {
                                ProgressView().padding(.trailing, 6)
                                Text("正在探测 ePDG…")
                            } else {
                                Text(voWiFiManager.isEnabled ? "停止探测" : "开始 ePDG 解析与 IKEv2 探测")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(voWiFiManager.isRunning || usbReader.usimIdentity == nil)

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

                    if let ike = voWiFiManager.ikeResult {
                        LabeledContent("IKEv2 端口", value: "UDP \(ike.port)")
                        LabeledContent("响应延迟", value: "\(ike.latencyMs) ms")
                        LabeledContent("Responder SPI", value: ike.responderSPI)
                            .font(.caption.monospaced())
                        LabeledContent("响应长度", value: "\(ike.responseBytes) B")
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
                    Label("阶段 1：ePDG DNS 解析 + RFC 7296 IKE_SA_INIT 探测", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 2：DH 密钥派生 + USIM EAP-AKA (00 88 00 81) 鉴权", systemImage: "key.horizontal")
                    Label("阶段 3：用户态 IPsec ESP 隧道（免 VPN 权限）", systemImage: "lock.shield")
                    Label("阶段 4：SIP REGISTER 与 SMS over IP 收发", systemImage: "message")
                }
            }
            .navigationTitle("VoWiFi")
        }
    }

    private func maskNAI(_ nai: String) -> String {
        guard let atIdx = nai.firstIndex(of: "@") else { return nai }
        let user = String(nai[..<atIdx])
        let domain = String(nai[atIdx...])
        guard user.count >= 8 else { return nai }
        return "\(user.prefix(6))••••\(user.suffix(3))\(domain)"
    }
}

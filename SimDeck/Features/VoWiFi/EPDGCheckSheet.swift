import SwiftUI

struct EPDGCheckSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var voWiFiManager: VoWiFiManager
    let activeIdentity: USIMIdentity?

    @State private var plmnInput: String = ""
    @State private var customHostInput: String = ""
    @State private var isChecking = false
    @State private var result: EPDGCheckResult?
    @State private var cachedNotice = false

    private var previewFlag: String {
        let digits = plmnInput.filter(\.isNumber)
        return digits.count >= 3 ? CountryLookup.flag(forPLMN: digits) : "🌐"
    }

    private var previewCountry: String {
        let digits = plmnInput.filter(\.isNumber)
        return digits.count >= 3 ? CountryLookup.countryName(forPLMN: digits) : ""
    }

    private var canCheck: Bool {
        let d = plmnInput.filter(\.isNumber)
        return d.count == 5 || d.count == 6 || !customHostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("选择号码 / 运营商") {
                    if let id = activeIdentity {
                        Button {
                            plmnInput = id.plmn
                            customHostInput = ""
                            Task { await runCheck() }
                        } label: {
                            HStack {
                                Text(CountryLookup.flag(forPLMN: id.plmn))
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("当前读卡 · PLMN \(id.plmn)")
                                        .font(.subheadline.weight(.semibold))
                                    Text(id.defaultEPDGHost)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("检测")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 10) {
                        Text(previewFlag)
                            .font(.title2)
                        TextField("输入 5–6 位 PLMN（如 28204 / 23487）", text: $plmnInput)
                            .keyboardType(.numberPad)
                            .font(.body.monospacedDigit())
                        if !previewCountry.isEmpty {
                            Text(previewCountry)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    TextField("可选：自定义 ePDG 域名（留空自动推导）", text: $customHostInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())

                    Button {
                        Task { await runCheck() }
                    } label: {
                        HStack {
                            Spacer()
                            if isChecking {
                                ProgressView().controlSize(.small)
                                Text("正在通过 DoH 检测…")
                                    .fontWeight(.semibold)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                Text("检测能否拉起 Wi-Fi Calling")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCheck || isChecking)
                    .listRowBackground(Color.clear)
                }

                if let res = result {
                    Section("检测结果") {
                        HStack(spacing: 10) {
                            Image(systemName: iconName(for: res.verdict))
                                .font(.title2)
                                .foregroundStyle(color(for: res.verdict))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(res.summaryTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(color(for: res.verdict))
                                Text("\(res.resolverUsed) · \(res.latencyMs) ms")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)

                        if !res.fqdn.isEmpty {
                            LabeledContent("FQDN") {
                                Text(res.fqdn)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        LabeledContent("真实 IPv4", value: res.ipv4.isEmpty ? "无" : res.ipv4.joined(separator: ", "))
                            .font(.caption.monospaced())
                        LabeledContent("真实 IPv6", value: res.ipv6.isEmpty ? "无" : res.ipv6.joined(separator: ", "))
                            .font(.caption.monospaced())
                        LabeledContent("系统 DNS") {
                            Text(res.systemDNSIPs.isEmpty ? "无" : res.systemDNSIPs.joined(separator: ", ") + (res.systemIsFakeIP ? " (Fake-IP)" : ""))
                                .font(.caption.monospaced())
                                .foregroundStyle(res.systemIsFakeIP ? .orange : .secondary)
                        }

                        if res.verdict == .supported, let firstIP = res.allRealIPs.first, !res.plmn.isEmpty {
                            Button {
                                UserDefaults.standard.set(firstIP, forKey: "simdeck.real_epdg.\(res.plmn)")
                                if activeIdentity?.plmn == res.plmn {
                                    voWiFiManager.loadCachedRealEPDGIP(for: activeIdentity)
                                }
                                cachedNotice = true
                            } label: {
                                Label(cachedNotice ? "已缓存真实 IP (\(firstIP))" : "缓存真实 ePDG IP (\(firstIP))", systemImage: cachedNotice ? "checkmark.circle.fill" : "square.and.arrow.down")
                                    .font(.caption.weight(.semibold))
                            }
                        }

                        Button {
                            UIPasteboard.general.string = res.formattedReport()
                        } label: {
                            Label("复制检测报告", systemImage: "doc.on.doc")
                                .font(.caption)
                        }
                    }

                    Section(res.verdict == .supported ? "拉起注意事项" : "无法拉起时，需要做什么") {
                        ForEach(Array(res.actionSteps.enumerated()), id: \.offset) { idx, step in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(idx + 1).")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(step)
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section("常见运营商快速检测") {
                    ForEach(EPDGCompatibilityChecker.presets) { preset in
                        Button {
                            plmnInput = preset.plmn
                            customHostInput = ""
                            Task { await runCheck() }
                        } label: {
                            HStack(spacing: 10) {
                                Text(CountryLookup.flag(forPLMN: preset.plmn))
                                Text(preset.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(preset.plmn)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("检测 ePDG / VoWiFi")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if plmnInput.isEmpty, let id = activeIdentity {
                    plmnInput = id.plmn
                }
            }
        }
    }

    private func runCheck() async {
        isChecking = true
        cachedNotice = false
        let res = await EPDGCompatibilityChecker.check(plmn: plmnInput, customHost: customHostInput)
        result = res
        isChecking = false
    }

    private func iconName(for verdict: EPDGCheckVerdict) -> String {
        switch verdict {
        case .supported: return "checkmark.shield.fill"
        case .sinkholed: return "exclamationmark.triangle.fill"
        case .nxdomain: return "xmark.octagon.fill"
        case .networkError: return "wifi.exclamationmark"
        }
    }

    private func color(for verdict: EPDGCheckVerdict) -> Color {
        switch verdict {
        case .supported: return .green
        case .sinkholed: return .orange
        case .nxdomain: return .red
        case .networkError: return .secondary
        }
    }
}

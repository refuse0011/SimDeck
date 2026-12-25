import SwiftUI

struct DownloadESIMSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var usbReader: USBSmartCardReaderManager

    @State private var lpaInput = ""
    @State private var confirmationCode = ""
    @State private var showingScanner = false

    private var parsedLPA: LPAActivationCode? {
        LPAActivationCode.parse(lpaInput)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("激活码 (LPA)") {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("扫描 eSIM 二维码", systemImage: "qrcode.viewfinder")
                    }
                    .disabled(usbReader.isDownloading)

                    TextField("或粘贴 LPA:1$SM-DP+$MatchingID", text: $lpaInput, axis: .vertical)
                        .lineLimit(2...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                        .disabled(usbReader.isDownloading)

                    if let lpa = parsedLPA {
                        LabeledContent("SM-DP+", value: lpa.smdpAddress)
                            .font(.caption)
                        LabeledContent("Matching ID", value: lpa.matchingID.isEmpty ? "—" : lpa.matchingID)
                            .font(.caption)
                        if lpa.confirmationCodeRequired {
                            Text("此激活码标记需要填写确认码")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    } else if !lpaInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("格式应为 LPA:1$SM-DP+地址$激活码")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("确认码（可选）") {
                    TextField("仅当运营商要求时填写", text: $confirmationCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(usbReader.isDownloading)
                }

                Section {
                    Button {
                        guard let lpa = parsedLPA else { return }
                        Task {
                            await usbReader.downloadProfile(
                                lpa: lpa,
                                confirmationCode: confirmationCode.isEmpty ? nil : confirmationCode
                            )
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if usbReader.isDownloading {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("正在下载并写入 eSIM…")
                            } else {
                                Text("开始下载并写入当前卡")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(parsedLPA == nil || usbReader.isDownloading || usbReader.slots.isEmpty)

                    if usbReader.slots.isEmpty {
                        Text("请先插入 USB 读卡器并确认检测到卡槽。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if usbReader.downloadSuccess {
                    Section {
                        Label("已成功写入卡内并自动刷新列表！", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }

                if let err = usbReader.downloadError {
                    Section("错误信息") {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if !usbReader.downloadLogs.isEmpty {
                    Section("下载进度日志") {
                        ForEach(Array(usbReader.downloadLogs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("下载 eSIM")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(usbReader.downloadSuccess ? "完成" : "关闭") {
                        dismiss()
                    }
                    .disabled(usbReader.isDownloading)
                }
            }
            .onAppear {
                usbReader.resetDownloadState()
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerSheet { code in
                    lpaInput = code
                }
            }
        }
    }
}

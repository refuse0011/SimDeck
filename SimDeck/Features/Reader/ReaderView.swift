import SwiftUI

struct ReaderView: View {
    @ObservedObject var bleReader: BLEReaderManager
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @State private var showingScanner = false
    @State private var lastScannedRaw: String = ""
    @State private var parsedLPA: LPAActivationCode?

    var body: some View {
        NavigationStack {
            List {
                Section("USB 智能卡读卡器 (CCID)") {
                    LabeledContent("权限状态", value: usbReader.isSupportedBySigning ? "已启用" : "未授权")
                    Text(usbReader.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button {
                        usbReader.refresh()
                    } label: {
                        Label("刷新 USB 读卡器", systemImage: "arrow.clockwise")
                    }

                    ForEach(usbReader.slots) { slot in
                        HStack {
                            Text(slot.name)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Button("读取卡片") {
                                usbReader.readCard(slotName: slot.name)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }

                    if let atr = usbReader.atrHex, !atr.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("ATR").font(.caption).foregroundStyle(.secondary)
                            Text(atr).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }

                    if let iccid = usbReader.iccid, !iccid.isEmpty {
                        LabeledContent("ICCID", value: iccid)
                            .textSelection(.enabled)
                    }
                }

                Section("蓝牙状态") {
                    LabeledContent("系统蓝牙", value: bleReader.stateDescription)
                    LabeledContent("当前状态", value: bleReader.statusMessage)
                    if let connected = bleReader.connectedReader {
                        Button("断开 \(connected.name)", role: .destructive) {
                            bleReader.disconnect()
                        }
                    } else {
                        Button(bleReader.isScanning ? "停止扫描" : "扫描 BLE 读卡器") {
                            if bleReader.isScanning {
                                bleReader.stopScanning()
                            } else {
                                bleReader.startScanning()
                            }
                        }
                    }
                }

                Section("eSIM 激活码扫码") {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("扫描 LPA 二维码", systemImage: "qrcode.viewfinder")
                    }

                    if let lpa = parsedLPA {
                        LabeledContent("SM-DP+", value: lpa.smdpAddress)
                        LabeledContent("Matching ID", value: lpa.matchingID.isEmpty ? "—" : lpa.matchingID)
                        LabeledContent("需要确认码", value: lpa.confirmationCodeRequired ? "是" : "否")
                    } else if !lastScannedRaw.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("非标准 LPA 字符串：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(lastScannedRaw)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("发现的 BLE 设备 (\(bleReader.discoveredReaders.count))") {
                    if bleReader.discoveredReaders.isEmpty {
                        Text("点击「扫描 BLE 读卡器」搜索附近设备")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bleReader.discoveredReaders) { reader in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(reader.name).font(.headline)
                                    Text("RSSI: \(reader.rssi) dBm")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("连接") {
                                    bleReader.connect(to: reader)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .navigationTitle("读卡器")
            .onAppear {
                usbReader.startMonitoring()
                bleReader.ensureInitialized()
            }
            .sheet(isPresented: $showingScanner) {
                QRScannerSheet { code in
                    lastScannedRaw = code
                    parsedLPA = LPAActivationCode.parse(code)
                }
            }
        }
    }
}

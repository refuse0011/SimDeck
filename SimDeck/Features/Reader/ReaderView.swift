import SwiftUI

struct ReaderView: View {
    @ObservedObject var bleReader: BLEReaderManager
    @State private var showingScanner = false
    @State private var lastScannedRaw: String = ""
    @State private var parsedLPA: LPAActivationCode?

    var body: some View {
        NavigationStack {
            List {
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

import SwiftUI

struct ReaderView: View {
    @ObservedObject var bleReader: BLEReaderManager
    @ObservedObject var usbReader: USBSmartCardReaderManager

    @State private var showingScanner = false
    @State private var showFullEID = false
    @State private var lastScannedRaw: String = ""
    @State private var parsedLPA: LPAActivationCode?
    @State private var renamingProfile: EUICCProfile?
    @State private var renameText = ""
    @State private var deletingProfile: EUICCProfile?
    @State private var showAdvancedBLE = false
    @State private var showDebugLog = false

    private let gridColumns = [
        GridItem(.adaptive(minimum: 260, maximum: 420), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    readerHeaderCard

                    if usbReader.connectedSlotName != nil {
                        memorySummaryCard
                        voWiFiStatusStrip
                        profilesSection
                    } else if !usbReader.slots.isEmpty {
                        slotPickerCard
                    }

                    if let err = usbReader.lastError {
                        errorBanner(err)
                    }

                    if parsedLPA != nil || !lastScannedRaw.isEmpty {
                        scannedLPACard
                    }

                    if !usbReader.debugLogs.isEmpty {
                        debugLogSection
                    }

                    bleSection

                    if let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                       let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                        Text("SimDeck v\(ver) (\(build))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 4)
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("读卡器")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        usbReader.refresh()
                    } label: {
                        if usbReader.isBusy {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(usbReader.isBusy)

                    Button {
                        showingScanner = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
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
            .alert("修改 Profile 昵称", isPresented: Binding(
                get: { renamingProfile != nil },
                set: { if !$0 { renamingProfile = nil } }
            )) {
                TextField("输入新昵称", text: $renameText)
                Button("取消", role: .cancel) { renamingProfile = nil }
                Button("保存") {
                    if let target = renamingProfile {
                        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                        renamingProfile = nil
                        Task { await usbReader.setNickname(newName, for: target) }
                    }
                }
            } message: {
                Text("昵称会直接写入 eSIM 卡内，更换设备后仍会保留。")
            }
            .confirmationDialog(
                "确定删除这个 Profile 吗？",
                isPresented: Binding(
                    get: { deletingProfile != nil },
                    set: { if !$0 { deletingProfile = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("永久删除", role: .destructive) {
                    if let target = deletingProfile {
                        deletingProfile = nil
                        Task { await usbReader.deleteProfile(target) }
                    }
                }
                Button("取消", role: .cancel) { deletingProfile = nil }
            } message: {
                Text("删除后无法恢复，可能需要联系运营商重新补发二维码。")
            }
        }
    }

    // MARK: - Header Card

    private var readerHeaderCard: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
                .frame(width: 44, height: 44)
                .overlay(
                    Image(systemName: usbReader.connectedSlotName != nil ? "simcard.fill" : "cable.connector")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(usbReader.connectedSlotName ?? usbReader.slots.first?.name ?? "未检测到 USB 读卡器")
                    .font(.headline)

                if !usbReader.euiccInfo.eid.isEmpty {
                    Button {
                        showFullEID.toggle()
                    } label: {
                        Text("EID \(showFullEID ? usbReader.euiccInfo.eid : usbReader.euiccInfo.maskedEID)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } else if let fallback = usbReader.fallbackICCID, !fallback.isEmpty {
                    Text("ICCID \(fallback)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Text(usbReader.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer()

            if usbReader.connectedSlotName != nil {
                Button {
                    usbReader.disconnect()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.red)
                        .frame(width: 30, height: 30)
                        .background(Color.red.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            } else {
                Text(usbReader.isSupportedBySigning ? "就绪" : "未授权")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(usbReader.isSupportedBySigning ? .green : .orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background((usbReader.isSupportedBySigning ? Color.green : Color.orange).opacity(0.12))
                    .clipShape(Capsule())
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Memory Summary Card

    private var memorySummaryCard: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("可用空间")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(usbReader.euiccInfo.formattedFreeSpace)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .frame(height: 36)
                .padding(.horizontal, 12)

            HStack(spacing: 10) {
                Image(systemName: "memorychip")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("RAM")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(usbReader.euiccInfo.formattedRAM)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Wi-Fi Calling Strip

    private var voWiFiStatusStrip: some View {
        let stages = ["解析", "IKE", "认证", "隧道", "IMS", "就绪"]
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "globe")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Wi-Fi 通话")
                        .font(.subheadline.weight(.semibold))
                    if let plmn = usbReader.euiccInfo.activePLMN {
                        Text("PLMN \(plmn)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("协议栈待接入（阶段 3）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("已读卡")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(Capsule())
                Toggle("", isOn: .constant(false))
                    .labelsHidden()
                    .disabled(true)
            }

            HStack(spacing: 0) {
                ForEach(Array(stages.enumerated()), id: \.offset) { idx, label in
                    VStack(spacing: 6) {
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(idx == 0 ? Color.clear : Color(.separator).opacity(0.4))
                                .frame(height: 1)
                            Circle()
                                .fill(Color(.tertiarySystemFill))
                                .frame(width: 8, height: 8)
                            Rectangle()
                                .fill(idx == stages.count - 1 ? Color.clear : Color(.separator).opacity(0.4))
                                .frame(height: 1)
                        }
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Profile Grid

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("卡内 Profile · \(usbReader.profiles.count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if usbReader.isBusy {
                    Text(usbReader.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if usbReader.profiles.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("未读取到 eSIM Profile")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(usbReader.profiles) { profile in
                        ProfileTileView(
                            profile: profile,
                            isBusy: usbReader.isBusy,
                            onToggle: { newState in
                                Task { await usbReader.setProfileEnabled(profile, enabled: newState) }
                            }
                        )
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = profile.iccid
                            } label: {
                                Label("复制 ICCID", systemImage: "doc.on.doc")
                            }

                            Button {
                                renameText = profile.nickname.isEmpty ? profile.profileName : profile.nickname
                                renamingProfile = profile
                            } label: {
                                Label("修改昵称", systemImage: "pencil")
                            }

                            Divider()

                            Button(role: .destructive) {
                                deletingProfile = profile
                            } label: {
                                Label("删除 Profile", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Auxiliary Cards

    private var slotPickerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("检测到读卡器卡槽")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(usbReader.slots) { slot in
                HStack {
                    Text(slot.name).font(.body.weight(.medium))
                    Spacer()
                    Button("读取卡片") {
                        Task { await usbReader.readCard(slotName: slot.name) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(usbReader.isBusy)
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var scannedLPACard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("最近扫码的激活码")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("清除") {
                    parsedLPA = nil
                    lastScannedRaw = ""
                }
                .font(.caption)
            }
            if let lpa = parsedLPA {
                LabeledContent("SM-DP+", value: lpa.smdpAddress).font(.caption)
                LabeledContent("Matching ID", value: lpa.matchingID.isEmpty ? "—" : lpa.matchingID).font(.caption)
                Text("（Profile 扫码下载 SM-DP+ 协议将在下一阶段接入）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(lastScannedRaw)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var debugLogSection: some View {
        DisclosureGroup("APDU 诊断日志（\(usbReader.debugLogs.count)）", isExpanded: $showDebugLog) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(usbReader.debugLogs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 6)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var bleSection: some View {
        DisclosureGroup("BLE 蓝牙读卡器（\(bleReader.stateDescription)）", isExpanded: $showAdvancedBLE) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(bleReader.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let connected = bleReader.connectedReader {
                        Button("断开 \(connected.name)", role: .destructive) {
                            bleReader.disconnect()
                        }
                        .font(.caption)
                    } else {
                        Button(bleReader.isScanning ? "停止扫描" : "扫描 BLE") {
                            if bleReader.isScanning { bleReader.stopScanning() }
                            else { bleReader.startScanning() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                ForEach(bleReader.discoveredReaders) { reader in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(reader.name).font(.subheadline)
                            Text("RSSI: \(reader.rssi) dBm").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("连接") { bleReader.connect(to: reader) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                }
            }
            .padding(.top, 8)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct ProfileTileView: View {
    let profile: EUICCProfile
    let isBusy: Bool
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(profile.flagEmoji)
                .font(.system(size: 32))

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(profile.maskedICCID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if !profile.displaySubtitle.isEmpty {
                    Text(profile.displaySubtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(
                get: { profile.isEnabled },
                set: { newValue in
                    guard newValue != profile.isEnabled else { return }
                    onToggle(newValue)
                }
            ))
            .labelsHidden()
            .disabled(isBusy)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(profile.isEnabled ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: Color.black.opacity(0.04), radius: 6, x: 0, y: 2)
    }
}

import SwiftUI

struct ReaderView: View {
    @ObservedObject var bleReader: BLEReaderManager
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager

    @State private var showingScanner = false
    @State private var showFullEID = false
    @State private var lastScannedRaw: String = ""
    @State private var parsedLPA: LPAActivationCode?
    @State private var renamingProfile: EUICCProfile?
    @State private var renameText = ""
    @State private var deletingProfile: EUICCProfile?
    @State private var showAdvancedBLE = false
    @State private var showDebugLog = false
    @State private var showVoWiFiLog = false
    @State private var showVoWiFiConfig = false
    @State private var showVoWiFiDiagnostics = false
    @State private var showEPDGChecker = false
    @State private var showNotifications = false
    @State private var editingMetadataProfile: EUICCProfile?
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared

    @Environment(\.horizontalSizeClass) private var sizeClass

    private var gridColumns: [GridItem] {
        if sizeClass == .regular {
            return [GridItem(.adaptive(minimum: 270, maximum: 440), spacing: 12)]
        }
        return [GridItem(.flexible(), spacing: 12)]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                SimDeckAdaptiveContainer {
                    VStack(alignment: .leading, spacing: 14) {
                        readerHeaderCard

                        if usbReader.connectedSlotName != nil {
                            voWiFiStatusStrip
                            profilesSection
                        } else if !usbReader.slots.isEmpty {
                            slotPickerCard
                        }

                        if let prompt = usbReader.pendingNotificationPrompt {
                            notificationPromptBanner(prompt)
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
                                .padding(.top, 6)
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("读卡器")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        usbReader.pendingNotificationPrompt = nil
                        showNotifications = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "bell")
                            if usbReader.pendingNotificationCount > 0 {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 8, height: 8)
                                    .offset(x: 3, y: -2)
                            }
                        }
                    }
                    .disabled(usbReader.connectedSlotName == nil && usbReader.notifications.isEmpty)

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
                voWiFiManager.loadCachedRealEPDGIP(for: usbReader.usimIdentity)
            }
            .onChange(of: usbReader.usimIdentity) { _, newIdentity in
                voWiFiManager.handleIdentityChanged(newIdentity)
                if let newIdentity {
                    Task { await voWiFiManager.refreshRealEPDGIP(for: newIdentity) }
                }
            }
            .sheet(isPresented: $showingScanner) {
                DownloadESIMSheet(usbReader: usbReader)
            }
            .sheet(isPresented: $showVoWiFiConfig) {
                VoWiFiConfigSheet(voWiFiManager: voWiFiManager, identity: usbReader.usimIdentity)
            }
            .sheet(isPresented: $showEPDGChecker) {
                EPDGCheckSheet(voWiFiManager: voWiFiManager, activeIdentity: usbReader.usimIdentity)
            }
            .sheet(isPresented: $showNotifications) {
                NotificationsSheet(usbReader: usbReader)
            }
            .sheet(item: $editingMetadataProfile) { profile in
                ProfileMetadataEditorSheet(
                    iccid: profile.iccid,
                    fallbackTitle: profile.displayTitle,
                    fallbackCarrier: profile.displaySubtitle,
                    fallbackFlag: profile.flagEmoji,
                    store: metadataStore
                )
            }
            .navigationDestination(isPresented: $showVoWiFiDiagnostics) {
                VoWiFiView(usbReader: usbReader, voWiFiManager: voWiFiManager)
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
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                SimDeckIconBadge(
                    systemImage: usbReader.connectedSlotName != nil ? "simcard.fill" : "cable.connector",
                    colors: usbReader.connectedSlotName != nil ? [.blue, .cyan] : [.gray, .secondary],
                    size: 46
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(usbReader.connectedSlotName ?? usbReader.slots.first?.name ?? "未检测到 USB 读卡器")
                        .font(.headline)
                        .lineLimit(1)

                    if !usbReader.euiccInfo.eid.isEmpty {
                        Button {
                            showFullEID.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Text("EID \(showFullEID ? usbReader.euiccInfo.eid : usbReader.euiccInfo.maskedEID)")
                                    .font(.caption.monospaced())
                                    .lineLimit(showFullEID ? 2 : 1)
                                Image(systemName: showFullEID ? "eye.slash" : "eye")
                                    .font(.caption2)
                            }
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

                Spacer(minLength: 6)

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
                    SimDeckStatusPill(
                        title: usbReader.isSupportedBySigning ? "就绪" : "未授权",
                        color: usbReader.isSupportedBySigning ? .green : .orange
                    )
                }
            }

            if usbReader.connectedSlotName != nil {
                Divider()
                HStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text("可用空间")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(usbReader.euiccInfo.formattedFreeSpace)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .frame(maxWidth: .infinity)

                    Divider()
                        .frame(height: 18)
                        .padding(.horizontal, 12)

                    HStack(spacing: 8) {
                        Image(systemName: "memorychip.fill")
                            .font(.caption)
                            .foregroundStyle(.indigo)
                        Text("RAM")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(usbReader.euiccInfo.formattedRAM)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(14)
        .simDeckCard()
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
        .simDeckCard()
    }

    // MARK: - Wi-Fi Calling Strip

    private var voWiFiStatusStrip: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                SimDeckIconBadge(
                    systemImage: "wifi",
                    colors: voWiFiManager.imsRegistration != nil ? [.green, .mint] : (voWiFiManager.failedStage != nil ? [.red, .orange] : [.blue, .teal]),
                    size: 36
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Wi-Fi 通话")
                            .font(.subheadline.weight(.semibold))
                        if !voWiFiManager.isRunning {
                            let isReady = voWiFiManager.imsRegistration != nil
                            let isFailed = voWiFiManager.failedStage != nil
                            SimDeckStatusPill(
                                title: isReady ? "已就绪" : (voWiFiManager.completedStageIndex >= 1 ? "链路已通" : (isFailed ? "失败" : "待开启")),
                                color: isReady || voWiFiManager.completedStageIndex >= 1 ? .green : (isFailed ? .red : .secondary)
                            )
                        }
                    }
                    if let identity = usbReader.usimIdentity {
                        Text("PLMN \(identity.plmn) · \(voWiFiManager.effectiveEPDGHost(for: identity))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let plmn = usbReader.euiccInfo.activePLMN {
                        Text("PLMN \(plmn)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(voWiFiManager.statusSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if voWiFiManager.isRunning {
                    ProgressView().controlSize(.small)
                }
                Button {
                    showEPDGChecker = true
                } label: {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(Circle())
                }
                .buttonStyle(SimDeckPressButtonStyle())
                .accessibilityLabel("检测 ePDG 可用性")
                Menu {
                    Button {
                        showVoWiFiConfig = true
                    } label: {
                        Label("查看 / 修改配置", systemImage: "slider.horizontal.3")
                    }
                    Button {
                        showVoWiFiLog = true
                    } label: {
                        Label("连接日志", systemImage: "doc.text")
                    }
                    Button {
                        showEPDGChecker = true
                    } label: {
                        Label("检测 ePDG / VoWiFi 可用性", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    Button {
                        showVoWiFiDiagnostics = true
                    } label: {
                        Label("VoWiFi 诊断详情", systemImage: "phone.badge.waveform")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                Toggle("", isOn: Binding(
                    get: { voWiFiManager.isEnabled || voWiFiManager.isRunning },
                    set: { newVal in
                        voWiFiManager.toggle(
                            enabled: newVal,
                            identity: usbReader.usimIdentity,
                            usimAuth: { rand, autn in
                                try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                            }
                        )
                    }
                ))
                .labelsHidden()
                .disabled(!voWiFiManager.isEnabled && !voWiFiManager.isRunning && usbReader.usimIdentity == nil)
            }

            HStack(spacing: 0) {
                ForEach(VoWiFiStage.allCases, id: \.rawValue) { stage in
                    let isDone = stage.rawValue <= voWiFiManager.completedStageIndex
                    let isActive = voWiFiManager.activeStage == stage
                    let isFailed = voWiFiManager.failedStage == stage
                    let dotColor: Color = isFailed ? .red : (isDone ? .green : (isActive ? Color.accentColor : Color(.tertiarySystemFill)))
                    VStack(spacing: 6) {
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(stage.rawValue == 0 ? Color.clear : (isDone ? Color.green.opacity(0.6) : Color(.separator).opacity(0.4)))
                                .frame(height: 1.5)
                            Circle()
                                .fill(dotColor)
                                .frame(width: isActive ? 10 : 8, height: isActive ? 10 : 8)
                            Rectangle()
                                .fill(stage.rawValue == VoWiFiStage.allCases.count - 1 ? Color.clear : (stage.rawValue < voWiFiManager.completedStageIndex ? Color.green.opacity(0.6) : Color(.separator).opacity(0.4)))
                                .frame(height: 1.5)
                        }
                        Text(stage.shortLabel)
                            .font(.caption2)
                            .foregroundStyle(isDone || isActive ? .primary : .secondary)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: voWiFiManager.completedStageIndex)
            .animation(.easeInOut(duration: 0.2), value: voWiFiManager.activeStage)
            .animation(.easeInOut(duration: 0.2), value: voWiFiManager.failedStage)

            if voWiFiManager.needsReconnectAfterSwitch && !voWiFiManager.isEnabled && !voWiFiManager.isRunning, usbReader.usimIdentity != nil {
                Button {
                    voWiFiManager.toggle(
                        enabled: true,
                        identity: usbReader.usimIdentity,
                        usimAuth: { rand, autn in
                            try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                        }
                    )
                } label: {
                    Label("检测到切卡，点此一键重连 VoWiFi", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if voWiFiManager.statusSummary != "未启动" {
                Text(voWiFiManager.statusSummary)
                    .font(.caption2)
                    .foregroundStyle(voWiFiManager.failedStage != nil ? .red : .secondary)
            }

            if !voWiFiManager.logs.isEmpty {
                DisclosureGroup("开启过程日志（\(voWiFiManager.logs.count)）", isExpanded: $showVoWiFiLog) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Spacer()
                            Button("复制日志") {
                                UIPasteboard.general.string = voWiFiManager.formattedLogs()
                            }
                            .font(.caption2)
                        }
                        ForEach(Array(voWiFiManager.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
            }
        }
        .padding(14)
        .simDeckCard(
            cornerRadius: 18,
            borderColor: voWiFiManager.imsRegistration != nil ? Color.green.opacity(0.35) : Color.primary.opacity(0.06),
            borderWidth: voWiFiManager.imsRegistration != nil ? 1.2 : 0.75
        )
    }

    // MARK: - Profile Grid

    private func notificationPromptBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button("查看") {
                usbReader.pendingNotificationPrompt = nil
                showNotifications = true
            }
            .font(.caption.weight(.semibold))
            Button {
                usbReader.pendingNotificationPrompt = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
    }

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
                .simDeckCard()
            } else {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(usbReader.profiles) { profile in
                        ProfileTileView(
                            profile: profile,
                            metadataStore: metadataStore,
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
                                editingMetadataProfile = profile
                            } label: {
                                Label("编辑备注与元数据", systemImage: "note.text")
                            }

                            Button {
                                renameText = profile.nickname.isEmpty ? profile.profileName : profile.nickname
                                renamingProfile = profile
                            } label: {
                                Label("修改卡内昵称", systemImage: "pencil")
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
                .simDeckCard()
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
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 0.75)
        )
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
                Text("点击右上角 + 可直接扫码、选图或粘贴 LPA 下载写入此 eSIM。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(lastScannedRaw)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .simDeckCard()
    }

    private var debugLogSection: some View {
        DisclosureGroup("APDU 诊断日志（\(usbReader.debugLogs.count)）", isExpanded: $showDebugLog) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = usbReader.debugLogs.joined(separator: "\n")
                    } label: {
                        Label("复制日志", systemImage: "doc.on.doc")
                            .font(.caption.weight(.medium))
                    }
                    Button(role: .destructive) {
                        usbReader.clearDebugLogs()
                    } label: {
                        Label("清空", systemImage: "trash")
                            .font(.caption)
                    }
                    Spacer()
                }
                .padding(.top, 4)

                ForEach(Array(usbReader.debugLogs.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 4)
        }
        .padding(14)
        .simDeckCard()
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
        .simDeckCard()
    }
}

private struct ProfileTileView: View {
    let profile: EUICCProfile
    @ObservedObject var metadataStore: ProfileMetadataStore
    let isBusy: Bool
    let onToggle: (Bool) -> Void

    var body: some View {
        let subtitle = metadataStore.displaySubtitle(for: profile)
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(profile.isEnabled ? Color.green.opacity(0.10) : Color(.tertiarySystemFill))
                    .frame(width: 44, height: 44)
                Text(metadataStore.displayFlag(for: profile))
                    .font(.system(size: 25))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(metadataStore.displayTitle(for: profile))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if profile.isEnabled {
                        SimDeckStatusPill(title: "使用中", color: .green)
                    }
                }
                Text(profile.maskedICCID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .simDeckCard(
            cornerRadius: 18,
            borderColor: profile.isEnabled ? Color.green.opacity(0.45) : nil,
            borderWidth: profile.isEnabled ? 1.4 : 0.75
        )
    }
}

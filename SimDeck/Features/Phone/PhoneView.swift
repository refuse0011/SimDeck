import SwiftUI

struct PhoneView: View {
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var dialedNumber: String = ""
    @State private var now: Date = Date()
    @State private var showCallLogs: Bool = false
    @State private var showInCallDTMF: Bool = false
    @State private var dtmfInput: String = ""
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)

    private let keypadRows: [[(digit: String, letters: String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")]
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                SimDeckAdaptiveContainer(maxWidth: 960) {
                    VStack(spacing: 16) {
                        statusHeader

                        if case .incoming(let caller) = voWiFiManager.callState {
                            incomingCallCard(caller: caller)
                        } else if voWiFiManager.callState.isActive {
                            activeCallCard
                        } else if case .ended(let reason) = voWiFiManager.callState {
                            endedBanner(reason: reason)
                        }

                        if sizeClass == .regular {
                            HStack(alignment: .top, spacing: 20) {
                                dialerCard
                                    .frame(maxWidth: 420)
                                VStack(spacing: 16) {
                                    recentCallsCard
                                    callLogsCard
                                }
                                .frame(maxWidth: .infinity)
                            }
                        } else {
                            dialerCard
                            if !voWiFiManager.callHistory.isEmpty {
                                recentCallsCard
                            }
                            callLogsCard
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("电话")
            .onReceive(timer) { tick in
                if case .connected = voWiFiManager.callState {
                    now = tick
                }
            }
            .onChange(of: voWiFiManager.callState.isActive) { _, active in
                if !active {
                    showInCallDTMF = false
                    dtmfInput = ""
                }
            }
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 12) {
            SimDeckIconBadge(
                systemImage: "phone.fill",
                colors: voWiFiManager.isEnabled ? [.green, .teal] : [.gray, .secondary],
                size: 42
            )
            VStack(alignment: .leading, spacing: 2) {
                let activeBadge = metadataStore.lineBadge(
                    forPhoneNumber: voWiFiManager.currentPhoneNumber,
                    fallbackDisplay: voWiFiManager.currentPhoneNumber
                )
                Text(activeBadge.isEmpty ? "Wi-Fi Calling 语音" : activeBadge)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(voWiFiManager.isEnabled ? "AMR-WB / AMR / G.711 已就绪" : "请先在「读卡器」开启 Wi-Fi 通话")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            SimDeckStatusPill(
                title: voWiFiManager.isEnabled ? "已连接" : "未连接",
                color: voWiFiManager.isEnabled ? .green : .secondary
            )
        }
        .padding(14)
        .simDeckCard()
    }

    private func incomingCallCard(caller: String) -> some View {
        VStack(spacing: 14) {
            Text("来电")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
            Text(caller)
                .font(.title2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            HStack(spacing: 24) {
                Button {
                    Task { await voWiFiManager.hangupCall() }
                } label: {
                    Label("拒接", systemImage: "phone.down.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)

                Button {
                    Task { await voWiFiManager.answerCall() }
                } label: {
                    Label("接听", systemImage: "phone.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
        }
        .padding(18)
        .simDeckCard(borderColor: .green.opacity(0.45), borderWidth: 1.5)
    }

    private var activeCallCard: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(voWiFiManager.callState.isActive ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text(activeCallSubtitle)
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(voWiFiManager.callState.remoteNumber)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            HStack(spacing: 16) {
                callControlButton(
                    icon: voWiFiManager.isCallMuted ? "mic.slash.fill" : "mic.fill",
                    label: "静音",
                    active: voWiFiManager.isCallMuted
                ) {
                    voWiFiManager.toggleMute()
                }

                callControlButton(
                    icon: "circle.grid.3x3.fill",
                    label: "按键",
                    active: showInCallDTMF
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showInCallDTMF.toggle()
                    }
                }

                callControlButton(
                    icon: voWiFiManager.isCallSpeaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                    label: "免提",
                    active: voWiFiManager.isCallSpeaker
                ) {
                    voWiFiManager.toggleSpeaker()
                }

                Button {
                    Task { await voWiFiManager.hangupCall() }
                } label: {
                    VStack(spacing: 6) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 56, height: 56)
                            .overlay(
                                Image(systemName: "phone.down.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                            )
                        Text("挂断")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(SimDeckPressButtonStyle())
            }

            if showInCallDTMF {
                VStack(spacing: 10) {
                    if !dtmfInput.isEmpty {
                        Text(dtmfInput)
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    ForEach(0..<keypadRows.count, id: \.self) { rowIdx in
                        HStack(spacing: 14) {
                            ForEach(keypadRows[rowIdx], id: \.digit) { key in
                                Button {
                                    lightImpact.impactOccurred()
                                    if let ch = key.digit.first {
                                        dtmfInput.append(ch)
                                        voWiFiManager.sendDTMF(ch)
                                    }
                                } label: {
                                    Text(key.digit)
                                        .font(.title3.weight(.medium))
                                        .frame(width: 52, height: 52)
                                        .background(Color(.tertiarySystemFill))
                                        .clipShape(Circle())
                                }
                                .buttonStyle(SimDeckPressButtonStyle(scale: 0.90))
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .simDeckCard(borderColor: Color.green.opacity(0.35), borderWidth: 1.2)
    }

    private var activeCallSubtitle: String {
        if case .connected(_, let start) = voWiFiManager.callState {
            let elapsed = max(0, Int(now.timeIntervalSince(start)))
            return String(format: "%02d:%02d · VoWiFi RTP", elapsed / 60, elapsed % 60)
        }
        return voWiFiManager.callState.statusLabel
    }

    private func callControlButton(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Circle()
                    .fill(active ? Color.accentColor : Color(.tertiarySystemFill))
                    .frame(width: 58, height: 58)
                    .overlay(
                        Image(systemName: icon)
                            .font(.title3)
                            .foregroundStyle(active ? .white : .primary)
                    )
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func endedBanner(reason: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "phone.down.circle.fill")
                .foregroundStyle(.secondary)
            Text(reason)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .simDeckCard()
    }

    private var dialerCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                TextField("输入电话号码（如 +44...）", text: $dialedNumber)
                    .font(.title2.weight(.medium).monospacedDigit())
                    .multilineTextAlignment(.center)
                    .keyboardType(.phonePad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !dialedNumber.isEmpty {
                    Button {
                        dialedNumber.removeLast()
                    } label: {
                        Image(systemName: "delete.left.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .simultaneousGesture(LongPressGesture().onEnded { _ in
                        dialedNumber = ""
                    })
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            VStack(spacing: 12) {
                ForEach(0..<keypadRows.count, id: \.self) { rowIdx in
                    HStack(spacing: 18) {
                        ForEach(keypadRows[rowIdx], id: \.digit) { key in
                            Button {
                                lightImpact.impactOccurred()
                                dialedNumber.append(key.digit)
                            } label: {
                                VStack(spacing: 1) {
                                    Text(key.digit)
                                        .font(.title2.weight(.regular))
                                    if !key.letters.isEmpty {
                                        Text(key.letters)
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 68, height: 68)
                                .background(Color(.tertiarySystemFill))
                                .clipShape(Circle())
                            }
                            .buttonStyle(SimDeckPressButtonStyle(scale: 0.90))
                            .simultaneousGesture(
                                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                    if key.digit == "0" {
                                        mediumImpact.impactOccurred()
                                        if dialedNumber.hasSuffix("0") {
                                            dialedNumber.removeLast()
                                        }
                                        dialedNumber.append("+")
                                    }
                                }
                            )
                        }
                    }
                }
            }

            Button {
                mediumImpact.impactOccurred()
                let target = dialedNumber
                Task { await voWiFiManager.makeCall(to: target) }
            } label: {
                Circle()
                    .fill(canDial ? Color.green : Color(.tertiarySystemFill))
                    .frame(width: 68, height: 68)
                    .overlay(
                        Image(systemName: "phone.fill")
                            .font(.title2)
                            .foregroundStyle(canDial ? .white : .secondary)
                    )
                    .shadow(color: canDial ? Color.green.opacity(0.32) : .clear, radius: 10, x: 0, y: 4)
            }
            .buttonStyle(SimDeckPressButtonStyle(scale: 0.92))
            .disabled(!canDial)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .simDeckCard()
    }

    private var canDial: Bool {
        !dialedNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        voWiFiManager.isEnabled &&
        !voWiFiManager.callState.isActive
    }

    private var recentCallsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近通话")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !voWiFiManager.callHistory.isEmpty {
                    Button("清空") {
                        voWiFiManager.clearCallHistory()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if voWiFiManager.callHistory.isEmpty {
                Text("暂无通话记录")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                ForEach(voWiFiManager.callHistory) { rec in
                    Button {
                        dialedNumber = rec.number
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: directionIcon(rec.direction))
                                .font(.footnote)
                                .foregroundStyle(rec.direction == .missed ? .red : .secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.number)
                                    .font(.subheadline.weight(.medium).monospacedDigit())
                                    .foregroundStyle(rec.direction == .missed ? .red : .primary)
                                Text(recordSubtitle(rec))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(shortTime(rec.timestamp))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    if rec.id != voWiFiManager.callHistory.last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding(16)
        .simDeckCard()
    }

    private var callLogsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCallLogs.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showCallLogs ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("通话与信令日志 (\(voWiFiManager.logs.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if !voWiFiManager.logs.isEmpty {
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

            if showCallLogs {
                if voWiFiManager.logs.isEmpty {
                    Text("暂无日志，发起或接听通话后会在这里显示 SIP 与 RTP 诊断信息。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(voWiFiManager.logs.enumerated()), id: \.offset) { idx, line in
                                    Text(line)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(idx)
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 240)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .onChange(of: voWiFiManager.logs.count) { _, newCount in
                            if newCount > 0 {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    proxy.scrollTo(newCount - 1, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .simDeckCard()
    }

    private func directionIcon(_ dir: VoWiFiCallRecord.Direction) -> String {
        switch dir {
        case .outgoing: return "phone.arrow.up.right"
        case .incoming: return "phone.arrow.down.left"
        case .missed: return "phone.arrow.down.left.fill"
        }
    }

    private func recordSubtitle(_ rec: VoWiFiCallRecord) -> String {
        let durText = rec.durationSeconds > 0
            ? String(format: "%d:%02d", rec.durationSeconds / 60, rec.durationSeconds % 60)
            : (rec.direction == .missed ? "未接" : "未接通")
        let badge = metadataStore.lineBadge(forPhoneNumber: rec.localLine, fallbackDisplay: rec.localLine)
        return badge.isEmpty ? durText : "\(durText) · \(badge)"
    }

    private func shortTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}

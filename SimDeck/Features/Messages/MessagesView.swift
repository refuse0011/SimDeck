import SwiftUI

struct MessagesView: View {
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject var smsStore: SMSStore
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared

    @State private var showingCompose = false
    @State private var recipient = ""
    @State private var draftText = ""
    @State private var quickReplyConv: SMSConversation?
    @State private var quickReplyText = ""

    private var isVoWiFiReady: Bool {
        voWiFiManager.imsRegistration != nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        SimDeckIconBadge(
                            systemImage: isVoWiFiReady ? "message.badge.waveform.fill" : "message.fill",
                            colors: isVoWiFiReady ? [.green, .mint] : [.gray, .secondary],
                            size: 38
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(isVoWiFiReady ? "VoWiFi 短信在线" : "VoWiFi 未连接")
                                    .font(.subheadline.weight(.semibold))
                                SimDeckStatusPill(
                                    title: isVoWiFiReady ? "可收发" : "离线",
                                    color: isVoWiFiReady ? .green : .secondary
                                )
                            }
                            Text(isVoWiFiReady
                                 ? (voWiFiManager.currentPhoneNumber.isEmpty
                                    ? "已开启 \(max(10, voWiFiManager.keepaliveSeconds))s 保活与 SMS over IP 监听"
                                    : "当前监听：\(voWiFiManager.currentPhoneNumber)（\(max(10, voWiFiManager.keepaliveSeconds))s 保活）")
                                 : "请先在「读卡器」页开启 Wi-Fi 通话开关")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    if smsStore.conversations.isEmpty {
                        ContentUnavailableView(
                            "暂无短信",
                            systemImage: "message",
                            description: Text("开启 Wi-Fi 通话后，收到的 SMS over IP 短信会自动显示在这里；点击右上角可发送新短信。")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(smsStore.conversations) { conv in
                            let lineBadge = metadataStore.lineBadge(
                                forPhoneNumber: conv.recipient,
                                plmn: conv.plmn,
                                fallbackDisplay: conv.recipientDisplay
                            )
                            NavigationLink {
                                SMSThreadView(
                                    peer: conv.peer,
                                    recipient: conv.recipient,
                                    recipientDisplay: lineBadge.isEmpty ? conv.recipientDisplay : lineBadge,
                                    voWiFiManager: voWiFiManager,
                                    smsStore: smsStore
                                )
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    ZStack {
                                        Circle()
                                            .fill(Color.accentColor.opacity(0.12))
                                            .frame(width: 42, height: 42)
                                        Text(metadataStore.metadata(matchingPhoneNumber: conv.recipient)?.flag.isEmpty == false
                                             ? metadataStore.metadata(matchingPhoneNumber: conv.recipient)!.flag
                                             : SMSMessage.flagFor(plmn: conv.plmn, number: conv.recipient))
                                            .font(.title3)
                                    }
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(conv.peer)
                                                .font(.headline)
                                                .lineLimit(1)
                                            Spacer()
                                            Text(conv.latest.timestamp, style: .time)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        if !lineBadge.isEmpty {
                                            Text(lineBadge)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.blue)
                                                .lineLimit(1)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Color.blue.opacity(0.10))
                                                .clipShape(Capsule())
                                        }
                                        HStack(alignment: .bottom, spacing: 8) {
                                            Text(conv.latest.body)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                            Spacer(minLength: 4)
                                            Button {
                                                quickReplyText = ""
                                                quickReplyConv = conv
                                            } label: {
                                                Image(systemName: "arrowshape.turn.up.left.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(isVoWiFiReady ? Color.accentColor : Color.secondary.opacity(0.5))
                                                    .padding(7)
                                                    .background(Color(.tertiarySystemFill))
                                                    .clipShape(Circle())
                                            }
                                            .buttonStyle(.borderless)
                                            .disabled(!isVoWiFiReady)
                                            .accessibilityLabel("快捷回复")
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    smsStore.deleteConversation(id: conv.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    quickReplyText = ""
                                    quickReplyConv = conv
                                } label: {
                                    Label("回复", systemImage: "arrowshape.turn.up.left")
                                }
                                .tint(.blue)
                                .disabled(!isVoWiFiReady)
                            }
                        }
                    }
                } header: {
                    Text("会话 (\(smsStore.conversations.count))")
                }
            }
            .navigationTitle("信息")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !smsStore.messages.isEmpty {
                        Button("清空", role: .destructive) {
                            smsStore.clear()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        recipient = ""
                        draftText = ""
                        showingCompose = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                }
            }
            .sheet(item: $quickReplyConv) { conv in
                let lineBadge = metadataStore.lineBadge(
                    forPhoneNumber: conv.recipient,
                    plmn: conv.plmn,
                    fallbackDisplay: conv.recipientDisplay
                )
                NavigationStack {
                    Form {
                        Section("快捷回复") {
                            LabeledContent("收件人", value: conv.peer)
                            if !lineBadge.isEmpty {
                                LabeledContent("使用线路", value: lineBadge)
                            }
                            TextEditor(text: $quickReplyText)
                                .frame(minHeight: 110)
                        }
                    }
                    .navigationTitle("快捷回复")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { quickReplyConv = nil }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("发送") {
                                let to = conv.peer
                                let text = quickReplyText
                                quickReplyConv = nil
                                Task {
                                    await voWiFiManager.sendSMS(to: to, text: text)
                                }
                            }
                            .disabled(quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isVoWiFiReady)
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showingCompose) {
                NavigationStack {
                    Form {
                        Section("收件人") {
                            TextField("例如 +447xxxxxxxxx 或 +86138xxxxxxxx", text: $recipient)
                                .keyboardType(.phonePad)
                        }
                        Section("内容") {
                            TextEditor(text: $draftText)
                                .frame(minHeight: 120)
                            Text("纯英文使用 GSM-7（最多 160 字符）；含中文自动使用 UCS-2（最多 70 字）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("新短信")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingCompose = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("发送") {
                                let to = recipient
                                let text = draftText
                                showingCompose = false
                                Task {
                                    await voWiFiManager.sendSMS(to: to, text: text)
                                }
                            }
                            .disabled(recipient.trimmingCharacters(in: .whitespaces).isEmpty || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isVoWiFiReady)
                        }
                    }
                }
            }
        }
    }
}

private struct SMSThreadView: View {
    let peer: String
    let recipient: String
    let recipientDisplay: String
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject var smsStore: SMSStore
    @State private var replyText = ""

    private var threadMessages: [SMSMessage] {
        smsStore.messages
            .filter { $0.peer == peer && ($0.recipient == recipient || recipient.isEmpty) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !recipientDisplay.isEmpty {
                HStack {
                    Image(systemName: "simcard")
                        .font(.caption)
                    Text("接收/发送号码：\(recipientDisplay)")
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                .foregroundStyle(.blue)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color.blue.opacity(0.08))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(threadMessages) { msg in
                            HStack {
                                if msg.direction == .outgoing { Spacer(minLength: 48) }
                                VStack(alignment: msg.direction == .outgoing ? .trailing : .leading, spacing: 3) {
                                    Text(msg.body)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(msg.direction == .outgoing ? Color.accentColor : Color(.secondarySystemBackground))
                                        .foregroundStyle(msg.direction == .outgoing ? .white : .primary)
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                        .textSelection(.enabled)
                                    Text("\(msg.timestamp.formatted(date: .omitted, time: .shortened)) · \(msg.status)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if msg.direction == .incoming { Spacer(minLength: 48) }
                            }
                            .id(msg.id)
                        }
                    }
                    .padding()
                    .frame(maxWidth: 780)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: threadMessages.count) { _, _ in
                    if let last = threadMessages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }

            Divider()
            if voWiFiManager.imsRegistration == nil {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.slash")
                        .font(.caption2)
                    Text("VoWiFi 未连接，请先在「读卡器」开启 Wi-Fi 通话后发送")
                        .font(.caption2)
                    Spacer()
                }
                .foregroundStyle(.orange)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10))
            }
            HStack(spacing: 8) {
                TextField("输入短信内容…", text: $replyText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                Button {
                    let text = replyText
                    replyText = ""
                    Task {
                        await voWiFiManager.sendSMS(to: peer, text: text)
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || voWiFiManager.imsRegistration == nil)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
        .navigationTitle(peer)
        .navigationBarTitleDisplayMode(.inline)
    }
}

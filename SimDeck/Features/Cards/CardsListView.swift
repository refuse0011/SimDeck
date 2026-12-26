import SwiftUI
import SwiftData

struct CardsListView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Query(sort: \SimCardRecord.createdAt, order: .reverse) private var cards: [SimCardRecord]

    @State private var searchText = ""
    @State private var showingAddCard = false
    @State private var editingMetaCard: SimCardRecord?
    @State private var confirmingKeepAliveCard: SimCardRecord?
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var iconStore = CarrierIconStore.shared
    private let successHaptic = UINotificationFeedbackGenerator()

    private var filteredCards: [SimCardRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return cards }
        return cards.filter {
            $0.nickname.localizedCaseInsensitiveContains(q) ||
            $0.carrier.localizedCaseInsensitiveContains(q) ||
            $0.iccid.localizedCaseInsensitiveContains(q) ||
            $0.phoneNumber.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredCards.isEmpty {
                    ContentUnavailableView(
                        "暂无卡片",
                        systemImage: "simcard",
                        description: Text("点击右上角 + 添加 SIM / eSIM 卡片与保号提醒。")
                    )
                } else {
                    List {
                        Section {
                            summaryStrip
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                        }
                        Section("全部卡片 (\(filteredCards.count))") {
                            ForEach(filteredCards) { card in
                                NavigationLink(destination: CardDetailView(card: card)) {
                                    SimCardRow(
                                        card: card,
                                        metadataStore: metadataStore,
                                        iconStore: iconStore,
                                        onKeepAlive: {
                                            confirmingKeepAliveCard = card
                                        }
                                    )
                                }
                                .contextMenu {
                                    Button {
                                        confirmingKeepAliveCard = card
                                    } label: {
                                        Label("确认保号（+\(max(1, card.renewalCycleDays))天）", systemImage: "checkmark.shield")
                                    }
                                    if !card.iccid.isEmpty {
                                        Button {
                                            editingMetaCard = card
                                        } label: {
                                            Label("编辑备注与元数据", systemImage: "note.text")
                                        }
                                    }
                                }
                            }
                            .onDelete(perform: deleteCards)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("我的卡片")
            .searchable(text: $searchText, prompt: "搜索名称、运营商、ICCID 或号码")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAddCard = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingAddCard) {
                AddSimCardSheet()
            }
            .sheet(item: $editingMetaCard) { card in
                ProfileMetadataEditorSheet(
                    iccid: card.iccid,
                    fallbackTitle: card.nickname,
                    fallbackCarrier: card.carrier,
                    fallbackFlag: "",
                    store: metadataStore
                )
            }
            .alert(
                "确认保号",
                isPresented: Binding(
                    get: { confirmingKeepAliveCard != nil },
                    set: { if !$0 { confirmingKeepAliveCard = nil } }
                ),
                presenting: confirmingKeepAliveCard
            ) { card in
                Button("取消", role: .cancel) {
                    confirmingKeepAliveCard = nil
                }
                Button("确认保号") {
                    performKeepAlive(for: card)
                }
            } message: { card in
                let days = max(1, card.renewalCycleDays)
                let newDate = Calendar.current.date(byAdding: .day, value: days, to: Date()) ?? Date()
                Text("确认已完成「\(card.nickname)」保号？\n到期日期将按周期（\(days) 天）更新至 \(newDate.formatted(date: .abbreviated, time: .omitted))，并同步更新提醒。")
            }
        }
    }

    private var summaryStrip: some View {
        let expiringSoon = cards.filter { ($0.daysUntilExpiry ?? 999) >= 0 && ($0.daysUntilExpiry ?? 999) <= 30 }.count
        let expired = cards.filter { ($0.daysUntilExpiry ?? 999) < 0 }.count
        return HStack(spacing: 10) {
            summaryMetric(title: "总卡数", value: "\(cards.count)", color: Color.accentColor)
            summaryMetric(title: "30天内到期", value: "\(expiringSoon)", color: expiringSoon > 0 ? .orange : .secondary)
            summaryMetric(title: "已过期", value: "\(expired)", color: expired > 0 ? .red : .secondary)
        }
        .padding(.vertical, 4)
    }

    private func summaryMetric(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .simDeckCard(cornerRadius: 14)
    }

    private func performKeepAlive(for card: SimCardRecord) {
        let days = max(1, card.renewalCycleDays)
        let now = Date()
        let newExpiry = Calendar.current.date(byAdding: .day, value: days, to: now) ?? now
        card.expiryDate = newExpiry
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "simdeck.last_keepalive.\(card.id.uuidString)")
        successHaptic.notificationOccurred(.success)
        confirmingKeepAliveCard = nil
        Task {
            await container.reminderScheduler.scheduleReminder(for: card)
        }
    }

    private func deleteCards(at offsets: IndexSet) {
        for idx in offsets {
            let card = filteredCards[idx]
            container.reminderScheduler.cancelReminder(for: card.id)
            modelContext.delete(card)
        }
    }
}

private struct SimCardRow: View {
    let card: SimCardRecord
    @ObservedObject var metadataStore: ProfileMetadataStore
    @ObservedObject var iconStore: CarrierIconStore
    let onKeepAlive: () -> Void

    private var meta: ProfileMetadata? {
        metadataStore.metadata(for: card.iccid)
    }

    private var displayTitle: String {
        if let nick = meta?.nickname.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
            return nick
        }
        return card.nickname
    }

    private var displayCarrier: String {
        if let c = meta?.carrier.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            return c
        }
        return card.carrier.isEmpty ? "未知运营商" : card.carrier
    }

    private var displayPhone: String {
        if let p = meta?.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            return p
        }
        return card.phoneNumber
    }

    var body: some View {
        HStack(spacing: 12) {
            let savedFlag = meta?.flag.trimmingCharacters(in: .whitespacesAndNewlines)
            CarrierIconView(
                iconURL: iconStore.iconURL(forKey: card.id.uuidString),
                size: 42,
                fallbackFlag: savedFlag,
                fallbackColors: card.kind == .eSIM ? [.indigo, .blue] : (card.kind == .removableESIM ? [.blue, .cyan] : [.teal, .green])
            )
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer()
                    Text(card.kind.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(Capsule())
                }
                HStack(spacing: 6) {
                    Text(displayCarrier)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !displayPhone.isEmpty {
                        Text("· \(displayPhone)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if let note = meta?.planNote.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text(card.iccid.isEmpty ? "未填写 ICCID" : card.iccid)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer()
                    if let days = card.daysUntilExpiry {
                        let color: Color = days <= 7 ? .red : (days <= 30 ? .orange : .green)
                        SimDeckStatusPill(
                            title: days < 0 ? "已过期 \(-days) 天" : "剩余 \(days) 天",
                            color: color,
                            showDot: false
                        )
                    }
                    Button {
                        onKeepAlive()
                    } label: {
                        Text("保号")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AddSimCardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer

    @State private var nickname = ""
    @State private var carrier = ""
    @State private var iccid = ""
    @State private var phoneNumber = ""
    @State private var countryCode = ""
    @State private var kind: SimCardKind = .eSIM
    @State private var selectedIconURL: String?
    @State private var showIconPicker = false
    @State private var hasExpiry = true
    @State private var renewalCycleText = "90"
    @State private var expiryDate = Calendar.current.date(byAdding: .day, value: 90, to: Date()) ?? Date()
    @State private var reminderLeadText = "7"
    @State private var enableReminder = true
    private let cyclePresets = [30, 60, 90, 120, 180, 365]

    private var renewalCycleDays: Int {
        max(1, min(3650, Int(renewalCycleText.filter(\.isNumber)) ?? 90))
    }

    private var reminderLeadDays: Int {
        max(1, min(365, Int(reminderLeadText.filter(\.isNumber)) ?? 7))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    LabeledContent("运营商图标") {
                        Button {
                            showIconPicker = true
                        } label: {
                            HStack(spacing: 8) {
                                CarrierIconView(
                                    iconURL: selectedIconURL,
                                    size: 28,
                                    fallbackFlag: nil,
                                    fallbackColors: [.indigo, .blue]
                                )
                                Text(selectedIconURL == nil ? "从 App Store 获取" : "更换图标")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }
                    LabeledContent("昵称") {
                        TextField("如：英国 Lebara", text: $nickname)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("运营商") {
                        TextField("例如 Lebara UK / VOXI", text: $carrier)
                            .multilineTextAlignment(.trailing)
                    }
                    Picker("卡片类型", selection: $kind) {
                        ForEach(SimCardKind.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    LabeledContent("国家/地区") {
                        TextField("如 UK / DE / PH", text: $countryCode)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.characters)
                    }
                    LabeledContent("手机号码") {
                        TextField("+44  7xxxxxxxxx", text: $phoneNumber)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.phonePad)
                            .onChange(of: phoneNumber) { _, newVal in
                                let formatted = CountryLookup.formatPhoneWithTwoSpaces(newVal)
                                if formatted != newVal {
                                    phoneNumber = formatted
                                }
                            }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ICCID").font(.caption).foregroundStyle(.secondary)
                        TextField("输入 ICCID（可选）", text: $iccid)
                            .font(.footnote.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("保号与提醒") {
                    Toggle("设置到期日", isOn: $hasExpiry)
                    if hasExpiry {
                        LabeledContent("保号周期（天）") {
                            TextField("输入天数", text: $renewalCycleText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .font(.body.monospacedDigit())
                                .onChange(of: renewalCycleText) { _, newVal in
                                    let digits = newVal.filter(\.isNumber)
                                    if digits != newVal { renewalCycleText = digits }
                                    if let d = Int(digits), d >= 1, d <= 3650 {
                                        expiryDate = Calendar.current.date(byAdding: .day, value: d, to: Date()) ?? expiryDate
                                    }
                                }
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(cyclePresets, id: \.self) { preset in
                                    Button("\(preset)天") {
                                        renewalCycleText = String(preset)
                                    }
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(renewalCycleDays == preset ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill))
                                    .foregroundStyle(renewalCycleDays == preset ? Color.accentColor : .primary)
                                    .clipShape(Capsule())
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        DatePicker("到期日期", selection: $expiryDate, displayedComponents: .date)
                        Toggle("开启本地通知提醒", isOn: $enableReminder)
                        if enableReminder {
                            LabeledContent("提前提醒（天）") {
                                TextField("天数", text: $reminderLeadText)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .font(.body.monospacedDigit())
                                    .onChange(of: reminderLeadText) { _, newVal in
                                        let digits = newVal.filter(\.isNumber)
                                        if digits != newVal { reminderLeadText = digits }
                                    }
                            }
                        }
                    }
                }
            }
            .navigationTitle("添加卡片")
            .sheet(isPresented: $showIconPicker) {
                AppStoreIconPickerSheet(
                    initialQuery: carrier.isEmpty ? nickname : carrier,
                    countryCode: countryCode,
                    selectedURL: selectedIconURL
                ) { picked in
                    selectedIconURL = picked
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(nickname.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func save() {
        let card = SimCardRecord(
            nickname: nickname.trimmingCharacters(in: .whitespaces),
            iccid: iccid.trimmingCharacters(in: .whitespaces),
            carrier: carrier.trimmingCharacters(in: .whitespaces),
            countryCode: countryCode.trimmingCharacters(in: .whitespaces),
            phoneNumber: phoneNumber.trimmingCharacters(in: .whitespaces),
            kind: kind,
            expiryDate: hasExpiry ? expiryDate : nil,
            renewalCycleDays: renewalCycleDays,
            autoRenewReminderEnabled: hasExpiry && enableReminder,
            reminderLeadDays: reminderLeadDays
        )
        modelContext.insert(card)
        if let url = selectedIconURL, !url.isEmpty {
            CarrierIconStore.shared.setIconURL(url, forKey: card.id.uuidString)
        }
        let cleanICCID = card.iccid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanICCID.isEmpty {
            var meta = ProfileMetadataStore.shared.metadata(for: cleanICCID) ?? ProfileMetadata()
            if !card.nickname.isEmpty { meta.nickname = card.nickname }
            if !card.carrier.isEmpty { meta.carrier = card.carrier }
            if !card.phoneNumber.isEmpty { meta.phoneNumber = card.phoneNumber }
            ProfileMetadataStore.shared.setMetadata(meta, for: cleanICCID)
        }
        Task {
            await container.reminderScheduler.scheduleReminder(for: card)
            if selectedIconURL == nil, !card.carrier.isEmpty {
                await CarrierIconStore.shared.fetchAndAssignIfNeeded(
                    forKey: card.id.uuidString,
                    carrier: card.carrier,
                    countryCode: card.countryCode
                )
            }
        }
        dismiss()
    }
}

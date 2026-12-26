import SwiftUI
import SwiftData

struct CardDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Bindable var card: SimCardRecord
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var iconStore = CarrierIconStore.shared

    @State private var showingAddBill = false
    @State private var showKeepAliveAlert = false
    @State private var lastKeepAliveTS: Double = 0
    @State private var cycleDaysText: String = ""
    @State private var leadDaysText: String = ""
    @State private var showIconPicker = false
    @State private var iconSearchQuery = ""
    @State private var iconCandidates: [AppStoreIconCandidate] = []
    @State private var isSearchingIcons = false
    private let cyclePresets = [30, 60, 90, 120, 180, 365]
    private let successHaptic = UINotificationFeedbackGenerator()

    private var meta: ProfileMetadata? {
        metadataStore.metadata(for: card.iccid)
    }

    private var lastKeepAliveDate: Date? {
        lastKeepAliveTS > 0 ? Date(timeIntervalSince1970: lastKeepAliveTS) : nil
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    let savedFlag = meta?.flag.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button {
                        iconSearchQuery = card.carrier.isEmpty ? card.nickname : card.carrier
                        showIconPicker = true
                        Task { await searchCarrierIcons() }
                    } label: {
                        CarrierIconView(
                            iconURL: iconStore.iconURL(forKey: card.id.uuidString),
                            size: 56,
                            fallbackFlag: savedFlag,
                            fallbackColors: card.kind == .eSIM ? [.indigo, .blue] : (card.kind == .removableESIM ? [.blue, .cyan] : [.teal, .green])
                        )
                    }
                    .buttonStyle(SimDeckPressButtonStyle())
                    VStack(alignment: .leading, spacing: 4) {
                        Text(card.nickname)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                        Text(card.carrier.isEmpty ? "未填写运营商" : card.carrier)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            SimDeckStatusPill(title: card.kind.displayName, color: Color.accentColor, showDot: false)
                            if let days = card.daysUntilExpiry {
                                let c: Color = days < 0 ? .red : (days <= 30 ? .orange : .green)
                                SimDeckStatusPill(title: days < 0 ? "已过期 \(-days) 天" : "剩余 \(days) 天", color: c)
                            }
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
            }

            Section("卡片信息") {
                LabeledContent("运营商图标") {
                    Button {
                        iconSearchQuery = card.carrier.isEmpty ? card.nickname : card.carrier
                        showIconPicker = true
                        Task { await searchCarrierIcons() }
                    } label: {
                        HStack(spacing: 6) {
                            if isSearchingIcons {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.down.app")
                            }
                            Text(iconStore.iconURL(forKey: card.id.uuidString) == nil ? "从 App Store 获取" : "更换图标")
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                LabeledContent("昵称") {
                    TextField("卡片昵称", text: $card.nickname)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("运营商") {
                    TextField("例如 Lebara UK / VOXI", text: $card.carrier)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: card.carrier) { _, _ in
                            syncMetadataFromCard()
                        }
                }
                Picker("卡片类型", selection: Binding(
                    get: { card.kind },
                    set: { card.kind = $0 }
                )) {
                    ForEach(SimCardKind.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                LabeledContent("国家/地区") {
                    TextField("如 UK / DE / PH", text: $card.countryCode)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.characters)
                }
                LabeledContent("手机号码") {
                    TextField("+44...", text: $card.phoneNumber)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.phonePad)
                        .onChange(of: card.phoneNumber) { _, _ in
                            syncMetadataFromCard()
                        }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("ICCID").font(.caption).foregroundStyle(.secondary)
                    TextField("输入 ICCID", text: $card.iccid)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }

            Section("保号提醒") {
                LabeledContent("保号周期（天）") {
                    TextField("输入天数", text: $cycleDaysText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.body.monospacedDigit())
                        .onChange(of: cycleDaysText) { _, newVal in
                            let digits = newVal.filter(\.isNumber)
                            if digits != newVal { cycleDaysText = digits }
                            if let d = Int(digits), d >= 1, d <= 3650 {
                                card.renewalCycleDays = d
                            }
                        }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(cyclePresets, id: \.self) { preset in
                            Button("\(preset)天") {
                                card.renewalCycleDays = preset
                                cycleDaysText = String(preset)
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(card.renewalCycleDays == preset ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill))
                            .foregroundStyle(card.renewalCycleDays == preset ? Color.accentColor : .primary)
                            .clipShape(Capsule())
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let expiry = card.expiryDate {
                    DatePicker("到期日期", selection: Binding(
                        get: { card.expiryDate ?? expiry },
                        set: { newDate in
                            card.expiryDate = newDate
                            Task { await container.reminderScheduler.scheduleReminder(for: card) }
                        }
                    ), displayedComponents: .date)
                    if let days = card.daysUntilExpiry {
                        LabeledContent("倒计时", value: days < 0 ? "已过期 \(-days) 天" : "\(days) 天")
                    }
                    if let last = lastKeepAliveDate {
                        LabeledContent("上次保号", value: last.formatted(date: .abbreviated, time: .shortened))
                    }
                    Toggle("到期前本地提醒", isOn: $card.autoRenewReminderEnabled)
                        .onChange(of: card.autoRenewReminderEnabled) { _, _ in
                            Task { await container.reminderScheduler.scheduleReminder(for: card) }
                        }
                    LabeledContent("提前提醒（天）") {
                        TextField("天数", text: $leadDaysText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospacedDigit())
                            .onChange(of: leadDaysText) { _, newVal in
                                let digits = newVal.filter(\.isNumber)
                                if digits != newVal { leadDaysText = digits }
                                if let d = Int(digits), d >= 1, d <= 365 {
                                    card.reminderLeadDays = d
                                    Task { await container.reminderScheduler.scheduleReminder(for: card) }
                                }
                            }
                    }
                } else {
                    Button {
                        let days = max(1, card.renewalCycleDays)
                        card.expiryDate = Calendar.current.date(byAdding: .day, value: days, to: Date())
                        Task { await container.reminderScheduler.scheduleReminder(for: card) }
                    } label: {
                        Label("启用保号到期日（从今天 +\(max(1, card.renewalCycleDays)) 天）", systemImage: "calendar.badge.plus")
                    }
                }

                Button {
                    showKeepAliveAlert = true
                } label: {
                    HStack {
                        Spacer()
                        Label("立即保号（+\(max(1, card.renewalCycleDays)) 天）", systemImage: "checkmark.shield.fill")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .listRowBackground(Color.clear)
            }

            Section {
                if card.bills.isEmpty {
                    Text("暂无充值或账单记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(card.bills.sorted(by: { $0.date > $1.date })) { bill in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(bill.title)
                                Text(bill.date.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(bill.currency) \(bill.amount, specifier: "%.2f")")
                                .font(.subheadline.monospacedDigit())
                        }
                    }
                    .onDelete(perform: deleteBills)
                }
            } header: {
                HStack {
                    Text("账单 / 充值记录")
                    Spacer()
                    Button("记一笔") { showingAddBill = true }
                        .font(.caption)
                }
            }

            Section("备注") {
                TextField("输入备注信息", text: $card.notes, axis: .vertical)
                    .lineLimit(3...6)
            }
        }
        .navigationTitle(card.nickname)
        .onAppear {
            lastKeepAliveTS = UserDefaults.standard.double(forKey: "simdeck.last_keepalive.\(card.id.uuidString)")
            cycleDaysText = String(max(1, card.renewalCycleDays))
            leadDaysText = String(max(1, card.reminderLeadDays))
            if iconStore.iconURL(forKey: card.id.uuidString) == nil, !card.carrier.isEmpty {
                Task {
                    await iconStore.fetchAndAssignIfNeeded(
                        forKey: card.id.uuidString,
                        carrier: card.carrier,
                        countryCode: card.countryCode
                    )
                }
            }
        }
        .sheet(isPresented: $showIconPicker) {
            NavigationStack {
                Form {
                    Section("搜索 App Store 运营商 App") {
                        HStack {
                            TextField("例如 MyLebara / VOXI / MeinVodafone", text: $iconSearchQuery)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("搜索") {
                                Task { await searchCarrierIcons() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(iconSearchQuery.trimmingCharacters(in: .whitespaces).isEmpty || isSearchingIcons)
                        }
                    }
                    Section("选择图标") {
                        if isSearchingIcons {
                            HStack {
                                Spacer()
                                ProgressView()
                                Text("正在从 App Store 拉取…").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                            }
                        } else if iconCandidates.isEmpty {
                            Text("未找到匹配图标，可换个关键词重试")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(iconCandidates) { item in
                                Button {
                                    iconStore.setIconURL(item.artworkURL, forKey: card.id.uuidString)
                                    showIconPicker = false
                                } label: {
                                    HStack(spacing: 12) {
                                        CarrierIconView(iconURL: item.artworkURL, size: 46, fallbackFlag: nil, fallbackColors: [.blue, .indigo])
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.trackName)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            if !item.sellerName.isEmpty {
                                                Text(item.sellerName)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if iconStore.iconURL(forKey: card.id.uuidString) == item.artworkURL {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(.green)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    if iconStore.iconURL(forKey: card.id.uuidString) != nil {
                        Section {
                            Button("移除自定义图标", role: .destructive) {
                                iconStore.clearIcon(forKey: card.id.uuidString)
                                showIconPicker = false
                            }
                        }
                    }
                }
                .navigationTitle("运营商图标 (App Store)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showIconPicker = false }
                    }
                }
            }
        }
        .alert("确认保号", isPresented: $showKeepAliveAlert) {
            Button("取消", role: .cancel) {}
            Button("确认保号") {
                let days = max(1, card.renewalCycleDays)
                let now = Date()
                card.expiryDate = Calendar.current.date(byAdding: .day, value: days, to: now) ?? now
                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "simdeck.last_keepalive.\(card.id.uuidString)")
                lastKeepAliveTS = now.timeIntervalSince1970
                successHaptic.notificationOccurred(.success)
                Task { await container.reminderScheduler.scheduleReminder(for: card) }
            }
        } message: {
            let days = max(1, card.renewalCycleDays)
            let newDate = Calendar.current.date(byAdding: .day, value: days, to: Date()) ?? Date()
            Text("确认已完成「\(card.nickname)」保号？\n到期日期将按周期（\(days) 天）更新至 \(newDate.formatted(date: .abbreviated, time: .omitted))，并同步更新提醒。")
        }
        .sheet(isPresented: $showingAddBill) {
            AddBillSheet(card: card)
        }
    }

    private func searchCarrierIcons() async {
        isSearchingIcons = true
        iconCandidates = await iconStore.searchIcons(
            query: iconSearchQuery,
            countryCode: card.countryCode,
            limit: 8
        )
        isSearchingIcons = false
    }

    private func syncMetadataFromCard() {
        let iccid = card.iccid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !iccid.isEmpty else { return }
        var existing = metadataStore.metadata(for: iccid) ?? ProfileMetadata()
        existing.carrier = card.carrier
        existing.phoneNumber = card.phoneNumber
        metadataStore.setMetadata(existing, for: iccid)
    }

    private func deleteBills(at offsets: IndexSet) {
        let sorted = card.bills.sorted(by: { $0.date > $1.date })
        for idx in offsets {
            modelContext.delete(sorted[idx])
        }
    }
}

private struct AddBillSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let card: SimCardRecord

    @State private var title = "保号充值"
    @State private var amountText = ""
    @State private var currency = "CNY"
    @State private var date = Date()

    var body: some View {
        NavigationStack {
            Form {
                TextField("项目名称", text: $title)
                TextField("金额", text: $amountText)
                    .keyboardType(.decimalPad)
                Picker("币种", selection: $currency) {
                    Text("CNY").tag("CNY")
                    Text("USD").tag("USD")
                    Text("GBP").tag("GBP")
                    Text("HKD").tag("HKD")
                    Text("EUR").tag("EUR")
                    Text("JPY").tag("JPY")
                }
                DatePicker("日期", selection: $date, displayedComponents: .date)
            }
            .navigationTitle("新增账单")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let value = Double(amountText) ?? 0
                        let bill = CardBillRecord(
                            title: title.isEmpty ? "充值" : title,
                            amount: value,
                            currency: currency,
                            date: date,
                            card: card
                        )
                        modelContext.insert(bill)
                        dismiss()
                    }
                    .disabled((Double(amountText) ?? 0) <= 0)
                }
            }
        }
    }
}

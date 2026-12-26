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
    @State private var cycleDaysText: String = ""
    @State private var leadDaysText: String = ""
    @State private var showIconPicker = false
    @State private var showAppearancePicker = false
    @State private var countryResolveTask: Task<Void, Never>?
    @State private var matchedCountryHint: String?
    @ObservedObject private var visualStore = CardVisualStore.shared
    @ObservedObject private var keepAliveStore = KeepAliveHistoryStore.shared
    private let cyclePresets = [30, 60, 90, 120, 180, 365]
    private let successHaptic = UINotificationFeedbackGenerator()

    private var meta: ProfileMetadata? {
        metadataStore.metadata(for: card.iccid)
    }

    private var keepAliveDates: [Date] {
        let _ = keepAliveStore.revision
        return keepAliveStore.dates(for: card.id)
    }

    private var lastKeepAliveDate: Date? {
        keepAliveDates.first
    }

    private var suggestedISOFromNumber: String? {
        guard card.countryCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return CountryLookup.iso(forPhoneNumber: card.phoneNumber) ?? CountryLookup.iso(forICCID: card.iccid)
    }

    var body: some View {
        Form {
            Section {
                Button {
                    showAppearancePicker = true
                } label: {
                    PhysicalSimCardView(
                        card: card,
                        metadataStore: metadataStore,
                        iconStore: iconStore,
                        visualStore: visualStore,
                        refreshToken: keepAliveStore.revision,
                        heightOverride: 186,
                        showKeepAliveButton: false,
                        onKeepAlive: {}
                    )
                }
                .buttonStyle(SimDeckPressButtonStyle(scale: 0.985))
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section("卡片信息") {
                LabeledContent("运营商图标") {
                    Button {
                        showIconPicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.app")
                            Text(iconStore.iconURL(forKey: card.id.uuidString) == nil ? "从 App Store 获取" : "更换图标")
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                LabeledContent("卡面样式") {
                    Button {
                        showAppearancePicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "photo.on.rectangle.angled")
                            Text(visualStore.hasCustomBackground(for: card.id) ? "已设自定义图片" : (visualStore.themeOverride(for: card.id) != nil ? "已选预设主题" : "自动匹配"))
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                LabeledContent("昵称") {
                    TextField("卡片昵称", text: $card.nickname)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: card.nickname) { _, _ in
                            syncMetadataFromCard()
                        }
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
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("国家/地区") {
                        TextField("如 菲律宾 / 英国 / PH", text: $card.countryCode)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.characters)
                            .onSubmit {
                                applyCountryLookup(for: card.countryCode, immediate: true)
                            }
                            .onChange(of: card.countryCode) { oldVal, newVal in
                                guard oldVal != newVal else { return }
                                applyCountryLookup(for: newVal, immediate: false)
                            }
                    }
                    if let hint = matchedCountryHint {
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    } else if let suggested = suggestedISOFromNumber {
                        Button {
                            commitCountryMatch(iso: suggested)
                        } label: {
                            Text("检测到 \(CountryLookup.flag(forISO: suggested)) \(CountryLookup.name(forISO: suggested)) · 点此填入 \(suggested)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .buttonStyle(.plain)
                    }
                }
                LabeledContent("手机号码") {
                    TextField("+63  9xxxxxxxxx", text: $card.phoneNumber)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.phonePad)
                        .onChange(of: card.phoneNumber) { _, newVal in
                            let formatted = CountryLookup.formatPhoneWithTwoSpaces(newVal)
                            if formatted != newVal {
                                card.phoneNumber = formatted
                            }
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

            if !keepAliveDates.isEmpty {
                Section("保号历史（最近 \(min(5, keepAliveDates.count)) 条）") {
                    ForEach(Array(keepAliveDates.prefix(5).enumerated()), id: \.offset) { idx, dt in
                        HStack {
                            Image(systemName: idx == 0 ? "checkmark.shield.fill" : "clock")
                                .font(.caption)
                                .foregroundStyle(idx == 0 ? .green : .secondary)
                            Text(dt.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline.monospacedDigit())
                            Spacer()
                            if idx == 0 {
                                Text("最新")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                }
            }

            Section("备注") {
                TextField("输入备注信息", text: $card.notes, axis: .vertical)
                    .lineLimit(3...6)
            }
        }
        .navigationTitle(card.nickname)
        .onAppear {
            _ = keepAliveStore.timestamps(for: card.id)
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
        .sheet(isPresented: $showAppearancePicker) {
            let iso = CountryCardTheme.resolveISO(countryCode: card.countryCode, phone: card.phoneNumber, iccid: card.iccid)
            CardAppearanceSheet(cardID: card.id, cardTitle: card.nickname, resolvedISO: iso)
        }
        .sheet(isPresented: $showIconPicker) {
            AppStoreIconPickerSheet(
                initialQuery: card.carrier.isEmpty ? card.nickname : card.carrier,
                countryCode: card.countryCode,
                selectedURL: iconStore.iconURL(forKey: card.id.uuidString)
            ) { picked in
                if let picked {
                    iconStore.setIconURL(picked, forKey: card.id.uuidString)
                } else {
                    iconStore.clearIcon(forKey: card.id.uuidString)
                }
            }
        }
        .alert("确认保号", isPresented: $showKeepAliveAlert) {
            Button("取消", role: .cancel) {}
            Button("确认保号") {
                let days = max(1, card.renewalCycleDays)
                let now = Date()
                card.expiryDate = Calendar.current.date(byAdding: .day, value: days, to: now) ?? now
                KeepAliveHistoryStore.shared.record(for: card.id, at: now)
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

    private func applyCountryLookup(for raw: String, immediate: Bool) {
        countryResolveTask?.cancel()
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            matchedCountryHint = nil
            return
        }
        guard let iso = CountryLookup.iso(forCountryInput: trimmed) else {
            matchedCountryHint = nil
            return
        }
        if !immediate && CountryLookup.isPrefixOfLongerCountryName(trimmed) {
            let name = CountryLookup.name(forISO: iso)
            let code = CountryLookup.callingCode(forISO: iso).map { "+\($0)" } ?? ""
            matchedCountryHint = "\(CountryLookup.flag(forISO: iso)) \(name) · \(iso) \(code)"
            countryResolveTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled else { return }
                commitCountryMatch(iso: iso)
            }
            return
        }
        commitCountryMatch(iso: iso)
    }

    private func commitCountryMatch(iso: String) {
        if card.countryCode != iso {
            card.countryCode = iso
        }
        if let dial = CountryLookup.callingCode(forISO: iso) {
            let updated = CountryLookup.applyCallingCode(dial, toPhoneNumber: card.phoneNumber)
            if updated != card.phoneNumber {
                card.phoneNumber = updated
                syncMetadataFromCard()
            }
            matchedCountryHint = "\(CountryLookup.flag(forISO: iso)) \(CountryLookup.name(forISO: iso)) · \(iso) · +\(dial)"
        } else {
            matchedCountryHint = "\(CountryLookup.flag(forISO: iso)) \(CountryLookup.name(forISO: iso)) · \(iso)"
        }
    }

    private func syncMetadataFromCard() {
        let iccid = card.iccid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !iccid.isEmpty else { return }
        var existing = metadataStore.metadata(for: iccid) ?? ProfileMetadata()
        existing.nickname = card.nickname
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
                    ForEach(CountryLookup.supportedCurrencies, id: \.self) { code in
                        Text(code).tag(code)
                    }
                }
                DatePicker("日期", selection: $date, displayedComponents: .date)
            }
            .navigationTitle("新增账单")
            .onAppear {
                let iso = CountryCardTheme.resolveISO(
                    countryCode: card.countryCode,
                    phone: card.phoneNumber,
                    iccid: card.iccid
                )
                currency = CountryLookup.defaultCurrency(forISO: iso)
            }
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

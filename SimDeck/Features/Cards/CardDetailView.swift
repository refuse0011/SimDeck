import SwiftUI
import SwiftData

struct CardDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Bindable var card: SimCardRecord
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared

    @State private var showingAddBill = false
    @State private var showKeepAliveAlert = false
    @State private var lastKeepAliveTS: Double = 0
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
                    if let flag = meta?.flag.trimmingCharacters(in: .whitespacesAndNewlines), !flag.isEmpty {
                        Circle()
                            .fill(Color.accentColor.opacity(0.12))
                            .frame(width: 52, height: 52)
                            .overlay(Text(flag).font(.system(size: 28)))
                    } else {
                        SimDeckIconBadge(
                            systemImage: "simcard.fill",
                            colors: card.kind == .eSIM ? [.indigo, .blue] : (card.kind == .removableESIM ? [.blue, .cyan] : [.teal, .green]),
                            size: 52
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(card.nickname)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                        Text(meta?.carrier.isEmpty == false ? meta!.carrier : (card.carrier.isEmpty ? "未知运营商" : card.carrier))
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
                LabeledContent("运营商", value: meta?.carrier.isEmpty == false ? meta!.carrier : (card.carrier.isEmpty ? "—" : card.carrier))
                LabeledContent("类型", value: card.kind.displayName)
                LabeledContent("国家/地区", value: card.countryCode.isEmpty ? "—" : card.countryCode)
                LabeledContent("号码", value: meta?.phoneNumber.isEmpty == false ? meta!.phoneNumber : (card.phoneNumber.isEmpty ? "—" : card.phoneNumber))
                if let note = meta?.planNote.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    LabeledContent("套餐备注", value: note)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("ICCID").font(.caption).foregroundStyle(.secondary)
                    Text(card.iccid.isEmpty ? "—" : card.iccid)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }

            Section("保号提醒") {
                Stepper("保号周期：\(max(1, card.renewalCycleDays)) 天", value: Binding(
                    get: { max(1, card.renewalCycleDays) },
                    set: { card.renewalCycleDays = $0 }
                ), in: 1...730)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(cyclePresets, id: \.self) { preset in
                            Button("\(preset)天") {
                                card.renewalCycleDays = preset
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
                    Stepper("提前 \(card.reminderLeadDays) 天", value: $card.reminderLeadDays, in: 1...60)
                        .onChange(of: card.reminderLeadDays) { _, _ in
                            Task { await container.reminderScheduler.scheduleReminder(for: card) }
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

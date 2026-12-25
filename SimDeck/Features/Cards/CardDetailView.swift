import SwiftUI
import SwiftData

struct CardDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Bindable var card: SimCardRecord

    @State private var showingAddBill = false

    var body: some View {
        Form {
            Section("卡片信息") {
                LabeledContent("运营商", value: card.carrier.isEmpty ? "—" : card.carrier)
                LabeledContent("类型", value: card.kind.displayName)
                LabeledContent("国家/地区", value: card.countryCode.isEmpty ? "—" : card.countryCode)
                LabeledContent("号码", value: card.phoneNumber.isEmpty ? "—" : card.phoneNumber)
                VStack(alignment: .leading, spacing: 4) {
                    Text("ICCID").font(.caption).foregroundStyle(.secondary)
                    Text(card.iccid.isEmpty ? "—" : card.iccid)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }

            Section("保号提醒") {
                if let expiry = card.expiryDate {
                    LabeledContent("到期日期", value: expiry.formatted(date: .abbreviated, time: .omitted))
                    if let days = card.daysUntilExpiry {
                        LabeledContent("倒计时", value: days < 0 ? "已过期 \(-days) 天" : "\(days) 天")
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
                    Text("未设置到期日")
                        .foregroundStyle(.secondary)
                }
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

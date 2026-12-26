import SwiftUI
import SwiftData

struct CardsListView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Query(sort: \SimCardRecord.createdAt, order: .reverse) private var cards: [SimCardRecord]

    @State private var searchText = ""
    @State private var showingAddCard = false
    @State private var editingMetaCard: SimCardRecord?
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared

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
                                    SimCardRow(card: card, metadataStore: metadataStore)
                                }
                                .contextMenu {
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
            if let flag = meta?.flag.trimmingCharacters(in: .whitespacesAndNewlines), !flag.isEmpty {
                Circle()
                    .fill(Color.accentColor.opacity(0.10))
                    .frame(width: 40, height: 40)
                    .overlay(Text(flag).font(.title3))
            } else {
                SimDeckIconBadge(
                    systemImage: "simcard.fill",
                    colors: card.kind == .eSIM ? [.indigo, .blue] : (card.kind == .removableESIM ? [.blue, .cyan] : [.teal, .green]),
                    size: 40
                )
            }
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
                HStack {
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
    @State private var hasExpiry = true
    @State private var expiryDate = Calendar.current.date(byAdding: .day, value: 90, to: Date()) ?? Date()
    @State private var reminderLeadDays = 7
    @State private var enableReminder = true

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("卡片昵称（如：英国 Giffgaff）", text: $nickname)
                    TextField("运营商", text: $carrier)
                    TextField("ICCID", text: $iccid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("手机号码（可选）", text: $phoneNumber)
                        .keyboardType(.phonePad)
                    TextField("国家/地区代码（如：UK / HK）", text: $countryCode)
                        .textInputAutocapitalization(.characters)
                    Picker("卡片类型", selection: $kind) {
                        ForEach(SimCardKind.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                }

                Section("保号与提醒") {
                    Toggle("设置到期日", isOn: $hasExpiry)
                    if hasExpiry {
                        DatePicker("到期日期", selection: $expiryDate, displayedComponents: .date)
                        Toggle("开启本地通知提醒", isOn: $enableReminder)
                        if enableReminder {
                            Stepper("提前 \(reminderLeadDays) 天提醒", value: $reminderLeadDays, in: 1...60)
                        }
                    }
                }
            }
            .navigationTitle("添加卡片")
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
            autoRenewReminderEnabled: hasExpiry && enableReminder,
            reminderLeadDays: reminderLeadDays
        )
        modelContext.insert(card)
        Task {
            await container.reminderScheduler.scheduleReminder(for: card)
        }
        dismiss()
    }
}

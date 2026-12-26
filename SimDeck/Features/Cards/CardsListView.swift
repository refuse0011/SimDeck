import SwiftUI
import SwiftData

struct CardsListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var container: AppContainer
    @Query(sort: \SimCardRecord.createdAt, order: .reverse) private var cards: [SimCardRecord]

    @State private var searchText = ""
    @State private var showingAddCard = false
    @State private var showingBackupSheet = false
    @State private var editingMetaCard: SimCardRecord?
    @State private var editingAppearanceCard: SimCardRecord?
    @State private var confirmingKeepAliveCard: SimCardRecord?
    @State private var deletingCard: SimCardRecord?
    @State private var keepAliveRefreshToken = 0
    @State private var activeFilter: CardFilter = .all
    @State private var sortOption: CardSortOption = .expirySoonest
    @State private var copiedToast: String?
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var iconStore = CarrierIconStore.shared
    @ObservedObject private var visualStore = CardVisualStore.shared
    @ObservedObject private var keepAliveStore = KeepAliveHistoryStore.shared
    private let successHaptic = UINotificationFeedbackGenerator()

    private enum CardFilter: String, CaseIterable {
        case all, expiringSoon, expired
    }

    private enum CardSortOption: String, CaseIterable, Identifiable {
        case expirySoonest = "到期最近"
        case newest = "最近添加"
        case country = "按国家/地区"
        case name = "按昵称"

        var id: String { rawValue }
    }

    private var gridColumns: [GridItem] {
        if sizeClass == .regular {
            return [GridItem(.adaptive(minimum: 340, maximum: 520), spacing: 16)]
        }
        return [GridItem(.flexible(), spacing: 14)]
    }

    private var filteredCards: [SimCardRecord] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = cards.filter { card in
            switch activeFilter {
            case .all:
                return true
            case .expiringSoon:
                guard let d = card.daysUntilExpiry else { return false }
                return d >= 0 && d <= 30
            case .expired:
                guard let d = card.daysUntilExpiry else { return false }
                return d < 0
            }
        }
        if !q.isEmpty {
            result = result.filter { card in
                let meta = metadataStore.metadata(for: card.iccid)
                return card.nickname.localizedCaseInsensitiveContains(q) ||
                    card.carrier.localizedCaseInsensitiveContains(q) ||
                    card.iccid.localizedCaseInsensitiveContains(q) ||
                    card.phoneNumber.localizedCaseInsensitiveContains(q) ||
                    card.countryCode.localizedCaseInsensitiveContains(q) ||
                    (meta?.nickname.localizedCaseInsensitiveContains(q) ?? false) ||
                    (meta?.carrier.localizedCaseInsensitiveContains(q) ?? false) ||
                    (meta?.phoneNumber.localizedCaseInsensitiveContains(q) ?? false)
            }
        }
        switch sortOption {
        case .expirySoonest:
            result.sort { ($0.daysUntilExpiry ?? Int.max) < ($1.daysUntilExpiry ?? Int.max) }
        case .newest:
            result.sort { $0.createdAt > $1.createdAt }
        case .country:
            result.sort {
                let isoA = CountryCardTheme.resolveISO(countryCode: $0.countryCode, phone: $0.phoneNumber, iccid: $0.iccid) ?? "ZZ"
                let isoB = CountryCardTheme.resolveISO(countryCode: $1.countryCode, phone: $1.phoneNumber, iccid: $1.iccid) ?? "ZZ"
                return isoA == isoB ? $0.nickname < $1.nickname : isoA < isoB
            }
        case .name:
            result.sort { $0.nickname.localizedCompare($1.nickname) == .orderedAscending }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Group {
                if cards.isEmpty {
                    ContentUnavailableView {
                        Label("暂无卡片", systemImage: "simcard")
                    } description: {
                        Text("添加你的 SIM / eSIM 卡片，享受国旗地标卡面、保号倒计时和本地提醒。")
                    } actions: {
                        Button("添加第一张卡片") {
                            showingAddCard = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ScrollView {
                        SimDeckAdaptiveContainer(maxWidth: 1120) {
                            VStack(alignment: .leading, spacing: 16) {
                                summaryStrip

                                HStack {
                                    Text(activeFilter == .all ? "全部卡片 (\(filteredCards.count))" : "筛选结果 (\(filteredCards.count))")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    if activeFilter != .all {
                                        Button("清除筛选") {
                                            withAnimation(.easeInOut(duration: 0.2)) {
                                                activeFilter = .all
                                            }
                                        }
                                        .font(.caption2.weight(.semibold))
                                    }
                                    Spacer()
                                    Menu {
                                        ForEach(CardSortOption.allCases) { opt in
                                            Button {
                                                withAnimation(.easeInOut(duration: 0.2)) {
                                                    sortOption = opt
                                                }
                                            } label: {
                                                Label(opt.rawValue, systemImage: sortOption == opt ? "checkmark" : "arrow.up.arrow.down")
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "arrow.up.arrow.down")
                                                .font(.caption2)
                                            Text(sortOption.rawValue)
                                                .font(.caption.weight(.medium))
                                        }
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color(.secondarySystemGroupedBackground))
                                        .clipShape(Capsule())
                                    }
                                }
                                .padding(.horizontal, 2)

                                if filteredCards.isEmpty {
                                    ContentUnavailableView(
                                        "没有匹配的卡片",
                                        systemImage: "line.3.horizontal.decrease.circle",
                                        description: Text("尝试调整搜索关键词或切换筛选条件。")
                                    )
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 24)
                                } else {
                                    LazyVGrid(columns: gridColumns, spacing: 16) {
                                        ForEach(filteredCards) { card in
                                            NavigationLink(destination: CardDetailView(card: card)) {
                                                PhysicalSimCardView(
                                                    card: card,
                                                    metadataStore: metadataStore,
                                                    iconStore: iconStore,
                                                    visualStore: visualStore,
                                                    refreshToken: keepAliveRefreshToken,
                                                    onKeepAlive: {
                                                        confirmingKeepAliveCard = card
                                                    }
                                                )
                                            }
                                            .buttonStyle(SimDeckPressButtonStyle(scale: 0.985))
                                            .contextMenu {
                                                let metaPhone = metadataStore.metadata(for: card.iccid)?.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                                let copyPhone = metaPhone.isEmpty ? card.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines) : metaPhone
                                                if !copyPhone.isEmpty {
                                                    Button {
                                                        UIPasteboard.general.string = copyPhone
                                                        successHaptic.notificationOccurred(.success)
                                                        copiedToast = "已复制 \(copyPhone)"
                                                        Task { @MainActor in
                                                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                                                            if copiedToast == "已复制 \(copyPhone)" {
                                                                copiedToast = nil
                                                            }
                                                        }
                                                    } label: {
                                                        Label("复制手机号", systemImage: "doc.on.doc")
                                                    }
                                                }
                                                Button {
                                                    confirmingKeepAliveCard = card
                                                } label: {
                                                    Label("确认保号（+\(max(1, card.renewalCycleDays))天）", systemImage: "checkmark.shield")
                                                }
                                                Button {
                                                    editingAppearanceCard = card
                                                } label: {
                                                    Label("更换卡面背景", systemImage: "photo.on.rectangle.angled")
                                                }
                                                if !card.iccid.isEmpty {
                                                    Button {
                                                        editingMetaCard = card
                                                    } label: {
                                                        Label("编辑备注与元数据", systemImage: "note.text")
                                                    }
                                                }
                                                Divider()
                                                Button(role: .destructive) {
                                                    deletingCard = card
                                                } label: {
                                                    Label("删除卡片", systemImage: "trash")
                                                }
                                            }
                                        }
                                    }
                                }

                                recentActivityCard
                            }
                        }
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            .overlay(alignment: .top) {
                if let toast = copiedToast {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.82))
                        .clipShape(Capsule())
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: copiedToast)
                }
            }
            .navigationTitle("我的卡片")
            .searchable(text: $searchText, prompt: "搜索名称、运营商、国家、ICCID 或号码")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            showingBackupSheet = true
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        Button {
                            showingAddCard = true
                        } label: {
                            Image(systemName: "plus")
                        }
                    }
                }
            }
            .sheet(isPresented: $showingBackupSheet) {
                SimDeckBackupSheet(cards: cards)
            }
            .sheet(isPresented: $showingAddCard) {
                AddSimCardSheet()
            }
            .sheet(item: $editingAppearanceCard) { card in
                let iso = CountryCardTheme.resolveISO(countryCode: card.countryCode, phone: card.phoneNumber, iccid: card.iccid)
                CardAppearanceSheet(cardID: card.id, cardTitle: card.nickname, resolvedISO: iso)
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
            .alert(
                "删除卡片",
                isPresented: Binding(
                    get: { deletingCard != nil },
                    set: { if !$0 { deletingCard = nil } }
                ),
                presenting: deletingCard
            ) { card in
                Button("取消", role: .cancel) { deletingCard = nil }
                Button("删除", role: .destructive) {
                    let deletedID = card.id
                    container.reminderScheduler.cancelReminder(for: deletedID)
                    CardVisualStore.shared.removeAllData(for: deletedID)
                    CarrierIconStore.shared.clearIcon(forKey: deletedID.uuidString)
                    KeepAliveHistoryStore.shared.clear(for: deletedID)
                    modelContext.delete(card)
                    deletingCard = nil
                }
            } message: { card in
                Text("确定删除「\(card.nickname)」及其账单和提醒记录吗？")
            }
        }
    }

    private var summaryStrip: some View {
        let expiringSoon = cards.filter { ($0.daysUntilExpiry ?? 999) >= 0 && ($0.daysUntilExpiry ?? 999) <= 30 }.count
        let expired = cards.filter { ($0.daysUntilExpiry ?? 999) < 0 }.count
        return HStack(spacing: 10) {
            summaryMetric(title: "总卡数", value: "\(cards.count)", color: Color.accentColor, filter: .all)
            summaryMetric(title: "30天内到期", value: "\(expiringSoon)", color: expiringSoon > 0 ? .orange : .secondary, filter: .expiringSoon)
            summaryMetric(title: "已过期", value: "\(expired)", color: expired > 0 ? .red : .secondary, filter: .expired)
        }
        .padding(.vertical, 4)
    }

    private func summaryMetric(title: String, value: String, color: Color, filter: CardFilter) -> some View {
        let isActive = activeFilter == filter
        return Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                activeFilter = (activeFilter == filter && filter != .all) ? .all : filter
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(value)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(isActive ? color : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .simDeckCard(
                cornerRadius: 14,
                borderColor: isActive && filter != .all ? color.opacity(0.6) : (isActive && filter == .all ? Color.accentColor.opacity(0.35) : nil),
                borderWidth: isActive ? 1.4 : 0.75
            )
        }
        .buttonStyle(SimDeckPressButtonStyle(scale: 0.96))
    }

    private var recentActivityCard: some View {
        let _ = keepAliveRefreshToken
        let events = buildRecentActivities()
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("最近保号与账单动态", systemImage: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !events.isEmpty {
                    Text("最近 \(events.count) 条")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if events.isEmpty {
                Text("点击任意卡片的「保号」按钮或在详情页记一笔账单后，动态会汇总显示在这里。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(events) { ev in
                    HStack(spacing: 10) {
                        Image(systemName: ev.icon)
                            .font(.caption)
                            .foregroundStyle(ev.color)
                            .frame(width: 26, height: 26)
                            .background(ev.color.opacity(0.12))
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ev.title)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(ev.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(ev.date.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if ev.id != events.last?.id {
                        Divider()
                    }
                }
            }
        }
        .padding(14)
        .simDeckCard()
    }

    private struct CardActivityItem: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let date: Date
        let icon: String
        let color: Color
    }

    private func buildRecentActivities() -> [CardActivityItem] {
        let _ = keepAliveStore.revision
        var list: [CardActivityItem] = []
        for card in cards {
            let dates = keepAliveStore.dates(for: card.id).prefix(4)
            for (idx, d) in dates.enumerated() {
                let expText = idx == 0 ? (card.expiryDate.map { "至 \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "") : ""
                list.append(CardActivityItem(
                    id: "ka-\(card.id.uuidString)-\(Int(d.timeIntervalSince1970))-\(idx)",
                    title: "\(card.nickname) · 已确认保号",
                    subtitle: "周期 \(max(1, card.renewalCycleDays)) 天 \(expText)",
                    date: d,
                    icon: "checkmark.shield.fill",
                    color: .green
                ))
            }
            for bill in card.bills {
                list.append(CardActivityItem(
                    id: "bill-\(bill.id.uuidString)",
                    title: "\(card.nickname) · \(bill.title)",
                    subtitle: "\(bill.currency) \(String(format: "%.2f", bill.amount))",
                    date: bill.date,
                    icon: "creditcard.fill",
                    color: .blue
                ))
            }
        }
        return Array(list.sorted { $0.date > $1.date }.prefix(8))
    }

    private func performKeepAlive(for card: SimCardRecord) {
        let days = max(1, card.renewalCycleDays)
        let now = Date()
        let newExpiry = Calendar.current.date(byAdding: .day, value: days, to: now) ?? now
        card.expiryDate = newExpiry
        KeepAliveHistoryStore.shared.record(for: card.id, at: now)
        keepAliveRefreshToken &+= 1
        successHaptic.notificationOccurred(.success)
        confirmingKeepAliveCard = nil
        Task {
            await container.reminderScheduler.scheduleReminder(for: card)
        }
    }
}

struct PhysicalSimCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    let card: SimCardRecord
    @ObservedObject var metadataStore: ProfileMetadataStore
    @ObservedObject var iconStore: CarrierIconStore
    @ObservedObject var visualStore: CardVisualStore
    let refreshToken: Int
    var heightOverride: CGFloat? = nil
    var showKeepAliveButton: Bool = true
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

    private var resolvedISO: String? {
        CountryCardTheme.resolveISO(countryCode: card.countryCode, phone: displayPhone, iccid: card.iccid)
    }

    private var autoFlag: String {
        if let f = meta?.flag.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty { return f }
        if let iso = resolvedISO { return CountryLookup.flag(forISO: iso) }
        return ""
    }

    private var activeThemeKey: String {
        let _ = visualStore.revision
        if let override = visualStore.themeOverride(for: card.id), !override.isEmpty {
            return override
        }
        return resolvedISO ?? "OBSIDIAN"
    }

    private var customImage: UIImage? {
        let _ = visualStore.revision
        return visualStore.customBackgroundImage(for: card.id)
    }

    private var isLightTop: Bool {
        customImage == nil && CountryCardTheme.usesLightBackground(themeKey: activeThemeKey)
    }

    private var isPhoneMasked: Bool {
        let _ = visualStore.revision
        return visualStore.isPhoneMasked(for: card.id)
    }

    private var expiryProgress: Double {
        let _ = refreshToken
        guard let days = card.daysUntilExpiry else { return 0 }
        let cycle = Double(max(1, card.renewalCycleDays))
        return max(0, min(1, Double(days) / cycle))
    }

    private var statusColor: Color {
        guard let days = card.daysUntilExpiry else { return .white.opacity(0.6) }
        if days <= 7 { return Color(red: 1.0, green: 0.36, blue: 0.36) }
        if days <= 30 { return Color(red: 1.0, green: 0.72, blue: 0.24) }
        return Color(red: 0.34, green: 0.90, blue: 0.48)
    }

    private var latestBillText: String? {
        guard let latest = card.bills.sorted(by: { $0.date > $1.date }).first else { return nil }
        return String(format: "%.2f %@", latest.amount, latest.currency)
    }

    private var cardHeight: CGFloat {
        if let heightOverride { return heightOverride }
        return sizeClass == .regular ? 228 : 212
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // 1. Full-bleed background artwork or custom user photo
            Group {
                if let img = customImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    CountryCardArtwork(themeKey: activeThemeKey, seed: displayTitle + displayCarrier)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            // Subtle top readability vignette for custom photos
            if customImage != nil {
                LinearGradient(
                    colors: [Color.black.opacity(0.32), .clear, Color.black.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            // 2. Foreground physical card layout
            VStack(spacing: 0) {
                // Top row: Card kind + uppercase country label
                HStack(alignment: .center, spacing: 8) {
                    Text(card.kind.displayName)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isLightTop ? Color.black.opacity(0.76) : Color.white.opacity(0.92))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(isLightTop ? Color.black.opacity(0.08) : Color.black.opacity(0.28))
                        .clipShape(Capsule())

                    if !card.iccid.isEmpty {
                        Text("…\(card.iccid.suffix(4))")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(isLightTop ? Color.black.opacity(0.45) : Color.white.opacity(0.58))
                    }

                    Spacer()

                    Text(CountryCardTheme.englishName(forISO: resolvedISO))
                        .font(.system(size: 10, weight: .bold))
                        .tracking(1.2)
                        .foregroundStyle(isLightTop ? Color.black.opacity(0.78) : Color.white.opacity(0.94))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(isLightTop ? Color.white.opacity(0.72) : Color.black.opacity(0.28))
                        .clipShape(Capsule())
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)

                Spacer(minLength: 6)

                // Middle row: Metallic gold EMV/SIM chip + live local time badge
                HStack(alignment: .center) {
                    SimGoldChipView(width: 46, height: 33)

                    Spacer()

                    if let _ = CountryCardTheme.timeZone(forISO: resolvedISO) {
                        TimelineView(.everyMinute) { ctx in
                            if let timeStr = CountryCardTheme.localTimeString(forISO: resolvedISO, at: ctx.date) {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(timeStr)
                                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                }
                                .foregroundStyle(isLightTop ? Color.black.opacity(0.72) : Color.white.opacity(0.92))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(isLightTop ? Color.white.opacity(0.62) : Color.black.opacity(0.32))
                                .clipShape(Capsule())
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)

                Spacer(minLength: 8)

                // Bottom frosted glass dock (carrier icon, keep-alive, masked phone, cost pill, progress edge)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .center, spacing: 10) {
                        CarrierIconView(
                            iconURL: iconStore.iconURL(forKey: card.id.uuidString),
                            size: 36,
                            fallbackFlag: autoFlag.isEmpty ? nil : autoFlag,
                            fallbackColors: card.kind == .eSIM ? [.indigo, .blue] : (card.kind == .removableESIM ? [.blue, .cyan] : [.teal, .green])
                        )
                        .shadow(color: Color.black.opacity(0.25), radius: 3, y: 1)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(displayTitle)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                if !autoFlag.isEmpty {
                                    Text(autoFlag)
                                        .font(.caption2)
                                }
                            }

                            HStack(spacing: 5) {
                                Text(displayCarrier)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.white.opacity(0.76))
                                    .lineLimit(1)
                                if let expiry = card.expiryDate, let days = card.daysUntilExpiry {
                                    Text("·")
                                        .font(.caption2)
                                        .foregroundStyle(Color.white.opacity(0.45))
                                    Text(days < 0 ? "已过期 \(-days) 天" : "剩 \(days) 天")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(statusColor)
                                        .lineLimit(1)
                                    Text("(\(expiry.formatted(date: .numeric, time: .omitted)))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(Color.white.opacity(0.55))
                                        .lineLimit(1)
                                } else {
                                    Text("· 未设到期日")
                                        .font(.caption2)
                                        .foregroundStyle(Color.white.opacity(0.55))
                                        .lineLimit(1)
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        if showKeepAliveButton {
                            Button {
                                onKeepAlive()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "checkmark.shield.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("保号")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.accentColor.opacity(0.92))
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.6)
                                )
                            }
                            .buttonStyle(SimDeckPressButtonStyle())
                        }
                    }

                    // Row 2: Phone + privacy toggle + bill/cycle pill
                    HStack(spacing: 7) {
                        if !displayPhone.isEmpty {
                            Image(systemName: "phone.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(Color.white.opacity(0.65))
                            Text(isPhoneMasked ? CountryCardTheme.maskPhoneNumber(displayPhone) : displayPhone)
                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color.white.opacity(0.94))
                                .lineLimit(1)
                            Button {
                                visualStore.togglePhoneMask(for: card.id)
                            } label: {
                                Image(systemName: isPhoneMasked ? "eye.slash" : "eye")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.75))
                                    .padding(4)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text("未填写号码")
                                .font(.caption2)
                                .foregroundStyle(Color.white.opacity(0.58))
                        }

                        Spacer(minLength: 6)

                        if let billText = latestBillText {
                            Text(billText)
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.cyan.opacity(0.32))
                                .overlay(Capsule().stroke(Color.cyan.opacity(0.55), lineWidth: 0.6))
                                .clipShape(Capsule())
                        } else {
                            Text("\(max(1, card.renewalCycleDays))天周期")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color.white.opacity(0.86))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.14))
                                .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 10)
                .background(
                    ZStack {
                        LinearGradient(
                            colors: [Color.black.opacity(0.36), Color.black.opacity(0.68)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .opacity(0.45)
                            .environment(\.colorScheme, .dark)
                    }
                )
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(Color.white.opacity(0.14))
                        .frame(height: 0.5)
                }

                // Bottom edge glowing keep-alive progress bar
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.16))
                        if let days = card.daysUntilExpiry {
                            Rectangle()
                                .fill(
                                    LinearGradient(
                                        colors: [statusColor.opacity(0.85), statusColor],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(days > 0 ? 10 : 0, geo.size.width * expiryProgress))
                                .animation(.easeInOut(duration: 0.35), value: expiryProgress)
                        }
                    }
                }
                .frame(height: 4)
            }
        }
        .frame(height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    (card.daysUntilExpiry ?? 999) <= 7
                        ? statusColor.opacity(0.75)
                        : (isLightTop ? Color.black.opacity(0.10) : Color.white.opacity(0.20)),
                    lineWidth: (card.daysUntilExpiry ?? 999) <= 7 ? 1.4 : 0.8
                )
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.16),
            radius: 14,
            x: 0,
            y: 6
        )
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
    @State private var countryResolveTask: Task<Void, Never>?
    @State private var matchedCountryHint: String?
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
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("国家/地区") {
                            TextField("如 菲律宾 / 英国 / PH", text: $countryCode)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.characters)
                                .onSubmit {
                                    applyCountryLookup(for: countryCode, immediate: true)
                                }
                                .onChange(of: countryCode) { oldVal, newVal in
                                    guard oldVal != newVal else { return }
                                    applyCountryLookup(for: newVal, immediate: false)
                                }
                        }
                        if let hint = matchedCountryHint {
                            Text(hint)
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    LabeledContent("手机号码") {
                        TextField("+63  9xxxxxxxxx", text: $phoneNumber)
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
        if countryCode != iso {
            countryCode = iso
        }
        if let dial = CountryLookup.callingCode(forISO: iso) {
            let updated = CountryLookup.applyCallingCode(dial, toPhoneNumber: phoneNumber)
            if updated != phoneNumber {
                phoneNumber = updated
            }
            matchedCountryHint = "\(CountryLookup.flag(forISO: iso)) \(CountryLookup.name(forISO: iso)) · \(iso) · +\(dial)"
        } else {
            matchedCountryHint = "\(CountryLookup.flag(forISO: iso)) \(CountryLookup.name(forISO: iso)) · \(iso)"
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

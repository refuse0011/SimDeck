import Foundation
import SwiftUI

struct ProfileMetadata: Codable, Equatable {
    var nickname: String = ""
    var carrier: String = ""
    var flag: String = ""
    var planNote: String = ""
    var phoneNumber: String = ""

    var isEmpty: Bool {
        nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        carrier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        flag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        planNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
final class ProfileMetadataStore: ObservableObject {
    static let shared = ProfileMetadataStore()

    @Published private(set) var items: [String: ProfileMetadata] = [:]
    private let storageKey = "simdeck.profile_metadata.v1"

    private init() {
        load()
    }

    func metadata(for iccid: String) -> ProfileMetadata? {
        let key = normalizeICCID(iccid)
        guard !key.isEmpty else { return nil }
        return items[key]
    }

    func setMetadata(_ meta: ProfileMetadata, for iccid: String) {
        let key = normalizeICCID(iccid)
        guard !key.isEmpty else { return }
        if meta.isEmpty {
            items.removeValue(forKey: key)
        } else {
            items[key] = meta
        }
        save()
    }

    func clearMetadata(for iccid: String) {
        let key = normalizeICCID(iccid)
        guard !key.isEmpty else { return }
        items.removeValue(forKey: key)
        save()
    }

    func exportAll() -> [String: ProfileMetadata] {
        items
    }

    func mergeAll(_ incoming: [String: ProfileMetadata]) {
        for (k, v) in incoming {
            let key = normalizeICCID(k)
            if !key.isEmpty && !v.isEmpty {
                items[key] = v
            }
        }
        save()
    }

    func displayTitle(for profile: EUICCProfile) -> String {
        if let meta = metadata(for: profile.iccid) {
            let nick = meta.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            if !nick.isEmpty { return nick }
        }
        return profile.displayTitle
    }

    func displayFlag(for profile: EUICCProfile) -> String {
        if let meta = metadata(for: profile.iccid) {
            let flag = meta.flag.trimmingCharacters(in: .whitespacesAndNewlines)
            if !flag.isEmpty { return flag }
        }
        return profile.flagEmoji
    }

    func displaySubtitle(for profile: EUICCProfile) -> String {
        if let meta = metadata(for: profile.iccid) {
            let parts = [
                meta.carrier.trimmingCharacters(in: .whitespacesAndNewlines),
                meta.planNote.trimmingCharacters(in: .whitespacesAndNewlines)
            ].filter { !$0.isEmpty }
            if !parts.isEmpty {
                return parts.joined(separator: " · ")
            }
        }
        return profile.displaySubtitle
    }

    func metadata(matchingPhoneNumber rawNumber: String) -> ProfileMetadata? {
        let digits = rawNumber.filter(\.isNumber)
        guard digits.count >= 6 else { return nil }
        let tail = String(digits.suffix(8))
        return items.values.first { meta in
            let saved = meta.phoneNumber.filter(\.isNumber)
            return saved.count >= 6 && (saved.hasSuffix(tail) || digits.hasSuffix(String(saved.suffix(8))))
        }
    }

    func lineBadge(forPhoneNumber rawNumber: String, plmn: String = "", fallbackDisplay: String = "") -> String {
        let meta = metadata(matchingPhoneNumber: rawNumber)
        let flag = (meta?.flag.isEmpty == false) ? meta!.flag : SMSMessage.flagFor(plmn: plmn, number: rawNumber)
        let label: String = {
            if let m = meta {
                let nick = m.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                let carrier = m.carrier.trimmingCharacters(in: .whitespacesAndNewlines)
                if !carrier.isEmpty { return carrier }
                if !nick.isEmpty { return nick }
            }
            return ""
        }()
        let numText = fallbackDisplay.isEmpty ? rawNumber : fallbackDisplay
        if !label.isEmpty && !numText.isEmpty {
            return "\(flag) \(label) · \(numText)"
        } else if !label.isEmpty {
            return "\(flag) \(label)"
        } else if !numText.isEmpty {
            return "\(flag) \(numText)"
        }
        return ""
    }

    private func normalizeICCID(_ iccid: String) -> String {
        iccid.filter(\.isNumber)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: ProfileMetadata].self, from: data) else {
            return
        }
        items = decoded
    }
}

struct ProfileMetadataEditorSheet: View {
    let iccid: String
    let fallbackTitle: String
    let fallbackCarrier: String
    let fallbackFlag: String
    @ObservedObject var store: ProfileMetadataStore

    @Environment(\.dismiss) private var dismiss
    @State private var nickname = ""
    @State private var carrier = ""
    @State private var flag = ""
    @State private var phoneNumber = ""
    @State private var planNote = ""

    private let quickFlags = ["🇬🇧", "🇩🇪", "🇵🇭", "🇭🇰", "🇯🇵", "🇺🇸", "🇸🇬", "🇫🇷", "🇪🇸", "🇨🇳"]

    var body: some View {
        NavigationStack {
            Form {
                Section("标识") {
                    TextField("自定义昵称（如：Lebara 主号）", text: $nickname)
                    TextField("运营商（如：Lebara UK / VOXI）", text: $carrier)
                    TextField("绑定手机号（可选，用于短信/电话标记）", text: $phoneNumber)
                        .keyboardType(.phonePad)
                        .onChange(of: phoneNumber) { _, newVal in
                            let formatted = CountryLookup.formatPhoneWithTwoSpaces(newVal)
                            if formatted != newVal {
                                phoneNumber = formatted
                            }
                        }
                }

                Section("国旗 Emoji") {
                    TextField("留空自动识别", text: $flag)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(quickFlags, id: \.self) { emoji in
                                Button {
                                    flag = emoji
                                } label: {
                                    Text(emoji)
                                        .font(.title2)
                                        .padding(6)
                                        .background(flag == emoji ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill))
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("套餐与保号备注") {
                    TextField("例如：月租 £5 / 180天保号 / 仅收验证码", text: $planNote, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section {
                    LabeledContent("ICCID", value: iccid)
                        .font(.caption.monospaced())
                    if store.metadata(for: iccid) != nil {
                        Button("清除本地备注", role: .destructive) {
                            store.clearMetadata(for: iccid)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("编辑备注与元数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let meta = ProfileMetadata(
                            nickname: nickname.trimmingCharacters(in: .whitespacesAndNewlines),
                            carrier: carrier.trimmingCharacters(in: .whitespacesAndNewlines),
                            flag: flag.trimmingCharacters(in: .whitespacesAndNewlines),
                            planNote: planNote.trimmingCharacters(in: .whitespacesAndNewlines),
                            phoneNumber: phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                        store.setMetadata(meta, for: iccid)
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let existing = store.metadata(for: iccid) {
                    nickname = existing.nickname
                    carrier = existing.carrier
                    flag = existing.flag
                    phoneNumber = existing.phoneNumber
                    planNote = existing.planNote
                } else {
                    nickname = fallbackTitle
                    carrier = fallbackCarrier
                    flag = fallbackFlag
                }
            }
        }
    }
}

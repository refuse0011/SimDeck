import Foundation
import CryptoTokenKit

struct SmartCardSlotItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
}

@MainActor
final class USBSmartCardReaderManager: ObservableObject {
    @Published private(set) var isSupportedBySigning = false
    @Published private(set) var slots: [SmartCardSlotItem] = []
    @Published private(set) var connectedSlotName: String?
    @Published private(set) var atrHex: String?
    @Published private(set) var iccid: String?
    @Published private(set) var statusMessage: String = "点击刷新检测 USB 读卡器"

    private var slotManager: TKSmartCardSlotManager?
    private var slotObservation: NSKeyValueObservation?
    private var activeCard: TKSmartCard?

    func startMonitoring() {
        guard let manager = TKSmartCardSlotManager.default else {
            isSupportedBySigning = false
            slots = []
            statusMessage = "未检测到 smartcard 权限（签名证书需包含 com.apple.security.smartcard）"
            return
        }

        isSupportedBySigning = true
        slotManager = manager
        updateSlots(from: manager.slotNames)

        if slotObservation == nil {
            slotObservation = manager.observe(\.slotNames, options: [.new]) { [weak self] mgr, _ in
                let names = mgr.slotNames
                Task { @MainActor in
                    self?.updateSlots(from: names)
                }
            }
        }
    }

    func refresh() {
        startMonitoring()
        if let manager = slotManager {
            updateSlots(from: manager.slotNames)
        }
    }

    private func updateSlots(from names: [String]) {
        slots = names.sorted().map { SmartCardSlotItem(name: $0) }
        if slots.isEmpty {
            statusMessage = "未检测到 USB 读卡器，请确认已通过拓展坞/转接头连接。"
        } else {
            statusMessage = "检测到 \(slots.count) 个 USB 读卡器卡槽"
        }
    }

    func readCard(slotName: String) {
        guard let manager = slotManager ?? TKSmartCardSlotManager.default else {
            isSupportedBySigning = false
            statusMessage = "未检测到 smartcard 权限（签名证书需包含 com.apple.security.smartcard）"
            return
        }

        statusMessage = "正在连接卡槽 \(slotName)…"
        atrHex = nil
        iccid = nil
        connectedSlotName = nil

        manager.getSlot(withName: slotName) { [weak self] slot in
            guard let slot else {
                Task { @MainActor in
                    self?.statusMessage = "无法打开卡槽：\(slotName)"
                }
                return
            }

            let atrString = slot.atr.map { Self.hexString($0.bytes) }
            guard let card = slot.makeSmartCard() else {
                Task { @MainActor in
                    self?.atrHex = atrString
                    self?.statusMessage = "卡槽已识别，但未检测到 SIM / eSIM 芯片（请检查插卡方向）"
                }
                return
            }

            card.beginSession { success, error in
                guard success else {
                    Task { @MainActor in
                        self?.atrHex = atrString
                        self?.statusMessage = "建立智能卡会话失败：\(error?.localizedDescription ?? "未知错误")"
                    }
                    return
                }

                // Read EF_ICCID (3F00 -> 2FE2) via standard ISO 7816-4 APDUs
                self?.readICCID(from: card) { resultICCID in
                    card.endSession()
                    Task { @MainActor in
                        self?.activeCard = nil
                        self?.connectedSlotName = slotName
                        self?.atrHex = atrString
                        if let resultICCID {
                            self?.iccid = resultICCID
                            self?.statusMessage = "已读取卡片信息（ICCID）"
                        } else {
                            self?.statusMessage = "已连接卡片，但未能读取 EF_ICCID（可能为非标准卡状态）"
                        }
                    }
                }
            }
            Task { @MainActor in
                self?.activeCard = card
            }
        }
    }

    private func readICCID(from card: TKSmartCard, completion: @escaping (String?) -> Void) {
        // SELECT MF (3F00)
        card.send(ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x3F, 0x00]), le: nil) { _, _, err1 in
            if err1 != nil {
                completion(nil)
                return
            }
            // SELECT EF_ICCID (2FE2)
            card.send(ins: 0xA4, p1: 0x00, p2: 0x0C, data: Data([0x2F, 0xE2]), le: nil) { _, _, err2 in
                if err2 != nil {
                    completion(nil)
                    return
                }
                // READ BINARY (10 bytes)
                card.send(ins: 0xB0, p1: 0x00, p2: 0x00, data: nil, le: 10) { data, sw, err3 in
                    guard err3 == nil, sw == 0x9000, let data, data.count >= 9 else {
                        completion(nil)
                        return
                    }
                    completion(Self.decodeICCID(data))
                }
            }
        }
    }

    private static func decodeICCID(_ data: Data) -> String {
        var digits = ""
        for byte in data {
            let low = byte & 0x0F
            let high = (byte >> 4) & 0x0F
            if low <= 9 { digits.append(String(low)) }
            if high <= 9 { digits.append(String(high)) }
        }
        return digits
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

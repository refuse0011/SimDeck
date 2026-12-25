import Foundation
import CoreBluetooth

struct DiscoveredBLEReader: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let peripheral: CBPeripheral
}

@MainActor
final class BLEReaderManager: NSObject, ObservableObject {
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var isScanning = false
    @Published private(set) var discoveredReaders: [DiscoveredBLEReader] = []
    @Published private(set) var connectedReader: DiscoveredBLEReader?
    @Published private(set) var statusMessage: String = "未连接"

    private var centralManager: CBCentralManager?

    func ensureInitialized() {
        guard centralManager == nil else { return }
        centralManager = CBCentralManager(delegate: self, queue: .main)
    }

    func startScanning() {
        ensureInitialized()
        guard let central = centralManager, central.state == .poweredOn else {
            statusMessage = "请先开启系统蓝牙"
            return
        }
        discoveredReaders.removeAll()
        isScanning = true
        statusMessage = "正在扫描附近的 BLE 读卡器…"
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScanning() {
        centralManager?.stopScan()
        isScanning = false
        if connectedReader == nil {
            statusMessage = "已停止扫描"
        }
    }

    func connect(to reader: DiscoveredBLEReader) {
        stopScanning()
        statusMessage = "正在连接 \(reader.name)…"
        centralManager?.connect(reader.peripheral, options: nil)
    }

    func disconnect() {
        if let peripheral = connectedReader?.peripheral {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        connectedReader = nil
        statusMessage = "已断开连接"
    }

    var stateDescription: String {
        switch bluetoothState {
        case .poweredOn: return "已开启"
        case .poweredOff: return "已关闭"
        case .unauthorized: return "未授权"
        case .unsupported: return "设备不支持"
        case .resetting: return "重置中"
        default: return "未知"
        }
    }
}

extension BLEReaderManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothState = central.state
            if central.state == .poweredOn {
                self.statusMessage = "蓝牙就绪"
            } else if central.state == .unauthorized {
                self.statusMessage = "请在系统设置中允许蓝牙权限"
            } else if central.state == .poweredOff {
                self.statusMessage = "蓝牙已关闭"
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? "未知设备"
        let rssiValue = RSSI.intValue
        Task { @MainActor in
            let item = DiscoveredBLEReader(id: peripheral.identifier, name: name, rssi: rssiValue, peripheral: peripheral)
            if let index = self.discoveredReaders.firstIndex(where: { $0.id == item.id }) {
                self.discoveredReaders[index] = item
            } else {
                self.discoveredReaders.append(item)
                self.discoveredReaders.sort { $0.rssi > $1.rssi }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            let name = peripheral.name ?? "BLE 读卡器"
            self.connectedReader = DiscoveredBLEReader(id: peripheral.identifier, name: name, rssi: 0, peripheral: peripheral)
            self.statusMessage = "已连接：\(name)（APDU 通道待阶段 2 适配）"
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.statusMessage = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.connectedReader = nil
            self.statusMessage = "设备已断开"
        }
    }
}

import Foundation
import SwiftData

@MainActor
final class AppContainer: ObservableObject {
    let modelContainer: ModelContainer
    let keychain: KeychainStore
    let reminderScheduler: ReminderScheduler
    let bleReader: BLEReaderManager
    let usbReader: USBSmartCardReaderManager
    let voWiFiManager: VoWiFiManager
    let gatewayClient: GatewayClient
    let bonjourBrowser: BonjourServiceBrowser
    let voWiFiEngine: any VoWiFiEngineProtocol

    init(inMemory: Bool = false) {
        self.modelContainer = PersistenceController.makeContainer(inMemory: inMemory)
        self.keychain = KeychainStore(service: "com.example.simdeck")
        self.reminderScheduler = ReminderScheduler()
        self.bleReader = BLEReaderManager()
        self.usbReader = USBSmartCardReaderManager()
        self.voWiFiManager = VoWiFiManager()
        self.gatewayClient = GatewayClient(keychain: keychain)
        self.bonjourBrowser = BonjourServiceBrowser()
        self.voWiFiEngine = StubVoWiFiEngine()
    }
}

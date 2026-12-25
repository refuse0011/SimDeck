import SwiftUI

struct RootTabView: View {
    @EnvironmentObject private var container: AppContainer

    var body: some View {
        TabView {
            CardsListView()
                .tabItem {
                    Label("卡片", systemImage: "simcard.2")
                }

            ReaderView(bleReader: container.bleReader, usbReader: container.usbReader, voWiFiManager: container.voWiFiManager)
                .tabItem {
                    Label("读卡器", systemImage: "wave.3.right")
                }

            GatewayView(bonjourBrowser: container.bonjourBrowser)
                .tabItem {
                    Label("网关", systemImage: "network")
                }

            VoWiFiView(usbReader: container.usbReader, voWiFiManager: container.voWiFiManager)
                .tabItem {
                    Label("VoWiFi", systemImage: "phone.badge.waveform")
                }
        }
    }
}

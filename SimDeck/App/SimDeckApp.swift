import SwiftUI
import SwiftData

@main
struct SimDeckApp: App {
    @StateObject private var container = AppContainer()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(container)
                .modelContainer(container.modelContainer)
        }
    }
}

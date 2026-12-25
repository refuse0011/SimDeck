import Foundation
import Network

struct DiscoveredGateway: Identifiable, Hashable {
    let id: String
    let name: String
    let type: String
    let domain: String
}

@MainActor
final class BonjourServiceBrowser: ObservableObject {
    @Published private(set) var services: [DiscoveredGateway] = []
    @Published private(set) var isSearching = false
    @Published private(set) var lastError: String?

    private var browsers: [NWBrowser] = []
    private let queue = DispatchQueue(label: "com.example.simdeck.bonjour")

    func start(types: [String] = ["_simdeck._tcp", "_http._tcp"]) {
        stop()
        isSearching = true
        lastError = nil

        for type in types {
            let descriptor = NWBrowser.Descriptor.bonjour(type: type, domain: nil)
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: descriptor, using: params)

            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    if case .failed(let error) = state {
                        self.lastError = error.localizedDescription
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let mapped: [DiscoveredGateway] = results.compactMap { result in
                    guard case let .service(name, svcType, domain, _) = result.endpoint else {
                        return nil
                    }
                    let id = "\(name).\(svcType).\(domain)"
                    return DiscoveredGateway(id: id, name: name, type: svcType, domain: domain)
                }
                Task { @MainActor in
                    guard let self else { return }
                    let other = self.services.filter { $0.type != type }
                    self.services = (other + mapped).sorted { $0.name < $1.name }
                }
            }

            browsers.append(browser)
            browser.start(queue: queue)
        }
    }

    func stop() {
        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        isSearching = false
    }
}

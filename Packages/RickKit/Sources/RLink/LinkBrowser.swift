import Foundation
import Network
import Observation

extension NWError {
    /// iOS refused Local Network access, which reaches a connection or a browse as a DNS policy denial.
    var isLocalNetworkDenied: Bool { if case .dns(let code) = self { code == -65570 } else { false } }
}

/// A Mac seen on the local network, by the id its Bonjour record carries.
struct NearbyMac: Equatable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

/// Browses `_rick._tcp`. A Mac shows up on every interface it has, so results collapse to one per Mac id, preferring one that is not on the peer-to-peer interface.
@MainActor @Observable
final class LinkBrowser {
    private(set) var nearby: [NearbyMac] = []
    private(set) var localNetworkDenied = false
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: LinkHost.service, domain: nil), using: .tcp)
        browser.stateUpdateHandler = { @Sendable [weak self] state in
            let denied: Bool
            if case .waiting(let error) = state { denied = error.isLocalNetworkDenied } else { denied = false }
            Task { @MainActor in self?.localNetworkDenied = denied }
        }
        browser.browseResultsChangedHandler = { @Sendable [weak self] results, _ in
            var best: [String: (mac: NearbyMac, awdl: Bool)] = [:]
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let txt) = result.metadata, let id = txt["id"] else { continue }
                let awdl = result.interfaces.contains { $0.name.hasPrefix("awdl") }
                if let current = best[id], !current.awdl || awdl { continue }
                best[id] = (NearbyMac(id: id, name: name, endpoint: result.endpoint), awdl)
            }
            let found = best.values.map(\.mac).sorted { $0.id < $1.id }
            Task { @MainActor in
                guard let self, self.nearby != found else { return }
                self.nearby = found
                self.onChange()
            }
        }
        browser.start(queue: DispatchQueue(label: "com.katipally.rick.link.browse"))
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
        nearby = []
    }
}

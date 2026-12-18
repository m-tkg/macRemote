import Foundation
import MacRemoteCore
import Network

/// Browses `_macremote._tcp` and reports the valid Secondary records on the main thread.
final class PeerBrowser {
  var onChange: (([MobilePeer]) -> Void)?

  private var browser: NWBrowser?
  private let queue = DispatchQueue(label: "com.mtkg.macRemote.mobile.browser")

  func start() {
    guard browser == nil else { return }
    let parameters = NWParameters.tcp
    parameters.includePeerToPeer = false
    let browser = NWBrowser(
      for: .bonjourWithTXTRecord(type: BonjourPeerRecord.serviceType, domain: nil),
      using: parameters)
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      let peers = Self.peers(from: results)
      DispatchQueue.main.async { self?.onChange?(peers) }
    }
    browser.stateUpdateHandler = { [weak self, weak browser] state in
      // A failed browser (for example after the network changes) is replaced on the next start.
      guard case .failed = state else { return }
      DispatchQueue.main.async {
        guard let self, self.browser === browser else { return }
        self.browser?.cancel()
        self.browser = nil
        self.start()
      }
    }
    self.browser = browser
    browser.start(queue: queue)
  }

  func stop() {
    browser?.cancel()
    browser = nil
    onChange?([])
  }

  private static func peers(from results: Set<NWBrowser.Result>) -> [MobilePeer] {
    var byKey: [Data: MobilePeer] = [:]
    for result in results {
      guard case .bonjour(let txt) = result.metadata,
        let record = try? BonjourPeerRecord(txtEntries: txt.dictionary)
      else { continue }
      let interfaceName = result.interfaces.first?.name ?? "en0"
      byKey[record.key] = MobilePeer(record: record, interfaceName: interfaceName)
    }
    return Array(byKey.values)
  }
}

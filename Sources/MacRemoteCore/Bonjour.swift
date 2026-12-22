import Foundation
import dnssd

/// What a Secondary advertises over Bonjour so iPhone and iPad can find it on Wi-Fi.
public struct BonjourPeerRecord: Equatable {
  public static let serviceType = "_macremote._tcp"

  public let proto: UInt16
  public let name: String
  public let key: Data
  public let ready: Bool
  /// The IPv4 address the Secondary listens on.
  public let address: String
  /// Whether the Secondary accepts a new display request during a session (v0.4.1 and later).
  public let acceptsDisplayResize: Bool
  /// Whether the Mac is already in a session with another device (v0.5.0 and later).
  public let busy: Bool

  public init(
    proto: UInt16 = protocolVersion, name: String, key: Data, ready: Bool, address: String,
    acceptsDisplayResize: Bool = true, busy: Bool = false
  ) {
    self.proto = proto
    self.name = name
    self.key = key
    self.ready = ready
    self.address = address
    self.acceptsDisplayResize = acceptsDisplayResize
    self.busy = busy
  }

  /// TXT entries; the name is shortened so every entry fits in 255 bytes.
  public var txtEntries: [String: String] {
    var entries = [
      "v": String(proto),
      "n": Self.truncated(name, maximumBytes: 200),
      "k": key.base64EncodedString(),
      "r": ready ? "1" : "0",
      "a": address,
    ]
    if acceptsDisplayResize { entries["f"] = "resize" }
    if busy { entries["b"] = "1" }
    return entries
  }

  /// DNS-SD TXT record bytes: length-prefixed `key=value` strings.
  public var txtData: Data {
    var data = Data()
    for (key, value) in txtEntries.sorted(by: { $0.key < $1.key }) {
      let entry = Data("\(key)=\(value)".utf8)
      data.append(UInt8(entry.count))
      data.append(entry)
    }
    return data
  }

  /// Validates a browsed TXT record; rejects malformed keys, names and addresses.
  public init(txtEntries entries: [String: String]) throws {
    guard let versionText = entries["v"], let proto = UInt16(versionText),
      let name = entries["n"], (1...64).contains(name.count),
      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      let keyText = entries["k"], let key = Data(base64Encoded: keyText), key.count == 32,
      let readyText = entries["r"], readyText == "0" || readyText == "1",
      let address = entries["a"], Self.isIPv4(address)
    else { throw RemoteError.invalidBeacon }
    // Feature flags are optional so records from v0.4.0 still decode.
    let features = Set((entries["f"] ?? "").split(separator: ",").map(String.init))
    self.init(
      proto: proto, name: name, key: key, ready: readyText == "1", address: address,
      acceptsDisplayResize: features.contains("resize"), busy: entries["b"] == "1")
  }

  public var versionMatches: Bool { proto == protocolVersion }

  private static func truncated(_ text: String, maximumBytes: Int) -> String {
    var result = ""
    for character in text {
      guard result.utf8.count + String(character).utf8.count <= maximumBytes else { break }
      result.append(character)
    }
    return result
  }

  private static func isIPv4(_ text: String) -> Bool {
    var address = in_addr()
    return inet_pton(AF_INET, text, &address) == 1
  }
}

/// Registers one `_macremote._tcp` service with mDNSResponder until stopped.
public final class BonjourAdvertiser {
  private let queue = DispatchQueue(label: "com.mtkg.macRemote.bonjour")
  private var service: DNSServiceRef?
  private var published: (name: String, interfaceIndex: UInt32, record: BonjourPeerRecord)?

  public init() {}

  deinit { queue.sync { stopLocked() } }

  /// Publishes the record, or updates its TXT when only the readiness changed.
  public func publish(
    serviceName: String, interfaceIndex: UInt32, port: UInt16, record: BonjourPeerRecord
  ) throws {
    try queue.sync {
      if let published, published.name == serviceName,
        published.interfaceIndex == interfaceIndex, published.record == record
      {
        return
      }
      if let published, let service, published.name == serviceName,
        published.interfaceIndex == interfaceIndex, published.record.address == record.address
      {
        let txt = record.txtData
        let status = txt.withUnsafeBytes { buffer in
          DNSServiceUpdateRecord(service, nil, 0, UInt16(buffer.count), buffer.baseAddress, 0)
        }
        if status == kDNSServiceErr_NoError {
          self.published = (serviceName, interfaceIndex, record)
          return
        }
      }
      stopLocked()
      var created: DNSServiceRef?
      let txt = record.txtData
      let status = txt.withUnsafeBytes { buffer in
        DNSServiceRegister(
          &created, 0, interfaceIndex, serviceName, BonjourPeerRecord.serviceType, nil, nil,
          port.bigEndian, UInt16(buffer.count), buffer.baseAddress, nil, nil)
      }
      guard status == kDNSServiceErr_NoError, let created else {
        throw NSError(domain: "DNSService", code: Int(status))
      }
      DNSServiceSetDispatchQueue(created, queue)
      service = created
      published = (serviceName, interfaceIndex, record)
    }
  }

  public func stop() {
    queue.sync { stopLocked() }
  }

  private func stopLocked() {
    if let service { DNSServiceRefDeallocate(service) }
    service = nil
    published = nil
  }
}

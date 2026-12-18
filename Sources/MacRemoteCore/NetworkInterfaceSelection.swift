import Darwin
import Foundation

public enum NetworkInterfaceKind: String, CaseIterable, Equatable {
  case thunderboltBridge
  case usb
  case wiredLAN
  case wifi
  case unavailable

  public var title: String {
    switch self {
    case .thunderboltBridge: "Thunderbolt Bridge"
    case .usb: NSLocalizedString("USB 接続", comment: "Network interface kind")
    case .wiredLAN: NSLocalizedString("有線 LAN", comment: "Network interface kind")
    case .wifi: "Wi-Fi"
    case .unavailable: NSLocalizedString("見つかりません", comment: "Network interface unavailable")
    }
  }

  public var explorationPriority: Int {
    switch self {
    case .thunderboltBridge: 0
    case .usb: 1
    case .wiredLAN: 2
    case .wifi: 3
    case .unavailable: 4
    }
  }

  public var isLAN: Bool { self == .wifi || self == .wiredLAN }
}

/// Resolves Main's automatic video codec policy from the connected interface.
public enum VideoCompressionPolicy {
  public static func resolve(_ requested: TileCompression, kind: NetworkInterfaceKind?) -> TileCompression {
    guard requested == .automatic else { return requested }
    return switch kind {
    case .thunderboltBridge: .none
    case .usb: .lz4
    case .wifi, .wiredLAN: .hevc
    case .unavailable, nil: .lz4
    }
  }
}

public struct NetworkInterfaceOption: Equatable, Identifiable {
  public let name: String
  public let kind: NetworkInterfaceKind
  public let ipv4Address: String?

  public var id: String { name }
  public var title: String {
    guard let ipv4Address else {
      return String(format: NSLocalizedString("%@（%@）", comment: "Interface name and kind"),
        name, kind.title)
    }
    return "\(name) — \(kind.title) (\(ipv4Address))"
  }

  public init(name: String, kind: NetworkInterfaceKind, ipv4Address: String?) {
    self.name = name
    self.kind = kind
    self.ipv4Address = ipv4Address
  }
}

/// Network properties needed to decide which cable interfaces are safe for macRemote.
public struct NetworkInterfaceCandidate: Equatable {
  public let name: String
  public let ipv4Addresses: [String]
  public let isUp: Bool
  public let isLoopback: Bool
  public let isWired: Bool
  public let isWireless: Bool
  public let hasDefaultRoute: Bool
  public let kind: NetworkInterfaceKind?

  public init(
    name: String, ipv4Addresses: [String], isUp: Bool, isLoopback: Bool = false,
    isWired: Bool, isWireless: Bool = false, hasDefaultRoute: Bool = false,
    kind: NetworkInterfaceKind? = nil
  ) {
    self.name = name
    self.ipv4Addresses = ipv4Addresses
    self.isUp = isUp
    self.isLoopback = isLoopback
    self.isWired = isWired
    self.isWireless = isWireless
    self.hasDefaultRoute = hasDefaultRoute
    self.kind = kind
  }
}

/// One getifaddrs row, normalized so AF_LINK and AF_INET data can be merged by name.
public struct NetworkInterfaceAddressRecord: Equatable {
  public let name: String
  public let family: UInt8
  public let ipv4Address: String?
  public let isUp: Bool
  public let isLoopback: Bool
  public let linkType: UInt8?

  public init(name: String, family: UInt8, ipv4Address: String? = nil, isUp: Bool,
              isLoopback: Bool, linkType: UInt8? = nil) {
    self.name = name
    self.family = family
    self.ipv4Address = ipv4Address
    self.isUp = isUp
    self.isLoopback = isLoopback
    self.linkType = linkType
  }
}

public enum NetworkInterfaceInventory {
  /// Joins link-layer type and IPv4 state from separate getifaddrs rows.
  public static func candidates(
    records: [NetworkInterfaceAddressRecord], ethernetType: UInt8,
    wirelessNames: Set<String> = [], defaultRouteNames: Set<String> = [],
    kindsByName: [String: NetworkInterfaceKind] = [:]
  ) -> [NetworkInterfaceCandidate] {
    struct Entry {
      var addresses = Set<String>()
      var isUp = false
      var isLoopback = false
      var isWired = false
    }
    var entries: [String: Entry] = [:]
    for record in records {
      var entry = entries[record.name] ?? Entry()
      if record.family == UInt8(AF_INET), let address = record.ipv4Address {
        entry.addresses.insert(address)
        entry.isUp = entry.isUp || record.isUp
        entry.isLoopback = entry.isLoopback || record.isLoopback
      }
      if record.family == UInt8(AF_LINK), record.linkType == ethernetType {
        entry.isWired = true
      }
      entries[record.name] = entry
    }
    return entries.compactMap { name, entry in
      guard !entry.addresses.isEmpty else { return nil }
      return NetworkInterfaceCandidate(
        name: name, ipv4Addresses: entry.addresses.sorted(), isUp: entry.isUp,
        isLoopback: entry.isLoopback, isWired: entry.isWired,
        isWireless: wirelessNames.contains(name), hasDefaultRoute: defaultRouteNames.contains(name),
        kind: kindsByName[name])
    }.sorted { $0.name < $1.name }
  }

  public static func defaultRouteInterfaceNames(
    globalIPv4: Any?, serviceIPv4Values: [Any?]
  ) -> Set<String> {
    var names = Set<String>()
    if let name = primaryDefaultRouteInterfaceName(from: globalIPv4) { names.insert(name) }
    for value in serviceIPv4Values {
      guard let service = value as? [String: Any],
        let router = service["Router"] as? String, !router.isEmpty,
        let name = service["InterfaceName"] as? String, !name.isEmpty else { continue }
      names.insert(name)
    }
    return names
  }

  public static func defaultRouteInterfaceNames(from value: Any?) -> Set<String> {
    defaultRouteInterfaceNames(globalIPv4: value, serviceIPv4Values: [])
  }

  public static func primaryDefaultRouteInterfaceName(from value: Any?) -> String? {
    guard let dictionary = value as? [String: Any],
      let name = dictionary["PrimaryInterface"] as? String, !name.isEmpty else { return nil }
    return name
  }
}

/// Pure automatic-interface selection, independent of the host's network state.
public enum NetworkInterfaceSelection {
  public static let automaticName = "auto"
  public static var noCableMessage: String {
    NSLocalizedString("Mac 同士をつないだケーブルが見つかりません（Thunderbolt Bridge も USB 接続も見つかりません）", comment: "No cable found")
  }

  /// A configured name is kept exact; `auto` selects bridge0 first, then cable link-local links.
  public static func select(configuredName: String, from candidates: [NetworkInterfaceCandidate])
    -> [NetworkInterfaceCandidate]
  {
    guard configuredName.lowercased() == automaticName else {
      return candidates.filter { $0.name.lowercased() == configuredName.lowercased() }
    }
    if let bridge = candidates.first(where: {
      $0.name == "bridge0" && $0.isUp && !$0.ipv4Addresses.isEmpty
    }) {
      return [bridge]
    }
    return candidates.filter { candidate in
      candidate.isUp && !candidate.isLoopback && candidate.isWired && !candidate.isWireless
        && !candidate.hasDefaultRoute && candidate.name != "bridge0"
        && !isExcludedName(candidate.name)
        && candidate.ipv4Addresses.contains(where: isLinkLocalIPv4)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// Returns the physical interfaces suitable for the settings picker, retaining a missing choice.
  public static func options(
    from candidates: [NetworkInterfaceCandidate], savedName: String
  ) -> [NetworkInterfaceOption] {
    let options = candidates.compactMap { candidate -> NetworkInterfaceOption? in
      guard candidate.isUp, !candidate.isLoopback, !candidate.ipv4Addresses.isEmpty,
        !isExcludedName(candidate.name) else { return nil }
      let kind = effectiveKind(for: candidate)
      guard let kind, kind != .unavailable else { return nil }
      return NetworkInterfaceOption(
        name: candidate.name, kind: kind, ipv4Address: candidate.ipv4Addresses.sorted().first)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    guard !savedName.isEmpty, savedName.lowercased() != automaticName,
      !options.contains(where: { $0.name == savedName }) else { return options }
    return options + [NetworkInterfaceOption(
      name: savedName, kind: .unavailable, ipv4Address: nil)]
  }

  /// Resolves the interfaces active in normal or exploration mode from one inventory snapshot.
  public static func activeInterfaces(
    configuredName: String, exploring: Bool, from candidates: [NetworkInterfaceCandidate]
  ) -> [NetworkInterfaceCandidate] {
    guard exploring else { return select(configuredName: configuredName, from: candidates) }
    let optionNames = Set(options(from: candidates, savedName: "").map(\.name))
    return candidates.filter { optionNames.contains($0.name) }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  public static func preferredExplorationInterface(
    _ interfaces: [(name: String, kind: NetworkInterfaceKind)]
  ) -> String? {
    interfaces.min {
      if $0.kind.explorationPriority == $1.kind.explorationPriority {
        return $0.name.localizedStandardCompare($1.name) == .orderedAscending
      }
      return $0.kind.explorationPriority < $1.kind.explorationPriority
    }?.name
  }

  /// LAN links (Wi-Fi or wired, with a default route) where iPhone and iPad can reach Secondary.
  public static func mobileAccessInterfaces(
    from candidates: [NetworkInterfaceCandidate]
  ) -> [(candidate: NetworkInterfaceCandidate, address: String)] {
    candidates.compactMap { candidate in
      // VPN tunnels such as utun also carry a default route; only physical LAN links count.
      guard candidate.isUp, !candidate.isLoopback, candidate.hasDefaultRoute,
        candidate.name != "bridge0", !isExcludedName(candidate.name),
        let address = candidate.ipv4Addresses.sorted().first(where: { !isLinkLocalIPv4($0) })
      else { return nil }
      return (candidate, address)
    }.sorted { $0.candidate.name.localizedStandardCompare($1.candidate.name) == .orderedAscending }
  }

  public static func isLinkLocalIPv4(_ address: String) -> Bool {
    let octets = address.split(separator: ".", omittingEmptySubsequences: false)
    guard octets.count == 4, let first = UInt8(octets[0]), let second = UInt8(octets[1]),
      octets.dropFirst(2).allSatisfy({ UInt8($0) != nil })
    else { return false }
    return first == 169 && second == 254
  }

  public static func preferredIPv4Address(
    for candidate: NetworkInterfaceCandidate, configuredName: String
  ) -> String? {
    guard configuredName.lowercased() == automaticName, candidate.name != "bridge0" else {
      return nil
    }
    return candidate.ipv4Addresses.first(where: isLinkLocalIPv4)
  }

  public static func isExcludedName(_ name: String) -> Bool {
    if name == "bridge0" { return false }
    let prefixes = ["lo", "utun", "ipsec", "awdl", "llw", "ap", "anpi", "gif", "stf",
                    "vmenet", "vmnet", "vnic", "feth", "tap", "tun", "vlan", "vboxnet",
                    "pktap", "iptap"]
    return prefixes.contains(where: name.hasPrefix) || name.hasPrefix("bridge")
  }

  private static func inferredKind(for candidate: NetworkInterfaceCandidate)
    -> NetworkInterfaceKind?
  {
    if candidate.name == "bridge0" { return .thunderboltBridge }
    if candidate.isWireless { return .wifi }
    if candidate.isWired { return .wiredLAN }
    return nil
  }

  public static func effectiveKind(for candidate: NetworkInterfaceCandidate)
    -> NetworkInterfaceKind?
  {
    if candidate.name == "bridge0" { return .thunderboltBridge }
    if candidate.kind == .usb { return .usb }
    if candidate.isWireless { return .wifi }
    return candidate.kind ?? inferredKind(for: candidate)
  }
}

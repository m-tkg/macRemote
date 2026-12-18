import Darwin
import Foundation
#if os(macOS)
import CoreWLAN
import SystemConfiguration
#endif

/// Identifies the interface used for binding and IPv4 discovery.
public struct LinkInterface {

  /// System interface name used by BSD socket binding.
  public let name: String
  public let preferredIPv4Address: String?
  public let kind: NetworkInterfaceKind?
  private let boundInterfaceIndex: UInt32

  /// Creates a selectable interface reference.
  public init(
    name: String = "bridge0", preferredIPv4Address: String? = nil,
    kind: NetworkInterfaceKind? = nil
  ) {
    self.name = name
    self.preferredIPv4Address = preferredIPv4Address
    self.kind = kind
    self.boundInterfaceIndex = if_nametoindex(name)
  }

  /// Returns the current interfaces with IPv4 addresses and their link properties.
  /// Selection stays separate so callers can inject synthetic inventories in tests.
  public static func systemCandidates() -> [NetworkInterfaceCandidate] {
    #if os(macOS)
    guard let defaultRouteNames = Self.defaultRouteInterfaceNames() else { return [] }
    let wirelessNames = Set(CWWiFiClient.shared().interfaces()?.compactMap(\.interfaceName) ?? [])
    var kindsByName: [String: NetworkInterfaceKind] = [:]
    let scInterfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
    for scInterface in scInterfaces {
      guard let name = SCNetworkInterfaceGetBSDName(scInterface) as String? else { continue }
      let displayName = SCNetworkInterfaceGetLocalizedDisplayName(scInterface) as String? ?? ""
      let type = SCNetworkInterfaceGetInterfaceType(scInterface) as String? ?? ""
      if name == "bridge0" || (displayName.localizedCaseInsensitiveContains("Thunderbolt Bridge")
        || displayName.localizedCaseInsensitiveContains("Thunderboltブリッジ")) {
        kindsByName[name] = .thunderboltBridge
      } else if displayName.localizedCaseInsensitiveContains("USB") {
        kindsByName[name] = .usb
      } else if wirelessNames.contains(name)
        || type == (kSCNetworkInterfaceTypeIEEE80211 as String)
      {
        kindsByName[name] = .wifi
      } else if type == (kSCNetworkInterfaceTypeEthernet as String) {
        kindsByName[name] = .wiredLAN
      }
    }
    #else
    // iOS has no SystemConfiguration interface inventory: en0 is Wi-Fi on iPhone and iPad.
    let defaultRouteNames: Set<String> = ["en0"]
    let wirelessNames: Set<String> = ["en0"]
    let kindsByName: [String: NetworkInterfaceKind] = ["en0": .wifi]
    #endif
    var records: [NetworkInterfaceAddressRecord] = []
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }
    var cursor = head
    while let item = cursor {
      cursor = item.pointee.ifa_next
      guard let address = item.pointee.ifa_addr else { continue }
      let name = String(cString: item.pointee.ifa_name)
      let flags = item.pointee.ifa_flags
      if address.pointee.sa_family == UInt8(AF_LINK) {
        let linkType = address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) {
          $0.pointee.sdl_type
        }
        records.append(NetworkInterfaceAddressRecord(
          name: name, family: UInt8(AF_LINK), isUp: flags & UInt32(IFF_UP) != 0,
          isLoopback: flags & UInt32(IFF_LOOPBACK) != 0, linkType: linkType))
      } else if address.pointee.sa_family == UInt8(AF_INET) {
        let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
          var value = $0.pointee.sin_addr
          var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
          return buffer.withUnsafeMutableBufferPointer { output -> String? in
            guard let destination = output.baseAddress else { return nil }
            return withUnsafePointer(to: &value) { source in
              inet_ntop(AF_INET, source, destination, socklen_t(INET_ADDRSTRLEN))
                .map { String(cString: $0) }
            }
          }
        }
        if let ipv4 {
          records.append(NetworkInterfaceAddressRecord(
            name: name, family: UInt8(AF_INET), ipv4Address: ipv4,
            isUp: flags & UInt32(IFF_UP) != 0, isLoopback: flags & UInt32(IFF_LOOPBACK) != 0))
        }
      }
    }
    return NetworkInterfaceInventory.candidates(
      records: records, ethernetType: UInt8(IFT_ETHER), wirelessNames: wirelessNames,
      defaultRouteNames: defaultRouteNames, kindsByName: kindsByName)
  }

  /// Returns the BSD interface index, or zero when the interface is absent.
  public var index: UInt32 { boundInterfaceIndex }

  /// Returns the interface IPv4 address when one is assigned.
  public func ipv4Address() -> String? { address(broadcast: false) }

  /// Returns the interface IPv4 broadcast address when available.
  public func broadcastIPv4Address() -> String? { address(broadcast: true) }

  /// Checks both the incoming interface index and source IPv4 subnet.
  public func accepts(sourceInterfaceIndex: UInt32, sourceAddress: in_addr) -> Bool {
    let currentIndex = if_nametoindex(name)
    guard boundInterfaceIndex != 0, currentIndex == boundInterfaceIndex,
      sourceInterfaceIndex != 0, sourceInterfaceIndex == boundInterfaceIndex
    else { return false }
    return containsIPv4Address(sourceAddress)
  }

  static func addressesMatchSubnet(
    localAddress: in_addr_t, remoteAddress: in_addr_t, netmask: in_addr_t
  ) -> Bool {
    netmask != 0 && localAddress & netmask == remoteAddress & netmask
  }

  /// Returns whether an address is assigned to this interface.
  public func isLocalIPv4Address(_ address: in_addr) -> Bool {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return false }
    defer { freeifaddrs(head) }
    var cursor = head
    while let item = cursor {
      cursor = item.pointee.ifa_next
      guard String(cString: item.pointee.ifa_name) == name,
        let interfaceAddress = item.pointee.ifa_addr,
        interfaceAddress.pointee.sa_family == UInt8(AF_INET)
      else { continue }
      let localAddress = interfaceAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr.s_addr
      }
      if let preferredIPv4Address,
        linkIPv4String(in_addr(s_addr: localAddress)) != preferredIPv4Address { continue }
      if localAddress == address.s_addr { return true }
    }
    return false
  }

  /// Validates that the interface exists and has an IPv4 address.
  public func validate() throws {
    guard index != 0, if_nametoindex(name) == index else {
      throw NSError(
        domain: "LinkInterface", code: 1,
        userInfo: [NSLocalizedDescriptionKey: String(format: NSLocalizedString(
          "ネットワークインターフェース %@ が見つかりません", comment: "Interface missing"), name)])
    }
    guard ipv4Address() != nil else {
      throw NSError(
        domain: "LinkInterface", code: 2,
        userInfo: [NSLocalizedDescriptionKey: String(format: NSLocalizedString(
          "ネットワークインターフェース %@ に IPv4 アドレスがありません", comment: "Interface has no IPv4 address"), name)])
    }
  }

  private func address(broadcast: Bool) -> String? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return nil }
    defer { freeifaddrs(head) }
    var cursor = head
    while let item = cursor {
      cursor = item.pointee.ifa_next
      guard let interfaceAddress = item.pointee.ifa_addr else {
        continue
      }
      guard String(cString: item.pointee.ifa_name) == name,
        interfaceAddress.pointee.sa_family == UInt8(AF_INET)
      else { continue }
      let local = interfaceAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr
      }
      if let preferredIPv4Address, linkIPv4String(local) != preferredIPv4Address { continue }
      if broadcast, item.pointee.ifa_flags & UInt32(IFF_BROADCAST) == 0 { continue }
      let ptr = broadcast ? item.pointee.ifa_dstaddr : interfaceAddress
      guard let ptr, ptr.pointee.sa_family == UInt8(AF_INET) else { continue }
      let addr = ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
      var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      return buffer.withUnsafeMutableBufferPointer { output in
        guard let destination = output.baseAddress else {
          return nil
        }
        return withUnsafePointer(to: addr) { source in
          inet_ntop(AF_INET, source, destination, socklen_t(INET_ADDRSTRLEN))
            .map { String(cString: $0) }
        }
      }
    }
    return nil
  }

  private func containsIPv4Address(_ sourceAddress: in_addr) -> Bool {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return false }
    defer { freeifaddrs(head) }
    var cursor = head
    while let item = cursor {
      cursor = item.pointee.ifa_next
      guard String(cString: item.pointee.ifa_name) == name,
        let address = item.pointee.ifa_addr,
        address.pointee.sa_family == UInt8(AF_INET),
        let netmask = item.pointee.ifa_netmask
      else { continue }
      let localAddress = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        $0.pointee.sin_addr
      }
      if let preferredIPv4Address, linkIPv4String(localAddress) != preferredIPv4Address { continue }
      let rawNetmask = UnsafeRawPointer(netmask)
      let saLength = Int(rawNetmask.load(as: UInt8.self))
      let availableLength = min(8, saLength)
      let rawMask = UnsafeRawBufferPointer(start: rawNetmask, count: availableLength)
      guard let mask = Self.parseIPv4Netmask(rawMask) else { continue }
      if Self.addressesMatchSubnet(
        localAddress: localAddress.s_addr, remoteAddress: sourceAddress.s_addr, netmask: mask)
      {
        return true
      }
    }
    return false
  }

  /// Parses a possibly truncated IPv4 netmask sockaddr without assuming sockaddr_in storage.
  static func parseIPv4Netmask(_ bytes: UnsafeRawBufferPointer) -> in_addr_t? {
    guard bytes.count >= 2 else { return nil }
    let saLength = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt8.self))
    let family = bytes.loadUnaligned(fromByteOffset: 1, as: UInt8.self)
    guard family == UInt8(AF_INET) || family == UInt8(AF_UNSPEC) else { return nil }
    let copyLength = min(max(0, saLength - 4), 4)
    guard copyLength > 0, bytes.count >= 4 + copyLength else { return nil }
    var maskBytes = [UInt8](repeating: 0, count: 4)
    for offset in 0..<copyLength {
      maskBytes[offset] = bytes.loadUnaligned(fromByteOffset: 4 + offset, as: UInt8.self)
    }
    let mask = maskBytes.withUnsafeBytes { $0.loadUnaligned(as: in_addr_t.self) }
    return mask == 0 ? nil : mask
  }

  static func defaultRouteInterfaceNames(from value: Any?) -> Set<String> {
    NetworkInterfaceInventory.defaultRouteInterfaceNames(globalIPv4: value, serviceIPv4Values: [])
  }

  #if os(macOS)
  private static func defaultRouteInterfaceNames() -> Set<String>? {
    guard let store = SCDynamicStoreCreate(
      nil, "com.mtkg.macRemote.interface-resolver" as CFString, nil, nil) else { return nil }
    let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString)
    let keyList = SCDynamicStoreCopyKeyList(
      store, "State:/Network/Service/.*/IPv4" as CFString)
    let keys: [String]
    if let keyList {
      keys = keyList as? [String] ?? []
    } else {
      let status = SCError()
      guard Self.isExpectedMissingDynamicStoreKeyList(status) else { return nil }
      keys = []
    }
    let services = keys.map { SCDynamicStoreCopyValue(store, $0 as CFString) as Any? }
    return NetworkInterfaceInventory.defaultRouteInterfaceNames(
      globalIPv4: global, serviceIPv4Values: services)
  }

  static func isExpectedMissingDynamicStoreKeyList(_ status: Int32) -> Bool {
    status == kSCStatusNoKey || status == kSCStatusOK
  }
  #endif
}

private func linkIPv4String(_ address: in_addr) -> String? {
  var address = address
  var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
  return buffer.withUnsafeMutableBufferPointer { output in
    guard let destination = output.baseAddress else { return nil }
    return withUnsafePointer(to: &address) { source in
      inet_ntop(AF_INET, source, destination, socklen_t(INET_ADDRSTRLEN))
        .map { String(cString: $0) }
    }
  }
}

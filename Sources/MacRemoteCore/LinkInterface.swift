import Darwin
import Foundation

/// Identifies the interface used for binding and IPv4 discovery.
public struct LinkInterface {

  /// System interface name used by BSD socket binding.
  public let name: String

  /// Creates a selectable interface reference.
  public init(name: String = "bridge0") { self.name = name }

  /// Returns the BSD interface index, or zero when the interface is absent.
  public var index: UInt32 { if_nametoindex(name) }

  /// Returns the interface IPv4 address when one is assigned.
  public func ipv4Address() -> String? { address(broadcast: false) }

  /// Returns the interface IPv4 broadcast address when available.
  public func broadcastIPv4Address() -> String? { address(broadcast: true) }

  /// Checks both the incoming interface index and source IPv4 subnet.
  public func accepts(sourceInterfaceIndex: UInt32, sourceAddress: in_addr) -> Bool {
    let interfaceIndex = index
    guard interfaceIndex != 0, sourceInterfaceIndex != 0, sourceInterfaceIndex == interfaceIndex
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
      if localAddress == address.s_addr { return true }
    }
    return false
  }

  /// Validates that the interface exists and has an IPv4 address.
  public func validate() throws {
    guard index != 0 else {
      throw NSError(
        domain: "LinkInterface", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "ネットワークインターフェース \(name) が見つかりません"])
    }
    guard ipv4Address() != nil else {
      throw NSError(
        domain: "LinkInterface", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "ネットワークインターフェース \(name) に IPv4 アドレスがありません"])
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
        $0.pointee.sin_addr.s_addr
      }
      let rawNetmask = UnsafeRawPointer(netmask)
      let saLength = Int(rawNetmask.load(as: UInt8.self))
      let availableLength = min(8, saLength)
      let rawMask = UnsafeRawBufferPointer(start: rawNetmask, count: availableLength)
      guard let mask = Self.parseIPv4Netmask(rawMask) else { continue }
      if Self.addressesMatchSubnet(
        localAddress: localAddress, remoteAddress: sourceAddress.s_addr, netmask: mask)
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
}

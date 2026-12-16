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
}

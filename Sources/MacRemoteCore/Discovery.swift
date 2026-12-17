import Darwin
import Foundation

/// Sends and validates UDP discovery beacons.
public struct Discovery {

  /// UDP discovery beacon port.
  public static let port: UInt16 = 50510

  /// TCP connection port.
  public static let tcpPort: UInt16 = 50511

  static func makeSocket(interface: LinkInterface? = nil) throws -> Int32 {
    let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
    guard descriptor >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var index = interface?.index ?? 0
    guard interface == nil || index != 0 else {
      Darwin.close(descriptor)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENXIO))
    }
    var broadcast: Int32 = 1
    var reuse: Int32 = 1
    var reusePort: Int32 = 1
    var receiveInterface: Int32 = 1
    let bindOptionOK = interface == nil || setsockopt(
      descriptor, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0
    let optionsOK = bindOptionOK &&
      setsockopt(
        descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0
      && (interface != nil || setsockopt(
        descriptor, SOL_SOCKET, SO_REUSEPORT, &reusePort, socklen_t(MemoryLayout<Int32>.size)) == 0)
      && setsockopt(
        descriptor, IPPROTO_IP, IP_RECVIF, &receiveInterface,
        socklen_t(MemoryLayout<Int32>.size)) == 0
      && setsockopt(
        descriptor, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size)) == 0
    guard optionsOK else {
      let error = errno
      Darwin.close(descriptor)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    return descriptor
  }

  /// Encodes a role, name, and public key into a JSON discovery beacon.
  public static func beaconData(role: String, name: String, key: Data) throws -> Data {
    try JSONEncoder().encode(Beacon(role: role, name: name, key: key))
  }

  /// Decodes a beacon and validates its size and fields.
  public static func decodeBeacon(
    _ data: Data, ownKey: Data?, sourceIsLocal: Bool
  ) throws -> Beacon {
    guard data.count <= 1024 else {
      throw RemoteError.invalidBeacon
    }
    let beacon = try JSONDecoder().decode(Beacon.self, from: data)
    try beacon.validate(ownKey: ownKey, sourceIsLocal: sourceIsLocal)
    return beacon
  }

  /// Sends one beacon to the selected interface's broadcast address.
  public static func broadcast(
    _ data: Data,
    interface: LinkInterface,
    port: UInt16 = Discovery.port,
    destinationAddress: String? = nil
  ) throws {
    let descriptor = try makeSocket(interface: interface)
    defer { Darwin.close(descriptor) }

    guard let broadcastAddress = destinationAddress ?? interface.broadcastIPv4Address() else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENETUNREACH))
    }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    guard inet_pton(AF_INET, broadcastAddress, &address.sin_addr) == 1 else {
      throw RemoteError.invalidBeacon
    }

    if let sourceAddress = interface.preferredIPv4Address {
      var localAddress = sockaddr_in()
      localAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      localAddress.sin_family = sa_family_t(AF_INET)
      localAddress.sin_port = 0
      guard inet_pton(AF_INET, sourceAddress, &localAddress.sin_addr) == 1 else {
        throw RemoteError.invalidBeacon
      }
      let bindResult = withUnsafePointer(to: &localAddress) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
          Darwin.bind(descriptor, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      guard bindResult == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    }

    let sent = data.withUnsafeBytes { buffer in
      withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
          sendto(
            descriptor, buffer.baseAddress, buffer.count, 0, socketAddress,
            socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
    guard sent == data.count else {
      throw NSError(domain: NSPOSIXErrorDomain, code: sent < 0 ? Int(errno) : Int(EIO))
    }
  }

  /// Collects validated beacons until an absolute timeout expires.
  public static func receive(
    interface: LinkInterface, timeout: TimeInterval = 4, ownKey: Data? = nil,
    port: UInt16 = Discovery.port
  ) throws -> [(Beacon, String)] {
    let listener = try BeaconListener(interface: interface, ownKey: ownKey, port: port)
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
    var beacons: [(Beacon, String)] = []

    while true {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else {
        return beacons
      }
      if let beacon = try listener.receiveNext(timeout: remaining) {
        beacons.append(beacon)
      }
    }
  }
}

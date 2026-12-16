import Darwin
import Foundation

/// Owns one bound UDP socket and receives validated beacons from it.
public final class BeaconListener {
  private let descriptor: Int32
  private let ownKey: Data?
  private let interface: LinkInterface
  private let closeLock = NSLock()
  private var isClosed = false

  /// Binds one UDP socket to the selected interface and discovery port.
  public init(interface: LinkInterface, ownKey: Data? = nil) throws {
    let socket = try Discovery.makeSocket(interface: interface)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = Discovery.port.bigEndian
    let bindResult = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
        Darwin.bind(
          socket, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindResult == 0 else {
      let error = errno
      Darwin.close(socket)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    descriptor = socket
    self.ownKey = ownKey
    self.interface = interface
  }

  deinit {
    close()
  }

  /// Receives one validated beacon, or returns nil when this call's deadline expires.
  public func receiveNext(timeout: TimeInterval) throws -> (Beacon, String)? {
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)

    while true {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else {
        return nil
      }
      var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      let milliseconds = Int32(min(Double(Int32.max), ceil(remaining * 1000)))
      let pollResult = Darwin.poll(&pollDescriptor, 1, milliseconds)
      if pollResult == 0 {
        return nil
      }
      if pollResult < 0 {
        if errno == EINTR {
          continue
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }

      var bytes = [UInt8](repeating: 0, count: 1025)
      var source = sockaddr_in()
      var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
      let received = withUnsafeMutablePointer(to: &source) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
          recvfrom(
            descriptor, &bytes, bytes.count, 0, socketAddress, &sourceLength)
        }
      }
      if received < 0 {
        if errno == EINTR {
          continue
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      guard received > 0, received <= 1024 else {
        continue
      }

      guard let address = ipv4String(source.sin_addr) else {
        continue
      }
      let data = Data(bytes.prefix(received))
      guard
        let beacon = try? Discovery.decodeBeacon(
          data,
          ownKey: ownKey,
          sourceIsLocal: address == interface.ipv4Address())
      else {
        continue
      }
      return (beacon, address)
    }
  }

  /// Closes this listener's UDP descriptor once.
  public func close() {
    closeLock.lock()
    defer { closeLock.unlock() }
    guard !isClosed else {
      return
    }
    isClosed = true
    Darwin.close(descriptor)
  }
}

private func ipv4String(_ address: in_addr) -> String? {
  var address = address
  var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
  return buffer.withUnsafeMutableBufferPointer { output in
    guard let destination = output.baseAddress else {
      return nil
    }
    return withUnsafePointer(to: &address) { source in
      inet_ntop(AF_INET, source, destination, socklen_t(INET_ADDRSTRLEN))
        .map { String(cString: $0) }
    }
  }
}

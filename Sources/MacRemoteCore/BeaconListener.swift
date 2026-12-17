import Darwin
import Foundation

struct ReceivedBeaconDatagram {
  let data: Data
  let sourceAddress: in_addr
  let interfaceIndex: UInt32
}

/// Owns one bound UDP socket and receives validated beacons from it.
public final class BeaconListener {
  private let descriptor: Int32
  private let wakePipe: (read: Int32, write: Int32)
  private let ownKey: Data?
  private let closeLock = NSLock()
  private var interfaces: [LinkInterface]
  private var isClosed = false

  /// Binds one UDP socket to all IPv4 interfaces and validates datagrams against current candidates.
  public convenience init(interface: LinkInterface, ownKey: Data? = nil, port: UInt16 = Discovery.port) throws {
    try self.init(interfaces: [interface], ownKey: ownKey, port: port)
  }

  public init(interfaces: [LinkInterface], ownKey: Data? = nil, port: UInt16 = Discovery.port) throws {
    let socket = try Discovery.makeSocket()
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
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
    var wakeFDs: [Int32] = [0, 0]
    guard pipe(&wakeFDs) == 0 else {
      let error = errno
      Darwin.close(socket)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    let readFlags = fcntl(wakeFDs[0], F_GETFL)
    let writeFlags = fcntl(wakeFDs[1], F_GETFL)
    guard readFlags >= 0, writeFlags >= 0,
      fcntl(wakeFDs[0], F_SETFL, readFlags | O_NONBLOCK) == 0,
      fcntl(wakeFDs[1], F_SETFL, writeFlags | O_NONBLOCK) == 0 else {
      let error = errno
      Darwin.close(socket)
      Darwin.close(wakeFDs[0])
      Darwin.close(wakeFDs[1])
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
    }
    descriptor = socket
    wakePipe = (wakeFDs[0], wakeFDs[1])
    self.ownKey = ownKey
    self.interfaces = interfaces
  }

  public func updateInterfaces(_ interfaces: [LinkInterface]) {
    closeLock.lock()
    self.interfaces = interfaces
    closeLock.unlock()
  }

  deinit {
    close()
    Darwin.close(descriptor)
    Darwin.close(wakePipe.read)
    Darwin.close(wakePipe.write)
  }

  /// Receives one validated beacon, or returns nil when this call's deadline expires.
  public func receiveNext(timeout: TimeInterval) throws -> (Beacon, String)? {
    guard let result = try receiveNextWithInterface(timeout: timeout) else { return nil }
    return (result.0, result.1)
  }

  public func receiveNextWithInterface(timeout: TimeInterval)
    throws -> (Beacon, String, String)?
  {
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
    while true {
      closeLock.lock()
      let closed = isClosed
      closeLock.unlock()
      if closed { return nil }
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { return nil }
      guard let datagram = try receiveDatagram(timeout: remaining) else { return nil }
      closeLock.lock()
      let candidates = interfaces
      closeLock.unlock()
      guard let interfaceName = Self.matchingInterfaceName(
        datagram, among: candidates), let interface = candidates.first(where: {
          $0.name == interfaceName
        }), let address = ipv4String(datagram.sourceAddress) else { continue }
      guard
        let beacon = try? Discovery.decodeBeacon(
          datagram.data,
          ownKey: ownKey,
          sourceIsLocal: interface.isLocalIPv4Address(datagram.sourceAddress))
      else { continue }
      return (beacon, address, interface.name)
    }
  }

  static func matchingInterfaceName(
    _ datagram: ReceivedBeaconDatagram, among candidates: [LinkInterface]
  ) -> String? {
    candidates.first {
      $0.accepts(sourceInterfaceIndex: datagram.interfaceIndex, sourceAddress: datagram.sourceAddress)
    }?.name
  }

  /// Receives one valid IPv4 datagram with its kernel-reported incoming interface.
  func receiveDatagram(timeout: TimeInterval) throws -> ReceivedBeaconDatagram? {
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
    while true {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { return nil }
      var pollDescriptors = [
        pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
        pollfd(fd: wakePipe.read, events: Int16(POLLIN), revents: 0),
      ]
      let milliseconds = Int32(min(Double(Int32.max), ceil(remaining * 1000)))
      let pollResult = Darwin.poll(&pollDescriptors, nfds_t(pollDescriptors.count), milliseconds)
      if pollResult == 0 { return nil }
      if pollResult < 0 {
        let pollError = errno
        if pollError == EINTR { continue }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(pollError))
      }
      if pollDescriptors[1].revents & Int16(POLLIN) != 0 { return nil }
      let socketEvents = pollDescriptors[0].revents
      if socketEvents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
        var socketErrorCode: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketErrorCode, &length) == 0 else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        throw NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(socketErrorCode != 0 ? socketErrorCode :
            (socketEvents & Int16(POLLNVAL) != 0 ? EBADF : EIO)))
      }
      guard socketEvents & Int16(POLLIN) != 0 else { continue }
      closeLock.lock()
      let wasClosed = isClosed
      closeLock.unlock()
      if wasClosed { return nil }

      var bytes = [UInt8](repeating: 0, count: 1025)
      var source = sockaddr_in()
      var control = [UInt8](repeating: 0, count: 512)
      let result = bytes.withUnsafeMutableBytes { bytesBuffer in
        withUnsafeMutablePointer(to: &source) { sourcePointer in
          control.withUnsafeMutableBytes { controlBuffer in
            var vector = iovec(iov_base: bytesBuffer.baseAddress, iov_len: bytesBuffer.count)
            return withUnsafeMutablePointer(to: &vector) { vectorPointer in
              var message = msghdr()
              message.msg_name = UnsafeMutableRawPointer(sourcePointer)
              message.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
              message.msg_iov = vectorPointer
              message.msg_iovlen = 1
              message.msg_control = controlBuffer.baseAddress
              message.msg_controllen = socklen_t(controlBuffer.count)
              let count = recvmsg(descriptor, &message, MSG_DONTWAIT)
              let receiveError = errno
              let interfaceIndex: UInt32?
              if count >= 0 {
                let controlLength = min(Int(message.msg_controllen), controlBuffer.count)
                interfaceIndex = Self.parseReceiveInterfaceIndex(
                  UnsafeRawBufferPointer(controlBuffer),
                  controlLength: controlLength,
                  messageFlags: message.msg_flags)
              } else {
                interfaceIndex = nil
              }
              return (
                count, receiveError, message.msg_flags, message.msg_namelen,
                interfaceIndex
              )
            }
          }
        }
      }
      let (count, receiveError, messageFlags, sourceLength, interfaceIndex) = result
      if count < 0 {
        if receiveError == EINTR || receiveError == EAGAIN || receiveError == EWOULDBLOCK {
          continue
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(receiveError))
      }
      guard count >= 0,
        messageFlags & Int32(MSG_TRUNC | MSG_CTRUNC) == 0,
        sourceLength >= socklen_t(MemoryLayout<sockaddr_in>.size),
        source.sin_family == sa_family_t(AF_INET),
        count > 0, count <= 1024,
        let interfaceIndex, interfaceIndex != 0
      else { continue }
      return ReceivedBeaconDatagram(
        data: Data(bytes.prefix(count)), sourceAddress: source.sin_addr,
        interfaceIndex: interfaceIndex)
    }
  }

  /// Parses all aligned control messages and returns a valid IP_RECVIF interface index.
  static func parseReceiveInterfaceIndex(
    _ bytes: UnsafeRawBufferPointer, controlLength: Int, messageFlags: Int32
  ) -> UInt32? {
    guard messageFlags & Int32(MSG_CTRUNC) == 0 else { return nil }
    let totalLength = min(max(0, controlLength), bytes.count)
    let headerLength = MemoryLayout<cmsghdr>.size
    let dataOffset = alignDarwin32(headerLength)
    let familyOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_family) ?? 1
    let indexOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_index) ?? 2
    let indexEnd = indexOffset + MemoryLayout<UInt16>.size
    var offset = 0
    while offset < totalLength {
      let remaining = totalLength - offset
      guard remaining >= headerLength else { return nil }
      let header = bytes.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
      let messageLength = Int(header.cmsg_len)
      guard messageLength >= headerLength, messageLength <= remaining else { return nil }
      if header.cmsg_level == IPPROTO_IP, header.cmsg_type == IP_RECVIF {
        guard messageLength >= dataOffset + max(familyOffset + 1, indexEnd) else { return nil }
        let family = bytes.loadUnaligned(
          fromByteOffset: offset + dataOffset + familyOffset, as: UInt8.self)
        let index = UInt32(
          bytes.loadUnaligned(fromByteOffset: offset + dataOffset + indexOffset, as: UInt16.self))
        guard family == UInt8(AF_LINK), index != 0 else { return nil }
        return index
      }
      let nextOffset = offset + alignDarwin32(messageLength)
      guard nextOffset > offset, nextOffset <= totalLength else { return nil }
      offset = nextOffset
    }
    return nil
  }

  /// Closes this listener's UDP descriptor once.
  public func close() {
    closeLock.lock()
    defer { closeLock.unlock() }
    guard !isClosed else { return }
    isClosed = true
    var byte: UInt8 = 1
    _ = write(wakePipe.write, &byte, 1)
  }
}

private func alignDarwin32(_ length: Int) -> Int {
  (length + 3) & ~3
}

private func ipv4String(_ address: in_addr) -> String? {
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

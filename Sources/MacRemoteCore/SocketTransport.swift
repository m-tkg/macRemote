import Darwin
import Foundation
import Synchronization

/// Owns one connected BSD socket and serializes writes to its byte stream.
public final class SocketTransport {
  private let descriptor: Int32
  /// Held for a whole write so concurrent records cannot interleave.
  private let sendLock = Mutex(())
  private let interfaceIndex: UInt32
  /// Whether `close` has run. Held while the descriptor is used, so it is not shut down meanwhile.
  private let isClosed = Mutex(false)

  /// Takes ownership of an already-created socket descriptor.
  public init(fd: Int32, interface: LinkInterface) {
    descriptor = fd
    interfaceIndex = if_nametoindex(interface.name)
  }

  /// Returns the connected peer's IPv4 address when available.
  public var remoteAddress: String? {
    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result: Int32? = isClosed.withLock { closed in
      guard !closed else { return nil }
      return withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getpeername(descriptor, $0, &length)
        }
      }
    }
    guard result == 0,
      length >= socklen_t(MemoryLayout<sockaddr_in>.size),
      address.sin_family == sa_family_t(AF_INET)
    else { return nil }
    var ipv4 = address.sin_addr
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    return buffer.withUnsafeMutableBufferPointer { output in
      guard let destination = output.baseAddress else { return nil }
      return withUnsafePointer(to: &ipv4) { source in
        inet_ntop(AF_INET, source, destination, socklen_t(INET_ADDRSTRLEN))
          .map { String(cString: $0) }
      }
    }
  }

  var descriptorFlags: Int32 { fcntl(descriptor, F_GETFL) }

  deinit {
    close()
    Darwin.close(descriptor)
  }

  /// Applies interface binding, TCP_NODELAY, SO_NOSIGPIPE, and keepalive settings.
  public func configureTCP() throws {
    var one: Int32 = 1
    var index = interfaceIndex
    var idle: Int32 = 5
    var interval: Int32 = 2
    var count: Int32 = 3
    guard index != 0 else { throw socketError(ENXIO) }
    guard
      setsockopt(
        descriptor, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0,
      setsockopt(
        descriptor, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
      setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
      setsockopt(
        descriptor, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
      setsockopt(descriptor, IPPROTO_TCP, TCP_KEEPALIVE, &idle, socklen_t(4)) == 0,
      setsockopt(descriptor, IPPROTO_TCP, TCP_KEEPINTVL, &interval, socklen_t(4)) == 0,
      setsockopt(descriptor, IPPROTO_TCP, TCP_KEEPCNT, &count, socklen_t(4)) == 0
    else {
      throw socketError()
    }
  }

  /// Sends all bytes, holding a lock so concurrent records cannot interleave.
  public func sendAll(_ data: Data) throws {
    try sendLock.withLock { _ in try sendAllLocked(data) }
  }

  private func sendAllLocked(_ data: Data) throws {
    try data.withUnsafeBytes { buffer in
      var sent = 0
      while sent < buffer.count {
        let count = send(
          descriptor, buffer.baseAddress!.advanced(by: sent), buffer.count - sent, 0)
        if count < 0 {
          if errno == EINTR {
            continue
          }
          throw socketError(errno)
        }
        guard count > 0 else {
          throw socketError(ECONNRESET)
        }
        sent += count
      }
    }
  }

  /// Reads exactly the requested number of bytes from the stream.
  public func receiveExactly(_ length: Int) throws -> Data {
    guard length >= 0 else { throw RemoteError.invalidRecord }
    var result = Data(count: length)
    try result.withUnsafeMutableBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { return }
      var received = 0
      while received < length {
        let count = recv(descriptor, baseAddress.advanced(by: received), length - received, 0)
        if count < 0 {
          if errno == EINTR { continue }
          throw socketError(errno)
        }
        guard count > 0 else { throw socketError(ECONNRESET) }
        received += count
      }
    }
    return result
  }

  func receiveFramedRecord() throws -> Data {
    var header = [UInt8](repeating: 0, count: 4)
    try header.withUnsafeMutableBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { throw RemoteError.invalidRecord }
      var received = 0
      while received < 4 {
        let count = recv(descriptor, baseAddress.advanced(by: received), 4 - received, 0)
        if count < 0 {
          if errno == EINTR { continue }
          throw socketError(errno)
        }
        guard count > 0 else { throw socketError(ECONNRESET) }
        received += count
      }
    }
    let length = Int(
      UInt32(header[0]) << 24 | UInt32(header[1]) << 16
        | UInt32(header[2]) << 8 | UInt32(header[3]))
    guard length >= 17, length <= RecordCipher.maximumPlaintextBytes + 16 else {
      throw RemoteError.invalidRecord
    }
    var record = Data(count: length + 4)
    try record.withUnsafeMutableBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { throw RemoteError.invalidRecord }
      _ = header.withUnsafeBytes { headerBytes in
        memcpy(baseAddress, headerBytes.baseAddress!, 4)
      }
      var received = 0
      while received < length {
        let count = recv(
          descriptor, baseAddress.advanced(by: 4 + received), length - received, 0)
        if count < 0 {
          if errno == EINTR { continue }
          throw socketError(errno)
        }
        guard count > 0 else { throw socketError(ECONNRESET) }
        received += count
      }
    }
    return record
  }

  /// Writes one plaintext Hello message to the socket.
  public func sendHello(_ hello: Hello) throws {
    try sendAll(hello.encoded())
  }

  /// Reads and decodes one plaintext Hello message from the socket.
  public func receiveHello() throws -> Hello {
    try Hello.decode(receiveExactly(102))
  }

  /// Closes the owned descriptor once. Safe to call repeatedly.
  public func close() {
    isClosed.withLock { closed in
      guard !closed else { return }
      closed = true
      _ = shutdown(descriptor, SHUT_RDWR)
    }
  }

  /// Checks for an orderly peer close without consuming pending bytes.
  public func isPeerDisconnected() -> Bool {
    isClosed.withLock { closed in
      guard !closed else { return true }
      var byte: UInt8 = 0
      let result = recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
      if result == 0 { return true }
      return result < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR
    }
  }

  /// Opens a bound TCP connection to an IPv4 peer.
  public static func connect(
    host: String, port: UInt16, interface: LinkInterface,
    timeout: TimeInterval = 3
  ) throws -> SocketTransport {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw socketError()
    }
    let transport = SocketTransport(fd: fd, interface: interface)
    do {
      try transport.configureTCP()
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = port.bigEndian
      guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
        throw RemoteError.invalidBeacon
      }
      let originalFlags = fcntl(fd, F_GETFL)
      guard originalFlags >= 0, fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
        throw socketError()
      }
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      if result != 0 {
        let connectError = errno
        guard connectError == EINPROGRESS || connectError == EWOULDBLOCK || connectError == EINTR
        else { throw socketError(connectError) }
        try waitForConnect(fd: fd, timeout: timeout)
      }
      guard fcntl(fd, F_SETFL, originalFlags & ~O_NONBLOCK) == 0 else { throw socketError() }
      return transport
    } catch {
      transport.close()
      throw error
    }
  }

  static func waitForConnect(
    fd: Int32, timeout: TimeInterval
  ) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
    while true {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { throw socketError(ETIMEDOUT) }
      var descriptors = [pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)]
      let milliseconds = Int32(min(Double(Int32.max), max(1, ceil(remaining * 1000))))
      let result = Darwin.poll(&descriptors, nfds_t(descriptors.count), milliseconds)
      if result == 0 { throw socketError(ETIMEDOUT) }
      if result < 0 {
        if errno == EINTR { continue }
        throw socketError()
      }
      let events = descriptors[0].revents
      if events & Int16(POLLERR | POLLHUP | POLLNVAL | POLLOUT) == 0 { continue }
      var socketErrorCode: Int32 = 0
      var length = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketErrorCode, &length) == 0 else {
        throw socketError()
      }
      if socketErrorCode != 0 { throw socketError(socketErrorCode) }
      if events & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { throw socketError(ECONNABORTED) }
      return
    }
  }
}

private func socketError(_ code: Int32 = errno) -> NSError {
  NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

import Darwin
import Foundation

/// Owns one connected BSD socket and serializes writes to its byte stream.
public final class SocketTransport {
  private let descriptor: Int32
  private let sendLock = NSLock()
  private let closeLock = NSLock()
  private let interfaceIndex: UInt32
  private var isClosed = false

  /// Takes ownership of an already-created socket descriptor.
  public init(fd: Int32, interface: LinkInterface) {
    descriptor = fd
    interfaceIndex = if_nametoindex(interface.name)
  }

  /// Returns the connected peer's IPv4 address when available.
  public var remoteAddress: String? {
    closeLock.lock()
    defer { closeLock.unlock() }
    guard !isClosed else { return nil }
    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getpeername(descriptor, $0, &length)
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

  deinit {
    close()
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
    sendLock.lock()
    defer { sendLock.unlock() }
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
    var result = Data()
    result.reserveCapacity(length)
    while result.count < length {
      var buffer = [UInt8](repeating: 0, count: length - result.count)
      let count = recv(descriptor, &buffer, buffer.count, 0)
      if count < 0 {
        if errno == EINTR {
          continue
        }
        throw socketError(errno)
      }
      guard count > 0 else {
        throw socketError(ECONNRESET)
      }
      result.append(contentsOf: buffer.prefix(count))
    }
    return result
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
    closeLock.lock()
    defer { closeLock.unlock() }
    guard !isClosed else {
      return
    }
    isClosed = true
    Darwin.close(descriptor)
  }

  /// Opens a bound TCP connection to an IPv4 peer.
  public static func connect(
    host: String, port: UInt16, interface: LinkInterface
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
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      guard result == 0 else {
        throw socketError()
      }
      return transport
    } catch {
      transport.close()
      throw error
    }
  }
}

private func socketError(_ code: Int32 = errno) -> NSError {
  NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

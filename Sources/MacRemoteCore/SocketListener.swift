import Darwin
import Foundation

/// Owns a TCP listener bound to the selected network interface.
public final class TCPListener {
  private let descriptor: Int32
  private let interface: LinkInterface
  private let closeLock = NSLock()
  private var isClosed = false

  /// Creates a listener on the requested TCP port and network interface.
  public init(interface: LinkInterface, port: UInt16 = Discovery.tcpPort) throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw listenerError()
    }
    var index = interface.index
    guard index != 0 else {
      Darwin.close(fd)
      throw listenerError(ENXIO)
    }
    var reuse: Int32 = 1
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: in_addr_t(0))
    guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(4)) == 0,
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(4)) == 0
    else {
      let error = listenerError()
      Darwin.close(fd)
      throw error
    }
    let bindResult = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindResult == 0 else {
      let error = listenerError()
      Darwin.close(fd)
      throw error
    }
    guard Darwin.listen(fd, 8) == 0 else {
      let error = listenerError()
      Darwin.close(fd)
      throw error
    }
    descriptor = fd
    self.interface = interface
  }

  deinit {
    close()
    Darwin.close(descriptor)
  }

  /// Accepts one peer and returns a configured transport that owns the accepted socket.
  public func accept() throws -> SocketTransport {
    var fd: Int32
    while true {
      closeLock.lock()
      let closed = isClosed
      closeLock.unlock()
      guard !closed else { throw listenerError(ECANCELED) }
      var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      let pollResult = Darwin.poll(&pollDescriptor, 1, 250)
      if pollResult == 0 { continue }
      if pollResult < 0 {
        if errno == EINTR { continue }
        throw listenerError(errno)
      }
      var address = sockaddr()
      var length = socklen_t(MemoryLayout<sockaddr>.size)
      fd = Darwin.accept(descriptor, &address, &length)
      if fd >= 0 {
        break
      }
      if errno == EINTR {
        continue
      }
      closeLock.lock()
      let wasClosed = isClosed
      closeLock.unlock()
      if wasClosed { throw listenerError(ECANCELED) }
      if errno == ECONNABORTED || errno == EAGAIN || errno == EWOULDBLOCK {
        continue
      }
      throw listenerError(errno)
    }
    let transport = SocketTransport(fd: fd, interface: interface)
    do {
      try transport.configureTCP()
      return transport
    } catch {
      transport.close()
      throw error
    }
  }

  /// Closes the listener descriptor once. Safe to call repeatedly.
  public func close() {
    closeLock.lock()
    defer { closeLock.unlock() }
    guard !isClosed else {
      return
    }
    isClosed = true
    _ = shutdown(descriptor, SHUT_RDWR)
  }
}

private func listenerError(_ code: Int32 = errno) -> NSError {
  NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

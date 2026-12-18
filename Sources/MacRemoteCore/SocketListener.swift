import Darwin
import Foundation
import Synchronization

/// Owns a TCP listener bound to the selected network interface.
public final class TCPListener {
  private let descriptor: Int32
  private let wakePipe: (read: Int32, write: Int32)
  private let interface: LinkInterface
  /// Held for each accept attempt, so `close` waits before releasing the descriptors.
  private let acceptLock = Mutex(())
  private let isClosed = Mutex(false)

  private enum AcceptStep {
    case retry
    case finished(SocketTransport?)
  }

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
    guard let localAddress = interface.ipv4Address(),
      inet_pton(AF_INET, localAddress, &address.sin_addr) == 1
    else {
      Darwin.close(fd)
      throw listenerError(ENETUNREACH)
    }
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
    let currentFlags = fcntl(fd, F_GETFL)
    guard currentFlags >= 0, fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK) == 0 else {
      let error = listenerError()
      Darwin.close(fd)
      throw error
    }
    var wakeFDs: [Int32] = [0, 0]
    guard pipe(&wakeFDs) == 0 else {
      let error = listenerError()
      Darwin.close(fd)
      throw error
    }
    let readFlags = fcntl(wakeFDs[0], F_GETFL)
    let writeFlags = fcntl(wakeFDs[1], F_GETFL)
    guard readFlags >= 0, writeFlags >= 0,
      fcntl(wakeFDs[0], F_SETFL, readFlags | O_NONBLOCK) == 0,
      fcntl(wakeFDs[1], F_SETFL, writeFlags | O_NONBLOCK) == 0 else {
      let error = listenerError()
      Darwin.close(fd)
      Darwin.close(wakeFDs[0])
      Darwin.close(wakeFDs[1])
      throw error
    }
    descriptor = fd
    wakePipe = (wakeFDs[0], wakeFDs[1])
    self.interface = interface
  }

  deinit {
    close()
  }

  /// Accepts one peer and returns a configured transport that owns the accepted socket.
  public func accept() throws -> SocketTransport {
    try acceptUntil(nil)!
  }

  /// Accepts one interface-local peer, or returns nil when the short polling deadline expires.
  public func accept(timeout: TimeInterval) throws -> SocketTransport? {
    try acceptUntil(ProcessInfo.processInfo.systemUptime + max(0, timeout))
  }

  private func acceptUntil(_ deadline: TimeInterval?) throws -> SocketTransport? {
    while true {
      let step = try acceptLock.withLock { _ in try acceptOnce(deadline) }
      if case .finished(let transport) = step { return transport }
    }
  }

  private func acceptOnce(_ deadline: TimeInterval?) throws -> AcceptStep {
    let closed = isClosed.withLock { $0 }
    let listenerFD = descriptor
    guard !closed else { throw listenerError(ECANCELED) }
    var pollDescriptors = [
      pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0),
      pollfd(fd: wakePipe.read, events: Int16(POLLIN), revents: 0),
    ]
    let timeout: Int32
    if let deadline {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { return .finished(nil) }
      timeout = Int32(min(250, max(1, ceil(remaining * 1000))))
    } else {
      timeout = 250
    }
    let pollResult = Darwin.poll(&pollDescriptors, nfds_t(pollDescriptors.count), timeout)
    if pollResult == 0 {
      if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return .finished(nil) }
      return .retry
    }
    if pollResult < 0 {
      if errno == EINTR { return .retry }
      throw listenerError(errno)
    }
    if pollDescriptors[1].revents & Int16(POLLIN) != 0 {
      throw listenerError(ECANCELED)
    }
    let socketEvents = pollDescriptors[0].revents
    if socketEvents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
      var socketErrorCode: Int32 = 0
      var length = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(listenerFD, SOL_SOCKET, SO_ERROR, &socketErrorCode, &length) == 0 else {
        throw listenerError()
      }
      throw listenerError(Self.pollFailureCode(
        revents: socketEvents, socketError: socketErrorCode))
    }
    guard pollDescriptors[0].revents & Int16(POLLIN) != 0 else { return .retry }
    var address = sockaddr()
    var length = socklen_t(MemoryLayout<sockaddr>.size)
    let acceptedFD = Darwin.accept(listenerFD, &address, &length)
    if acceptedFD >= 0 {
      let acceptedFlags = fcntl(acceptedFD, F_GETFL)
      guard acceptedFlags >= 0,
        fcntl(acceptedFD, F_SETFL, acceptedFlags & ~O_NONBLOCK) == 0 else {
        let error = listenerError()
        Darwin.close(acceptedFD)
        throw error
      }
      let transport = SocketTransport(fd: acceptedFD, interface: interface)
      guard let remoteAddress = transport.remoteAddress else {
        transport.close()
        return .retry
      }
      var remoteIPv4 = in_addr()
      guard inet_pton(AF_INET, remoteAddress, &remoteIPv4) == 1,
        interface.accepts(
          sourceInterfaceIndex: interface.index, sourceAddress: remoteIPv4)
      else {
        transport.close()
        return .retry
      }
      do {
        try transport.configureTCP()
        return .finished(transport)
      } catch {
        transport.close()
        throw error
      }
    }
    if errno == EINTR {
      return .retry
    }
    let acceptError = errno
    let wasClosed = isClosed.withLock { $0 }
    if wasClosed { throw listenerError(ECANCELED) }
    if acceptError == ECONNABORTED || acceptError == EAGAIN || acceptError == EWOULDBLOCK {
      return .retry
    }
    throw listenerError(acceptError)
  }

  static func pollFailureCode(revents: Int16, socketError: Int32) -> Int32 {
    socketError != 0 ? socketError :
      (revents & Int16(POLLNVAL) != 0 ? EBADF : EIO)
  }

  /// Closes the listener descriptor once. Safe to call repeatedly.
  public func close() {
    let alreadyClosed = isClosed.withLock { closed in
      defer { closed = true }
      return closed
    }
    guard !alreadyClosed else { return }
    var byte: UInt8 = 1
    _ = write(wakePipe.write, &byte, 1)
    acceptLock.withLock { _ in
      _ = shutdown(descriptor, SHUT_RDWR)
      Darwin.close(descriptor)
      Darwin.close(wakePipe.read)
      Darwin.close(wakePipe.write)
    }
  }
}

private func listenerError(_ code: Int32 = errno) -> NSError {
  NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

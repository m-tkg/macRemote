import Foundation
import Synchronization

/// Sends and receives authenticated records over an owned socket transport.
public final class RecordConnection {
  private let cipher: RecordCipher
  private let socket: SocketTransport
  /// Held across sealing and writing so the nonce order matches the wire order.
  private let sendLock = Mutex(())

  /// Creates a record stream using the directional keys for this connection.
  public init(socket: SocketTransport, cipher: RecordCipher) {
    self.socket = socket
    self.cipher = cipher
  }

  /// Encrypts and writes a record without allowing counter and wire order to diverge.
  public func send(_ channel: RecordChannel, _ payload: Data) throws {
    try sendLock.withLock { _ in
      let record = try cipher.seal(channel: channel, payload: payload)
      try socket.sendAll(record)
    }
  }

  /// Reads, validates, and decrypts one framed record, closing on any malformed packet.
  public func receive() throws -> (RecordChannel, Data) {
    do {
      return try cipher.open(socket.receiveFramedRecord())
    } catch {
      socket.close()
      throw error
    }
  }
}

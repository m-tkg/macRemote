import Foundation

/// Sends and receives authenticated records over an owned socket transport.
public final class RecordConnection {
  private let cipher: RecordCipher
  private let socket: SocketTransport
  private let sendLock = NSLock()

  /// Creates a record stream using the directional keys for this connection.
  public init(socket: SocketTransport, cipher: RecordCipher) {
    self.socket = socket
    self.cipher = cipher
  }

  /// Encrypts and writes a record without allowing counter and wire order to diverge.
  public func send(_ channel: RecordChannel, _ payload: Data) throws {
    sendLock.lock()
    defer { sendLock.unlock() }
    let record = try cipher.seal(channel: channel, payload: payload)
    try socket.sendAll(record)
  }

  /// Reads, validates, and decrypts one framed record, closing on any malformed packet.
  public func receive() throws -> (RecordChannel, Data) {
    do {
      let header = try socket.receiveExactly(4)
      let bytes = Array(header)
      let length =
        UInt32(bytes[0]) << 24
        | UInt32(bytes[1]) << 16
        | UInt32(bytes[2]) << 8
        | UInt32(bytes[3])
      guard length >= 17, length <= 4 * 1024 * 1024 + 16 else {
        throw RemoteError.invalidRecord
      }
      let payload = try socket.receiveExactly(Int(length))
      return try cipher.open(header + payload)
    } catch {
      socket.close()
      throw error
    }
  }
}

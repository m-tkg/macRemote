import CryptoKit
import Foundation

/// Identifies the payload type inside an encrypted record.
public enum RecordChannel: UInt8 {

  /// Authenticated protocol control messages.
  case control = 0

  /// Screen video payloads reserved for the next project stage.
  case video = 1

  /// Input payloads reserved for the next project stage.
  case input = 2

  /// Clipboard payloads reserved for a later project stage.
  case clipboard = 3
}

/// Encrypts and authenticates framed AES-GCM records with directional counters.
public final class RecordCipher {
  private let sendKey: SymmetricKey
  private let receiveKey: SymmetricKey
  private var sendCount: UInt64 = 0
  private var receiveCount: UInt64 = 0
  private let sendLock = NSLock()
  private let receiveLock = NSLock()

  /// Creates a cipher with independent 32-byte directional keys.
  public init(sendKey: Data, receiveKey: Data) {
    self.sendKey = SymmetricKey(data: sendKey)
    self.receiveKey = SymmetricKey(data: receiveKey)
  }

  /// Encrypts a channel and payload into a length-prefixed record.
  public func seal(channel: RecordChannel, payload: Data) throws -> Data {
    sendLock.lock()
    defer { sendLock.unlock() }
    guard payload.count + 1 <= 4 * 1024 * 1024 else {
      throw RemoteError.invalidRecord
    }

    var plaintext = Data([channel.rawValue])
    plaintext.append(payload)
    let box = try AES.GCM.seal(plaintext, using: sendKey, nonce: nonce(sendCount))
    sendCount &+= 1

    var record = Data()
    record.appendBE(UInt32(box.ciphertext.count + box.tag.count))
    record.append(box.ciphertext)
    record.append(box.tag)
    return record
  }

  /// Decrypts a record and rejects invalid lengths, channels, or authentication tags.
  public func open(_ data: Data) throws -> (RecordChannel, Data) {
    receiveLock.lock()
    defer { receiveLock.unlock() }

    let bytes = Array(data)
    guard bytes.count >= 21, bytes.count <= 4 * 1024 * 1024 + 20 else {
      throw RemoteError.invalidRecord
    }
    let length =
      UInt32(bytes[0]) << 24
      | UInt32(bytes[1]) << 16
      | UInt32(bytes[2]) << 8
      | UInt32(bytes[3])
    guard Int(length) == bytes.count - 4 else {
      throw RemoteError.invalidRecord
    }

    let tagStart = bytes.count - 16
    let ciphertext = Data(bytes[4..<tagStart])
    let tag = Data(bytes[tagStart..<bytes.count])
    let box = try AES.GCM.SealedBox(
      nonce: nonce(receiveCount), ciphertext: ciphertext, tag: tag)
    let plaintext = try AES.GCM.open(box, using: receiveKey)
    guard let channelByte = plaintext.first,
      let channel = RecordChannel(rawValue: channelByte)
    else {
      throw RemoteError.invalidRecord
    }
    receiveCount &+= 1
    return (channel, Data(plaintext.dropFirst()))
  }

  private func nonce(_ counter: UInt64) -> AES.GCM.Nonce {
    var nonceBytes = Data(repeating: 0, count: 4)
    var bigEndianCounter = counter.bigEndian
    withUnsafeBytes(of: &bigEndianCounter) { bytes in
      nonceBytes.append(contentsOf: bytes)
    }
    return try! AES.GCM.Nonce(data: nonceBytes)
  }
}

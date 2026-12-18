import CryptoKit
import Foundation
import Synchronization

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

  /// Uncompressed PCM audio payloads.
  case audio = 4
}

/// Encrypts and authenticates framed AES-GCM records with directional counters.
public final class RecordCipher {
  /// Maximum encrypted record plaintext, including its one-byte channel identifier.
  public static let maximumPlaintextBytes = 4 * 1024 * 1024
  /// Maximum channel payload after reserving one byte for the channel identifier.
  public static let maximumPayloadBytes = maximumPlaintextBytes - 1
  private let sendKey: SymmetricKey
  private let receiveKey: SymmetricKey
  /// Records sealed so far; also the next send nonce.
  private let sendCount = Mutex<UInt64>(0)
  /// Records opened so far; also the next expected receive nonce.
  private let receiveCount = Mutex<UInt64>(0)

  /// Creates a cipher with independent 32-byte directional keys.
  public init(sendKey: Data, receiveKey: Data) {
    self.sendKey = SymmetricKey(data: sendKey)
    self.receiveKey = SymmetricKey(data: receiveKey)
  }

  /// Encrypts a channel and payload into a length-prefixed record.
  public func seal(channel: RecordChannel, payload: Data) throws -> Data {
    guard payload.count <= Self.maximumPayloadBytes else {
      throw RemoteError.invalidRecord
    }

    var plaintext = Data([channel.rawValue])
    plaintext.append(payload)
    let box = try sendCount.withLock { count in
      let box = try AES.GCM.seal(plaintext, using: sendKey, nonce: nonce(count))
      count &+= 1
      return box
    }

    var record = Data()
    record.appendBE(UInt32(box.ciphertext.count + box.tag.count))
    record.append(box.ciphertext)
    record.append(box.tag)
    return record
  }

  /// Decrypts a record and rejects invalid lengths, channels, or authentication tags.
  public func open(_ data: Data) throws -> (RecordChannel, Data) {
    guard data.count >= 21, data.count <= Self.maximumPlaintextBytes + 20 else {
      throw RemoteError.invalidRecord
    }
    let length: UInt32 = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> UInt32 in
      let a = UInt32(bytes[0]) << 24
      let b = UInt32(bytes[1]) << 16
      let c = UInt32(bytes[2]) << 8
      let d = UInt32(bytes[3])
      return a | b | c | d
    }
    guard Int(length) == data.count - 4 else {
      throw RemoteError.invalidRecord
    }

    let tagStart = data.count - 16
    let recordStart = data.startIndex
    let ciphertext = data[(recordStart + 4)..<(recordStart + tagStart)]
    let tag = data[(recordStart + tagStart)..<data.endIndex]
    // The counter advances only when a record authenticates, so a forged record cannot
    // desynchronize the stream.
    return try receiveCount.withLock { count in
      let box = try AES.GCM.SealedBox(nonce: nonce(count), ciphertext: ciphertext, tag: tag)
      let plaintext = try AES.GCM.open(box, using: receiveKey)
      guard let channelByte = plaintext.first,
        let channel = RecordChannel(rawValue: channelByte)
      else {
        throw RemoteError.invalidRecord
      }
      count &+= 1
      return (channel, plaintext.dropFirst())
    }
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

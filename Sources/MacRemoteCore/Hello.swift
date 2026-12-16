import Foundation

/// The fixed-size plaintext Hello exchanged before key confirmation.
public struct Hello: Equatable {

  /// Protocol version announced by this peer.
  public let proto: UInt16

  /// Static and ephemeral Curve25519 public keys and the 32-byte random nonce.
  public let staticKey: Data
  public let ephemeralKey: Data
  public let nonce: Data

  /// Creates a Hello from fixed-size public keys and nonce bytes.
  public init(proto: UInt16 = protocolVersion, staticKey: Data, ephemeralKey: Data, nonce: Data)
    throws
  {
    guard staticKey.count == 32, ephemeralKey.count == 32, nonce.count == 32 else {
      throw RemoteError.invalidHello
    }
    self.proto = proto
    self.staticKey = staticKey
    self.ephemeralKey = ephemeralKey
    self.nonce = nonce
  }

  /// Encodes the 102-byte MRM1 Hello packet.
  public func encoded() -> Data {
    var d = Data("MRM1".utf8)
    d.appendBE(proto)
    d.append(staticKey)
    d.append(ephemeralKey)
    d.append(nonce)
    return d
  }

  /// Decodes an MRM1 Hello packet and validates its fixed field sizes.
  public static func decode(_ data: Data) throws -> Hello {
    let bytes = Array(data)
    guard bytes.count == 102, Array(bytes[0..<4]) == Array("MRM1".utf8) else {
      throw RemoteError.invalidHello
    }
    let version = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
    return try Hello(
      proto: version,
      staticKey: Data(bytes[6..<38]),
      ephemeralKey: Data(bytes[38..<70]),
      nonce: Data(bytes[70..<102]))
  }

  /// Throws when the peer advertises another protocol version.
  public func validateVersion() throws {
    guard proto == protocolVersion else { throw RemoteError.versionMismatch }
  }
}

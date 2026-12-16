import Foundation

/// A JSON discovery beacon broadcast on the selected interface.
public struct Beacon: Codable, Equatable {

  /// Discovery service identifier.
  public let svc: String

  /// Wire protocol version.
  public let proto: UInt16

  /// Peer role, visible name, and Base64 static public key.
  public let role: String
  public let name: String
  public let key: String

  /// Whether the peer can accept a connection.
  public let ready: Bool

  /// Creates a beacon with a 32-byte static public key.
  public init(
    proto: UInt16 = protocolVersion, role: String, name: String, key: Data, ready: Bool = true
  ) {
    self.svc = "macRemote"
    self.proto = proto
    self.role = role
    self.name = name
    self.key = key.base64EncodedString()
    self.ready = ready
  }

  /// Checks service, key size, peer name, and self-origin constraints.
  public func validate(ownKey: Data? = nil, sourceIsLocal: Bool = false) throws {
    guard svc == "macRemote", let k = Data(base64Encoded: key), k.count == 32,
      (1...64).contains(name.count),
      role == "main" || role == "secondary",
      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      k != ownKey, !sourceIsLocal
    else { throw RemoteError.invalidBeacon }
  }
}

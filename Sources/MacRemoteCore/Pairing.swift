import Foundation

/// A peer identity retained after both users approve the SAS.
public struct PairedPeer: Codable, Equatable {

  /// Static public key bytes for the peer.
  public let key: Data

  /// Expected role of the stored peer.
  public let role: String

  /// Last advertised peer name.
  public let name: String

  /// Creates a stored peer record.
  public init(key: Data, role: String, name: String) {
    self.key = key
    self.role = role
    self.name = name
  }
}

/// Performs the Hello exchange, key confirmation, peer-state sync, and SAS approval.
public enum Pairing {

  /// Authenticates a peer and persists its static key after mutual approval if needed.
  public static func authenticate(
    socket: SocketTransport,
    identity: HandshakeIdentity,
    role: String,
    approve: (String) -> Bool,
    peerNameForKey: ((Data) -> String?)? = nil,
    expectedPeerKey: Data? = nil,
    service: String = "com.mtkg.macRemote.peer",
    identityStore: IdentityStoreProtocol = IdentityStoreProvider.current,
    onAuthenticatedPeerKey: ((Data) -> Void)? = nil
  ) throws -> (RecordConnection, String) {
    do {
      let (localHello, ephemeralPrivateKey) = try identity.makeHello()
      try socket.sendHello(localHello)
      let remoteHello = try socket.receiveHello()
      try remoteHello.validateVersion()
      if let expectedPeerKey, expectedPeerKey != remoteHello.staticKey {
        throw RemoteError.authenticationFailed
      }
      let keys = try identity.derive(
        local: localHello,
        localEphemeral: ephemeralPrivateKey,
        remote: remoteHello,
        role: role)
      let sendKey = role == "main" ? keys.m2s : keys.s2m
      let receiveKey = role == "main" ? keys.s2m : keys.m2s
      let connection = RecordConnection(
        socket: socket,
        cipher: RecordCipher(sendKey: sendKey, receiveKey: receiveKey))

      try connection.send(.control, ControlMessage.confirm.encoded)
      guard try receiveControl(connection) == .confirm else {
        throw RemoteError.authenticationFailed
      }

      let storedPeers = try loadPeers(service: service, identityStore: identityStore)
      let alreadyPaired = storedPeers.contains {
        $0.key == remoteHello.staticKey && $0.role != role
      }
      try connection.send(.control, ControlMessage.peerState(alreadyPaired).encoded)
      guard case .peerState(let peerAlreadyPaired) = try receiveControl(connection) else {
        throw RemoteError.authenticationFailed
      }

      if !alreadyPaired || !peerAlreadyPaired {
        guard approve(keys.sas) else {
          try? connection.send(.control, ControlMessage.reject.encoded)
          _ = try? receiveControl(connection)
          throw RemoteError.authenticationFailed
        }
        try connection.send(.control, ControlMessage.approve.encoded)
        guard try receiveControl(connection) == .approve else {
          throw RemoteError.authenticationFailed
        }
        let peerName = peerNameForKey?(remoteHello.staticKey) ?? "peer"
        try savePeer(
          PairedPeer(
            key: remoteHello.staticKey,
            role: role == "main" ? "secondary" : "main",
            name: peerName),
          replacing: storedPeers,
          service: service,
          identityStore: identityStore)
      }
      onAuthenticatedPeerKey?(remoteHello.staticKey)
      return (connection, keys.sas)
    } catch {
      socket.close()
      throw error
    }
  }

  /// Removes all paired peers from the supplied service.
  public static func forget(
    service: String = "com.mtkg.macRemote.peer",
    identityStore: IdentityStoreProtocol = IdentityStoreProvider.current
  ) throws {
    try identityStore.delete(service: service)
  }

  private static func loadPeers(
    service: String, identityStore: IdentityStoreProtocol
  ) throws -> [PairedPeer] {
    guard let data = try identityStore.load(service: service) else {
      return []
    }
    return try JSONDecoder().decode([PairedPeer].self, from: data)
  }

  private static func savePeer(
    _ peer: PairedPeer, replacing peers: [PairedPeer], service: String,
    identityStore: IdentityStoreProtocol
  ) throws {
    var updated = peers
    updated.removeAll { $0.key == peer.key }
    updated.append(peer)
    try identityStore.save(try JSONEncoder().encode(updated), service: service)
  }

  private static func receiveControl(_ connection: RecordConnection) throws -> ControlMessage {
    let (channel, payload) = try connection.receive()
    guard channel == .control else {
      throw RemoteError.invalidRecord
    }
    return try ControlMessage.decode(payload)
  }
}

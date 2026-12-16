/// Errors raised when a macRemote packet or peer fails protocol validation.
public enum RemoteError: Error, Equatable {

  /// The Hello packet failed validation.
  case invalidHello

  /// The peer advertises an unsupported wire version.
  case versionMismatch

  /// A beacon failed field or source validation.
  case invalidBeacon

  /// A record failed framing, counter, channel, or authentication checks.
  case invalidRecord

  /// Peer authentication or user approval failed.
  case authenticationFailed

  /// The authenticated peer explicitly requested session shutdown.
  case peerRequestedDisconnect
}

/// Current MRM wire protocol version.
public let protocolVersion: UInt16 = 1

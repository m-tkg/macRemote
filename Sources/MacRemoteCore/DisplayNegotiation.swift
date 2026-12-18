import Foundation

public struct DisplaySelectionDecision: Equatable {
  public let selection: DisplaySelection
  public let releaseAllKeys: Bool
  public let shouldSend: Bool
}

public struct InitialVideoSettings: Equatable {
  public let compression: TileCompression
  public let bitRateMbps: UInt32
  public let maximumInFlight: UInt8
  private init(validatedCompression compression: TileCompression, bitRateMbps: UInt32, maximumInFlight: UInt8) {
    self.compression = compression; self.bitRateMbps = bitRateMbps; self.maximumInFlight = maximumInFlight
  }
  public static let fallback = InitialVideoSettings(validatedCompression: .lz4, bitRateMbps: 50, maximumInFlight: 3)
  public init(compression: TileCompression, bitRateMbps: UInt32, maximumInFlight: UInt8) throws {
    guard compression != .automatic, [0, 20, 50, 100].contains(bitRateMbps),
      (1...3).contains(maximumInFlight) else { throw RemoteError.invalidRecord }
    self.compression = compression
    self.bitRateMbps = bitRateMbps
    self.maximumInFlight = maximumInFlight
  }
}

/// Shared Main/Secondary display negotiation rules used during initial setup and hotplug.
public enum DisplayNegotiation {
  public static func decision(
    list: DisplayList, previous: DisplayPreference?, current: DisplaySelection?, isInitial: Bool
  ) -> DisplaySelectionDecision {
    if isInitial {
      return DisplaySelectionDecision(
        selection: DisplaySelectionResolver.initial(from: list, previous: previous),
        releaseAllKeys: false, shouldSend: true)
    }
    guard let current else {
      return DisplaySelectionDecision(
        selection: DisplaySelectionResolver.initial(from: list, previous: previous),
        releaseAllKeys: false, shouldSend: true)
    }
    let resolved = DisplaySelectionResolver.valid(current, in: list)
    let changed = resolved != current
    return DisplaySelectionDecision(
      selection: resolved, releaseAllKeys: changed, shouldSend: changed)
  }

  public static func send(
    _ decision: DisplaySelectionDecision, over connection: RecordConnection,
    videoSettings: InitialVideoSettings,
    audioEnabled: Bool? = nil,
    timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds
  ) throws {
    guard decision.shouldSend else { return }
    if decision.releaseAllKeys {
      try connection.send(.input, InputEvent.allKeysUp(timestamp: timestamp).encoded)
    }
    try connection.send(.control, ControlMessage.setCompression(
      videoSettings.compression, bitRateMbps: videoSettings.bitRateMbps,
      maximumInFlight: videoSettings.maximumInFlight).encoded)
    if let audioEnabled {
      try connection.send(.control, ControlMessage.setAudioEnabled(audioEnabled).encoded)
    }
    try connection.send(.control, ControlMessage.selectDisplay(decision.selection).encoded)
  }

  /// Waits through setup traffic, replying to heartbeat probes and ignoring stale input.
  public static func receiveSetup(over connection: RecordConnection) throws
    -> (selection: DisplaySelection, videoSettings: InitialVideoSettings, audioEnabled: Bool)
  {
    var videoSettings: InitialVideoSettings?
    var audioEnabled = true
    while true {
      let (channel, payload) = try connection.receive()
      if channel == .input {
        _ = try InputEvent.decode(payload)
        continue
      }
      guard channel == .control else { throw RemoteError.invalidRecord }
      switch try ControlMessage.decode(payload) {
      case .ping(let value):
        try connection.send(.control, ControlMessage.pong(value).encoded)
      case .pong:
        continue
      case .setCompression(let compression, let bitRate, let maximumInFlight):
        videoSettings = try InitialVideoSettings(
          compression: compression, bitRateMbps: bitRate, maximumInFlight: maximumInFlight)
      case .setAudioEnabled(let enabled):
        audioEnabled = enabled
      case .selectDisplay(let selection):
        guard let videoSettings else { throw RemoteError.invalidRecord }
        return (selection, videoSettings, audioEnabled)
      case .bye:
        throw RemoteError.peerRequestedDisconnect
      default:
        continue
      }
    }
  }
}

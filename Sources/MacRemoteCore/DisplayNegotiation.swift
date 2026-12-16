import Foundation

public struct DisplaySelectionDecision: Equatable {
  public let selection: DisplaySelection
  public let releaseAllKeys: Bool
  public let shouldSend: Bool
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
    timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds
  ) throws {
    guard decision.shouldSend else { return }
    if decision.releaseAllKeys {
      try connection.send(.input, InputEvent.allKeysUp(timestamp: timestamp).encoded)
    }
    try connection.send(.control, ControlMessage.selectDisplay(decision.selection).encoded)
  }

  /// Waits through setup traffic, replying to heartbeat probes and ignoring stale input.
  public static func receiveSelection(over connection: RecordConnection) throws -> DisplaySelection {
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
      case .selectDisplay(let selection):
        return selection
      case .bye:
        throw RemoteError.peerRequestedDisconnect
      default:
        continue
      }
    }
  }
}

import Foundation

public struct NoticePayload: Equatable, Codable {
  public let key: String
  public let arguments: [String]

  public init(key: String, arguments: [String] = []) {
    self.key = key
    self.arguments = arguments
  }
}

/// Authenticated control packets exchanged over the control channel.
public enum ControlMessage: Equatable {

  /// Confirms that the peer derived the matching record keys.
  case confirm

  /// Approves the displayed SAS.
  case approve

  /// Rejects the displayed SAS.
  case reject

  /// Reports whether this side has the remote static key stored.
  case peerState(Bool)

  /// Starts one measured round trip.
  case ping(UInt64)

  /// Completes a measured round trip.
  case pong(UInt64)

  /// Closes the authenticated session with a reason.
  case bye(String)

  /// Ends a video throughput measurement interval.
  case throughputEnd

  /// Returns the number of video payload bytes received.
  case throughputBytes(UInt64)

  /// Announces the dimensions and fixed pixel format of a screen stream.
  case streamStart(StreamStart)

  /// Acknowledges that a complete video frame was displayed.
  case frameAck(UInt32)

  /// Reports the sender's capture-to-acknowledgement interval.
  case videoStatistics(fpsMilli: UInt32, medianNanoseconds: UInt64, p95Nanoseconds: UInt64)
  case displayRequest(DisplayRequest)
  case notice(NoticePayload)
  case displayList(DisplayList)
  case selectDisplay(DisplaySelection)
  case inputApplied(UInt64)
  case inputSequence(UInt64)
  case setCompression(TileCompression, bitRateMbps: UInt32, maximumInFlight: UInt8)
  case requestKeyframe
  case setAudioEnabled(Bool)
  /// Sent by Main right after pairing to end the session the Secondary is already in.
  case takeover

  /// The `bye` reason sent to a peer whose session ends because another device took over.
  public static let takeoverByeReason = "takeover"

  public static func notice(_ key: String, arguments: [String] = []) -> ControlMessage {
    .notice(NoticePayload(key: key, arguments: arguments))
  }

  /// Encodes a control packet as its type byte followed by its payload.
  public var encoded: Data {
    var data: Data
    switch self {
    case .confirm:
      data = Data([0])
    case .approve:
      data = Data([1])
    case .reject:
      data = Data([2])
    case .ping(let value):
      data = Data([3])
      data.appendUInt64(value)
    case .pong(let value):
      data = Data([4])
      data.appendUInt64(value)
    case .bye(let reason):
      data = Data([5])
      data.append(Data(reason.utf8))
    case .peerState(let paired):
      data = Data([6, paired ? 1 : 0])
    case .throughputEnd:
      data = Data([7])
    case .throughputBytes(let count):
      data = Data([8])
      data.appendUInt64(count)
    case .streamStart(let start):
      data = Data([9])
      data.append(start.encoded)
    case .frameAck(let frame):
      data = Data([10])
      data.appendBE(frame)
    case .videoStatistics(let fpsMilli, let medianNanoseconds, let p95Nanoseconds):
      data = Data([11])
      data.appendBE(fpsMilli)
      data.appendUInt64(medianNanoseconds)
      data.appendUInt64(p95Nanoseconds)
    case .displayRequest(let request):
      data = Data([12])
      data.append(request.encoded)
    case .notice(let notice):
      data = Data([13])
      data.append(0xFF)
      var key = notice.key
      var arguments = Array(notice.arguments.prefix(16))
      func encodeBoundedNotice() -> Data? {
        try? JSONEncoder().encode(NoticePayload(key: key, arguments: arguments))
      }
      var payload = encodeBoundedNotice() ?? Data()
      while payload.count > 1024, !arguments.isEmpty {
        var last = arguments.removeLast()
        while payload.count > 1024, !last.isEmpty {
          last = String(last.prefix(last.count / 2))
          arguments.append(last)
          payload = encodeBoundedNotice() ?? Data(repeating: 0, count: 1025)
          arguments.removeLast()
        }
        if !last.isEmpty { arguments.append(last) }
        payload = encodeBoundedNotice() ?? Data(repeating: 0, count: 1025)
      }
      if payload.count > 1024 {
        repeat {
          key = String(key.prefix(max(0, key.count / 2)))
          payload = encodeBoundedNotice() ?? Data(repeating: 0, count: 1025)
        } while payload.count > 1024 && !key.isEmpty
      }
      data.append(payload.prefix(1024))
    case .displayList(let list):
      data = Data([14])
      data.append(list.encoded)
    case .selectDisplay(let selection):
      data = Data([15])
      data.append(selection.encoded)
    case .inputApplied(let sequence):
      data = Data([16])
      data.appendUInt64(sequence)
    case .inputSequence(let sequence):
      data = Data([17])
      data.appendUInt64(sequence)
    case .setCompression(let compression, let bitRateMbps, let maximumInFlight):
      data = Data([18, compression.rawValue])
      data.appendBE(bitRateMbps)
      data.append(maximumInFlight)
    case .requestKeyframe:
      data = Data([19])
    case .setAudioEnabled(let enabled):
      data = Data([20, enabled ? 1 : 0])
    case .takeover:
      data = Data([21])
    }
    return data
  }

  /// Decodes a control packet and rejects malformed payload lengths or types.
  public static func decode(_ data: Data) throws -> ControlMessage {
    let bytes = Array(data)
    guard let type = bytes.first else {
      throw RemoteError.invalidRecord
    }
    switch type {
    case 0 where bytes.count == 1:
      return .confirm
    case 1 where bytes.count == 1:
      return .approve
    case 2 where bytes.count == 1:
      return .reject
    case 3 where bytes.count == 9:
      return .ping(readUInt64(bytes, at: 1))
    case 4 where bytes.count == 9:
      return .pong(readUInt64(bytes, at: 1))
    case 5:
      guard let reason = String(bytes: bytes.dropFirst(), encoding: .utf8) else {
        throw RemoteError.invalidRecord
      }
      return .bye(reason)
    case 6 where bytes.count == 2 && bytes[1] == 0:
      return .peerState(false)
    case 6 where bytes.count == 2 && bytes[1] == 1:
      return .peerState(true)
    case 7 where bytes.count == 1:
      return .throughputEnd
    case 8 where bytes.count == 9:
      return .throughputBytes(readUInt64(bytes, at: 1))
    case 9:
      return .streamStart(try StreamStart.decode(Data(bytes.dropFirst())))
    case 10 where bytes.count == 5:
      return .frameAck(readUInt32(bytes, at: 1))
    case 11 where bytes.count == 21:
      return .videoStatistics(
        fpsMilli: readUInt32(bytes, at: 1),
        medianNanoseconds: readUInt64(bytes, at: 5),
        p95Nanoseconds: readUInt64(bytes, at: 13))
    case 12:
      return .displayRequest(try DisplayRequest.decode(Data(bytes.dropFirst())))
    case 13 where bytes.count >= 2 && bytes.count <= 1026 && bytes[1] == 0xFF:
      guard let notice = try? JSONDecoder().decode(NoticePayload.self, from: Data(bytes.dropFirst(2))),
        notice.arguments.count <= 16 else { throw RemoteError.invalidRecord }
      return .notice(notice)
    case 14:
      return .displayList(try DisplayList.decode(Data(bytes.dropFirst())))
    case 15:
      return .selectDisplay(try DisplaySelection.decode(Data(bytes.dropFirst())))
    case 16 where bytes.count == 9:
      return .inputApplied(readUInt64(bytes, at: 1))
    case 17 where bytes.count == 9:
      return .inputSequence(readUInt64(bytes, at: 1))
    case 18 where bytes.count == 7:
      guard let compression = TileCompression(rawValue: bytes[1]),
        compression != .automatic
      else { throw RemoteError.invalidRecord }
      let bitRateMbps = readUInt32(bytes, at: 2)
      let maximumInFlight = bytes[6]
      guard [0, 20, 50, 100].contains(bitRateMbps), (1...3).contains(maximumInFlight) else {
        throw RemoteError.invalidRecord
      }
      return .setCompression(compression, bitRateMbps: bitRateMbps,
                             maximumInFlight: maximumInFlight)
    case 19 where bytes.count == 1:
      return .requestKeyframe
    case 20 where bytes.count == 2 && bytes[1] <= 1:
      return .setAudioEnabled(bytes[1] == 1)
    case 21 where bytes.count == 1:
      return .takeover
    default:
      throw RemoteError.invalidRecord
    }
  }
}

private func readUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
  bytes[offset..<offset + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
}

private func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
  bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}

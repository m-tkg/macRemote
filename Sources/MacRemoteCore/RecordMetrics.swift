import Foundation

extension RecordConnection {

  /// Measures sequential Ping/Pong round-trip times in milliseconds.
  public func pingRoundTrips(count: Int = 100) throws -> [Double] {
    var samples: [Double] = []
    for sequence in 0..<count {
      let start = ProcessInfo.processInfo.systemUptime
      try send(.control, ControlMessage.ping(UInt64(sequence)).encoded)
      let (channel, payload) = try receive()
      guard channel == .control,
        try ControlMessage.decode(payload) == .pong(UInt64(sequence))
      else {
        throw RemoteError.invalidRecord
      }
      samples.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
    return samples
  }

  /// Handles Ping requests and reports video bytes after a throughput end marker.
  @discardableResult
  public func serveRequests() throws -> String {
    var receivedVideoBytes: UInt64 = 0
    while true {
      let (channel, payload) = try receive()
      if channel == .video {
        receivedVideoBytes += UInt64(payload.count)
        continue
      }
      guard channel == .control else {
        throw RemoteError.invalidRecord
      }
      switch try ControlMessage.decode(payload) {
      case .ping(let sequence):
        try send(.control, ControlMessage.pong(sequence).encoded)
      case .throughputEnd:
        try send(.control, ControlMessage.throughputBytes(receivedVideoBytes).encoded)
        receivedVideoBytes = 0
      case .bye(let reason):
        return reason
      default:
        throw RemoteError.invalidRecord
      }
    }
  }

  /// Serves the control protocol through the shared request loop.
  public func servePings() throws {
    _ = try serveRequests()
  }
}

/// Returns the median and nearest-rank 95th percentile for millisecond samples.
public func latencySummary(_ samples: [Double]) -> (median: Double, p95: Double) {
  guard !samples.isEmpty else {
    return (0, 0)
  }
  let sorted = samples.sorted()
  let middle = sorted.count / 2
  let median =
    sorted.count.isMultiple(of: 2)
    ? (sorted[middle - 1] + sorted[middle]) / 2
    : sorted[middle]
  let p95Index = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
  return (median, sorted[p95Index])
}

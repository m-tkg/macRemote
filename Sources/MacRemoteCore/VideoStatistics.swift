import Foundation

/// Collects frame counters and timings into rolling five-second summaries.
public struct VideoStatistics {
  /// One frame's counters and timings, in nanoseconds.
  public struct Sample {
    /// Changed tile count.
    public let tiles: Int
    /// Encoded video bytes.
    public let bytes: Int
    /// Encoding duration.
    public let encodeNanoseconds: UInt64
    /// Capture-to-ACK duration.
    public let captureToAckNanoseconds: UInt64
    /// Creates one statistics sample.
    public init(tiles: Int, bytes: Int, encodeNanoseconds: UInt64, captureToAckNanoseconds: UInt64)
    {
      self.tiles = tiles
      self.bytes = bytes
      self.encodeNanoseconds = encodeNanoseconds
      self.captureToAckNanoseconds = captureToAckNanoseconds
    }
  }
  private var start: UInt64?
  private var samples: [Sample] = []
  /// Creates an empty statistics window.
  public init() {}
  /// Adds a sample and returns a summary once five seconds have elapsed.
  public mutating func add(_ sample: Sample, now: UInt64) -> Summary? {
    if start == nil { start = now }
    samples.append(sample)
    guard let currentStart = start, now >= currentStart,
      now - currentStart >= 5_000_000_000
    else {
      return nil
    }
    let a = samples
    samples = []
    start = now
    return Summary(
      count: a.count, medianTiles: medianInt(a.map { $0.tiles }),
      p95Tiles: percentileInt(a.map { $0.tiles }, 0.95), medianBytes: medianInt(a.map { $0.bytes }),
      p95Bytes: percentileInt(a.map { $0.bytes }, 0.95),
      medianEncode: median(a.map { $0.encodeNanoseconds }),
      p95Encode: percentile(a.map { $0.encodeNanoseconds }, 0.95),
      medianLatency: median(a.map { $0.captureToAckNanoseconds }),
      p95Latency: percentile(a.map { $0.captureToAckNanoseconds }, 0.95))
  }
  /// Summary statistics for a completed window.
  public struct Summary {
    /// Number of frame samples in the window.
    public let count: Int
    /// Median and p95 number of changed tiles per frame.
    public let medianTiles: Int
    public let p95Tiles: Int
    /// Median and p95 encoded bytes per frame.
    public let medianBytes: Int
    public let p95Bytes: Int
    /// Median and p95 encoding time in nanoseconds.
    public let medianEncode: UInt64
    public let p95Encode: UInt64
    /// Median and p95 capture-to-ACK time in nanoseconds.
    public let medianLatency: UInt64
    public let p95Latency: UInt64
  }
}

private func medianInt(_ values: [Int]) -> Int {
  let s = values.sorted()
  let lo = s[(s.count - 1) / 2]
  let hi = s[s.count / 2]
  return lo + (hi - lo) / 2
}
private func percentileInt(_ values: [Int], _ p: Double) -> Int {
  values.sorted()[max(0, Int(ceil(Double(values.count) * p)) - 1)]
}
private func median(_ values: [UInt64]) -> UInt64 {
  let s = values.sorted()
  let lo = s[(s.count - 1) / 2]
  let hi = s[s.count / 2]
  return lo + (hi - lo) / 2
}
private func percentile(_ values: [UInt64], _ p: Double) -> UInt64 {
  values.sorted()[max(0, Int(ceil(Double(values.count) * p)) - 1)]
}

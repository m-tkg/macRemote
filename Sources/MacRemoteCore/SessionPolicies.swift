import Foundation

/// Tracks peer traffic using an injectable monotonic clock.
public struct HeartbeatTracker {
  private let timeoutNanoseconds: UInt64
  private let clock: () -> UInt64
  private var lastReceived: UInt64
  private var isActive = false

  public init(timeoutNanoseconds: UInt64 = 3_000_000_000, clock: @escaping () -> UInt64) {
    self.timeoutNanoseconds = timeoutNanoseconds
    self.clock = clock
    lastReceived = clock()
  }

  public mutating func start() {
    lastReceived = clock()
    isActive = true
  }
  public mutating func received() { lastReceived = clock() }
  public func isTimedOut() -> Bool {
    guard isActive else { return false }
    let now = clock()
    return now >= lastReceived && now - lastReceived >= timeoutNanoseconds
  }
}

public enum ReconnectPolicy {
  public enum Reason: Equatable {
    case unexpected
    case userDisconnect
    case peerBye
    case pairingRejected
    case versionMismatch
  }
  public static func shouldReconnect(reason: Reason, wasEstablished: Bool) -> Bool {
    reason == .unexpected && wasEstablished
  }

  /// First retry at 0.5s, then 1s, 2s, and every 2s thereafter.
  public static func delay(attempt: Int) -> TimeInterval {
    switch max(0, attempt) {
    case 0: return 0.5
    case 1: return 1
    default: return 2
    }
  }
}

public struct RollingLatency {
  private let capacity: Int
  private var samples: [UInt64] = []
  public init(capacity: Int = 50) { self.capacity = max(1, capacity) }
  public mutating func append(_ value: UInt64) {
    samples.append(value)
    if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
  }
  public var count: Int { samples.count }
  public var median: UInt64 { percentile(0.5) }
  public var p95: UInt64 { percentile(0.95) }
  private func percentile(_ fraction: Double) -> UInt64 {
    guard !samples.isEmpty else { return 0 }
    let sorted = samples.sorted()
    if fraction == 0.5 {
      let lower = sorted[(sorted.count - 1) / 2]
      let upper = sorted[sorted.count / 2]
      return lower + (upper - lower) / 2
    }
    return sorted[max(0, Int(ceil(Double(sorted.count) * fraction)) - 1)]
  }
}

/// Correlates a sent key sequence with its acknowledgement and the first displayed frame.
public struct InputLatencyLedger {
  private let capacity: Int
  private let sampleCapacity: Int
  private var sentTimes: [UInt64: UInt64] = [:]
  private var sentOrder: [UInt64] = []
  private var applied: [UInt64] = []
  private var latencies: RollingLatency

  public init(sampleCapacity: Int = 50, pendingCapacity: Int = 128) {
    capacity = max(1, pendingCapacity)
    self.sampleCapacity = max(1, sampleCapacity)
    latencies = RollingLatency(capacity: self.sampleCapacity)
  }

  public mutating func recordSent(sequence: UInt64, at timestamp: UInt64) {
    if sentTimes[sequence] == nil { sentOrder.append(sequence) }
    sentTimes[sequence] = timestamp
    while sentOrder.count > capacity {
      let expired = sentOrder.removeFirst()
      sentTimes.removeValue(forKey: expired)
      applied.removeAll { $0 == expired }
    }
  }

  public mutating func cancel(sequence: UInt64) {
    sentTimes.removeValue(forKey: sequence)
    sentOrder.removeAll { $0 == sequence }
    applied.removeAll { $0 == sequence }
  }

  @discardableResult
  public mutating func recordApplied(sequence: UInt64) -> Bool {
    guard sentTimes[sequence] != nil else { return false }
    applied.append(sequence)
    return true
  }

  @discardableResult
  public mutating func recordDisplay(at timestamp: UInt64) -> [UInt64] {
    var measured: [UInt64] = []
    for sequence in applied {
      guard let sentAt = sentTimes[sequence], timestamp >= sentAt else { continue }
      let latency = timestamp - sentAt
      latencies.append(latency)
      measured.append(latency)
      sentTimes.removeValue(forKey: sequence)
      sentOrder.removeAll { $0 == sequence }
    }
    applied.removeAll(keepingCapacity: true)
    return measured
  }

  public var sampleCount: Int { latencies.count }
  public var median: UInt64 { latencies.median }
  public var p95: UInt64 { latencies.p95 }

  public mutating func reset() {
    sentTimes.removeAll(keepingCapacity: true)
    sentOrder.removeAll(keepingCapacity: true)
    applied.removeAll(keepingCapacity: true)
    latencies = RollingLatency(capacity: sampleCapacity)
  }
}

public enum CaptureCadence {
  public static func minimumIntervalTimescale(refreshHz: Double, legacy: Bool) -> Int32 {
    let refresh = refreshHz.isFinite && refreshHz > 0 ? refreshHz : 60
    return max(1, Int32((refresh * (legacy ? 1 : 2)).rounded()))
  }
}

public struct VirtualDisplayGrace: Equatable {
  public let ownerKey: Data
  public let request: DisplayRequest
  public let expiresAtNanoseconds: UInt64
  public init(ownerKey: Data, request: DisplayRequest, disconnectedAtNanoseconds: UInt64) {
    self.ownerKey = ownerKey
    self.request = request
    expiresAtNanoseconds = disconnectedAtNanoseconds &+ 30_000_000_000
  }
  public func permitsReuse(by key: Data, request: DisplayRequest, at now: UInt64) -> Bool {
    key == ownerKey && request == self.request && now < expiresAtNanoseconds
  }
  public func isExpired(at now: UInt64) -> Bool { now >= expiresAtNanoseconds }
}

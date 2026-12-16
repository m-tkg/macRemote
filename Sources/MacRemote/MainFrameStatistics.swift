import Foundation

struct MainFrameStatistics {
  struct Summary {
    let framesPerSecond: Double
    let decodeMedian: UInt64
    let decodeP95: UInt64
    let displayMedian: UInt64
    let displayP95: UInt64
    let ackMedian: UInt64
    let ackP95: UInt64
  }

  private let windowNanoseconds: UInt64
  private var windowStart: UInt64
  private var frameCount = 0
  private var decodeSamples: [UInt64] = []
  private var displaySamples: [UInt64] = []
  private var ackSamples: [UInt64] = []

  init(now: UInt64, windowNanoseconds: UInt64 = 5_000_000_000) {
    windowStart = now
    self.windowNanoseconds = windowNanoseconds
  }

  mutating func recordFrame(decodeNanoseconds: UInt64) {
    frameCount += 1
    decodeSamples.append(decodeNanoseconds)
  }

  mutating func recordDisplay(nanoseconds: UInt64) {
    displaySamples.append(nanoseconds)
  }

  mutating func recordAck(nanoseconds: UInt64) {
    ackSamples.append(nanoseconds)
  }

  mutating func summaryIfReady(now: UInt64) -> Summary? {
    guard now >= windowStart, now - windowStart >= windowNanoseconds else { return nil }
    let elapsed = now - windowStart
    let summary = Summary(
      framesPerSecond: Double(frameCount) / (Double(elapsed) / 1_000_000_000),
      decodeMedian: median(decodeSamples),
      decodeP95: percentile(decodeSamples, fraction: 0.95),
      displayMedian: median(displaySamples),
      displayP95: percentile(displaySamples, fraction: 0.95),
      ackMedian: median(ackSamples),
      ackP95: percentile(ackSamples, fraction: 0.95))
    frameCount = 0
    decodeSamples.removeAll(keepingCapacity: true)
    displaySamples.removeAll(keepingCapacity: true)
    ackSamples.removeAll(keepingCapacity: true)
    windowStart = now
    return summary
  }

  private func percentile(_ values: [UInt64], fraction: Double) -> UInt64 {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let index = max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1))
    return sorted[index]
  }

  private func median(_ values: [UInt64]) -> UInt64 {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let lower = sorted[(sorted.count - 1) / 2]
    let upper = sorted[sorted.count / 2]
    return lower + (upper - lower) / 2
  }
}

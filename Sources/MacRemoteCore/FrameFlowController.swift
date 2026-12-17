import Foundation

/// Value token used to reject work queued before a surface reset.
public struct SurfaceGeneration: Equatable {
  public private(set) var value: UInt64 = 0

  public init() {}

  public mutating func invalidate() { value &+= 1 }

  public func accepts(_ token: UInt64) -> Bool { token == value }
}

/// Pure ACK-window flow control with the newest deferred frame retained while blocked.
public struct FrameFlowController<Frame> {
  /// A deferred frame released when an acknowledgement opens a slot.
  public struct PendingFrame {
    /// Frame payload.
    public let frame: Frame
    /// Monotonic frame number.
    public let number: UInt32
    /// Capture time in the injected clock domain.
    public let sentAt: UInt64
    /// Accumulated dirty rectangles, or nil when a full comparison is required.
    public let dirtyRects: [CGRect]?
  }

  /// Result of acknowledging a sent frame.
  public struct Acknowledgement {
    /// Timestamp recorded when the acknowledged frame was sent.
    public let sentAt: UInt64
    /// Deferred frame registered into the newly opened slot, if any.
    public let pendingFrame: PendingFrame?
  }

  /// Maximum number of outstanding frame acknowledgements.
  public let maximumInFlight: Int
  /// Frame identifiers and the time each frame was sent.
  public private(set) var inFlight: [UInt32: UInt64] = [:]
  /// Newest frame retained while the ACK window is full.
  public private(set) var pending: PendingFrame?
  private var lastNumber: UInt32?

  /// Whether the ACK window can accept work without encoding a frame that cannot be sent.
  public var hasCapacity: Bool { inFlight.count < maximumInFlight }

  /// Runs expensive encoding only while the ACK window can admit its result.
  public mutating func encodeIfCapacity<Output>(
    _ encode: () throws -> Output
  ) rethrows -> Output? {
    guard hasCapacity else { return nil }
    return try encode()
  }

  /// Creates flow control with a 1–3 frame ACK window.
  public init(maximumInFlight: Int = 2) {
    self.maximumInFlight = min(3, max(1, maximumInFlight))
  }

  /// Offers a captured frame, replacing the previous pending frame when the ACK window is full.
  public mutating func offer(
    _ frame: Frame,
    number: UInt32,
    now: UInt64,
    dirtyRects: [CGRect]? = nil
  ) -> Frame? {
    guard lastNumber.map({ number > $0 }) ?? true else { return nil }
    lastNumber = number
    if inFlight.count < maximumInFlight {
      inFlight[number] = now
      return frame
    }
    let merged = pending.map { merge($0.dirtyRects, dirtyRects) } ?? normalize(dirtyRects)
    pending = PendingFrame(frame: frame, number: number, sentAt: now, dirtyRects: merged)
    return nil
  }

  /// Removes a frame that was registered but produced no video fragments and will not be sent.
  @discardableResult
  public mutating func cancelUnsent(_ number: UInt32) -> PendingFrame? {
    guard inFlight.removeValue(forKey: number) != nil,
      inFlight.count < maximumInFlight, let pending
    else { return nil }
    inFlight[pending.number] = pending.sentAt
    self.pending = nil
    return pending
  }

  /// Accepts a valid ACK and returns the released timestamp and any newly admitted pending frame.
  public mutating func acknowledge(_ number: UInt32) -> Acknowledgement? {
    guard let sentAt = inFlight.removeValue(forKey: number) else { return nil }
    var admitted: PendingFrame?
    if inFlight.count < maximumInFlight, let pending {
      inFlight[pending.number] = pending.sentAt
      admitted = pending
      self.pending = nil
    }
    return Acknowledgement(sentAt: sentAt, pendingFrame: admitted)
  }

  private func merge(_ old: [CGRect]?, _ new: [CGRect]?) -> [CGRect]? {
    guard let old, let new, !old.isEmpty, !new.isEmpty,
      old.count <= 4096, new.count <= 4096, old.count <= 4096 - new.count
    else {
      return nil
    }
    return old + new
  }

  private func normalize(_ rectangles: [CGRect]?) -> [CGRect]? {
    guard let rectangles, !rectangles.isEmpty, rectangles.count <= 4096 else { return nil }
    return rectangles
  }
}

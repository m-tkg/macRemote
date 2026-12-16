import CoreFoundation
import CoreGraphics
import CoreVideo
import Foundation
import MacRemoteCore
import MacRemoteVirtualDisplay
import OSLog
import ScreenCaptureKit

final class ScreenCaptureSender: NSObject, SCStreamOutput, SCStreamDelegate {
  struct StatisticsSummary {
    let medianTiles: Int
    let medianBytes: Int
    let medianEncode: UInt64
    let medianLatency: UInt64
    let p95Latency: UInt64
  }
  private struct CapturedFrame {
    let pixelBuffer: CVPixelBuffer
    let dirtyRects: [CGRect]?
    let captureTime: UInt64
  }

  private struct FrameMetrics {
    let tileCount: Int
    let byteCount: Int
    let encodeNanoseconds: UInt64
    let captureTime: UInt64
  }

  static func dirtyRectCandidates(_ rects: [CGRect]?, scale: CGFloat) -> [CGRect]? {
    guard let rects, scale.isFinite, scale > 0 else { return nil }
    var candidates: [CGRect] = []
    for rect in rects {
      guard rect.origin.x.isFinite, rect.origin.y.isFinite,
        rect.width.isFinite, rect.height.isFinite,
        rect.width > 0, rect.height > 0
      else { return nil }
      candidates.append(rect)
      let scaled = CGRect(
        x: rect.minX * scale, y: rect.minY * scale,
        width: rect.width * scale, height: rect.height * scale)
      if scaled != rect { candidates.append(scaled) }
    }
    return candidates
  }

  static func pixelDimension(
    points: CGFloat, modePixels: Int?, requestedScale: CGFloat?
  ) -> Int {
    if let modePixels, modePixels > 0 { return modePixels }
    return Int((points * (requestedScale ?? 1)).rounded())
  }

  private let connection: RecordConnection
  private let compression: TileCompression
  private let maximumInFlight: Int
  private let onStatistics: (StatisticsSummary, Double) -> Void
  private let onFailure: (Error) -> Void
  private let onBeforeVideoFrame: (UInt64) -> Void
  private let requestedDisplay: SCDisplay?
  private let requestedDisplayScale: CGFloat?
  private let requestedPixelSize: CGSize?
  private let sampleQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.samples")
  private let processingQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.encode")
  private let sendQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.send")
  private let lock = NSLock()
  private let logger = Logger(subsystem: "com.mtkg.macRemote", category: "video")

  private var stream: SCStream?
  private var encoder: TileEncoder?
  private var encoderStride = 0
  private var pendingFrame: CapturedFrame?
  private var workerScheduled = false
  private var stopped = false
  private var nextFrame: UInt32 = 0
  private var flow: FrameFlowController<UInt32>
  private var frameMetrics: [UInt32: FrameMetrics] = [:]
  private var statusCounts: [String: Int] = [:]
  private var unchangedCount = 0
  private var retainedCount = 0
  private var replacedCount = 0
  private var sentCount = 0
  private var inFlightSamples = 0
  private var inFlightTotal = 0
  private var diagnosticTicks = 0
  private var diagnosticTimer: DispatchSourceTimer?
  private var statistics = VideoStatistics()
  private var statisticsWindowStart: UInt64?
  private var started = false
  private var startupTask: Task<Void, Never>?
  private var stopWaiters: [DispatchSemaphore] = []
  private var stopCleanupFinished = false
  private var captureScale: CGFloat = 1

  init(
    connection: RecordConnection,
    compression: TileCompression,
    maximumInFlight: Int,
    requestedDisplay: SCDisplay? = nil,
    requestedDisplayScale: CGFloat? = nil,
    requestedPixelSize: CGSize? = nil,
    initialFrameNumber: UInt32 = 0,
    onBeforeVideoFrame: @escaping (UInt64) -> Void = { _ in },
    onStatistics: @escaping (StatisticsSummary, Double) -> Void,
    onFailure: @escaping (Error) -> Void
  ) {
    self.connection = connection
    self.compression = compression
    self.maximumInFlight = min(3, max(1, maximumInFlight))
    self.onStatistics = onStatistics
    self.onFailure = onFailure
    self.onBeforeVideoFrame = onBeforeVideoFrame
    self.requestedDisplay = requestedDisplay
    self.requestedDisplayScale = requestedDisplayScale
    self.requestedPixelSize = requestedPixelSize
    nextFrame = initialFrameNumber
    flow = FrameFlowController(maximumInFlight: maximumInFlight)
    super.init()
  }

  func start() {
    lock.lock()
    guard !stopped, !started else {
      lock.unlock()
      return
    }
    started = true
    startupTask = Task { [weak self] in
      guard let self else { return }
      do {
        try Task.checkCancellation()
        let displayID = requestedDisplay?.displayID ?? CGMainDisplayID()
        let display: SCDisplay
        if let requestedDisplay {
          display = requestedDisplay
        } else {
          let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true)
          guard let found = content.displays.first(where: { $0.displayID == displayID }) else {
            throw RemoteError.invalidRecord
          }
          display = found
        }
        try Task.checkCancellation()
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        let mode = CGDisplayCopyDisplayMode(displayID)
        let pixelWidth =
          requestedPixelSize.map { Int($0.width) }
          ?? Self.pixelDimension(
            points: CGFloat(display.width), modePixels: mode?.pixelWidth,
            requestedScale: requestedDisplayScale)
        let pixelHeight =
          requestedPixelSize.map { Int($0.height) }
          ?? Self.pixelDimension(
            points: CGFloat(display.height), modePixels: mode?.pixelHeight,
            requestedScale: requestedDisplayScale)
        configuration.width = pixelWidth
        configuration.height = pixelHeight
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.displayP3
        configuration.showsCursor = false
        let reportedRefresh = mode?.refreshRate ?? 0
        let refresh = reportedRefresh > 0 ? reportedRefresh : 60
        setCaptureScale(CGFloat(pixelWidth) / max(CGFloat(display.width), 1))
        let legacyCadence = UserDefaults.standard.bool(forKey: "macRemoteLegacyCaptureCadence")
        let timescale = CaptureCadence.minimumIntervalTimescale(
          refreshHz: refresh, legacy: legacyCadence)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: timescale)
        configuration.queueDepth = 5
        let streamStart = try StreamStart(
          width: UInt32(pixelWidth), height: UInt32(pixelHeight), compression: compression)
        try sendQueue.sync {
          try connection.send(.control, ControlMessage.streamStart(streamStart).encoded)
        }
        self.logger.info(
          "capture minimumFrameInterval=\(configuration.minimumFrameInterval.seconds, privacy: .public)s queueDepth=\(configuration.queueDepth, privacy: .public) legacyCadence=\(legacyCadence, privacy: .public) displayRefreshHz=\(refresh, privacy: .public) reportedRefreshHz=\(reportedRefresh, privacy: .public) pixelWidth=\(pixelWidth, privacy: .public) pixelHeight=\(pixelHeight, privacy: .public)"
        )

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        guard installStreamIfRunning(stream) else { return }
        self.startDiagnostics()
        try await stream.startCapture()
        if isStoppedSnapshot { try? await stream.stopCapture() }
      } catch {
        if !isStoppedSnapshot { self.onFailure(error) }
      }
    }
    lock.unlock()
  }

  func stop() {
    stopCapture(waiter: nil)
  }

  func stopAndWait() {
    let waiter = DispatchSemaphore(value: 0)
    stopCapture(waiter: waiter)
    waiter.wait()
    processingQueue.sync {}
    sendQueue.sync {}
  }

  var nextFrameNumber: UInt32 {
    processingQueue.sync { nextFrame }
  }

  private func stopCapture(waiter: DispatchSemaphore?) {
    lock.lock()
    if let waiter {
      if stopCleanupFinished {
        lock.unlock()
        waiter.signal()
        return
      }
      stopWaiters.append(waiter)
    }
    guard !stopped else {
      lock.unlock()
      return
    }
    stopped = true
    let startTask = startupTask
    startupTask = nil
    diagnosticTimer?.cancel()
    diagnosticTimer = nil
    let activeStream = stream
    stream = nil
    let pending = pendingFrame
    pendingFrame = nil
    lock.unlock()
    _ = pending
    startTask?.cancel()
    Task {
      await startTask?.value
      if let activeStream { try? await activeStream.stopCapture() }
      self.lock.lock()
      self.stopCleanupFinished = true
      let waiters = self.stopWaiters
      self.stopWaiters.removeAll()
      self.lock.unlock()
      for waiter in waiters { waiter.signal() }
    }
  }

  private func installStreamIfRunning(_ stream: SCStream) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { return false }
    self.stream = stream
    return true
  }

  private var isStoppedSnapshot: Bool {
    lock.lock()
    defer { lock.unlock() }
    return stopped
  }

  private func setCaptureScale(_ scale: CGFloat) {
    lock.lock()
    captureScale = scale
    lock.unlock()
  }

  private var captureScaleSnapshot: CGFloat {
    lock.lock()
    defer { lock.unlock() }
    return captureScale
  }

  func acknowledge(_ frame: UInt32) {
    processingQueue.async { [weak self] in
      guard let self, let acknowledgement = self.flow.acknowledge(frame) else { return }
      let now = DispatchTime.now().uptimeNanoseconds
      guard let metrics = self.frameMetrics.removeValue(forKey: frame) else { return }
      let windowStart = self.statisticsWindowStart ?? now
      self.statisticsWindowStart = windowStart
      let sample = VideoStatistics.Sample(
        tiles: metrics.tileCount,
        bytes: metrics.byteCount,
        encodeNanoseconds: metrics.encodeNanoseconds,
        captureToAckNanoseconds: now &- acknowledgement.sentAt)
      if let result = self.statistics.add(sample, now: now) {
        let summary = StatisticsSummary(
          medianTiles: result.medianTiles,
          medianBytes: result.medianBytes,
          medianEncode: result.medianEncode,
          medianLatency: result.medianLatency,
          p95Latency: result.p95Latency)
        let fps = Double(result.count) / (Double(now - windowStart) / 1_000_000_000)
        self.logger.info(
          "video fps=\(fps, privacy: .public) tiles_median=\(summary.medianTiles, privacy: .public) bytes_median=\(summary.medianBytes, privacy: .public) encode_median_ns=\(summary.medianEncode, privacy: .public) ack_median_ns=\(summary.medianLatency, privacy: .public) ack_p95_ns=\(summary.p95Latency, privacy: .public)"
        )
        self.onStatistics(summary, fps)
        self.statisticsWindowStart = now
      }
      self.processPendingIfPossible()
      _ = metrics
    }
  }

  func stream(
    _ stream: SCStream,
    didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of type: SCStreamOutputType
  ) {
    let attachments =
      CMSampleBufferGetSampleAttachmentsArray(
        sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
    let rawStatus = attachments?.first?[.status] as? Int
    let status = rawStatus.flatMap(SCFrameStatus.init(rawValue:))
    lock.lock()
    let statusName = status.map { String(describing: $0) } ?? "missing"
    statusCounts[statusName, default: 0] += 1
    lock.unlock()
    guard type == .screen,
      let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
    else { return }
    guard status == .complete else {
      return
    }
    let dictionaries = attachments?.first?[.dirtyRects] as? [CFDictionary]
    let dirtyRects = dictionaries.flatMap { values -> [CGRect]? in
      let decoded = values.compactMap(CGRect.init(dictionaryRepresentation:))
      guard decoded.count == values.count else { return nil }
      return Self.dirtyRectCandidates(decoded, scale: captureScaleSnapshot)
    }
    let frame = CapturedFrame(
      pixelBuffer: pixelBuffer,
      dirtyRects: dirtyRects,
      captureTime: DispatchTime.now().uptimeNanoseconds)
    lock.lock()
    guard !stopped else {
      lock.unlock()
      return
    }
    if let previous = pendingFrame {
      replacedCount += 1
      let merged = mergeDirtyRects(previous.dirtyRects, dirtyRects)
      pendingFrame = CapturedFrame(
        pixelBuffer: pixelBuffer, dirtyRects: merged, captureTime: frame.captureTime)
      _ = previous
    } else {
      pendingFrame = frame
    }
    let shouldSchedule = !workerScheduled
    workerScheduled = true
    lock.unlock()
    if shouldSchedule {
      processingQueue.async { [weak self] in self?.processPendingIfPossible() }
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    lock.lock()
    let shouldReport = !stopped
    lock.unlock()
    if shouldReport { onFailure(error) }
  }

  private func processPendingIfPossible() {
    lock.lock()
    guard !stopped else {
      lock.unlock()
      return
    }
    guard flow.inFlight.count < maximumInFlight, let frame = pendingFrame else {
      if pendingFrame != nil { retainedCount += 1 }
      workerScheduled = false
      lock.unlock()
      return
    }
    pendingFrame = nil
    lock.unlock()

    process(frame)
    lock.lock()
    if pendingFrame == nil {
      workerScheduled = false
      lock.unlock()
      return
    }
    lock.unlock()
    processingQueue.async { [weak self] in self?.processPendingIfPossible() }
  }

  private func process(_ frame: CapturedFrame) {
    guard CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly) == kCVReturnSuccess else {
      onFailure(RemoteError.invalidRecord)
      return
    }
    defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(frame.pixelBuffer) else {
      onFailure(RemoteError.invalidRecord)
      return
    }
    let width = CVPixelBufferGetWidth(frame.pixelBuffer)
    let height = CVPixelBufferGetHeight(frame.pixelBuffer)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)
    do {
      if encoder == nil || encoder?.width != width || encoder?.height != height
        || encoderStride != bytesPerRow
      {
        encoder = try TileEncoder(width: width, height: height, bytesPerRow: bytesPerRow)
        encoderStride = bytesPerRow
      }
      encoder?.accumulateDirtyRects(frame.dirtyRects)
      let encodeStart = DispatchTime.now().uptimeNanoseconds
      let fragments = try encoder!.encode(
        baseAddress: baseAddress,
        frame: nextFrame,
        captureTimeNanoseconds: frame.captureTime,
        compression: compression)
      let encodeDuration = DispatchTime.now().uptimeNanoseconds &- encodeStart
      guard !fragments.isEmpty else {
        lock.lock()
        unchangedCount += 1
        lock.unlock()
        return
      }
      let number = nextFrame
      nextFrame &+= 1
      guard flow.offer(number, number: number, now: frame.captureTime) == number else {
        throw RemoteError.invalidRecord
      }
      let tileCount = fragments.reduce(0) { $0 + $1.tileCount }
      let byteCount = fragments.reduce(0) { $0 + $1.encoded.count }
      frameMetrics[number] = FrameMetrics(
        tileCount: tileCount,
        byteCount: byteCount,
        encodeNanoseconds: encodeDuration,
        captureTime: frame.captureTime)
      sendQueue.async { [weak self] in
        guard let self else { return }
        do {
          self.onBeforeVideoFrame(frame.captureTime)
          for fragment in fragments {
            try self.connection.send(.video, fragment.encoded)
          }
          self.lock.lock()
          self.sentCount += 1
          self.lock.unlock()
        } catch {
          self.onFailure(error)
        }
      }
    } catch {
      onFailure(error)
    }
  }

  private func startDiagnostics() {
    let timer = DispatchSource.makeTimerSource(queue: processingQueue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      self.lock.lock()
      guard !self.stopped else {
        self.lock.unlock()
        return
      }
      self.inFlightTotal += self.flow.inFlight.count
      self.inFlightSamples += 1
      self.diagnosticTicks += 1
      guard self.diagnosticTicks >= 5 else {
        self.lock.unlock()
        return
      }
      let statuses = self.statusCounts.map { "\($0.key):\($0.value)" }.sorted().joined(
        separator: ",")
      let unchanged = self.unchangedCount
      let retained = self.retainedCount
      let replaced = self.replacedCount
      let sent = self.sentCount
      let average =
        self.inFlightSamples == 0 ? 0 : Double(self.inFlightTotal) / Double(self.inFlightSamples)
      self.statusCounts.removeAll(keepingCapacity: true)
      self.unchangedCount = 0
      self.retainedCount = 0
      self.replacedCount = 0
      self.sentCount = 0
      self.inFlightSamples = 0
      self.inFlightTotal = 0
      self.diagnosticTicks = 0
      self.lock.unlock()
      self.logger.info(
        "capture5s status={\(statuses, privacy: .public)} unchanged=\(unchanged, privacy: .public) retained=\(retained, privacy: .public) replaced=\(replaced, privacy: .public) sent=\(sent, privacy: .public) inflight_average=\(average, privacy: .public)"
      )
    }
    lock.lock()
    guard !stopped else {
      lock.unlock()
      timer.cancel()
      return
    }
    diagnosticTimer = timer
    timer.resume()
    lock.unlock()
  }

  private func mergeDirtyRects(_ old: [CGRect]?, _ new: [CGRect]?) -> [CGRect]? {
    guard let old, let new, !old.isEmpty, !new.isEmpty,
      old.count <= 4096, new.count <= 4096, old.count <= 4096 - new.count
    else { return nil }
    return old + new
  }
}

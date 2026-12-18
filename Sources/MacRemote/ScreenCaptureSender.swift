import CoreAudio
import CoreFoundation
import CoreGraphics
import CoreMedia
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
  private let hevcBitrateMbps: Int
  private let onStatistics: (StatisticsSummary, Double) -> Void
  private let onFailure: (Error) -> Void
  private let onBeforeVideoFrame: (UInt64) -> Void
  private let requestedDisplay: SCDisplay?
  private let requestedDisplayScale: CGFloat?
  private let requestedPixelSize: CGSize?
  private let sampleQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.samples")
  private let processingQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.encode")
  private let sendQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.send")
  private let audioSampleQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.audio")
  private let audioSendQueue = DispatchQueue(label: "com.mtkg.macRemote.capture.audio-send")
  private let lock = NSLock()
  private let logger = Logger(subsystem: "com.mtkg.macRemote", category: "video")
  private let audioLogger = Logger(subsystem: "com.mtkg.macRemote", category: "audio")
  private static let maxPendingAudioSends = 8

  private var stream: SCStream?
  private var streamConfigurationTemplate: (
    width: Int, height: Int, pixelFormat: OSType, colorSpaceName: CFString,
    minimumFrameInterval: CMTime, queueDepth: Int
  )?
  private var encoder: TileEncoder?
  private var hevcEncoder: HEVCEncoder?
  private var forceNextKeyframe = true
  private var encoderStride = 0
  private var pendingFrame: CapturedFrame?
  private var lastCapturedFrame: CapturedFrame?
  private var workerScheduled = false
  private var stopped = false
  private var nextFrame: UInt32 = 0
  private var audioEnabled: Bool
  /// Whether the running stream captures audio; nil until `startCapture` succeeds.
  private var appliedCapturesAudio: Bool?
  private var audioUpdateInFlight = false
  private let onAudioStateChange: (ScreenCaptureSender) -> Void
  private var nextAudioSequence: UInt64
  private var pendingAudioSends = 0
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
    hevcBitrateMbps: Int = 50,
    requestedDisplay: SCDisplay? = nil,
    requestedDisplayScale: CGFloat? = nil,
    requestedPixelSize: CGSize? = nil,
    initialFrameNumber: UInt32 = 0,
    audioEnabled: Bool = true,
    initialAudioSequence: UInt64 = 0,
    onAudioStateChange: @escaping (ScreenCaptureSender) -> Void = { _ in },
    onBeforeVideoFrame: @escaping (UInt64) -> Void = { _ in },
    onStatistics: @escaping (StatisticsSummary, Double) -> Void,
    onFailure: @escaping (Error) -> Void
  ) {
    self.connection = connection
    self.compression = compression
    self.maximumInFlight = min(3, max(1, maximumInFlight))
    self.hevcBitrateMbps = [20, 50, 100].contains(hevcBitrateMbps) ? hevcBitrateMbps : 50
    self.onStatistics = onStatistics
    self.onFailure = onFailure
    self.onBeforeVideoFrame = onBeforeVideoFrame
    self.requestedDisplay = requestedDisplay
    self.requestedDisplayScale = requestedDisplayScale
    self.requestedPixelSize = requestedPixelSize
    nextFrame = initialFrameNumber
    self.audioEnabled = audioEnabled
    self.nextAudioSequence = initialAudioSequence
    self.onAudioStateChange = onAudioStateChange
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
        configuration.pixelFormat = compression == .hevc
          ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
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
        let initialAudioEnabled = isAudioEnabledSnapshot
        configuration.capturesAudio = initialAudioEnabled
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = Int(AudioPacket.sampleRate)
        configuration.channelCount = AudioPacket.channelCount
        setStreamConfigurationTemplate(
          width: pixelWidth, height: pixelHeight, pixelFormat: configuration.pixelFormat,
          colorSpaceName: CGColorSpace.displayP3,
          minimumFrameInterval: configuration.minimumFrameInterval,
          queueDepth: configuration.queueDepth)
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
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioSampleQueue)
        guard installStreamIfRunning(stream) else { return }
        self.startDiagnostics()
        try await stream.startCapture()
        if isStoppedSnapshot {
          try? await stream.stopCapture()
        } else {
          await applyAudioConfiguration(stream, started: initialAudioEnabled)
        }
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
    audioSampleQueue.sync {}
    audioSendQueue.sync {}
  }

  var nextFrameNumber: UInt32 {
    processingQueue.sync { nextFrame }
  }

  var nextAudioSequenceNumber: UInt64 {
    audioSampleQueue.sync {
      lock.lock()
      defer { lock.unlock() }
      return nextAudioSequence
    }
  }

  /// True while the running stream captures audio and audio is wanted. Secondary mutes its own
  /// output only while this holds, so a failed capture never silences it.
  var isAudioCaptureActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !stopped && audioEnabled && appliedCapturesAudio == true
  }

  /// Requests audio capture on or off. Changes are applied one at a time, always to the latest
  /// request, and `onAudioStateChange` fires once the stream matches it (or has failed to).
  func setAudioEnabled(_ enabled: Bool) {
    lock.lock()
    audioEnabled = enabled
    let activeStream = stopped ? nil : stream
    let startUpdate =
      activeStream != nil && appliedCapturesAudio != nil && !audioUpdateInFlight
    if startUpdate { audioUpdateInFlight = true }
    lock.unlock()
    // Turning audio off takes effect at once, because sends check `audioEnabled`.
    if !enabled { onAudioStateChange(self) }
    guard startUpdate, let activeStream else { return }
    Task { [weak self] in await self?.reconcileAudioConfiguration(activeStream) }
  }

  private func applyAudioConfiguration(_ stream: SCStream, started capturesAudio: Bool) async {
    if beginAudioUpdate(started: capturesAudio) { await reconcileAudioConfiguration(stream) }
  }

  /// Records the started state and claims the update slot if no update is running.
  private func beginAudioUpdate(started capturesAudio: Bool) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    appliedCapturesAudio = capturesAudio
    guard !audioUpdateInFlight else { return false }
    audioUpdateInFlight = true
    return true
  }

  /// The next configuration to apply, or nil (releasing the update slot) when none is needed.
  private func nextAudioUpdate() -> (target: Bool, configuration: SCStreamConfiguration)? {
    lock.lock()
    defer { lock.unlock() }
    let target = audioEnabled
    guard !stopped, appliedCapturesAudio != target,
      let configuration = makeStreamConfigurationLocked(capturesAudio: target)
    else {
      audioUpdateInFlight = false
      return nil
    }
    return (target, configuration)
  }

  private func finishAudioUpdate(applied target: Bool?) {
    lock.lock()
    defer { lock.unlock() }
    if let target {
      appliedCapturesAudio = target
    } else {
      audioUpdateInFlight = false
    }
  }

  /// Runs with `audioUpdateInFlight` set; clears it before returning.
  private func reconcileAudioConfiguration(_ stream: SCStream) async {
    while let update = nextAudioUpdate() {
      do {
        try await stream.updateConfiguration(update.configuration)
        finishAudioUpdate(applied: update.target)
      } catch {
        audioLogger.error(
          "failed to update audio capture configuration: \(error.localizedDescription, privacy: .public)"
        )
        finishAudioUpdate(applied: nil)
        break
      }
    }
    onAudioStateChange(self)
  }

  var captureDisplay: SCDisplay? { requestedDisplay }
  var capturePixelSize: CGSize? { requestedPixelSize }

  func requestKeyframe() {
    processingQueue.async { [weak self] in
      guard let self else { return }
      self.forceNextKeyframe = true
      self.lock.lock()
      if self.pendingFrame == nil, let last = self.lastCapturedFrame {
        self.pendingFrame = CapturedFrame(pixelBuffer: last.pixelBuffer, dirtyRects: nil,
          captureTime: DispatchTime.now().uptimeNanoseconds)
      }
      let shouldSchedule = self.pendingFrame != nil && !self.workerScheduled
      if shouldSchedule { self.workerScheduled = true }
      self.lock.unlock()
      if shouldSchedule { self.processPendingIfPossible() }
    }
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
      self.processingQueue.sync {
        self.hevcEncoder?.invalidate()
        self.hevcEncoder = nil
        self.lock.lock()
        self.lastCapturedFrame = nil
        self.lock.unlock()
      }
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

  private var isAudioEnabledSnapshot: Bool {
    lock.lock()
    defer { lock.unlock() }
    return audioEnabled
  }

  private func setStreamConfigurationTemplate(
    width: Int, height: Int, pixelFormat: OSType, colorSpaceName: CFString,
    minimumFrameInterval: CMTime, queueDepth: Int
  ) {
    lock.lock()
    streamConfigurationTemplate = (
      width: width, height: height, pixelFormat: pixelFormat, colorSpaceName: colorSpaceName,
      minimumFrameInterval: minimumFrameInterval, queueDepth: queueDepth
    )
    lock.unlock()
  }

  private func makeStreamConfigurationLocked(capturesAudio: Bool) -> SCStreamConfiguration? {
    guard let template = streamConfigurationTemplate else { return nil }
    let config = SCStreamConfiguration()
    config.width = template.width
    config.height = template.height
    config.pixelFormat = template.pixelFormat
    config.colorSpaceName = template.colorSpaceName
    config.showsCursor = false
    config.minimumFrameInterval = template.minimumFrameInterval
    config.queueDepth = template.queueDepth
    config.capturesAudio = capturesAudio
    config.excludesCurrentProcessAudio = true
    config.sampleRate = Int(AudioPacket.sampleRate)
    config.channelCount = AudioPacket.channelCount
    return config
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
    if type == .audio {
      handleAudioSampleBuffer(sampleBuffer)
      return
    }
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
    lastCapturedFrame = frame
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
    guard flow.hasCapacity, let frame = pendingFrame else {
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
    if compression == .hevc {
      processHEVC(frame)
      return
    }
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

  private func processHEVC(_ frame: CapturedFrame) {
    let width = CVPixelBufferGetWidth(frame.pixelBuffer)
    let height = CVPixelBufferGetHeight(frame.pixelBuffer)
    do {
      if hevcEncoder?.matches(width: width, height: height, bitRateMbps: hevcBitrateMbps) != true {
        hevcEncoder?.invalidate()
        hevcEncoder = try HEVCEncoder(width: width, height: height,
                                      bitRate: hevcBitrateMbps * 1_000_000)
      }
      let number = nextFrame
      let encodeStarted = DispatchTime.now().uptimeNanoseconds
      guard let hevcEncoder else { throw RemoteError.invalidRecord }
      guard let encoded = try flow.encodeIfCapacity({
        try hevcEncoder.encode(frame.pixelBuffer,
          captureTimeNanoseconds: frame.captureTime, forceKeyframe: forceNextKeyframe)
      }) else { return }
      let encodeNanoseconds = DispatchTime.now().uptimeNanoseconds &- encodeStarted
      forceNextKeyframe = false
      let fragments = try HEVCVideoFragment.fragments(
        frame: number, captureTimeNanoseconds: frame.captureTime,
        isKeyframe: encoded.1, bytes: encoded.0)
      guard flow.offer(number, number: number, now: frame.captureTime) == number else {
        throw RemoteError.invalidRecord
      }
      nextFrame &+= 1
      let byteCount = fragments.reduce(0) { $0 + $1.encoded.count }
      frameMetrics[number] = FrameMetrics(tileCount: 1, byteCount: byteCount,
        encodeNanoseconds: encodeNanoseconds, captureTime: frame.captureTime)
      sendQueue.async { [weak self] in
        guard let self else { return }
        do {
          self.onBeforeVideoFrame(frame.captureTime)
          for fragment in fragments { try self.connection.send(.video, fragment.encoded) }
          self.lock.lock(); self.sentCount += 1; self.lock.unlock()
        } catch { self.onFailure(error) }
      }
    } catch { onFailure(error) }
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

  private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
    guard !isStoppedSnapshot, isAudioEnabledSnapshot,
      CMSampleBufferDataIsReady(sampleBuffer)
    else { return }
    let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
    guard frameCount > 0,
      let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee,
      asbd.mFormatID == kAudioFormatLinearPCM,
      Int(asbd.mSampleRate.rounded()) == Int(AudioPacket.sampleRate),
      Int(asbd.mChannelsPerFrame) == AudioPacket.channelCount
    else { return }

    var bufferListSize = 0
    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer, bufferListSizeNeededOut: &bufferListSize,
      bufferListOut: nil, bufferListSize: 0,
      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
    guard bufferListSize > 0 else { return }

    let rawBufferList = UnsafeMutableRawPointer.allocate(
      byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { rawBufferList.deallocate() }
    let ablPointer = rawBufferList.assumingMemoryBound(to: AudioBufferList.self)
    var blockBuffer: CMBlockBuffer?
    let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sampleBuffer, bufferListSizeNeededOut: nil,
      bufferListOut: ablPointer, bufferListSize: bufferListSize,
      blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
      flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
      blockBufferOut: &blockBuffer)
    guard status == noErr else { return }

    // The buffer list points into `blockBuffer`, which must outlive the copy.
    let extracted = withExtendedLifetime(blockBuffer) {
      Self.extractInterleavedFloat32Stereo(
        from: UnsafeMutableAudioBufferListPointer(ablPointer), asbd: asbd, frameCount: frameCount)
    }
    guard let interleaved = extracted else { return }

    lock.lock()
    guard !stopped, audioEnabled, pendingAudioSends < Self.maxPendingAudioSends else {
      lock.unlock()
      return
    }
    let startingSequence = nextAudioSequence
    let packets: [AudioPacket]
    do {
      packets = try AudioPacket.packets(startingSequence: startingSequence, pcmData: interleaved)
    } catch {
      lock.unlock()
      return
    }
    nextAudioSequence &+= UInt64(packets.count)
    pendingAudioSends += 1
    lock.unlock()

    audioSendQueue.async { [weak self] in
      guard let self else { return }
      defer {
        self.lock.lock()
        self.pendingAudioSends -= 1
        self.lock.unlock()
      }
      guard !self.isStoppedSnapshot, self.isAudioEnabledSnapshot else { return }
      do {
        for packet in packets {
          try self.connection.send(.audio, packet.encoded)
        }
      } catch {
        self.onFailure(error)
      }
    }
  }

  private static func extractInterleavedFloat32Stereo(
    from abl: UnsafeMutableAudioBufferListPointer,
    asbd: AudioStreamBasicDescription,
    frameCount: Int
  ) -> Data? {
    let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
    let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

    var data = Data(count: frameCount * AudioPacket.bytesPerFrame)
    let copied = data.withUnsafeMutableBytes { dstRaw -> Bool in
      guard let dstBase = dstRaw.baseAddress else { return false }
      let dst = dstBase.assumingMemoryBound(to: UInt32.self)
      if isFloat && asbd.mBitsPerChannel == 32 {
        if isNonInterleaved {
          guard abl.count >= 2,
            let leftData = abl[0].mData,
            let rightData = abl[1].mData,
            Int(abl[0].mDataByteSize) >= frameCount * MemoryLayout<Float>.size,
            Int(abl[1].mDataByteSize) >= frameCount * MemoryLayout<Float>.size
          else { return false }
          let left = leftData.assumingMemoryBound(to: Float.self)
          let right = rightData.assumingMemoryBound(to: Float.self)
          for i in 0..<frameCount {
            dst[i * 2] = left[i].bitPattern.littleEndian
            dst[i * 2 + 1] = right[i].bitPattern.littleEndian
          }
          return true
        } else {
          guard let interleavedData = abl.first?.mData,
            Int(abl.first?.mDataByteSize ?? 0) >= frameCount * AudioPacket.bytesPerFrame
          else { return false }
          let src = interleavedData.assumingMemoryBound(to: Float.self)
          for i in 0..<(frameCount * 2) {
            dst[i] = src[i].bitPattern.littleEndian
          }
          return true
        }
      } else if isSignedInt && asbd.mBitsPerChannel == 16 {
        let scale: Float = 1.0 / 32768.0
        if isNonInterleaved {
          guard abl.count >= 2,
            let leftData = abl[0].mData,
            let rightData = abl[1].mData,
            Int(abl[0].mDataByteSize) >= frameCount * MemoryLayout<Int16>.size,
            Int(abl[1].mDataByteSize) >= frameCount * MemoryLayout<Int16>.size
          else { return false }
          let left = leftData.assumingMemoryBound(to: Int16.self)
          let right = rightData.assumingMemoryBound(to: Int16.self)
          for i in 0..<frameCount {
            dst[i * 2] = (Float(left[i]) * scale).bitPattern.littleEndian
            dst[i * 2 + 1] = (Float(right[i]) * scale).bitPattern.littleEndian
          }
          return true
        } else {
          guard let interleavedData = abl.first?.mData,
            Int(abl.first?.mDataByteSize ?? 0) >= frameCount * 2 * MemoryLayout<Int16>.size
          else { return false }
          let src = interleavedData.assumingMemoryBound(to: Int16.self)
          for i in 0..<(frameCount * 2) {
            dst[i] = (Float(src[i]) * scale).bitPattern.littleEndian
          }
          return true
        }
      }
      return false
    }
    return copied ? data : nil
  }

  private func mergeDirtyRects(_ old: [CGRect]?, _ new: [CGRect]?) -> [CGRect]? {
    guard let old, let new, !old.isEmpty, !new.isEmpty,
      old.count <= 4096, new.count <= 4096, old.count <= 4096 - new.count
    else { return nil }
    return old + new
  }
}

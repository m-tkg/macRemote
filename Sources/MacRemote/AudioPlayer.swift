import AVFoundation
import Foundation
import MacRemoteCore
import OSLog

/// Plays decoded 48 kHz stereo PCM packets on Main via AVAudioEngine and AudioJitterBuffer.
final class AudioPlayer {
  private let jitterBuffer: AudioJitterBuffer
  private let engineQueue = DispatchQueue(label: "com.mtkg.macRemote.audio-player")
  private let logger = Logger(subsystem: "com.mtkg.macRemote", category: "audio")

  // Guarded by `stateLock`. Packets arrive on the receive thread, which only reads these.
  private let stateLock = NSLock()
  private var enabled = true
  /// True from the first packet until `stop` or a failed start; at most one start is queued.
  private var engineRequested = false

  // Confined to `engineQueue`.
  private var engine: AVAudioEngine?
  private var sourceNode: AVAudioSourceNode?
  private var configObserver: NSObjectProtocol?

  init(jitterBuffer: AudioJitterBuffer = AudioJitterBuffer()) {
    self.jitterBuffer = jitterBuffer
  }

  deinit {
    // Queued blocks hold `self` weakly, so nothing else can touch the engine here.
    stopEngine()
  }

  func setEnabled(_ enabled: Bool) {
    stateLock.lock()
    self.enabled = enabled
    stateLock.unlock()
    if !enabled { stop() }
  }

  func enqueue(_ packet: AudioPacket) {
    stateLock.lock()
    guard enabled else {
      stateLock.unlock()
      return
    }
    let shouldStart = !engineRequested
    engineRequested = true
    stateLock.unlock()

    jitterBuffer.enqueue(packet)
    if shouldStart {
      engineQueue.async { [weak self] in self?.startEngineIfNeeded() }
    }
  }

  func stop() {
    stateLock.lock()
    engineRequested = false
    stateLock.unlock()
    jitterBuffer.reset()
    engineQueue.async { [weak self] in self?.stopEngine() }
  }

  private var shouldRun: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return enabled && engineRequested
  }

  private func markStartFailed() {
    stateLock.lock()
    engineRequested = false
    stateLock.unlock()
  }

  private func startEngineIfNeeded() {
    guard shouldRun else { return }

    if let existing = engine {
      if !existing.isRunning {
        do {
          try existing.start()
        } catch {
          logger.error("audio engine restart failed: \(error.localizedDescription, privacy: .public)")
          stopEngine()
          markStartFailed()
        }
      }
      return
    }

    guard let format = AVAudioFormat(
      standardFormatWithSampleRate: Double(AudioPacket.sampleRate),
      channels: AVAudioChannelCount(AudioPacket.channelCount))
    else {
      markStartFailed()
      return
    }

    let engine = AVAudioEngine()
    let buffer = jitterBuffer
    let sourceNode = AVAudioSourceNode(format: format) {
      _, _, frameCount, audioBufferList -> OSStatus in
      let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
      guard abl.count >= 2,
        let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
        let right = abl[1].mData?.assumingMemoryBound(to: Float.self)
      else {
        for item in abl {
          if let ptr = item.mData {
            memset(ptr, 0, Int(item.mDataByteSize))
          }
        }
        return noErr
      }
      // Never waits for the receive thread: a busy buffer yields one period of silence.
      buffer.tryReadDeinterleaved(frameCount: Int(frameCount), left: left, right: right)
      return noErr
    }

    engine.attach(sourceNode)
    do {
      if #available(macOS 27.0, *) {
        try engine.connectNode(sourceNode, to: engine.mainMixerNode, format: format)
      } else {
        engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
      }
      engine.prepare()
      try engine.start()
    } catch {
      logger.error("audio engine start failed: \(error.localizedDescription, privacy: .public)")
      engine.stop()
      markStartFailed()
      return
    }

    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: nil
    ) { [weak self] _ in
      self?.engineQueue.async { [weak self] in
        guard let self, self.shouldRun, let currentEngine = self.engine,
          currentEngine === engine, !currentEngine.isRunning
        else { return }
        do {
          try currentEngine.start()
        } catch {
          self.logger.error(
            "audio engine configuration restart failed: \(error.localizedDescription, privacy: .public)")
        }
      }
    }

    self.engine = engine
    self.sourceNode = sourceNode
  }

  private func stopEngine() {
    if let observer = configObserver {
      NotificationCenter.default.removeObserver(observer)
      configObserver = nil
    }
    if let engine {
      engine.stop()
      if let sourceNode {
        engine.detach(sourceNode)
      }
    }
    sourceNode = nil
    engine = nil
  }
}

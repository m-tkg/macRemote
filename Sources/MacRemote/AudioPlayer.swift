import AVFoundation
import Foundation
import MacRemoteCore
import OSLog
import Synchronization

/// Plays decoded 48 kHz stereo PCM packets on Main via AVAudioEngine and AudioJitterBuffer.
final class AudioPlayer {
  private let jitterBuffer: AudioJitterBuffer
  private let engineQueue = DispatchQueue(label: "com.mtkg.macRemote.audio-player")
  private let logger = Logger(subsystem: "com.mtkg.macRemote", category: "audio")

  private struct State {
    var enabled = true
    /// True from the first packet until `stop` or a failed start; at most one start is queued.
    var engineRequested = false
  }

  /// Packets arrive on the receive thread; the engine queue and the main thread change this.
  private let state = Mutex(State())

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
    state.withLock { $0.enabled = enabled }
    if !enabled { stop() }
  }

  func enqueue(_ packet: AudioPacket) {
    let shouldStart: Bool? = state.withLock { state in
      guard state.enabled else { return nil }
      defer { state.engineRequested = true }
      return !state.engineRequested
    }
    guard let shouldStart else { return }

    jitterBuffer.enqueue(packet)
    if shouldStart {
      engineQueue.async { [weak self] in self?.startEngineIfNeeded() }
    }
  }

  func stop() {
    state.withLock { $0.engineRequested = false }
    jitterBuffer.reset()
    engineQueue.async { [weak self] in self?.stopEngine() }
  }

  private var shouldRun: Bool {
    state.withLock { $0.enabled && $0.engineRequested }
  }

  private func markStartFailed() {
    state.withLock { $0.engineRequested = false }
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
      engine.connect(sourceNode, to: engine.mainMixerNode, format: format)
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

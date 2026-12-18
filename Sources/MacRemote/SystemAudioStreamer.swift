import AVFoundation
import CoreAudio
import Foundation
import MacRemoteCore
import OSLog
import Synchronization

/// Sends everything Secondary plays to Main, and keeps it from playing on Secondary.
///
/// A Core Audio process tap on every other process captures the mixed output before the device
/// volume is applied, and `mutedWhenTapped` keeps that audio from reaching Secondary's own output
/// while the tap is read. Nothing on the output device is changed, so there is nothing to restore,
/// and volume or mute keys on Secondary have no effect on what Main hears.
final class SystemAudioStreamer {
  enum StreamerError: Error {
    case coreAudio(String, OSStatus)
    case unsupportedFormat
  }

  private static let maximumPendingSends = 8

  private let connection: RecordConnection
  private let queue = DispatchQueue(label: "com.mtkg.macRemote.audio-capture")
  private let logger = Logger(subsystem: "com.mtkg.macRemote", category: "audio")
  private let outputFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioPacket.sampleRate),
    channels: AVAudioChannelCount(AudioPacket.channelCount), interleaved: true)!

  private struct State {
    var stopped = false
    var pendingSends = 0
    // Created in `start`, destroyed in `stop`.
    var tapID = AudioObjectID(kAudioObjectUnknown)
    var aggregateID = AudioObjectID(kAudioObjectUnknown)
    var ioProcID: AudioDeviceIOProcID?
  }

  private let state = Mutex(State())

  // Confined to `queue`.
  private var inputFormat: AVAudioFormat?
  private var converter: AVAudioConverter?
  private var nextSequence: UInt64 = 0

  init(connection: RecordConnection) {
    self.connection = connection
  }

  deinit {
    stop()
  }

  /// Creates the tap and starts reading it. On failure everything created so far is released.
  func start() throws {
    do {
      try startTap()
    } catch {
      stop()
      throw error
    }
  }

  /// Stops reading the tap and releases it; Secondary's output plays normally again.
  func stop() {
    let (aggregateID, ioProcID, tapID) = state.withLock { state in
      state.stopped = true
      defer {
        state.aggregateID = AudioObjectID(kAudioObjectUnknown)
        state.ioProcID = nil
        state.tapID = AudioObjectID(kAudioObjectUnknown)
      }
      return (state.aggregateID, state.ioProcID, state.tapID)
    }

    if aggregateID != AudioObjectID(kAudioObjectUnknown) {
      if let ioProcID {
        AudioDeviceStop(aggregateID, ioProcID)
        AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
      }
      AudioHardwareDestroyAggregateDevice(aggregateID)
    }
    if tapID != AudioObjectID(kAudioObjectUnknown) {
      AudioHardwareDestroyProcessTap(tapID)
    }
  }

  private func startTap() throws {
    let excluded = Self.processObjectID(for: getpid()).map { [$0] } ?? []
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
    description.name = "macRemote"
    description.isPrivate = true
    description.muteBehavior = .mutedWhenTapped

    var tapID = AudioObjectID(kAudioObjectUnknown)
    try Self.check(AudioHardwareCreateProcessTap(description, &tapID), "create process tap")
    state.withLock { $0.tapID = tapID }

    var streamDescription = try Self.tapFormat(tapID)
    guard let inputFormat = AVAudioFormat(streamDescription: &streamDescription),
      inputFormat.commonFormat == .pcmFormatFloat32, inputFormat.channelCount > 0
    else {
      throw StreamerError.unsupportedFormat
    }
    queue.sync {
      self.inputFormat = inputFormat
      self.converter =
        inputFormat == outputFormat ? nil : AVAudioConverter(from: inputFormat, to: outputFormat)
    }

    let aggregate: [String: Any] = [
      kAudioAggregateDeviceNameKey: "macRemote audio",
      kAudioAggregateDeviceUIDKey: "com.mtkg.macRemote.audio.\(UUID().uuidString)",
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [
        [
          kAudioSubTapUIDKey: description.uuid.uuidString,
          kAudioSubTapDriftCompensationKey: true,
        ]
      ],
    ]
    var aggregateID = AudioObjectID(kAudioObjectUnknown)
    try Self.check(
      AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
      "create aggregate device")
    state.withLock { $0.aggregateID = aggregateID }

    var ioProcID: AudioDeviceIOProcID?
    try Self.check(
      AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) {
        [weak self] _, inputData, _, _, _ in
        self?.capture(inputData, format: inputFormat)
      }, "create IO proc")
    let stoppedMeanwhile = state.withLock { state in
      state.ioProcID = ioProcID
      return state.stopped
    }
    guard !stoppedMeanwhile else { return }
    try Self.check(AudioDeviceStart(aggregateID, ioProcID), "start aggregate device")
  }

  /// Runs on the Core Audio IO thread: copies the input and hands it to `queue`.
  private func capture(_ inputData: UnsafePointer<AudioBufferList>, format: AVAudioFormat) {
    let accepted = state.withLock { state in
      guard !state.stopped, state.pendingSends < Self.maximumPendingSends else { return false }
      state.pendingSends += 1
      return true
    }
    guard accepted else { return }

    let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
    let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
    let frames = input.first.map { Int($0.mDataByteSize) / max(bytesPerFrame, 1) } ?? 0
    guard frames > 0,
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
    else {
      finishSend()
      return
    }
    buffer.frameLength = AVAudioFrameCount(frames)
    let copy = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
    for index in 0..<min(input.count, copy.count) {
      guard let source = input[index].mData, let destination = copy[index].mData else { continue }
      memcpy(
        destination, source, min(Int(input[index].mDataByteSize), Int(copy[index].mDataByteSize)))
    }
    queue.async { [weak self] in
      guard let self else { return }
      defer { self.finishSend() }
      self.send(buffer)
    }
  }

  private func finishSend() {
    state.withLock { $0.pendingSends -= 1 }
  }

  /// Runs on `queue`.
  private func send(_ buffer: AVAudioPCMBuffer) {
    guard let interleaved = convert(buffer), interleaved.frameLength > 0,
      let samples = interleaved.floatChannelData?[0]
    else { return }
    let byteCount = Int(interleaved.frameLength) * AudioPacket.bytesPerFrame
    let pcm = Data(bytes: samples, count: byteCount)
    do {
      let packets = try AudioPacket.packets(startingSequence: nextSequence, pcmData: pcm)
      nextSequence &+= UInt64(packets.count)
      for packet in packets {
        guard !state.withLock({ $0.stopped }) else { return }
        try connection.send(.audio, packet.encoded)
      }
    } catch {
      // The session tears the streamer down when the connection fails.
      logger.error("audio send failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    guard let converter else { return buffer }
    let ratio = outputFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
      return nil
    }
    var consumed = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, inputStatus in
      if consumed {
        inputStatus.pointee = .noDataNow
        return nil
      }
      consumed = true
      inputStatus.pointee = .haveData
      return buffer
    }
    if status == .error {
      logger.error("audio conversion failed: \(error?.localizedDescription ?? "", privacy: .public)")
      return nil
    }
    return output
  }

  private static func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw StreamerError.coreAudio(operation, status) }
  }

  private static func tapFormat(_ tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format), "read tap format")
    return format
  }

  private static func processObjectID(for pid: pid_t) -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var pid = pid
    var objectID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid,
      &size, &objectID)
    guard status == noErr, objectID != AudioObjectID(kAudioObjectUnknown) else { return nil }
    return objectID
  }
}

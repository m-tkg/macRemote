import Foundation
import os

/// One packet of 48 kHz stereo interleaved Float32 PCM audio sent on `RecordChannel.audio`.
public struct AudioPacket: Equatable {
  public static let sampleRate: UInt32 = 48_000
  public static let channelCount: Int = 2
  public static let bytesPerSample: Int = 4
  public static let bytesPerFrame: Int = channelCount * bytesPerSample
  public static let maximumFrameCount: Int = 4_800
  public static let defaultPacketFrameCount: Int = 960
  public static let headerSize: Int = 13
  public static let formatFloat32Stereo48k: UInt8 = 1

  public let sequence: UInt64
  public let frameCount: UInt32
  public let pcmData: Data

  public init(sequence: UInt64, frameCount: UInt32, pcmData: Data) throws {
    guard frameCount > 0, frameCount <= UInt32(Self.maximumFrameCount),
      pcmData.count == Int(frameCount) * Self.bytesPerFrame
    else {
      throw RemoteError.invalidRecord
    }
    self.sequence = sequence
    self.frameCount = frameCount
    self.pcmData = pcmData
  }

  /// Encodes format tag, big-endian sequence number, big-endian frame count, and PCM bytes.
  public var encoded: Data {
    var data = Data(capacity: Self.headerSize + pcmData.count)
    data.append(Self.formatFloat32Stereo48k)
    data.appendUInt64(sequence)
    data.appendBE(frameCount)
    data.append(pcmData)
    return data
  }

  /// Splits an interleaved Float32 stereo buffer into bounded packets with sequential numbers.
  public static func packets(
    startingSequence: UInt64, pcmData: Data, maxFramesPerPacket: Int = defaultPacketFrameCount
  ) throws -> [AudioPacket] {
    guard maxFramesPerPacket > 0, maxFramesPerPacket <= maximumFrameCount,
      !pcmData.isEmpty, pcmData.count % bytesPerFrame == 0
    else {
      throw RemoteError.invalidRecord
    }
    let totalFrames = pcmData.count / bytesPerFrame
    var packets: [AudioPacket] = []
    packets.reserveCapacity((totalFrames + maxFramesPerPacket - 1) / maxFramesPerPacket)
    var frameOffset = 0
    var sequence = startingSequence
    while frameOffset < totalFrames {
      let chunkFrames = min(maxFramesPerPacket, totalFrames - frameOffset)
      let byteStart = pcmData.index(pcmData.startIndex, offsetBy: frameOffset * bytesPerFrame)
      let byteEnd = pcmData.index(byteStart, offsetBy: chunkFrames * bytesPerFrame)
      packets.append(
        try AudioPacket(
          sequence: sequence,
          frameCount: UInt32(chunkFrames),
          pcmData: Data(pcmData[byteStart..<byteEnd])))
      frameOffset += chunkFrames
      sequence &+= 1
    }
    return packets
  }

  /// Decodes an audio packet and rejects malformed headers, formats, or payload lengths.
  public static func decode(_ data: Data) throws -> AudioPacket {
    let maximumPacketBytes = headerSize + maximumFrameCount * bytesPerFrame
    guard data.count >= headerSize, data.count <= maximumPacketBytes else {
      throw RemoteError.invalidRecord
    }
    let start = data.startIndex
    guard data[start] == formatFloat32Stereo48k else {
      throw RemoteError.invalidRecord
    }
    let sequence = readUInt64(data, offset: 1)
    let frameCount = readUInt32(data, offset: 9)
    guard frameCount > 0, frameCount <= UInt32(maximumFrameCount),
      data.count == headerSize + Int(frameCount) * bytesPerFrame
    else {
      throw RemoteError.invalidRecord
    }
    let payloadStart = data.index(start, offsetBy: headerSize)
    return try AudioPacket(
      sequence: sequence,
      frameCount: frameCount,
      pcmData: Data(data[payloadStart..<data.endIndex]))
  }

  private static func readUInt64(_ data: Data, offset: Int) -> UInt64 {
    let start = data.index(data.startIndex, offsetBy: offset)
    return data[start..<data.index(start, offsetBy: 8)].reduce(UInt64(0)) {
      ($0 << 8) | UInt64($1)
    }
  }

  private static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
    let start = data.index(data.startIndex, offsetBy: offset)
    return data[start..<data.index(start, offsetBy: 4)].reduce(UInt32(0)) {
      ($0 << 8) | UInt32($1)
    }
  }
}

/// Fixed-capacity stereo Float32 ring buffer with priming delay, overflow drop, and silence fill.
public final class AudioJitterBuffer: @unchecked Sendable {
  public struct Stats: Equatable {
    public let bufferedFrames: Int
    public let droppedFrames: UInt64
    public let underrunCount: UInt64
    public let isPriming: Bool
  }

  public let capacityFrames: Int
  public let targetDelayFrames: Int

  private let unfairLock: os_unfair_lock_t
  private var ring: [Float]
  private var headFrame = 0
  private var countFrames = 0
  private var priming: Bool
  private var lastSequence: UInt64?
  private var droppedFrames: UInt64 = 0
  private var underrunCount: UInt64 = 0

  /// Default capacity is 80 ms (3,840 frames) with a 40 ms (1,920 frames) priming target at 48 kHz.
  public init(capacityFrames: Int = 3_840, targetDelayFrames: Int = 1_920) {
    let clampedCapacity = max(1, capacityFrames)
    let clampedTarget = min(clampedCapacity, max(0, targetDelayFrames))
    self.capacityFrames = clampedCapacity
    self.targetDelayFrames = clampedTarget
    self.priming = clampedTarget > 0
    self.unfairLock = .allocate(capacity: 1)
    self.unfairLock.initialize(to: os_unfair_lock())
    self.ring = [Float](repeating: 0, count: clampedCapacity * AudioPacket.channelCount)
  }

  deinit {
    unfairLock.deinitialize(count: 1)
    unfairLock.deallocate()
  }

  public var stats: Stats {
    withUnfairLock {
      Stats(
        bufferedFrames: countFrames,
        droppedFrames: droppedFrames,
        underrunCount: underrunCount,
        isPriming: priming)
    }
  }

  /// Appends decoded stereo Float32 PCM frames, dropping the oldest frames if capacity is exceeded.
  public func enqueue(_ packet: AudioPacket) {
    let incomingFrames = Int(packet.frameCount)
    guard incomingFrames > 0 else { return }
    packet.pcmData.withUnsafeBytes { rawBytes in
      guard let baseAddress = rawBytes.baseAddress else { return }
      let byteCount = rawBytes.count
      withUnfairLock {
        if let last = lastSequence, packet.sequence <= last {
          return
        }
        lastSequence = packet.sequence
        guard byteCount == incomingFrames * AudioPacket.bytesPerFrame else { return }

        var sourceFrameStart = 0
        var framesToCopy = incomingFrames
        if framesToCopy >= capacityFrames {
          let skippedFromPacket = framesToCopy - capacityFrames
          droppedFrames += UInt64(countFrames + skippedFromPacket)
          headFrame = 0
          countFrames = 0
          sourceFrameStart = skippedFromPacket
          framesToCopy = capacityFrames
        } else if countFrames + framesToCopy > capacityFrames {
          let overflow = countFrames + framesToCopy - capacityFrames
          headFrame = (headFrame + overflow) % capacityFrames
          countFrames -= overflow
          droppedFrames += UInt64(overflow)
        }

        let tailFrame = (headFrame + countFrames) % capacityFrames
        let channels = AudioPacket.channelCount
        for i in 0..<framesToCopy {
          let srcByteOffset = (sourceFrameStart + i) * AudioPacket.bytesPerFrame
          let dstFrame = (tailFrame + i) % capacityFrames
          let dstSampleOffset = dstFrame * channels
          let leftBits = baseAddress.loadUnaligned(
            fromByteOffset: srcByteOffset, as: UInt32.self)
          let rightBits = baseAddress.loadUnaligned(
            fromByteOffset: srcByteOffset + 4, as: UInt32.self)
          let left = Float(bitPattern: UInt32(littleEndian: leftBits))
          let right = Float(bitPattern: UInt32(littleEndian: rightBits))
          ring[dstSampleOffset] = left.isFinite ? left : 0
          ring[dstSampleOffset + 1] = right.isFinite ? right : 0
        }
        countFrames += framesToCopy
        if priming && countFrames >= targetDelayFrames {
          priming = false
        }
      }
    }
  }

  /// Reads non-interleaved stereo frames for `AVAudioSourceNode`, padding shortfalls with silence.
  @discardableResult
  public func readDeinterleaved(
    frameCount: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>
  ) -> Int {
    readLocked(
      frameCount: frameCount,
      writeFrame: { index, l, r in
        left[index] = l
        right[index] = r
      },
      zeroRange: { start, end in
        for i in start..<end {
          left[i] = 0
          right[i] = 0
        }
      })
  }

  /// Real-time variant of `readDeinterleaved`: never blocks on the lock. When the writer holds
  /// it, the whole period is silence and nothing is consumed. Returns the frames read.
  @discardableResult
  public func tryReadDeinterleaved(
    frameCount: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>
  ) -> Int {
    guard frameCount > 0 else { return 0 }
    guard os_unfair_lock_trylock(unfairLock) else {
      left.update(repeating: 0, count: frameCount)
      right.update(repeating: 0, count: frameCount)
      return 0
    }
    defer { os_unfair_lock_unlock(unfairLock) }
    return readHoldingLock(
      frameCount: frameCount,
      writeFrame: { index, l, r in
        left[index] = l
        right[index] = r
      },
      zeroRange: { start, end in
        for i in start..<end {
          left[i] = 0
          right[i] = 0
        }
      })
  }

  /// Reads interleaved stereo frames into a caller-provided buffer, padding shortfalls with silence.
  @discardableResult
  public func readInterleaved(frameCount: Int, into output: UnsafeMutablePointer<Float>) -> Int {
    readLocked(
      frameCount: frameCount,
      writeFrame: { index, l, r in
        let base = index * AudioPacket.channelCount
        output[base] = l
        output[base + 1] = r
      },
      zeroRange: { start, end in
        let sampleStart = start * AudioPacket.channelCount
        let sampleEnd = end * AudioPacket.channelCount
        for i in sampleStart..<sampleEnd {
          output[i] = 0
        }
      })
  }

  /// Convenience helper that returns interleaved stereo samples, padding shortfalls with silence.
  public func readInterleaved(frameCount: Int) -> [Float] {
    guard frameCount > 0 else { return [] }
    var output = [Float](repeating: 0, count: frameCount * AudioPacket.channelCount)
    output.withUnsafeMutableBufferPointer { buffer in
      if let base = buffer.baseAddress {
        _ = readInterleaved(frameCount: frameCount, into: base)
      }
    }
    return output
  }

  /// Clears buffered audio and resets priming state.
  public func reset(resetSequence: Bool = true) {
    withUnfairLock {
      headFrame = 0
      countFrames = 0
      priming = targetDelayFrames > 0
      if resetSequence {
        lastSequence = nil
      }
    }
  }

  private func withUnfairLock<T>(_ body: () -> T) -> T {
    os_unfair_lock_lock(unfairLock)
    defer { os_unfair_lock_unlock(unfairLock) }
    return body()
  }

  private func readLocked(
    frameCount: Int,
    writeFrame: (Int, Float, Float) -> Void,
    zeroRange: (Int, Int) -> Void
  ) -> Int {
    guard frameCount > 0 else { return 0 }
    return withUnfairLock {
      readHoldingLock(frameCount: frameCount, writeFrame: writeFrame, zeroRange: zeroRange)
    }
  }

  private func readHoldingLock(
    frameCount: Int,
    writeFrame: (Int, Float, Float) -> Void,
    zeroRange: (Int, Int) -> Void
  ) -> Int {
    if priming {
      if countFrames < targetDelayFrames {
        zeroRange(0, frameCount)
        return 0
      }
      priming = false
    }
    let framesToRead = min(frameCount, countFrames)
    let channels = AudioPacket.channelCount
    for i in 0..<framesToRead {
      let srcFrame = (headFrame + i) % capacityFrames
      let srcSample = srcFrame * channels
      writeFrame(i, ring[srcSample], ring[srcSample + 1])
    }
    headFrame = (headFrame + framesToRead) % capacityFrames
    countFrames -= framesToRead
    if framesToRead < frameCount {
      zeroRange(framesToRead, frameCount)
      underrunCount += 1
      if targetDelayFrames > 0 {
        priming = true
      }
    }
    return framesToRead
  }
}

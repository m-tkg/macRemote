import CoreMedia
import CoreGraphics
import CoreVideo
import Foundation
import Synchronization
import IOSurface
import MacRemoteCore
import VideoToolbox

struct DecodedHEVCFrame {
  let pixelBuffer: CVPixelBuffer
  var surface: IOSurface? { CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() }
}

final class HEVCDecoder {
  fileprivate final class ResultBox {
    let semaphore = DispatchSemaphore(value: 0)
    private let result = Mutex<(OSStatus, CVPixelBuffer?)?>(nil)
    func store(_ status: OSStatus, _ pixelBuffer: CVPixelBuffer?) {
      result.withLock { $0 = (status, pixelBuffer) }
      semaphore.signal()
    }
    func load() -> (OSStatus, CVPixelBuffer?)? { result.withLock { $0 } }
  }

  /// Guards the session, format description and parameter sets; held for a whole decode.
  private let lock = Mutex(())
  private var session: VTDecompressionSession?
  private var formatDescription: CMFormatDescription?
  private var parameterSets: [Data] = []
  private let width: Int
  private let height: Int

  init(width: Int, height: Int) { self.width = width; self.height = height }
  deinit { invalidate() }

  func invalidate() {
    lock.withLock { _ in invalidateLocked() }
  }

  private func invalidateLocked() {
    let old = session
    session = nil
    formatDescription = nil
    parameterSets = []
    if let old {
      VTDecompressionSessionWaitForAsynchronousFrames(old)
      VTDecompressionSessionInvalidate(old)
    }
  }

  func decode(_ bytes: Data, isKeyframe: Bool) throws -> DecodedHEVCFrame {
    try lock.withLock { _ in try decodeLocked(bytes, isKeyframe: isKeyframe) }
  }

  private func decodeLocked(_ bytes: Data, isKeyframe: Bool) throws -> DecodedHEVCFrame {
    let nals = try Self.nalUnits(bytes)
    let sets = [32, 33, 34].compactMap { type in nals.first(where: { Self.nalType($0) == type }) }
    if isKeyframe, sets.count == 3, sets != parameterSets { invalidateLocked() }
    if session == nil {
      guard isKeyframe, sets.count == 3 else { throw RemoteError.invalidRecord }
      try createSession(sets)
    }
    guard let session, let format = formatDescription else { throw RemoteError.invalidRecord }
    var sampleBytes = Data()
    for nal in nals where (0...31).contains(Self.nalType(nal)) {
      var length = UInt32(nal.count).bigEndian
      withUnsafeBytes(of: &length) { sampleBytes.append(contentsOf: $0) }
      sampleBytes.append(nal)
    }
    guard !sampleBytes.isEmpty else { throw RemoteError.invalidRecord }
    var block: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: sampleBytes.count,
      blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
      dataLength: sampleBytes.count, flags: 0, blockBufferOut: &block)
    guard status == kCMBlockBufferNoErr, let block else { throw RemoteError.invalidRecord }
    status = sampleBytes.withUnsafeBytes { source in
      guard let base = source.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
      return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
        offsetIntoDestination: 0, dataLength: sampleBytes.count)
    }
    guard status == kCMBlockBufferNoErr else { throw RemoteError.invalidRecord }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var sampleSize = sampleBytes.count
    var sample: CMSampleBuffer?
    status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
      formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
      sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
      sampleBufferOut: &sample)
    guard status == noErr, let sample else { throw RemoteError.invalidRecord }
    let resultBox = ResultBox()
    let frameRef = Unmanaged.passRetained(resultBox).toOpaque()
    var info = VTDecodeInfoFlags()
    status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [],
      frameRefcon: frameRef, infoFlagsOut: &info)
    guard status == noErr else {
      Unmanaged<ResultBox>.fromOpaque(frameRef).release()
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    guard resultBox.semaphore.wait(timeout: .now() + 5) == .success else {
      VTDecompressionSessionWaitForAsynchronousFrames(session)
      guard let completed = resultBox.load() else {
        throw NSError(domain: NSOSStatusErrorDomain, code: -1)
      }
      guard completed.0 == noErr, let pixel = completed.1 else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(completed.0 == noErr ? -1 : completed.0))
      }
      return try makeFrame(pixel)
    }
    guard let completed = resultBox.load(), completed.0 == noErr,
      let pixel = completed.1 else {
      let callback = resultBox.load()
      let callbackStatus = callback?.0 ?? -1
      throw NSError(domain: NSOSStatusErrorDomain,
                    code: Int(callbackStatus == noErr ? -1 : callbackStatus))
    }
    return try makeFrame(pixel)
  }

  private func makeFrame(_ pixel: CVPixelBuffer) throws -> DecodedHEVCFrame {
    guard CVPixelBufferGetWidth(pixel) == width,
      CVPixelBufferGetHeight(pixel) == height else {
      throw RemoteError.invalidRecord
    }
    if let surface = CVPixelBufferGetIOSurface(pixel)?.takeUnretainedValue() {
      IOSurfaceSetValue(surface, kIOSurfaceColorSpace, CGColorSpace.displayP3)
    }
    return DecodedHEVCFrame(pixelBuffer: pixel)
  }

  private func createSession(_ sets: [Data]) throws {
    guard sets.count == 3, sets.allSatisfy({ !$0.isEmpty }) else { throw RemoteError.invalidRecord }
    var format: CMFormatDescription?
    let status = sets[0].withUnsafeBytes { vps in
      sets[1].withUnsafeBytes { sps in
        sets[2].withUnsafeBytes { pps in
          guard let v = vps.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let s = sps.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let p = pps.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return OSStatus(-1) }
          let pointers = [v, s, p]
          return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: 3,
            parameterSetPointers: pointers, parameterSetSizes: sets.map(\.count),
            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
      }
    }
    guard status == noErr, let format else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    var created: VTDecompressionSession?
    var callback = VTDecompressionOutputCallbackRecord(
      decompressionOutputCallback: hevcDecoderCallback, decompressionOutputRefCon: nil)
    let result = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
      formatDescription: format,
      decoderSpecification: [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary,
      imageBufferAttributes: attributes as CFDictionary, outputCallback: &callback,
      decompressionSessionOut: &created)
    guard result == noErr, let created else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
    let realTimeStatus = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime,
                                              value: kCFBooleanTrue)
    guard realTimeStatus == noErr else {
      VTDecompressionSessionInvalidate(created)
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(realTimeStatus))
    }
    session = created
    formatDescription = format
    parameterSets = sets
  }

  private static func nalUnits(_ bytes: Data) throws -> [Data] {
    let raw = [UInt8](bytes)
    var cursor = 0
    var result: [Data] = []
    while cursor < raw.count {
      guard raw.count - cursor >= 4 else { throw RemoteError.invalidRecord }
      let length = Int(read32(raw, cursor)); cursor += 4
      guard length > 0, length <= raw.count - cursor else { throw RemoteError.invalidRecord }
      result.append(Data(raw[cursor..<cursor + length])); cursor += length
    }
    return result
  }
  private static func read32(_ b: [UInt8], _ i: Int) -> UInt32 {
    b[i..<i + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
  }
  private static func nalType(_ nal: Data) -> Int { nal.first.map { Int(($0 >> 1) & 0x3f) } ?? -1 }
}

private let hevcDecoderCallback: VTDecompressionOutputCallback = { _, frameRefcon, status, _, image, _, _ in
  guard let frameRefcon else { return }
  Unmanaged<HEVCDecoder.ResultBox>.fromOpaque(frameRefcon).takeRetainedValue().store(status, image)
}

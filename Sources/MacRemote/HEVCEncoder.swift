import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import MacRemoteCore
import VideoToolbox

/// Low latency hardware HEVC encoder for full captured frames.
final class HEVCEncoder {
  fileprivate final class ResultBox {
    let semaphore = DispatchSemaphore(value: 0)
    private let result = Mutex<Result<(Data, Bool), Error>?>(nil)
    func store(_ result: Result<(Data, Bool), Error>) {
      self.result.withLock { $0 = result }
      semaphore.signal()
    }
    func load() -> Result<(Data, Bool), Error>? { result.withLock { $0 } }
  }

  private(set) var width: Int
  private(set) var height: Int
  private let bitRate: Int
  /// Nil once invalidated.
  private let session = Mutex<VTCompressionSession?>(nil)

  init(width: Int, height: Int, bitRate: Int = 50_000_000) throws {
    self.width = width; self.height = height; self.bitRate = bitRate
    let specification: [CFString: Any] = [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
      kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
    ]
    var created: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
      width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
      encoderSpecification: specification as CFDictionary, imageBufferAttributes: nil,
      compressedDataAllocator: nil, outputCallback: hevcEncoderCallback,
      refcon: nil, compressionSessionOut: &created)
    guard status == noErr, let created else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    session.withLock { $0 = created }
    let properties: [(CFString, CFTypeRef)] = [
      (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
      (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
      (kVTCompressionPropertyKey_ExpectedFrameRate, 60 as CFNumber),
      (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 10 as CFNumber),
      (kVTCompressionPropertyKey_AverageBitRate, bitRate as CFNumber),
      (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65),
      (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB),
      (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
    ]
    for (key, value) in properties {
      let propertyStatus = VTSessionSetProperty(created, key: key, value: value)
      if propertyStatus != noErr {
        NSLog("HEVC encoder property %@ failed: %d", key as String, propertyStatus)
      }
    }
    let prepared = VTCompressionSessionPrepareToEncodeFrames(created)
    guard prepared == noErr else { invalidate(); throw NSError(domain: NSOSStatusErrorDomain, code: Int(prepared)) }
  }

  deinit { invalidate() }

  func matches(width: Int, height: Int, bitRateMbps: Int) -> Bool {
    self.width == width && self.height == height && bitRate == bitRateMbps * 1_000_000
      && session.withLock { $0 != nil }
  }

  func invalidate() {
    let old = session.withLock { session in
      defer { session = nil }
      return session
    }
    guard let old else { return }
    VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
    VTCompressionSessionInvalidate(old)
  }

  func encode(_ pixelBuffer: CVPixelBuffer, captureTimeNanoseconds: UInt64,
              forceKeyframe: Bool) throws -> (Data, Bool) {
    let current = session.withLock { $0 }
    guard let current else { throw RemoteError.invalidRecord }
    let box = ResultBox()
    var flags = VTEncodeInfoFlags()
    let properties: CFDictionary? = forceKeyframe
      ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let boxRef = Unmanaged.passRetained(box).toOpaque()
    let status = VTCompressionSessionEncodeFrame(current, imageBuffer: pixelBuffer,
      presentationTimeStamp: CMTime(value: CMTimeValue(captureTimeNanoseconds), timescale: 1_000_000_000),
      duration: CMTime(value: 1, timescale: 60), frameProperties: properties,
      sourceFrameRefcon: boxRef, infoFlagsOut: &flags)
    guard status == noErr else { Unmanaged<ResultBox>.fromOpaque(boxRef).release(); throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    guard box.semaphore.wait(timeout: .now() + 10) == .success,
      let result = box.load() else { throw NSError(domain: NSOSStatusErrorDomain, code: -1) }
    return try result.get()
  }

  fileprivate static func complete(_ box: ResultBox, status: OSStatus, sample: CMSampleBuffer?) {
    guard status == noErr, let sample, let block = CMSampleBufferGetDataBuffer(sample) else {
      box.store(.failure(NSError(domain: NSOSStatusErrorDomain, code: Int(status == noErr ? -1 : status))))
      return
    }
    var totalLength = 0
    let dataStatus = CMBlockBufferGetDataLength(block) == 0 ? kCMBlockBufferBadLengthParameterErr : noErr
    totalLength = CMBlockBufferGetDataLength(block)
    guard dataStatus == noErr, totalLength > 0 else { box.store(.failure(RemoteError.invalidRecord)); return }
    var frameData = Data(count: totalLength)
    let copyStatus = frameData.withUnsafeMutableBytes { destination in
      guard let base = destination.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
      return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLength, destination: base)
    }
    guard copyStatus == kCMBlockBufferNoErr else { box.store(.failure(RemoteError.invalidRecord)); return }
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
      as? [[CFString: Any]]
    let keyframe = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    var accessUnit = Data()
    if keyframe {
      guard let description = CMSampleBufferGetFormatDescription(sample) else {
        box.store(.failure(RemoteError.invalidRecord)); return
      }
      var count = 0
      var nalLength: Int32 = 0
      let parameterStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(description,
        parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength)
      guard parameterStatus == noErr, count >= 3, nalLength == 4 else {
        box.store(.failure(RemoteError.invalidRecord)); return
      }
      for index in 0..<count {
        var parameterSet: UnsafePointer<UInt8>?
        var size = 0
        let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(description,
          parameterSetIndex: index, parameterSetPointerOut: &parameterSet,
          parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard status == noErr, let parameterSet, size > 0 else {
          box.store(.failure(RemoteError.invalidRecord)); return
        }
        var length = UInt32(size).bigEndian
        withUnsafeBytes(of: &length) { accessUnit.append(contentsOf: $0) }
        accessUnit.append(UnsafeBufferPointer(start: parameterSet, count: size))
      }
    }
    accessUnit.append(frameData)
    box.store(.success((accessUnit, keyframe)))
  }
}

private let hevcEncoderCallback: VTCompressionOutputCallback = { _, sourceFrameRefcon, status, _, sample in
  guard let sourceFrameRefcon else { return }
  let box = Unmanaged<HEVCEncoder.ResultBox>.fromOpaque(sourceFrameRefcon).takeRetainedValue()
  HEVCEncoder.complete(box, status: status, sample: sample)
}

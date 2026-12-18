import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Synchronization

/// Hands decoded frames to the screen's display layer and acknowledges each once it is queued.
final class FrameSink {
  private let layer = Mutex<AVSampleBufferDisplayLayer?>(nil)

  func attach(_ displayLayer: AVSampleBufferDisplayLayer?) {
    layer.withLock { $0 = displayLayer }
  }

  /// Shows the frame as soon as possible; `displayed` runs after it is queued or dropped.
  func display(_ pixelBuffer: CVPixelBuffer, displayed: @escaping () -> Void) {
    guard let sample = Self.sampleBuffer(pixelBuffer) else {
      displayed()
      return
    }
    DispatchQueue.main.async { [weak self] in
      defer { displayed() }
      guard let target = self?.layer.withLock({ $0 }) else { return }
      let renderer = target.sampleBufferRenderer
      if renderer.status == .failed { renderer.flush() }
      renderer.enqueue(sample)
    }
  }

  func clear() {
    DispatchQueue.main.async { [weak self] in
      self?.layer.withLock { $0 }?.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }
  }

  private static func sampleBuffer(_ pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
      == noErr, let format
    else { return nil }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescription: format,
      sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample
    else { return nil }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
      CFArrayGetCount(attachments) > 0
    {
      let dictionary = unsafeBitCast(
        CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
  }
}

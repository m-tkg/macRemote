import CoreGraphics
import CoreVideo
import Darwin
import IOSurface
import MacRemoteCore

final class IOSurfaceFramePool {
  let surfaces: [IOSurface]
  let decoder: TileDecoder
  let width: Int
  let height: Int

  private var latestIndex: Int?
  private var writingIndex: Int?
  private let bytesPerRow: Int

  init(stream: StreamStart) throws {
    width = Int(stream.width)
    height = Int(stream.height)
    decoder = try TileDecoder(width: width, height: height)
    bytesPerRow = (width * 4 + 63) & ~63
    let properties: [String: Any] = [
      kIOSurfaceWidth as String: width,
      kIOSurfaceHeight as String: height,
      kIOSurfaceBytesPerElement as String: 4,
      kIOSurfaceBytesPerRow as String: bytesPerRow,
      kIOSurfacePixelFormat as String: UInt32(kCVPixelFormatType_32BGRA),
      kIOSurfaceAllocSize as String: bytesPerRow * height,
    ]
    var allocated: [IOSurface] = []
    for _ in 0..<4 {
      guard let surface = IOSurfaceCreate(properties as CFDictionary) else {
        throw RemoteError.invalidRecord
      }
      IOSurfaceSetValue(surface, kIOSurfaceColorSpace, CGColorSpace.displayP3)
      allocated.append(surface)
    }
    surfaces = allocated
  }

  func apply(_ fragment: VideoFragment) throws -> IOSurface? {
    if fragment.index == 0 {
      try beginFrame()
    }
    guard let writingIndex else { throw RemoteError.invalidRecord }
    let baseAddress = IOSurfaceGetBaseAddress(surfaces[writingIndex])
    do {
      let finished = try decoder.apply(
        fragment,
        to: baseAddress,
        bytesPerRow: IOSurfaceGetBytesPerRow(surfaces[writingIndex]),
        bufferID: writingIndex)
      guard fragment.isLast else { return nil }
      IOSurfaceUnlock(surfaces[writingIndex], [], nil)
      let surface = surfaces[writingIndex]
      latestIndex = writingIndex
      self.writingIndex = nil
      guard finished == fragment.frame else { throw RemoteError.invalidRecord }
      return surface
    } catch {
      abortFrame()
      throw error
    }
  }

  func abortFrame() {
    guard let writingIndex else { return }
    IOSurfaceUnlock(surfaces[writingIndex], [], nil)
    self.writingIndex = nil
  }

  private func beginFrame() throws {
    guard writingIndex == nil else { throw RemoteError.invalidRecord }
    let deadline = DispatchTime.now().uptimeNanoseconds + 100_000_000
    var availableIndex: Int?
    repeat {
      availableIndex = surfaces.indices.first { candidate in
        candidate != latestIndex && !IOSurfaceIsInUse(surfaces[candidate])
      }
      if availableIndex == nil { usleep(1_000) }
    } while availableIndex == nil && DispatchTime.now().uptimeNanoseconds < deadline
    guard let index = availableIndex else { throw RemoteError.invalidRecord }
    let target = surfaces[index]
    guard IOSurfaceLock(target, [], nil) == kIOReturnSuccess else {
      throw RemoteError.invalidRecord
    }
    let targetAddress = IOSurfaceGetBaseAddress(target)
    if let latestIndex {
      let source = surfaces[latestIndex]
      guard IOSurfaceLock(source, .readOnly, nil) == kIOReturnSuccess else {
        IOSurfaceUnlock(target, [], nil)
        throw RemoteError.invalidRecord
      }
      let sourceAddress = IOSurfaceGetBaseAddress(source)
      defer { IOSurfaceUnlock(source, .readOnly, nil) }
      do {
        try decoder.synchronize(
          bufferID: index,
          from: sourceAddress,
          sourceBytesPerRow: IOSurfaceGetBytesPerRow(source),
          to: targetAddress,
          targetBytesPerRow: IOSurfaceGetBytesPerRow(target))
      } catch {
        IOSurfaceUnlock(target, [], nil)
        throw error
      }
    }
    writingIndex = index
  }
}
